//! Tests for host collections, charts, presentation propagation, and widgets.

const std = @import("std");
const table_view = @import("../runtime/table_view.zig");
const check = @import("../compiler/check.zig");
const diagnostic = @import("../compiler/diagnostic.zig");
const parse = @import("../compiler/parse.zig");
const source_mod = @import("../base/source.zig");
const syntax = @import("../ir/syntax.zig");
const type_table = @import("../runtime/type_table.zig");
const cell_mod = @import("../compiler/cell.zig");
const module_mod = @import("../compiler/module.zig");
const presentation = @import("kiki_presentation");
const obj_mod = @import("../runtime/object.zig");
const scheduler_mod = @import("../runtime/scheduler.zig");
const workspace_mod = @import("../workspace/workspace.zig");
const helpers = @import("helpers.zig");

const Workspace = workspace_mod.Workspace;
const CellStatus = workspace_mod.CellStatus;
const addTestSource = helpers.addTestSource;
const updateAndRun = helpers.updateAndRun;

test "host collections read as typed provider tables and mutate through the gateway" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    try workspace.registerHostCollection(.{
        .module = "io",
        .member = "members",
        .op = "app/member-table",
        .columns = &.{ .{ .name = "Name" }, .{ .name = "Email" }, .{ .name = "Role" } },
        .insert = &.{ "Email", "Role" },
        .update = &.{"Role"},
        .can_delete = true,
    });

    const Host = struct {
        allocator: std.mem.Allocator,
        last_op: []u8 = &.{},
        last_payload: []u8 = &.{},

        fn callback(
            raw: ?*anyopaque,
            allocator: std.mem.Allocator,
            mode: scheduler_mod.HostCallMode,
            op: []const u8,
            payload: []const u8,
        ) anyerror!scheduler_mod.HostResult {
            _ = allocator;
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (!std.mem.eql(u8, op, "app/member-table")) return .{ .unavailable = "unknown op" };
            if (mode == .read and payload.len == 0) {
                return .{ .ready = "key,Name,Email,Role\nuser:1,Ada,a@x.test,owner\nuser:2,Bo,b@x.test,viewer" };
            }
            self.allocator.free(self.last_op);
            self.allocator.free(self.last_payload);
            self.last_op = try self.allocator.dupe(u8, op);
            self.last_payload = try self.allocator.dupe(u8, payload);
            return .{ .ready = "ok" };
        }
    };
    var host: Host = .{ .allocator = std.testing.allocator };
    defer {
        std.testing.allocator.free(host.last_op);
        std.testing.allocator.free(host.last_payload);
    }
    _ = workspace.setHost(.{ .context = &host, .call = Host.callback });
    defer _ = workspace.setHost(.{});

    const source = try addTestSource(&workspace,
        \\> members = io.members
        \\> viewers = members |> filter Role == "viewer"
        \\> promote = table.update members (members |> filter Email == "b@x.test") {Role = "editor"}
        \\> invite = table.insert members [{Email = "c@x.test" Role = "viewer"}]
        \\> boot = table.delete members (members |> filter Email == "b@x.test")
        \\> bad = table.insert members [{Name = "X" Email = "c@x.test" Role = "viewer"}]
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    // `Name` is generated, not insertable: exactly the last cell diagnoses.
    try std.testing.expectEqual(@as(usize, 1), artifact.check.?.diagnostics.items.len);

    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[2].id));
    try std.testing.expect(workspace.taskFailure(artifact.cells.items[2].id) == null);
    try std.testing.expectEqualStrings("app/member-table", host.last_op);
    try std.testing.expectEqualStrings(
        \\{"kind":"update","keys":["user:2"],"patch":{"Role":"editor"}}
    , host.last_payload);

    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[3].id));
    try std.testing.expectEqualStrings(
        \\{"kind":"insert","rows":[{"Email":"c@x.test","Role":"viewer"}]}
    , host.last_payload);

    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[4].id));
    try std.testing.expectEqualStrings(
        \\{"kind":"delete","keys":["user:2"]}
    , host.last_payload);
}

test "a host collection takes a direct target and table-valued rows" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    try workspace.registerHostCollection(.{
        .module = "io",
        .member = "members",
        .op = "app/member-table",
        .columns = &.{ .{ .name = "Name" }, .{ .name = "Email" }, .{ .name = "Role" } },
        .insert = &.{ "Email", "Role" },
        .update = &.{"Role"},
        .can_delete = true,
    });
    const Host = struct {
        allocator: std.mem.Allocator,
        last_payload: []u8 = &.{},

        fn callback(raw: ?*anyopaque, _: std.mem.Allocator, mode: scheduler_mod.HostCallMode, _: []const u8, payload: []const u8) anyerror!scheduler_mod.HostResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (mode == .read and payload.len == 0) return .{ .ready = "key,Name,Email,Role\nuser:1,Ada,a@x.test,owner" };
            self.allocator.free(self.last_payload);
            self.last_payload = try self.allocator.dupe(u8, payload);
            return .{ .ready = "ok" };
        }
    };
    var host: Host = .{ .allocator = std.testing.allocator };
    defer std.testing.allocator.free(host.last_payload);
    _ = workspace.setHost(.{ .context = &host, .call = Host.callback });
    defer _ = workspace.setHost(.{});

    // Mutations against a concrete host collection accept both record literals and table literals.
    const source = try addTestSource(&workspace,
        \\> direct = table.insert io.members [{Email = "c@x.test" Role = "viewer"}]
        \\> rows = |Email Role| "c@x.test" viewer "d@x.test" guest
        \\> batch = table.insert io.members rows
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[0].id));
    try std.testing.expectEqualStrings(
        \\{"kind":"insert","rows":[{"Email":"c@x.test","Role":"viewer"}]}
    , host.last_payload);
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[2].id));
    try std.testing.expectEqualStrings(
        \\{"kind":"insert","rows":[{"Email":"c@x.test","Role":"viewer"},{"Email":"d@x.test","Role":"guest"}]}
    , host.last_payload);
}

test "host collections with different schemas compose inside a do scope" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    try workspace.registerHostCollection(.{
        .module = "io",
        .member = "members",
        .op = "app/member-table",
        .columns = &.{ .{ .name = "Name" }, .{ .name = "Email" } },
    });
    try workspace.registerHostCollection(.{
        .module = "io",
        .member = "plans",
        .op = "app/plan-table",
        .columns = &.{ .{ .name = "Plan" }, .{ .name = "Price", .ty = .decimal } },
    });

    const source = try addTestSource(&workspace,
        \\> summary = do
        \\    members = io.members
        \\    plans = io.plans
        \\    "ready"
    );
    var artifact = try workspace.update(&source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
}

test "a host collection's column feeds a choice worn by another collection's projection" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    try workspace.registerHostCollection(.{
        .module = "io",
        .member = "members",
        .op = "app/member-table",
        .columns = &.{ .{ .name = "Email" }, .{ .name = "Role" } },
        .update = &.{"Role"},
    });
    try workspace.registerHostCollection(.{
        .module = "io",
        .member = "roles",
        .op = "app/role-table",
        .columns = &.{.{ .name = "Name" }},
    });

    const source = try addTestSource(&workspace,
        \\> names = io.roles.Name
        \\> pick = choice names
        \\> roster = io.members |> select Email Role = (Role |> pick)
    );
    var artifact = try workspace.update(&source);
    defer artifact.deinit(std.testing.allocator);
    for (artifact.stageDiagnostics()) |stage| try std.testing.expectEqual(@as(usize, 0), stage.len);
}

test "a failed host collection read resolves as the empty table" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    try workspace.registerHostCollection(.{
        .module = "io",
        .member = "plans",
        .op = "app/plan-table",
        .columns = &.{ .{ .name = "Plan" }, .{ .name = "Sync", .ty = .bool } },
    });

    // Unavailable takes the same branch: a terminally failed read is the documented zero-row
    // state, not a dead cell, so gated sections render their empty branch while the host is
    // unreachable and refill when it comes back.
    const Host = struct {
        fn callback(
            raw: ?*anyopaque,
            allocator: std.mem.Allocator,
            mode: scheduler_mod.HostCallMode,
            op: []const u8,
            payload: []const u8,
        ) anyerror!scheduler_mod.HostResult {
            _ = raw;
            _ = allocator;
            _ = payload;
            _ = mode;
            _ = op;
            return .{ .failed = "server unreachable" };
        }
    };
    _ = workspace.setHost(.{ .context = null, .call = Host.callback });
    defer _ = workspace.setHost(.{});

    const source = try addTestSource(&workspace,
        \\> plans = io.plans
        \\> plan-count = length plans
        \\> gated = if length (plans |> filter Sync) > 0 -> 1 else -> 0
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(?u64, 0), workspace.cellValue(artifact.cells.items[1].id));
    try std.testing.expectEqual(@as(?u64, 0), workspace.cellValue(artifact.cells.items[2].id));
}

test "host collection columns parse typed and nullable values from the reply" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    try workspace.registerHostCollection(.{
        .module = "io",
        .member = "plans",
        .op = "app/plan-table",
        .columns = &.{
            .{ .name = "Plan" },
            .{ .name = "Price", .ty = .decimal },
            .{ .name = "Sync", .ty = .bool },
            .{ .name = "AiPerWeek", .ty = .int },
            // Dates cross as ISO strings: the CSV reply parser has no temporal lane yet.
            .{ .name = "RenewsAt", .nullable = true },
        },
    });

    const Host = struct {
        fn callback(
            raw: ?*anyopaque,
            allocator: std.mem.Allocator,
            mode: scheduler_mod.HostCallMode,
            op: []const u8,
            payload: []const u8,
        ) anyerror!scheduler_mod.HostResult {
            _ = raw;
            _ = allocator;
            _ = payload;
            _ = mode;
            if (!std.mem.eql(u8, op, "app/plan-table")) return .{ .unavailable = "unknown op" };
            return .{
                .ready = "key,Plan,Price,Sync,AiPerWeek,RenewsAt\n" ++
                    "free,Free,0,false,0,\n" ++
                    "plus,Plus,3,true,25,2026-08-14",
            };
        }
    };
    _ = workspace.setHost(.{ .context = null, .call = Host.callback });
    defer _ = workspace.setHost(.{});

    const source = try addTestSource(&workspace,
        \\> plans = io.plans
        \\> synced = plans |> filter Sync
        \\> total = plans |> aggregate sum AiPerWeek
        \\> plan-of = fn code -> (plans |> filter Plan == code).0
        \\> plus-ai = (plan-of "Plus").AiPerWeek
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);

    // The filter ran over a real boolean column: only the plus row satisfies Sync.
    const synced_bits = workspace.cellValue(artifact.cells.items[1].id).?;
    const synced_header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, synced_bits);
    try std.testing.expectEqual(obj_mod.ObjectType.table, synced_header.type_tag);
    const synced_table: *obj_mod.Table = @ptrCast(@alignCast(synced_header));
    try std.testing.expectEqual(@as(u32, 1), synced_table.row_count);

    // The aggregate ran over a real integer column.
    const total_bits = workspace.cellValue(artifact.cells.items[2].id).?;
    try std.testing.expectEqual(@as(i64, 25), @as(i64, @bitCast(total_bits)));

    // Row access expands the concretely-typed collection like the query verbs do: `.0` on a
    // filtered view reads a typed row record whose fields resolve.
    const plus_ai_bits = workspace.cellValue(artifact.cells.items[4].id).?;
    try std.testing.expectEqual(@as(i64, 25), @as(i64, @bitCast(plus_ai_bits)));
}

test "deleting every row preserves a typed empty literal" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const source = try addTestSource(&workspace,
        \\> tasks = |Title Done| A false B true
        \\> all = tasks |> select Title
        \\> clear = table.delete tasks all
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try workspace.runTask(artifact.cells.items[2].id));
    const rendered = try source.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(
        \\> tasks = |:string Title :bool Done|
        \\> all = tasks |> select Title
        \\> clear = table.delete tasks all
    , rendered);
}

test "view.table presents styled, linked, and action view columns alongside source-backed data" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> people = |Name Age| Alice 30 Bob 20 Cara 40
        \\> people |> filter Age >= 20 |> sort -Age |> view.table Name Age Bold = (bold Name) Code = (backtick ~ \(Age))
        \\> people |> view.table Name Action = (button "Open" (print Name))
        \\> people |> sort Name |> view.table Name = (if Age >= 30 -> bold Name else -> dim Name) Standing = (if Age >= 30 -> bold "senior" else -> dim "junior")
        \\> people |> sort -Age |> view.table Name = (link (concat "people/" Name) Name) Age
        \\> mark = bold
        \\> composed-mark = bold . (fn value -> value)
        \\> people |> view.table Alias = (mark Name) Composed = (composed-mark Name)
        \\> plain-flags = |(Selected |> plain) (plain Confirmed)| true false
        \\> plain-flags
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);

    const result = artifact.cells.items[1];
    const view = table_view.RuntimeTableView.init(&workspace.types, result.ty, workspace.cellValue(result.id).?).?;
    try std.testing.expectEqual(type_table.TypeId.string, view.columnType(0));
    try std.testing.expectEqual(type_table.TypeId.int, view.columnType(1));
    try std.testing.expectEqual(type_table.TypeId.view, view.columnType(2));
    try std.testing.expectEqual(type_table.TypeId.view, view.columnType(3));
    try std.testing.expectEqual(@as(u64, 1), view.columnLineage(0));
    try std.testing.expectEqual(@as(u64, 2), view.columnLineage(1));
    try std.testing.expectEqualStrings("Cara", view.cellString(0, 0).?);
    const age = view.cell(1, 0).?;
    try std.testing.expectEqual(@as(i64, 40), obj_mod.seqElement(i64, age.ref));
    try std.testing.expectEqual(obj_mod.Mark.bold, view.cellView(2, 0).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.backtick, view.cellView(3, 0).?.markKind());

    const mixed_result = artifact.cells.items[2];
    const mixed = table_view.RuntimeTableView.init(&workspace.types, mixed_result.ty, workspace.cellValue(mixed_result.id).?).?;
    try std.testing.expectEqual(type_table.TypeId.string, mixed.columnType(0));
    try std.testing.expectEqual(type_table.TypeId.view, mixed.columnType(1));
    try std.testing.expectEqual(@as(u64, 1), mixed.columnLineage(0));
    try std.testing.expectEqual(obj_mod.no_column_lineage, mixed.columnLineage(1));
    try std.testing.expectEqual(obj_mod.Mark.button, mixed.cellView(1, 2).?.markKind());

    const conditional_result = artifact.cells.items[3];
    const conditional = table_view.RuntimeTableView.init(&workspace.types, conditional_result.ty, workspace.cellValue(conditional_result.id).?).?;
    try std.testing.expectEqual(type_table.TypeId.view, conditional.columnType(0));
    try std.testing.expectEqual(obj_mod.Mark.bold, conditional.cellView(0, 0).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.dim, conditional.cellView(0, 1).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.bold, conditional.cellView(0, 2).?.markKind());
    try std.testing.expectEqual(type_table.TypeId.view, conditional.columnType(1));
    try std.testing.expectEqual(obj_mod.Mark.dim, conditional.cellView(1, 1).?.markKind());

    const linked_result = artifact.cells.items[4];
    const linked = table_view.RuntimeTableView.init(&workspace.types, linked_result.ty, workspace.cellValue(linked_result.id).?).?;
    try std.testing.expectEqual(type_table.TypeId.view, linked.columnType(0));
    try std.testing.expectEqual(obj_mod.Mark.link, linked.cellView(0, 0).?.markKind());
    try std.testing.expectEqualStrings("people/Cara", linked.cellView(0, 0).?.paramText());
    try std.testing.expectEqualStrings("people/Alice", linked.cellView(0, 1).?.paramText());

    const reusable_result = artifact.cells.items[7];
    const reusable = table_view.RuntimeTableView.init(&workspace.types, reusable_result.ty, workspace.cellValue(reusable_result.id).?).?;
    try std.testing.expectEqual(obj_mod.Mark.bold, reusable.cellView(0, 0).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.bold, reusable.cellView(1, 0).?.markKind());

    const plain_result = artifact.cells.items[9];
    const plain = table_view.RuntimeTableView.init(&workspace.types, plain_result.ty, workspace.cellValue(plain_result.id).?).?;
    try std.testing.expectEqual(presentation.Control.none, plain.columnPresentation(0).control);
    try std.testing.expectEqual(presentation.Control.none, plain.columnPresentation(1).control);
}

test "parameterized format and widget decorators accumulate in static column programs" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> percent1 = format.percent 1
        \\> ratio-slider = slider 0 1 0.01
        \\> percent-slider = ratio-slider . percent1
        \\> goals = |(Ratio |> percent1 |> ratio-slider) (Backup |> percent-slider)| 0.625 0.5
        \\> goals
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);

    const result = artifact.cells.items[4];
    const bits = workspace.cellValue(result.id).?;
    const view = table_view.RuntimeTableView.init(&workspace.types, result.ty, bits).?;
    for (0..2) |column| {
        try std.testing.expectEqual(type_table.TypeId.decimal, view.columnType(column));
        const spec = view.columnPresentation(column);
        try std.testing.expectEqual(presentation.Format.percent, spec.format);
        try std.testing.expectEqual(@as(u16, 1), spec.format_arg);
        try std.testing.expectEqual(presentation.Control.slider, spec.control);
        const slider = presentation.decodeSlider(
            view.columnControlPayload(column),
        ).?;
        try std.testing.expectEqual(@import("../runtime/decimal.zig").fromInt(0).?, slider.minimum);
        try std.testing.expectEqual(@import("../runtime/decimal.zig").fromInt(1).?, slider.maximum);
        try std.testing.expectEqual(try @import("../runtime/decimal.zig").parse("0.01"), slider.step);
    }
    const ratio = view.cell(0, 0).?;
    const unpacked = @import("../runtime/decimal.zig").unpack(@bitCast(obj_mod.seqElement(i64, ratio.ref)));
    try std.testing.expectEqual(@as(i56, 625), unpacked.coeff);
    try std.testing.expectEqual(@as(u8, 3), unpacked.scale);
}

test "choice seats a select over written-out options" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> role-pick = choice ["owner" "editor" "viewer"]
        \\> team = |Name (Role |> role-pick)| Alice owner Bob viewer
        \\> team
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);

    const result = artifact.cells.items[2];
    const view = table_view.RuntimeTableView.init(&workspace.types, result.ty, workspace.cellValue(result.id).?).?;
    const spec = view.columnPresentation(1);
    try std.testing.expectEqual(presentation.Control.choice, spec.control);
    try std.testing.expectEqual(@as(u30, 3), spec.control_arg);
    var options = presentation.decodeChoice(
        view.columnControlPayload(1),
        spec.control_arg,
    ).?;
    try std.testing.expectEqualStrings("owner", options.next().?);
    try std.testing.expectEqualStrings("editor", options.next().?);
    try std.testing.expectEqualStrings("viewer", options.next().?);
    try std.testing.expect(options.next() == null);
    try std.testing.expectEqual(type_table.TypeId.string, view.columnType(1));
}

test "presentation constructors reject invalid parameters and conflicting effects" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> invalid-slider = 0.5 |> slider 1 0 0.01
        \\> invalid-date = 2026-08-14 |> format.date "MM/dd/yyy"
        \\> invalid-number = 1 |> format.number 3 2
        \\> invalid-money = 1 |> format.money "usd"
        \\> percent1 = format.percent 1
        \\> percent2 = format.percent 2
        \\> |(Ratio |> percent1 |> percent2)| 0.5
    );
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var invalid_parameters: usize = 0;
    var conflict = false;
    for (artifact.check.?.diagnostics.items) |item| switch (item.code) {
        .presentation_parameter_invalid => invalid_parameters += 1,
        .presentation_conflict => conflict = true,
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 4), invalid_parameters);
    try std.testing.expect(conflict);
}

test "date pattern and date picker accumulate without changing date values" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> friendly-date = format.date "MMM d, yyyy"
        \\> schedule = |(:date? Due |> friendly-date |> date-picker)| null 2026-08-14
        \\> schedule
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);

    const result = artifact.cells.items[2];
    const view = table_view.RuntimeTableView.init(&workspace.types, result.ty, workspace.cellValue(result.id).?).?;
    const spec = view.columnPresentation(0);
    try std.testing.expectEqual(presentation.Format.date, spec.format);
    try std.testing.expectEqual(presentation.Control.date_picker, spec.control);
    var tokens = try presentation.temporalPatternIterator(
        view.columnFormatPayload(0),
    );
    try std.testing.expectEqual(presentation.TemporalField.month_short, tokens.next().?.field);
    while (tokens.next() != null) {}
    try std.testing.expect(tokens.isValid());
    const column_type = workspace.types.get(view.columnType(0));
    try std.testing.expect(column_type == .optional);
    try std.testing.expectEqual(type_table.TypeId.date, column_type.optional);
}

test "check format decorates boolean columns without changing values" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> flags = |Name (Done |> format.check)| Alpha true Beta false
        \\> flags
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);

    const result = artifact.cells.items[1];
    const view = table_view.RuntimeTableView.init(&workspace.types, result.ty, workspace.cellValue(result.id).?).?;
    const spec = view.columnPresentation(1);
    try std.testing.expectEqual(presentation.Format.check, spec.format);
    try std.testing.expectEqual(presentation.Control.inferred, spec.control);
    try std.testing.expectEqual(type_table.TypeId.bool, view.columnType(1));
}

test "number money and compact decorators stay polymorphic over numeric columns" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> grouped = format.number 1 2
        \\> usd = format.money "USD"
        \\> abbreviated = format.compact 1
        \\> metrics = |(Count |> grouped) (Revenue |> usd) (Audience |> abbreviated)| 1200 1234.5 1250000
        \\> metrics
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);

    const result = artifact.cells.items[4];
    const view = table_view.RuntimeTableView.init(&workspace.types, result.ty, workspace.cellValue(result.id).?).?;
    const count = presentation.NumberOptions.fromBits(
        view.columnPresentation(0).format_arg,
    );
    try std.testing.expect(count.grouping);
    try std.testing.expectEqual(@as(u3, 1), count.min_fraction);
    try std.testing.expectEqual(@as(u3, 2), count.max_fraction);
    const money = presentation.decodeMoney(
        view.columnFormatPayload(1),
    ).?;
    try std.testing.expectEqualStrings("USD", &money.currency);
    try std.testing.expectEqual(@as(u8, 2), money.fraction_digits);
    const compact = presentation.NumberOptions.fromBits(
        view.columnPresentation(2).format_arg,
    );
    try std.testing.expect(compact.compact);
    try std.testing.expectEqual(type_table.TypeId.int, view.columnType(0));
    try std.testing.expectEqual(type_table.TypeId.decimal, view.columnType(1));
    try std.testing.expectEqual(type_table.TypeId.int, view.columnType(2));
}

test "number and money decorators lift over nullable numeric columns" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> grouped = format.number 0 3
        \\> jpy = format.money "JPY"
        \\> kwd = format.money "KWD"
        \\> metrics = |(Count |> grouped) (Yen |> jpy) (Dinar |> kwd)| 1 2 3 null null null
        \\> metrics
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);

    const result = artifact.cells.items[4];
    const view = table_view.RuntimeTableView.init(&workspace.types, result.ty, workspace.cellValue(result.id).?).?;
    const expected_inner = [_]type_table.TypeId{ .int, .decimal, .decimal };
    for (0..3) |column| {
        const column_type = workspace.types.get(view.columnType(column));
        try std.testing.expect(column_type == .optional);
        try std.testing.expectEqual(expected_inner[column], column_type.optional);
    }
    const yen = presentation.decodeMoney(
        view.columnFormatPayload(1),
    ).?;
    try std.testing.expectEqual(@as(u8, 0), yen.fraction_digits);
    const dinar = presentation.decodeMoney(
        view.columnFormatPayload(2),
    ).?;
    try std.testing.expectEqual(@as(u8, 3), dinar.fraction_digits);
}

test "user module exports retain typed face descriptors" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const library = try workspace.repo.createFile("presentation.ki", 0o100644);
    try library.insert(0,
        \\> export titled = table.label "Progress"
        \\> export percent1 = format.percent 1
        \\> export ratio-slider = slider 0 1 0.01
    );
    const main = try workspace.repo.createFile("main.ki", 0o100644);
    try main.insert(0,
        \\> p = import "presentation"
        \\> goals = |(Ratio |> p.percent1 |> p.titled |> p.ratio-slider)| 0.625
        \\> goals
    );
    const source = main.asConst();
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);

    const result = artifact.cells.items[2];
    const view = table_view.RuntimeTableView.init(&workspace.types, result.ty, workspace.cellValue(result.id).?).?;
    try std.testing.expectEqual(presentation.Format.percent, view.columnPresentation(0).format);
    try std.testing.expectEqual(presentation.Control.slider, view.columnPresentation(0).control);
    try std.testing.expect(presentation.decodeSlider(view.columnControlPayload(0)) != null);
    try std.testing.expectEqualStrings("Progress", view.columnLabel(&workspace.types, 0));
}

test "workspace compiles and evaluates a document" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> 12");
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expect(artifact.parse.tree.root != syntax.missing_node);
    try std.testing.expect(artifact.module != module_mod.none);
    try std.testing.expectEqual(@as(usize, 1), artifact.cells.items.len);
    try std.testing.expect(artifact.check != null);
    try std.testing.expectEqual(@as(?u64, 12), workspace.cellValue(artifact.cells.items[0].id));
}

test "workspace evaluates chart query payload" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> people = |Name Age| Alice 30 Bob 25
        \\> matrix = |Region Product Revenue| West A 10 West B 20 East A 14 East B 12
        \\> scores = |Group Score| A 10 A 14 A 20 B 7 B 9 B 12 B 17
        \\> forecast = |Month Low High Actual| Jan 8 12 10 Feb 10 16 14 Mar 11 18 15
        \\> temporal_sales = |Revenue Day| 10 2026-01-01 25 2026-01-02 40 2026-01-03
        \\> people |> chart.bar x=Name y=Age
        \\> people |> chart.bar x=Name y=Age height=360
        \\> people |> chart.bar x=Name y=Age title="Age by person"
        \\> people |> chart.bar x=Name y=Age caption="Ages by person"
        \\> people |> chart.bar
        \\> people |> chart.compose (bar x=Name y=Age) (rule y=30)
        \\> people |> chart.compose (bar x=Name y=Age) (caption = "Ages by person")
        \\> people |> chart.compose (bar x=Name y=Age) (height = 340)
        \\> people |> chart.bar x=Name y=Age facet=Name
        \\> people |> chart.compose
        \\    bar x=Name y=Age
        \\    line y=Age
        \\    rule y=30
        \\    (title = "Age by person")
        \\    (caption = "Ages by person")
        \\    (height = 340)
        \\> people |> chart.point x=Name y=Age size=Age text=Name
        \\> people |> chart.histogram
        \\> people |> chart.density
        \\> matrix |> chart.heatmap x=Product y=Region color=Revenue
        \\> scores |> chart.box x=Group y=Score
        \\> people |> chart.pie x=Name y=Age
        \\> forecast |> chart.compose (band x=Month y1=Low y2=High) (line x=Month y=Actual)
        \\> people |> chart.bar x=Name y=Age color=Name stack=true
        \\> people |> chart.bar x=Name y=Age x-label="Person" y-label="Age in years"
        \\> people |> chart.compose (bar x=Name y=Age) (x-label = "Person") (y-label = "Age in years")
        \\> people |> chart.point x=Name y=Age opacity=0.35
        \\> people |> chart.bar x=Name y=Age color=Name legend=false
        \\> people |> chart.histogram x=Age bins=4
        \\> people |> chart.density x=Age bandwidth=2
        \\> people |> chart.bar x=Name y=Age y-min=0 y-max=100
        \\> people |> chart.bar x=Name y=Age width=720
        \\> people |> chart.point x=Age y=Age x-min=0 x-max=100
        \\> people |> select Name PercentAge = (Age |> format.percent 1) |> chart.point x=PercentAge y=PercentAge
        \\> people |> chart.bar x=Age y=Name orient="horizontal"
        \\> temporal_sales |> chart.line
        \\> chart_waits = |Wait| 5m 10m 15m 20m
        \\> chart_waits |> chart.histogram
        \\> chart_waits |> chart.density
        \\> single_score = |Score| 10 20 15
        \\> single_score |> chart.line
        \\> reversed_metric = |Revenue Region| 10 West 12 East
        \\> reversed_metric |> chart.bar
        \\> forecast |> chart.bar x=Month y=Actual
        \\> people |> chart.compose
        \\> forecast |> chart.compose (bar x=Month y=Actual)
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.parse.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);

    const explicit_bits = workspace.cellValue(artifact.cells.items[5].id).?;
    const explicit_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, explicit_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, explicit_payload, "\"version\":1") != null);
    try std.testing.expect(std.mem.find(u8, explicit_payload, "\"schema\":{\"Name\":\"string\",\"Age\":\"int\"}") != null);
    try std.testing.expect(std.mem.find(u8, explicit_payload, "\"layers\":[{\"mark\":\"bar\",\"x\":\"Name\",\"y\":\"Age\"}]") != null);

    const sugar_height_bits = workspace.cellValue(artifact.cells.items[6].id).?;
    const sugar_height_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, sugar_height_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, sugar_height_payload, "\"layers\":[{\"mark\":\"bar\",\"x\":\"Name\",\"y\":\"Age\"}]") != null);
    try std.testing.expect(std.mem.find(u8, sugar_height_payload, "\"options\":{\"height\":360}") != null);

    const sugar_title_bits = workspace.cellValue(artifact.cells.items[7].id).?;
    const sugar_title_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, sugar_title_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, sugar_title_payload, "\"layers\":[{\"mark\":\"bar\",\"x\":\"Name\",\"y\":\"Age\"}]") != null);
    try std.testing.expect(std.mem.find(u8, sugar_title_payload, "\"options\":{\"title\":\"Age by person\"}") != null);

    const sugar_caption_bits = workspace.cellValue(artifact.cells.items[8].id).?;
    const sugar_caption_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, sugar_caption_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, sugar_caption_payload, "\"layers\":[{\"mark\":\"bar\",\"x\":\"Name\",\"y\":\"Age\"}]") != null);
    try std.testing.expect(std.mem.find(u8, sugar_caption_payload, "\"caption\":\"Ages by person\"") != null);

    const default_bits = workspace.cellValue(artifact.cells.items[9].id).?;
    const default_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, default_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, default_payload, "\"layers\":[{\"mark\":\"bar\",\"x\":\"Name\",\"y\":\"Age\"}]") != null);

    const rule_bits = workspace.cellValue(artifact.cells.items[10].id).?;
    const rule_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, rule_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, rule_payload, "\"layers\":[{\"mark\":\"bar\",\"x\":\"Name\",\"y\":\"Age\"},{\"mark\":\"rule\",\"y\":30}]") != null);

    const caption_bits = workspace.cellValue(artifact.cells.items[11].id).?;
    const caption_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, caption_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, caption_payload, "\"caption\":\"Ages by person\"") != null);

    const height_bits = workspace.cellValue(artifact.cells.items[12].id).?;
    const height_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, height_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, height_payload, "\"options\":{\"height\":340}") != null);

    const facet_bits = workspace.cellValue(artifact.cells.items[13].id).?;
    const facet_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, facet_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, facet_payload, "\"layers\":[{\"mark\":\"bar\",\"x\":\"Name\",\"y\":\"Age\",\"facet\":\"Name\"}]") != null);

    const multiline_bits = workspace.cellValue(artifact.cells.items[14].id).?;
    const multiline_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, multiline_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, multiline_payload, "\"mark\":\"bar\"") != null);
    try std.testing.expect(std.mem.find(u8, multiline_payload, "\"mark\":\"line\"") != null);
    try std.testing.expect(std.mem.find(u8, multiline_payload, "\"mark\":\"rule\",\"y\":30") != null);
    try std.testing.expect(std.mem.find(u8, multiline_payload, "\"caption\":\"Ages by person\"") != null);
    try std.testing.expect(std.mem.find(u8, multiline_payload, "\"options\":{\"height\":340,\"title\":\"Age by person\"}") != null);

    const text_bits = workspace.cellValue(artifact.cells.items[15].id).?;
    const text_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, text_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, text_payload, "\"mark\":\"point\"") != null);
    try std.testing.expect(std.mem.find(u8, text_payload, "\"size\":\"Age\"") != null);
    try std.testing.expect(std.mem.find(u8, text_payload, "\"text\":\"Name\"") != null);

    const histogram_bits = workspace.cellValue(artifact.cells.items[16].id).?;
    const histogram_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, histogram_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, histogram_payload, "\"layers\":[{\"mark\":\"histogram\",\"x\":\"Age\"}]") != null);

    const density_bits = workspace.cellValue(artifact.cells.items[17].id).?;
    const density_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, density_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, density_payload, "\"layers\":[{\"mark\":\"density\",\"x\":\"Age\"}]") != null);

    const heatmap_bits = workspace.cellValue(artifact.cells.items[18].id).?;
    const heatmap_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, heatmap_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, heatmap_payload, "\"layers\":[{\"mark\":\"heatmap\",\"x\":\"Product\",\"y\":\"Region\",\"color\":\"Revenue\"}]") != null);

    const box_bits = workspace.cellValue(artifact.cells.items[19].id).?;
    const box_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, box_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, box_payload, "\"layers\":[{\"mark\":\"box\",\"x\":\"Group\",\"y\":\"Score\"}]") != null);

    const pie_bits = workspace.cellValue(artifact.cells.items[20].id).?;
    const pie_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, pie_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, pie_payload, "\"layers\":[{\"mark\":\"pie\",\"x\":\"Name\",\"y\":\"Age\"}]") != null);

    const band_bits = workspace.cellValue(artifact.cells.items[21].id).?;
    const band_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, band_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, band_payload, "\"layers\":[{\"mark\":\"band\",\"x\":\"Month\",\"y1\":\"Low\",\"y2\":\"High\"},{\"mark\":\"line\",\"x\":\"Month\",\"y\":\"Actual\"}]") != null);

    const stacked_bar_bits = workspace.cellValue(artifact.cells.items[22].id).?;
    const stacked_bar_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, stacked_bar_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, stacked_bar_payload, "\"layers\":[{\"mark\":\"bar\",\"x\":\"Name\",\"y\":\"Age\",\"color\":\"Name\",\"stack\":true}]") != null);

    const sugar_label_bits = workspace.cellValue(artifact.cells.items[23].id).?;
    const sugar_label_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, sugar_label_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, sugar_label_payload, "\"layers\":[{\"mark\":\"bar\",\"x\":\"Name\",\"y\":\"Age\"}]") != null);
    try std.testing.expect(std.mem.find(u8, sugar_label_payload, "\"options\":{\"x-label\":\"Person\",\"y-label\":\"Age in years\"}") != null);

    const chart_label_bits = workspace.cellValue(artifact.cells.items[24].id).?;
    const chart_label_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, chart_label_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, chart_label_payload, "\"layers\":[{\"mark\":\"bar\",\"x\":\"Name\",\"y\":\"Age\"}]") != null);
    try std.testing.expect(std.mem.find(u8, chart_label_payload, "\"options\":{\"x-label\":\"Person\",\"y-label\":\"Age in years\"}") != null);

    const opacity_bits = workspace.cellValue(artifact.cells.items[25].id).?;
    const opacity_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, opacity_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, opacity_payload, "\"layers\":[{\"mark\":\"point\",\"x\":\"Name\",\"y\":\"Age\",\"opacity\":0.35}]") != null);

    const legend_bits = workspace.cellValue(artifact.cells.items[26].id).?;
    const legend_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, legend_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, legend_payload, "\"layers\":[{\"mark\":\"bar\",\"x\":\"Name\",\"y\":\"Age\",\"color\":\"Name\"}]") != null);
    try std.testing.expect(std.mem.find(u8, legend_payload, "\"options\":{\"legend\":false}") != null);

    const bins_bits = workspace.cellValue(artifact.cells.items[27].id).?;
    const bins_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, bins_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, bins_payload, "\"layers\":[{\"mark\":\"histogram\",\"x\":\"Age\",\"bins\":4}]") != null);

    const bandwidth_bits = workspace.cellValue(artifact.cells.items[28].id).?;
    const bandwidth_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, bandwidth_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, bandwidth_payload, "\"layers\":[{\"mark\":\"density\",\"x\":\"Age\",\"bandwidth\":2}]") != null);

    const y_domain_bits = workspace.cellValue(artifact.cells.items[29].id).?;
    const y_domain_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, y_domain_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, y_domain_payload, "\"layers\":[{\"mark\":\"bar\",\"x\":\"Name\",\"y\":\"Age\"}]") != null);
    try std.testing.expect(std.mem.find(u8, y_domain_payload, "\"options\":{\"y-min\":0,\"y-max\":100}") != null);

    const width_bits = workspace.cellValue(artifact.cells.items[30].id).?;
    const width_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, width_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, width_payload, "\"layers\":[{\"mark\":\"bar\",\"x\":\"Name\",\"y\":\"Age\"}]") != null);
    try std.testing.expect(std.mem.find(u8, width_payload, "\"options\":{\"width\":720}") != null);

    const x_domain_bits = workspace.cellValue(artifact.cells.items[31].id).?;
    const x_domain_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, x_domain_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, x_domain_payload, "\"layers\":[{\"mark\":\"point\",\"x\":\"Age\",\"y\":\"Age\"}]") != null);
    try std.testing.expect(std.mem.find(u8, x_domain_payload, "\"options\":{\"x-min\":0,\"x-max\":100}") != null);

    const format_bits = workspace.cellValue(artifact.cells.items[32].id).?;
    const format_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, format_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, format_payload, "\"layers\":[{\"mark\":\"point\",\"x\":\"PercentAge\",\"y\":\"PercentAge\"}]") != null);
    try std.testing.expect(std.mem.find(u8, format_payload, "\"formats\":{\"PercentAge\":{\"kind\":\"percent\",\"fractionDigits\":1}}") != null);

    const horizontal_bar_bits = workspace.cellValue(artifact.cells.items[33].id).?;
    const horizontal_bar_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, horizontal_bar_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, horizontal_bar_payload, "\"layers\":[{\"mark\":\"bar\",\"x\":\"Age\",\"y\":\"Name\",\"orient\":\"horizontal\"}]") != null);

    const temporal_default_bits = workspace.cellValue(artifact.cells.items[34].id).?;
    const temporal_default_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, temporal_default_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, temporal_default_payload, "\"schema\":{\"Revenue\":\"int\",\"Day\":\"date\"}") != null);
    try std.testing.expect(std.mem.find(u8, temporal_default_payload, "\"layers\":[{\"mark\":\"line\",\"x\":\"Day\",\"y\":\"Revenue\"}]") != null);

    const duration_histogram_bits = workspace.cellValue(artifact.cells.items[36].id).?;
    const duration_histogram_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, duration_histogram_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, duration_histogram_payload, "\"schema\":{\"Wait\":\"duration\"}") != null);
    try std.testing.expect(std.mem.find(u8, duration_histogram_payload, "\"layers\":[{\"mark\":\"histogram\",\"x\":\"Wait\"}]") != null);

    const duration_density_bits = workspace.cellValue(artifact.cells.items[37].id).?;
    const duration_density_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, duration_density_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, duration_density_payload, "\"schema\":{\"Wait\":\"duration\"}") != null);
    try std.testing.expect(std.mem.find(u8, duration_density_payload, "\"layers\":[{\"mark\":\"density\",\"x\":\"Wait\"}]") != null);

    const row_index_default_bits = workspace.cellValue(artifact.cells.items[39].id).?;
    const row_index_default_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, row_index_default_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, row_index_default_payload, "\"schema\":{\"Score\":\"int\"}") != null);
    try std.testing.expect(std.mem.find(u8, row_index_default_payload, "\"layers\":[{\"mark\":\"line\",\"x\":\"\\u0000row\",\"y\":\"Score\"}]") != null);

    const measure_first_bits = workspace.cellValue(artifact.cells.items[41].id).?;
    const measure_first_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, measure_first_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, measure_first_payload, "\"schema\":{\"Revenue\":\"int\",\"Region\":\"string\"}") != null);
    try std.testing.expect(std.mem.find(u8, measure_first_payload, "\"layers\":[{\"mark\":\"bar\",\"x\":\"Region\",\"y\":\"Revenue\"}]") != null);

    const multi_measure_default_bits = workspace.cellValue(artifact.cells.items[42].id).?;
    const multi_measure_default_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, multi_measure_default_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, multi_measure_default_payload, "\"schema\":{\"Month\":\"string\",\"Low\":\"int\",\"High\":\"int\",\"Actual\":\"int\"}") != null);
    try std.testing.expect(std.mem.find(u8, multi_measure_default_payload, "\"layers\":[{\"mark\":\"bar\",\"x\":\"Month\",\"y\":\"Actual\"}]") != null);

    const bare_chart_default_bits = workspace.cellValue(artifact.cells.items[43].id).?;
    const bare_chart_default_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, bare_chart_default_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, bare_chart_default_payload, "\"layers\":[{\"mark\":\"bar\",\"x\":\"Name\",\"y\":\"Age\"}]") != null);

    const bare_chart_multi_measure_bits = workspace.cellValue(artifact.cells.items[44].id).?;
    const bare_chart_multi_measure_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, bare_chart_multi_measure_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, bare_chart_multi_measure_payload, "\"layers\":[{\"mark\":\"bar\",\"x\":\"Month\",\"y\":\"Actual\"}]") != null);
}

test "workspace materializes computed chart channels" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> people = |Name Age| Alice 30 Bob 25
        \\> people |> chart.bar x=Name y=Age + 1
        \\> people |> chart.compose (point x=Age y=Age + Age size=Age + 1)
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.parse.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);

    const bar_bits = workspace.cellValue(artifact.cells.items[1].id).?;
    const bar_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, bar_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, bar_payload, "\"computed-1-y\":31") != null);
    try std.testing.expect(std.mem.find(u8, bar_payload, "\"computed-1-y\":26") != null);
    try std.testing.expect(std.mem.find(u8, bar_payload, "\"layers\":[{\"mark\":\"bar\",\"x\":\"Name\",\"y\":\"computed-1-y\"}]") != null);
    try std.testing.expect(std.mem.find(u8, bar_payload, "\"schema\":{\"Name\":\"string\",\"Age\":\"int\",\"computed-1-y\":\"int\"}") != null);

    const point_bits = workspace.cellValue(artifact.cells.items[2].id).?;
    const point_payload = obj_mod.ptrFromInt(*obj_mod.StringObject, point_bits).asSlice();
    try std.testing.expect(std.mem.find(u8, point_payload, "\"computed-1-y\":60") != null);
    try std.testing.expect(std.mem.find(u8, point_payload, "\"computed-1-size\":31") != null);
    try std.testing.expect(std.mem.find(u8, point_payload, "\"layers\":[{\"mark\":\"point\",\"x\":\"Age\",\"y\":\"computed-1-y\",\"size\":\"computed-1-size\"}]") != null);
}

test "workspace reports chart default candidates" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> metrics = |Region Revenue Cost| West 10 7 East 12 8
        \\> metrics |> chart.bar
    );
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    const diagnostics = artifact.check.?.diagnostics.items;
    try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
    try std.testing.expectEqual(diagnostic.Code.chart_ambiguous_default, diagnostics[0].code);
    const candidates = diagnostics[0].args.type_names;
    try std.testing.expectEqual(@as(u8, 2), candidates.len);
    try std.testing.expectEqualStrings("Revenue", workspace.types.name(candidates.items[0]));
    try std.testing.expectEqualStrings("Cost", workspace.types.name(candidates.items[1]));
}

test "workspace compiles a borrowed repo file" {
    var repo = source_mod.MemStore.init(std.testing.allocator);
    defer repo.deinit();

    const file = try repo.createFile("main.ki", 0o100644);
    try file.insert(0, "> 12");

    var workspace = try Workspace.init(std.testing.allocator, repo.store());
    defer workspace.deinit();

    var artifact = try workspace.compileFile(file.id);
    defer artifact.deinit(std.testing.allocator);
    try workspace.apply(&artifact);
    try workspace.runToIdle();

    try std.testing.expectEqual(file.id, artifact.module);
    try std.testing.expectEqual(@as(usize, 1), artifact.cells.items.len);
    try std.testing.expectEqual(@as(?u64, 12), workspace.cellValue(artifact.cells.items[0].id));
}

test "workspace artifact records top-level defs" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> x = 1\n> x + 2");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), artifact.cells.items.len);
    try std.testing.expect(artifact.cells.items[0].isDef());
    try std.testing.expect(!artifact.cells.items[1].isDef());
}

test "workspace keeps first duplicate def as canonical" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> x = 1\n> x = 2\n> x");
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 3), artifact.cells.items.len);
    try std.testing.expect(artifact.cells.items[0].isDef());
    try std.testing.expect(!artifact.cells.items[1].isDef());
    try std.testing.expectEqual(cell_mod.CellStatus.check_error, artifact.cells.items[1].status);
    try std.testing.expectEqual(@as(?u64, 1), workspace.cellValue(artifact.cells.items[2].id));
}

test "dynamic chart text options evaluate, escape JSON, and react to state" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const doc =
        \\> people = |Name Age| Alice 30 Bob 25
        \\> target = state (30 |> slider 10 50 1)
        \\> quote-note = "Q\"4\\final"
        \\> people |> chart.compose
        \\    bar x = Name y = Age
        \\    rule y = target label = "Goal: \(target)"
        \\    (title = "Ages vs. \(target) (\(quote-note))")
        \\    (subtitle = "Cutoff \(target)")
        \\    (x-label = "Team")
        \\    (y-label = "Age (\(target))")
        \\    (caption = "Cap: \(target)")
        \\> people |> chart.bar x = Name y = Age title = "Bar \(target)"
    ;
    const source = try addTestSource(&workspace, doc);
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(cell_mod.CellStatus.ok, artifact.cells.items[3].status);
    try std.testing.expectEqual(cell_mod.CellStatus.ok, artifact.cells.items[4].status);
    const compose_cell = artifact.cells.items[3].id;
    const bar_cell = artifact.cells.items[4].id;

    const initial_compose = obj_mod.ptrFromInt(*obj_mod.StringObject, workspace.cellValue(compose_cell).?).asSlice();
    try std.testing.expect(std.mem.find(u8, initial_compose, "\"label\":\"Goal: 30\"") != null);
    try std.testing.expect(std.mem.find(u8, initial_compose, "\"title\":\"Ages vs. 30 (Q\\\"4\\\\final)\"") != null);
    try std.testing.expect(std.mem.find(u8, initial_compose, "\"subtitle\":\"Cutoff 30\"") != null);
    try std.testing.expect(std.mem.find(u8, initial_compose, "\"y-label\":\"Age (30)\"") != null);
    try std.testing.expect(std.mem.find(u8, initial_compose, "\"caption\":\"Cap: 30\"") != null);

    const initial_bar = obj_mod.ptrFromInt(*obj_mod.StringObject, workspace.cellValue(bar_cell).?).asSlice();
    try std.testing.expect(std.mem.find(u8, initial_bar, "\"title\":\"Bar 30\"") != null);

    // Updating the slider recomputes the dynamic chart titles and rule label.
    _ = try workspace.setParamOverrideText(artifact.module, "target", "42");
    try workspace.runToIdle();

    const updated_compose = obj_mod.ptrFromInt(*obj_mod.StringObject, workspace.cellValue(compose_cell).?).asSlice();
    try std.testing.expect(std.mem.find(u8, updated_compose, "\"label\":\"Goal: 42\"") != null);
    try std.testing.expect(std.mem.find(u8, updated_compose, "\"title\":\"Ages vs. 42 (Q\\\"4\\\\final)\"") != null);
    try std.testing.expect(std.mem.find(u8, updated_compose, "\"caption\":\"Cap: 42\"") != null);

    const updated_bar = obj_mod.ptrFromInt(*obj_mod.StringObject, workspace.cellValue(bar_cell).?).asSlice();
    try std.testing.expect(std.mem.find(u8, updated_bar, "\"title\":\"Bar 42\"") != null);
}
