//! Tests for document rendering, publish HTML, faces, controls, and views.

const std = @import("std");
const table_view_mod = @import("../runtime/table_view.zig");
const value_format = @import("../runtime/value_format.zig");
const render = @import("../render/render.zig");
const output_mod = @import("../render/output.zig");
const face_mod = @import("../render/face.zig");
const workspace_mod = @import("../workspace/workspace.zig");
const cell_mod = @import("../compiler/cell.zig");
const typed = @import("../ir/typed.zig");
const obj_mod = @import("../runtime/object.zig");
const scheduler_mod = @import("../runtime/scheduler.zig");
const temporal_mod = @import("../runtime/temporal.zig");
const check_mod = @import("../compiler/check.zig");
const presentation_mod = @import("kiki_presentation");
const helpers = @import("helpers.zig");

const expectRender = helpers.expectRender;

test "document context schema rejects unknown fields and non-variant values" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var report: std.Io.Writer.Allocating = .init(allocator);
    const failures = try render.testSource(
        allocator,
        null,
        "> set mystery = 'x\n> set view = \"display\"\n> 1\n",
        &report.writer,
    );
    try std.testing.expect(failures >= 2);
    try std.testing.expect(std.mem.find(u8, report.written(), "unknown context field") != null);
    try std.testing.expect(std.mem.find(u8, report.written(), "invalid context value") != null);
}

// A failing assertion whose value is a heap object (a query-result table) must render its
// diagnostic without a use-after-free: fail promotes the (expected, got) payloads out of the
// dying fiber heap into durable storage so the formatter can read them after the fibers release.
test "failing object assert renders without use-after-free" {
    const src =
        \\## P
        \\> people = |Name Age| "Alice" 30 "Bob" 25
        \\> other = |K V| "y" 1 "x" 2
        \\> other |> sort K
        \\> people |> sort Age => |Name Age| "WRONG" 0
        \\> people |> filter Age > 18 => |Name Age| "WRONG" 0
    ;
    var report: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer report.deinit();
    const failures = try render.testSource(std.testing.allocator, null, src, &report.writer);
    try std.testing.expect(failures >= 2);
    try std.testing.expect(std.mem.find(u8, report.written(), "got |Name Age|") != null);
}

test "meta context rejects unknown fields and computed values" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try render.renderSource(std.testing.allocator, null, "> set meta = {descripton = \"x\"}\n", "text", &buf.writer);
    try std.testing.expect(std.mem.find(u8, buf.written(), "unknown context field") != null);

    buf.clearRetainingCapacity();
    try render.renderSource(std.testing.allocator, null, "> set meta = {date = 42}\n", "text", &buf.writer);
    try std.testing.expect(std.mem.find(u8, buf.written(), "invalid context value") != null);
}

test "a state's spec record holds its default, and computed choice options" {
    const doc =
        \\> volume = state (50 |> slider 0 100 1)
        \\> plan = state ("sync" |> choice ["sync" "pro"])
        \\> regions = ["West" "East"]
        \\> region = state ("West" |> choice regions)
        \\> name = state "hi"
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var seen: usize = 0;
    for (artifact.cells.items) |cell| {
        if (!cell.isDef()) continue;
        const value = ws.cellValue(cell.id) orelse continue;
        const view = value_format.runtimeWidgetView(value) orelse continue;
        const def_name = ws.symbols.name(cell.name);
        // A state's control comes from the checked decoration of its default; the record
        // holds only data (default value and any runtime-computed options).
        const decorated = check_mod.decoratedControl(&artifact.check.?.tree, &ws.symbols, cell.id.atom);
        if (std.mem.eql(u8, def_name, "volume")) {
            try std.testing.expectEqual(@import("kiki_presentation").Control.slider, decorated.?.spec.control);
            try std.testing.expectEqual(@as(?[]const u8, null), view.options);
            seen += 1;
        } else if (std.mem.eql(u8, def_name, "plan")) {
            try std.testing.expectEqualStrings("sync\npro", decorated.?.options(&ws.symbols));
            try std.testing.expectEqual(@as(?[]const u8, null), view.options);
            seen += 1;
        } else if (std.mem.eql(u8, def_name, "region")) {
            try std.testing.expectEqual(@import("kiki_presentation").Control.choice, decorated.?.spec.control);
            try std.testing.expectEqualStrings("West\nEast", view.options.?);
            seen += 1;
        } else if (std.mem.eql(u8, def_name, "name")) {
            try std.testing.expect(decorated == null);
            seen += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 4), seen);
}

test "typed choice states format display labels while preserving typed values and validation" {
    const doc =
        \\> rate = state (0.10 |> format.percent 0 |> choice [0.05 0.10 0.20])
        \\> months = [2026-08-01 2026-09-01]
        \\> month = state (months.0 |> format.date "MMM yyyy" |> choice months)
        \\> stage = state ('open |> choice ['open 'active 'done])
        \\> input rate
        \\> input month
        \\> input stage
        \\> rate * 100
        \\> date.month month
        \\> stage |> (fn 'open -> 1
        \\            fn 'active -> 2
        \\            fn 'done -> 3)
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const main_file = try ws.repo.createFile("typed-choice.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);

    // Check Flow detail formatting and HTML <option value="...">label</option> rendering.
    var html: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer html.deinit();
    try render.renderSource(std.testing.allocator, null, doc, "html", &html.writer);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "<option value=\"0.10\" selected>10%</option>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "<option value=\"2026-08-01\" selected>Aug 2026</option>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html.written(), "<option selected>'open</option>") != null);

    // Submit valid and invalid typed values; downstream typed formulas see the typed values.
    try std.testing.expectEqual(.invalid, try ws.setParamOverrideText(main_file.id, "rate", "0.99"));
    try std.testing.expectEqual(.accepted, try ws.setParamOverrideText(main_file.id, "rate", "0.20"));
    try std.testing.expectEqual(.invalid, try ws.setParamOverrideText(main_file.id, "month", "2026-12-01"));
    try std.testing.expectEqual(.accepted, try ws.setParamOverrideText(main_file.id, "month", "2026-09-01"));
    try std.testing.expectEqual(.invalid, try ws.setParamOverrideText(main_file.id, "stage", "'closed"));
    try std.testing.expectEqual(.accepted, try ws.setParamOverrideText(main_file.id, "stage", "'done"));
    try ws.runToIdle();

    const rate_cell = artifact.cells.items[7];
    const month_cell = artifact.cells.items[8];
    const stage_cell = artifact.cells.items[9];
    const rate_text = try value_format.formatPlainAlloc(&ws.types, std.testing.allocator, rate_cell.ty, ws.cellValue(rate_cell.id).?, .utc);
    defer std.testing.allocator.free(rate_text);
    const month_text = try value_format.formatPlainAlloc(&ws.types, std.testing.allocator, month_cell.ty, ws.cellValue(month_cell.id).?, .utc);
    defer std.testing.allocator.free(month_text);
    const stage_text = try value_format.formatPlainAlloc(&ws.types, std.testing.allocator, stage_cell.ty, ws.cellValue(stage_cell.id).?, .utc);
    defer std.testing.allocator.free(stage_text);
    try std.testing.expectEqualStrings("20.00", rate_text);
    try std.testing.expectEqualStrings("9", month_text);
    try std.testing.expectEqualStrings("3", stage_text);
}

test "a projected column wears a choice whose options come from data" {
    const doc =
        \\> roles = |Name Seeded| builder true teacher false
        \\> pick = choice roles.Name
        \\> mapped-pick = choice (roles |> map "\(Name)")
        \\> picked-role = state (mapped-pick "builder")
        \\> members = |Email Role| a@x.y teacher b@x.y builder
        \\> roster = members |> select Email Role = (Role |> pick)
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);

    const picked = for (artifact.cells.items) |cell| {
        if (cell.isDef() and std.mem.eql(u8, ws.symbols.name(cell.name), "picked-role")) break cell;
    } else return error.TestUnexpectedResult;
    const picked_view = value_format.runtimeWidgetView(ws.cellValue(picked.id).?).?;
    try std.testing.expectEqualStrings("builder\nteacher", picked_view.options.?);

    const roster = for (artifact.cells.items) |cell| {
        if (cell.isDef() and std.mem.eql(u8, ws.symbols.name(cell.name), "roster")) break cell;
    } else return error.TestUnexpectedResult;
    const table = obj_mod.ptrFromInt(*obj_mod.Table, ws.cellValue(roster.id).?);
    try std.testing.expectEqual(@import("kiki_presentation").Control.choice, table.columnPresentation(1).control);
    try std.testing.expectEqualStrings("builder\nteacher", table.columnControlPayload(1));
}

test "field and hint compose semantic labels and help with every widget spec" {
    const doc =
        \\> owner = state "Maya"
        \\> volume = state (50 |> slider 0 100 1)
        \\> field "Owner" owner |> hint "Responsible person."
        \\> field "Volume" volume
        \\> owner
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    // State definitions stay silent; placed field views render with their label and hint.
    try std.testing.expect(!face_mod.attaches(doc, &artifact, artifact.cells.items[0]));
    try std.testing.expect(!face_mod.reads(&artifact, artifact.cells.items[0]));
    try std.testing.expect(!face_mod.attaches(doc, &artifact, artifact.cells.items[1]));
    try std.testing.expect(!face_mod.reads(&artifact, artifact.cells.items[1]));

    var owner_att = (try output_mod.buildCell(std.testing.allocator, &ws, doc, &src, &artifact, artifact.cells.items[2], .{})) orelse return error.TestUnexpectedResult;
    defer owner_att.deinit(std.testing.allocator);
    const owner_field = owner_att.payload.flow.flow.nodes[0].content.element;
    try std.testing.expectEqualStrings("Owner", owner_field.parameter);
    try std.testing.expectEqualStrings("Responsible person.", owner_field.children[1].content.element.children[0].content.leaf.label);

    var vol_att = (try output_mod.buildCell(std.testing.allocator, &ws, doc, &src, &artifact, artifact.cells.items[3], .{})) orelse return error.TestUnexpectedResult;
    defer vol_att.deinit(std.testing.allocator);
    const vol_field = vol_att.payload.flow.flow.nodes[0].content.element;
    try std.testing.expectEqualStrings("Volume", vol_field.parameter);
    try std.testing.expectEqual(@as(usize, 1), vol_field.children.len);

    const reading = artifact.cells.items[4];
    const reading_bits = (ws.cellView(reading.id) orelse return error.TestUnexpectedResult).value orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Maya", obj_mod.ptrFromInt(*obj_mod.StringObject, reading_bits).asSlice());
}

test "input defines a string parameter with a widget face" {
    const doc =
        \\> name = state "Untitled"
        \\> concat "hi " name
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const checked = artifact.check orelse return error.TestUnexpectedResult;
    var name_elem: ?typed.TypeId = null;
    for (checked.defs.items) |def| {
        if (std.mem.eql(u8, ws.symbols.name(def.symbol), "name")) name_elem = def.param_elem;
    }
    try std.testing.expectEqual(typed.TypeId.string, name_elem.?);

    const reader = blk: {
        for (artifact.cells.items) |cell| {
            if (cell.kind == .expr and cell.ty == .string and !cell.isDef()) break :blk cell;
        }
        return error.TestUnexpectedResult;
    };
    const readingText = struct {
        fn get(w: *workspace_mod.Workspace, id: anytype) []const u8 {
            const bits = (w.cellView(id) orelse return "").value orelse return "";
            return obj_mod.ptrFromInt(*obj_mod.StringObject, bits).asSlice();
        }
    }.get;
    try std.testing.expectEqualStrings("hi Untitled", readingText(&ws, reader.id));

    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(artifact.module, "name", "Sam"));
    try ws.runToIdle();
    try std.testing.expectEqualStrings("hi Sam", readingText(&ws, reader.id));
    try std.testing.expect((try ws.paramOverride(artifact.module, "name")) != null);

    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(artifact.module, "name", "Alex"));
    try ws.runToIdle();
    try std.testing.expectEqualStrings("hi Alex", readingText(&ws, reader.id));

    try ws.clearParamOverride(artifact.module, "name");
    try ws.runToIdle();
    try std.testing.expectEqualStrings("hi Untitled", readingText(&ws, reader.id));
}

test "toggle and choice define parameters with widget faces" {
    const doc =
        \\> dark = state (toggle false)
        \\> plan = state ("sync" |> choice ["sync" "pro"])
        \\> concat plan (if dark -> " on" else -> " off")
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const checked = artifact.check orelse return error.TestUnexpectedResult;
    var dark_elem: ?typed.TypeId = null;
    var plan_elem: ?typed.TypeId = null;
    for (checked.defs.items) |def| {
        if (std.mem.eql(u8, ws.symbols.name(def.symbol), "dark")) dark_elem = def.param_elem;
        if (std.mem.eql(u8, ws.symbols.name(def.symbol), "plan")) plan_elem = def.param_elem;
    }
    try std.testing.expectEqual(typed.TypeId.bool, dark_elem.?);
    try std.testing.expectEqual(typed.TypeId.string, plan_elem.?);

    const reader = blk: {
        for (artifact.cells.items) |cell| {
            if (cell.kind == .expr and cell.ty == .string and !cell.isDef()) break :blk cell;
        }
        return error.TestUnexpectedResult;
    };
    const readingText = struct {
        fn get(w: *workspace_mod.Workspace, id: anytype) []const u8 {
            const bits = (w.cellView(id) orelse return "").value orelse return "";
            return obj_mod.ptrFromInt(*obj_mod.StringObject, bits).asSlice();
        }
    }.get;
    try std.testing.expectEqualStrings("sync off", readingText(&ws, reader.id));

    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(artifact.module, "plan", "pro"));
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(artifact.module, "dark", "true"));
    try ws.runToIdle();
    try std.testing.expectEqualStrings("pro on", readingText(&ws, reader.id));

    try ws.clearParamOverride(artifact.module, "plan");
    try ws.runToIdle();
    try std.testing.expectEqualStrings("sync on", readingText(&ws, reader.id));
}

test "range and date-input parameters read defaults and take text overrides" {
    const doc =
        \\> volume = state (50 |> slider 0 100 1)
        \\> day = state 2026-07-04
        \\> volume + 1
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const checked = artifact.check orelse return error.TestUnexpectedResult;
    for (checked.defs.items) |def| {
        if (std.mem.eql(u8, ws.symbols.name(def.symbol), "volume"))
            try std.testing.expectEqual(typed.TypeId.int, def.param_elem);
        if (std.mem.eql(u8, ws.symbols.name(def.symbol), "day"))
            try std.testing.expectEqual(typed.TypeId.date, def.param_elem);
    }

    const reader = blk: {
        for (artifact.cells.items) |cell| {
            if (cell.kind == .expr and cell.ty == .int and !cell.isDef()) break :blk cell;
        }
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, 51))), (ws.cellView(reader.id) orelse return error.TestUnexpectedResult).value.?);

    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(artifact.module, "volume", "80"));
    try ws.runToIdle();
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, 81))), (ws.cellView(reader.id) orelse return error.TestUnexpectedResult).value.?);

    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(artifact.module, "day", "2026-12-31"));
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.invalid, try ws.setParamOverrideText(artifact.module, "day", "not-a-date"));
}

test "a lazy button body runs on click and a string result streams as the reply" {
    const doc = "> button \"Say\" (concat \"hi \" \"there\")\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    for (artifact.cells.items) |cell| {
        if (cell.ty != .view) continue;
        try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runTask(cell.id));
        try std.testing.expectEqualStrings("hi there\n", ws.taskOutput(cell.id));
        return;
    }
    return error.TestUnexpectedResult;
}

test "setParamOverrideText parses per the parameter's kind and re-runs readers" {
    const doc =
        \\> growth = state 2
        \\> growth * 10
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const reader = blk: {
        for (artifact.cells.items) |cell| {
            if (cell.kind == .expr and cell.ty == .int and !cell.isDef()) break :blk cell;
        }
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, 20))), (ws.cellView(reader.id) orelse return error.TestUnexpectedResult).value.?);

    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(artifact.module, "growth", "7"));
    try ws.runToIdle();
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, 70))), (ws.cellView(reader.id) orelse return error.TestUnexpectedResult).value.?);

    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.invalid, try ws.setParamOverrideText(artifact.module, "growth", "not-a-number"));
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.unknown, try ws.setParamOverrideText(artifact.module, "no-such-param", "1"));
}

test "todayOf reads a cell's set today pin, else the host clock" {
    const doc =
        \\> rows = |A| 1 2
        \\> before = rows |> filter A > 0
        \\> set today = 2026-10-30
        \\> after = rows |> filter A > 1
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();
    var pinned: ?i64 = null;
    var unpinned: ?i64 = 0;
    for (artifact.cells.items) |cell| {
        if (!cell.isDef()) continue;
        const name = ws.symbols.name(cell.name);
        if (std.mem.eql(u8, name, "after")) pinned = ws.runtime.scheduler.todayOf(@bitCast(cell.id));
        if (std.mem.eql(u8, name, "before")) unpinned = ws.runtime.scheduler.todayOf(@bitCast(cell.id));
    }
    try std.testing.expectEqual(@as(?i64, try temporal_mod.parseDate("2026-10-30")), pinned);
    // No pin and no host clock in this workspace: no day to open on.
    try std.testing.expectEqual(@as(?i64, null), unpinned);
}

test "an email or url state takes typed text and refuses what its parser refuses" {
    const doc =
        \\> to = state ann@example.com
        \\> site = state https://example.com
        \\> to
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(artifact.module, "to", " bob@example.com "));
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.invalid, try ws.setParamOverrideText(artifact.module, "to", "not an address"));
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(artifact.module, "site", "https://kikiai.app"));
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.invalid, try ws.setParamOverrideText(artifact.module, "site", "nowhere"));
    try ws.runToIdle();
    for (artifact.cells.items) |cell| {
        if (cell.isDef()) continue;
        const view = ws.cellView(cell.id) orelse return error.TestUnexpectedResult;
        const text = try value_format.formatPlainAlloc(&ws.types, std.testing.allocator, cell.ty, view.value.?, .utc);
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings("bob@example.com", text);
        return;
    }
    return error.TestUnexpectedResult;
}

test "invalid widget submissions retain drafts without changing typed readings" {
    const doc =
        \\> age = state 10
        \\> score = state (50 |> slider 0 100 1)
        \\> plan = state ("free" |> choice ["free" "pro"])
        \\> title = state "" |> required "Add a title."
        \\> age * 2
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const main_file = try ws.repo.createFile("validation.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const reader = artifact.cells.items[4];
    try std.testing.expectEqual(@as(?u64, 20), ws.cellValue(reader.id));
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.invalid, try ws.setParamOverrideText(artifact.module, "age", "ten"));
    try std.testing.expectEqualStrings("ten", ws.paramDraftSymbol(artifact.module, try ws.symbols.intern("age")).?.text);
    try std.testing.expectEqualStrings("Enter a whole number.", ws.paramDraftSymbol(artifact.module, try ws.symbols.intern("age")).?.message);
    try std.testing.expectEqual(@as(?u64, 20), ws.cellValue(reader.id));

    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.invalid, try ws.setParamOverrideText(artifact.module, "score", "101"));
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.invalid, try ws.setParamOverrideText(artifact.module, "plan", "enterprise"));
    // Growing the symbol table must not invalidate registered choice options.
    var sym_buf: [32]u8 = undefined;
    for (0..256) |i| {
        _ = try ws.symbols.intern(std.fmt.bufPrint(&sym_buf, "growth-symbol-{d}", .{i}) catch unreachable);
    }
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(artifact.module, "plan", "pro"));
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.invalid, try ws.setParamOverrideText(artifact.module, "title", "   "));
    try std.testing.expectEqualStrings("Add a title.", ws.paramDraftSymbol(artifact.module, try ws.symbols.intern("title")).?.message);

    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(artifact.module, "age", "7"));
    try ws.runToIdle();
    try std.testing.expect(ws.paramDraftSymbol(artifact.module, try ws.symbols.intern("age")) == null);
    try std.testing.expectEqual(@as(?u64, 14), ws.cellValue(reader.id));
}

test "tasks cannot consume stale committed values behind invalid parameter drafts" {
    const doc =
        \\> title = state "Draft" |> required "Add a title."
        \\> payload = {Title = title}
        \\> button "Save" (print payload.Title)
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const main_file = try ws.repo.createFile("validation-action.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(artifact.module, "title", "Ready"));
    try ws.runToIdle();
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.invalid, try ws.setParamOverrideText(artifact.module, "title", ""));

    const action = artifact.cells.items[2];
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runTask(action.id));
    try std.testing.expectEqualStrings("Add a title.", ws.taskFailure(action.id).?.description());
    try std.testing.expectEqualStrings("", ws.taskOutput(action.id));
}

test "a task run rejects a required parameter still standing at its empty default" {
    const doc =
        \\> title = state "" |> required "Add a title."
        \\> note = state ""
        \\> payload = {Title = title Note = note}
        \\> button "Save" (print payload.Title)
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const main_file = try ws.repo.createFile("validation-untouched.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    // Nothing was ever typed: the run itself is the empty submission.
    const action = artifact.cells.items[3];
    try std.testing.expect(ws.paramDraftSymbol(artifact.module, try ws.symbols.intern("title")) == null);
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runTask(action.id));
    try std.testing.expectEqualStrings("Add a title.", ws.taskFailure(action.id).?.description());
    try std.testing.expectEqualStrings("", ws.taskOutput(action.id));
    try std.testing.expectEqualStrings("Add a title.", ws.paramDraftSymbol(artifact.module, try ws.symbols.intern("title")).?.message);
    try std.testing.expect(ws.paramDraftSymbol(artifact.module, try ws.symbols.intern("note")) == null);

    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(artifact.module, "title", "Ready"));
    try ws.runToIdle();
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runTask(action.id));
    try std.testing.expect(ws.taskFailure(action.id) == null);
    try std.testing.expectEqualStrings("Ready\n", ws.taskOutput(action.id));
}

test "print task writes to the sink only when run" {
    const doc = "> main = print \"hello\"\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    var sink: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sink.deinit();
    ws.env().print_sink = &sink.writer;

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    try std.testing.expectEqual(@as(usize, 0), sink.written().len);

    for (artifact.cells.items) |cell| _ = try ws.runTask(cell.id);
    try std.testing.expectEqualStrings("hello\n", sink.written());
}

test "print formats a non-string value by its type when run" {
    const doc = "> main = [(print 42) (print true) (print [1 2 3])]\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    var sink: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sink.deinit();
    ws.env().print_sink = &sink.writer;

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    for (artifact.cells.items) |cell| _ = try ws.runTask(cell.id);
    try std.testing.expectEqualStrings("42\ntrue\n[1 2 3]\n", sink.written());
}

test "a task parks on stdin in the notebook and resumes with submitted input" {
    const doc = "> greet = print (concat \"hi \" (io.read-line or-else \"\"))\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    for (artifact.cells.items) |cell| {
        if (cell.name == 0 or !std.mem.eql(u8, ws.symbols.name(cell.name), "greet")) continue;
        try std.testing.expectEqual(scheduler_mod.RunTaskResult.awaiting_input, try ws.runTask(cell.id));
        try std.testing.expect(ws.awaitingInput(cell.id));
        try std.testing.expect(try ws.submitInput(cell.id, "Sam"));
        try std.testing.expect(!ws.awaitingInput(cell.id));
        try std.testing.expectEqualStrings("hi Sam\n", ws.taskOutput(cell.id));
        return;
    }
    return error.TestUnexpectedResult;
}

test "a task list parks per element and runs the rest after each submit" {
    const doc = "> both = [(print (concat \"a=\" (io.read-line or-else \"\"))) (print (concat \"b=\" (io.read-line or-else \"\")))]\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const cell = artifact.cells.items[0];
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.awaiting_input, try ws.runTask(cell.id));
    try std.testing.expect(try ws.submitInput(cell.id, "1"));
    try std.testing.expect(ws.awaitingInput(cell.id));
    try std.testing.expect(try ws.submitInput(cell.id, "2"));
    try std.testing.expect(!ws.awaitingInput(cell.id));
    try std.testing.expectEqualStrings("a=1\nb=2\n", ws.taskOutput(cell.id));
}

test "param override re-runs readers; clearing restores the default" {
    const doc = "> growth = state 2\n> revenue = 100 * growth\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var revenue: ?cell_mod.CellId = null;
    for (artifact.cells.items) |cell| {
        if (cell.name != 0 and std.mem.eql(u8, ws.symbols.name(cell.name), "revenue")) revenue = cell.id;
    }
    try std.testing.expectEqual(@as(u64, 200), ws.cellValue(revenue.?).?);

    try ws.setParamOverride(artifact.module, "growth", 3);
    try ws.runToIdle();
    try std.testing.expectEqual(@as(u64, 300), ws.cellValue(revenue.?).?);

    try ws.clearParamOverride(artifact.module, "growth");
    try ws.runToIdle();
    try std.testing.expectEqual(@as(u64, 200), ws.cellValue(revenue.?).?);
}

test "same-named states on two pages of one workspace keep separate values" {
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const pages = [_][]const u8{
        "> growth = state 2\n> revenue = 100 * growth\n",
        "> growth = state 5\n> revenue = 10 * growth\n",
    };
    var artifacts: [2]workspace_mod.Artifact = undefined;
    var revenues: [2]cell_mod.CellId = undefined;
    for (pages, 0..) |doc, index| {
        const file = try ws.repo.createFile(if (index == 0) "a.ki" else "b.ki", 0o100644);
        try file.insert(0, doc);
        const src = file.asConst();
        artifacts[index] = try ws.update(&src);
        for (artifacts[index].cells.items) |cell| {
            if (cell.name != 0 and std.mem.eql(u8, ws.symbols.name(cell.name), "revenue")) revenues[index] = cell.id;
        }
    }
    defer for (&artifacts) |*artifact| artifact.deinit(std.testing.allocator);
    try ws.runToIdle();
    try std.testing.expectEqual(@as(u64, 200), ws.cellValue(revenues[0]).?);
    try std.testing.expectEqual(@as(u64, 50), ws.cellValue(revenues[1]).?);

    // A value set on one page is that page's: the other page keeps its default.
    try ws.setParamOverride(artifacts[0].module, "growth", 3);
    try ws.runToIdle();
    try std.testing.expectEqual(@as(u64, 300), ws.cellValue(revenues[0]).?);
    try std.testing.expectEqual(@as(u64, 50), ws.cellValue(revenues[1]).?);
    try std.testing.expect((try ws.paramOverride(artifacts[1].module, "growth")) == null);

    try ws.setParamOverride(artifacts[1].module, "growth", 7);
    try ws.runToIdle();
    try std.testing.expectEqual(@as(u64, 300), ws.cellValue(revenues[0]).?);
    try std.testing.expectEqual(@as(u64, 70), ws.cellValue(revenues[1]).?);
}

test "handle over a state effect receives the live param override and updates reactively" {
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const doc =
        \\> growth = state 2
        \\> base = 100 * growth
        \\> bull = do
        \\    handle !growth cur -> resume (cur + 3)
        \\    100 * growth
        \\
    ;
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var base: ?cell_mod.CellId = null;
    var bull: ?cell_mod.CellId = null;
    for (artifact.cells.items) |cell| {
        if (cell.name == 0) continue;
        const name = ws.symbols.name(cell.name);
        if (std.mem.eql(u8, name, "base")) base = cell.id;
        if (std.mem.eql(u8, name, "bull")) bull = cell.id;
    }
    try std.testing.expectEqual(@as(u64, 200), ws.cellValue(base.?).?);
    try std.testing.expectEqual(@as(u64, 500), ws.cellValue(bull.?).?);

    try ws.setParamOverride(artifact.module, "growth", 6);
    try ws.runToIdle();
    try std.testing.expectEqual(@as(u64, 600), ws.cellValue(base.?).?);
    try std.testing.expectEqual(@as(u64, 900), ws.cellValue(bull.?).?);

    try ws.clearParamOverride(artifact.module, "growth");
    try ws.runToIdle();
    try std.testing.expectEqual(@as(u64, 500), ws.cellValue(bull.?).?);
}

test "lookup key type mismatch reports both column types" {
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const doc =
        \\> a = |:string? Key Val| "x" 1
        \\> b = |:string Key Extra| "x" 2
        \\> a |> lookup b Key
        \\
    ;
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);

    var found_pair = false;
    for (artifact.check.?.diagnostics.items) |diag| {
        if (diag.code == .type_mismatch and diag.args == .type_pair) found_pair = true;
    }
    try std.testing.expect(found_pair);
}

test "typed JSON read-table parses temporal strings and optional nulls" {
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const json_file = try ws.repo.createFile("events.json", 0o100644);
    try json_file.insert(0,
        \\[
        \\  {"Id": "E1", "At": "2026-10-04T14:12:00", "Ended": "2026-10-04T15:05:00"},
        \\  {"Id": "E2", "At": "2026-10-05T09:00:00", "Ended": null}
        \\]
    );

    const doc =
        \\> events = :|Id = string At = timestamp Ended = timestamp?| read-table "events.json"
        \\> mins = duration.minutes ((events.0.Ended or-else events.0.At) - events.0.At)
        \\> open-count = length (events |> filter Ended == null)
        \\
    ;
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var mins_cell: ?cell_mod.CellId = null;
    var open_cell: ?cell_mod.CellId = null;
    for (artifact.cells.items) |cell| {
        if (cell.name == 0) continue;
        const name = ws.symbols.name(cell.name);
        if (std.mem.eql(u8, name, "mins")) mins_cell = cell.id;
        if (std.mem.eql(u8, name, "open-count")) open_cell = cell.id;
    }
    try std.testing.expectEqual(@as(u64, 53), ws.cellValue(mins_cell.?).?);
    try std.testing.expectEqual(@as(u64, 1), ws.cellValue(open_cell.?).?);
}

test "reset task clears state overrides and invalid drafts and updates readers" {
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const doc =
        \\> name = state "Untitled"
        \\> count = state 10 |> required "Enter count"
        \\> summary = "\(name): \(count)"
        \\> clear-name = button "Clear name" (reset name)
        \\> clear-all = button "Reset form" (task [(reset name) (ui.reset count)])
        \\
    ;
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var summary_cell: ?cell_mod.CellId = null;
    var clear_name_cell: ?cell_mod.CellId = null;
    var clear_all_cell: ?cell_mod.CellId = null;
    for (artifact.cells.items) |cell| {
        if (cell.name == 0) continue;
        const name = ws.symbols.name(cell.name);
        if (std.mem.eql(u8, name, "summary")) summary_cell = cell.id;
        if (std.mem.eql(u8, name, "clear-name")) clear_name_cell = cell.id;
        if (std.mem.eql(u8, name, "clear-all")) clear_all_cell = cell.id;
    }

    const readingText = struct {
        fn get(w: *workspace_mod.Workspace, id: cell_mod.CellId) []const u8 {
            const bits = (w.cellView(id) orelse return "").value orelse return "";
            return obj_mod.ptrFromInt(*obj_mod.StringObject, bits).asSlice();
        }
    }.get;

    try std.testing.expectEqualStrings("Untitled: 10", readingText(&ws, summary_cell.?));

    // Set overrides on both controls, plus submit an invalid draft on `count`.
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(artifact.module, "name", "Ada"));
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(artifact.module, "count", "42"));
    try ws.runToIdle();
    try std.testing.expectEqualStrings("Ada: 42", readingText(&ws, summary_cell.?));

    // Submitting invalid text on `count` leaves a draft while keeping committed override 42.
    const rejected = try ws.setParamOverrideText(artifact.module, "count", "not-a-number");
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.invalid, rejected);
    try std.testing.expect((try ws.paramDraft(artifact.module, "count")) != null);

    // Single reset clears only `name`.
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runTask(clear_name_cell.?));
    try ws.runToIdle();
    try std.testing.expectEqualStrings("Untitled: 42", readingText(&ws, summary_cell.?));
    try std.testing.expect((try ws.paramOverride(artifact.module, "name")) == null);
    try std.testing.expect((try ws.paramOverride(artifact.module, "count")) != null);
    try std.testing.expect((try ws.paramDraft(artifact.module, "count")) != null);

    // Override `name` again, then batch reset clears BOTH controls including `count`'s invalid draft!
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(artifact.module, "name", "Grace"));
    try ws.runToIdle();
    try std.testing.expectEqualStrings("Grace: 42", readingText(&ws, summary_cell.?));

    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runTask(clear_all_cell.?));
    try ws.runToIdle();
    try std.testing.expectEqualStrings("Untitled: 10", readingText(&ws, summary_cell.?));
    try std.testing.expect((try ws.paramOverride(artifact.module, "name")) == null);
    try std.testing.expect((try ws.paramOverride(artifact.module, "count")) == null);
    try std.testing.expect((try ws.paramDraft(artifact.module, "count")) == null);
}

test "imported helper functions preserve dynamic choice options across modules" {
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const catalog_file = try ws.repo.createFile("catalog.ki", 0o100644);
    try catalog_file.insert(0,
        \\> export items = |Item Active|
        \\    "Beans" true
        \\    "Tea"   false
        \\    "Cups"  true
        \\> hidden = |Size| "S" "M" "L"
        \\> export pick-item = choice items.Item
        \\> export pick-active = choice (items |> filter Active).Item
        \\> export pick-size = choice hidden.Size
        \\
    );
    const catalog_src = catalog_file.asConst();
    var catalog_art = try ws.update(&catalog_src);
    defer catalog_art.deinit(std.testing.allocator);
    try ws.runToIdle();
    try std.testing.expectEqual(@as(usize, 0), catalog_art.check.?.diagnostics.items.len);

    // Re-export a wrapped dynamic choice helper from an intermediate module.
    const ui_helpers_file = try ws.repo.createFile("helpers.ki", 0o100644);
    try ui_helpers_file.insert(0,
        \\> cat = import "catalog"
        \\> export pick-labeled = cat.pick-item |> table.label "Item"
        \\
    );
    const helpers_src = ui_helpers_file.asConst();
    var helpers_art = try ws.update(&helpers_src);
    defer helpers_art.deinit(std.testing.allocator);
    try ws.runToIdle();
    try std.testing.expectEqual(@as(usize, 0), helpers_art.check.?.diagnostics.items.len);

    const page_file = try ws.repo.createFile("page.ki", 0o100644);
    try page_file.insert(0,
        \\> cat = import "catalog"
        \\> h = import "helpers"
        \\> item = state ("Beans" |> cat.pick-item)
        \\> active = state ("Beans" |> cat.pick-active)
        \\> size = state ("S" |> cat.pick-size)
        \\> labeled-item = state ("Beans" |> h.pick-labeled)
        \\> orders = |Customer (Item |> cat.pick-active)|
        \\    "Alice" "Beans"
        \\> orders
        \\> projected = orders |> select Customer (Item |> cat.pick-item)
        \\> projected
        \\> summary = "\(item)-\(active)-\(size)-\(labeled-item)"
        \\
    );
    const page_src = page_file.asConst();
    var page_art = try ws.update(&page_src);
    defer page_art.deinit(std.testing.allocator);
    try ws.runToIdle();
    try std.testing.expectEqual(@as(usize, 0), page_art.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 0), page_art.lower.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 0), page_art.emit.?.diagnostics.items.len);

    // Verify dynamic choice validation accepts listed options and rejects unlisted ones.
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(page_art.module, "item", "Tea"));
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.invalid, try ws.setParamOverrideText(page_art.module, "item", "Cake"));
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(page_art.module, "active", "Cups"));
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.invalid, try ws.setParamOverrideText(page_art.module, "active", "Tea"));
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(page_art.module, "size", "L"));
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.invalid, try ws.setParamOverrideText(page_art.module, "size", "XL"));
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(page_art.module, "labeled-item", "Cups"));
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.invalid, try ws.setParamOverrideText(page_art.module, "labeled-item", "Nope"));
    try ws.runToIdle();

    var summary_cell: ?cell_mod.CellId = null;
    var orders_expr: ?cell_mod.Cell = null;
    var projected_expr: ?cell_mod.Cell = null;
    for (page_art.cells.items) |cell| {
        if (cell.name != 0) {
            const name = ws.symbols.name(cell.name);
            if (std.mem.eql(u8, name, "summary")) summary_cell = cell.id;
        } else if (cell.kind == .expr and ws.types.tableRow(cell.ty) != null) {
            if (orders_expr == null)
                orders_expr = cell
            else
                projected_expr = cell;
        }
    }
    const summary_bits = (ws.cellView(summary_cell.?) orelse return error.TestUnexpectedResult).value orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Tea-Cups-L-Cups", obj_mod.ptrFromInt(*obj_mod.StringObject, summary_bits).asSlice());

    // Verify both the table literal header (`cat.pick-active`) and `select` projection (`cat.pick-item`)
    // carry their dynamic choice options.
    const orders_bits = ws.cellValue(orders_expr.?.id) orelse return error.TestUnexpectedResult;
    const table_view = table_view_mod.RuntimeTableView.init(&ws.types, orders_expr.?.ty, orders_bits) orelse return error.TestUnexpectedResult;
    const item_pres = table_view.value.columnProgramBytes(table_view.slot(1));
    try std.testing.expectEqualStrings("Beans\nCups", presentation_mod.controlPayload(item_pres));

    const projected_bits = ws.cellValue(projected_expr.?.id) orelse return error.TestUnexpectedResult;
    const projected_view = table_view_mod.RuntimeTableView.init(&ws.types, projected_expr.?.ty, projected_bits) orelse return error.TestUnexpectedResult;
    const projected_pres = projected_view.value.columnProgramBytes(projected_view.slot(1));
    try std.testing.expectEqualStrings("Beans\nTea\nCups", presentation_mod.controlPayload(projected_pres));

    // In-place edit of exported `items` in catalog.ki reactively updates imported choice options
    // through the live extern slot without even recompiling page.ki.
    const tea_text = "\"Tea\"   false";
    const catalog_bytes = try catalog_file.render(std.testing.allocator);
    defer std.testing.allocator.free(catalog_bytes);
    const tea_pos: u32 = @intCast(std.mem.indexOf(u8, catalog_bytes, tea_text) orelse return error.TestUnexpectedResult);
    try catalog_file.delete(tea_pos, tea_text.len);
    try catalog_file.insert(tea_pos, "\"Matcha\" true");
    const catalog_src2 = catalog_file.asConst();
    var catalog_art2 = try ws.update(&catalog_src2);
    defer catalog_art2.deinit(std.testing.allocator);
    try ws.runToIdle();

    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(page_art.module, "active", "Matcha"));
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(page_art.module, "labeled-item", "Matcha"));

    // Editing private `hidden` in catalog.ki reactively updates `pick-size`'s runtime slot
    // without marking page.ki stale or recompiling it.
    const catalog_bytes2 = try catalog_file.render(std.testing.allocator);
    defer std.testing.allocator.free(catalog_bytes2);
    const size_pos: u32 = @intCast(std.mem.indexOf(u8, catalog_bytes2, "\"L\"") orelse return error.TestUnexpectedResult);
    try catalog_file.delete(size_pos, 3);
    try catalog_file.insert(size_pos, "\"XL\"");
    const catalog_src3 = catalog_file.asConst();
    var catalog_art3 = try ws.update(&catalog_src3);
    defer catalog_art3.deinit(std.testing.allocator);
    const stale = try ws.modules.staleModules(std.testing.allocator);
    defer std.testing.allocator.free(stale);
    try std.testing.expect(std.mem.indexOfScalar(@TypeOf(page_art.module), stale, page_art.module) == null);
    try ws.runToIdle();
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(page_art.module, "size", "XL"));
}

test "writeHtmlEscaped escapes double quotes inside HTML attributes" {
    const render_mod = @import("../render/render.zig");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try render_mod.writeHtmlEscaped(&out.writer, "a\"b<c>&d");
    try std.testing.expectEqualStrings("a&quot;b&lt;c&gt;&amp;d", out.written());
}

test "escaped prose mentions render without the escape backslash" {
    try expectRender("hello \\@alice\n", "hello @alice");
}

test "prose only escapes a backslash before inline code" {
    try expectRender(
        \\bare \\ stays; inline \\(text)
    ,
        \\bare \\ stays; inline \(text)
    );
}

test "text render keeps invalid inline escape source" {
    try expectRender(
        \\hi \(missing) hi
    ,
        \\error unknown name 'missing'
        \\hi \(missing) hi
    );
}

test "block prose body strips structural indentation" {
    try expectRender(
        \\> ui.callout ~
        \\  pay \(1 + 2) attention!
        \\    keep extra indent
        \\done
    ,
        \\> ui.callout ~
        \\  pay \(1 + 2) attention!
        \\    keep extra indent
        \\pay 3 attention!
        \\  keep extra indent
        \\done
    );
}

test "block prose computed leaves carry escape source origins" {
    const source =
        \\> ui.bold ~
        \\  say \("hi") and \(1 + 2)
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const file = try ws.repo.createFile("preview.ki", 0o100644);
    try file.insert(0, source);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const value = ws.cellValue(artifact.cells.items[0].id).?;
    const string_item = findViewItem(value, .string).?;
    const value_item = findViewItem(value, .value).?;

    const string_start: u32 = @intCast(std.mem.find(u8, source, "\\(\"hi\")").?);
    const value_start: u32 = @intCast(std.mem.find(u8, source, "\\(1 + 2)").?);
    try std.testing.expectEqual(@as(u64, @bitCast((try src.posToAtom(string_start)).?)), string_item.origin);
    try std.testing.expectEqual(@as(u64, "\\(\"hi\")".len), string_item.len);
    try std.testing.expectEqual(@as(u64, @bitCast((try src.posToAtom(value_start)).?)), value_item.origin);
    try std.testing.expectEqual(@as(u64, "\\(1 + 2)".len), value_item.len);
}

fn findViewItem(value: u64, kind: obj_mod.ViewItemKind) ?obj_mod.ViewItem {
    if (value == 0) return null;
    const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, value);
    if (header.type_tag != .view) return null;
    const prose = obj_mod.ptrFromInt(*obj_mod.ViewObject, value);
    for (prose.items()) |item| {
        const item_kind: obj_mod.ViewItemKind = @fromBackingInt(item.kind);
        if (item_kind == kind) return item;
        if (item_kind == .view and item.a != 0) {
            if (findViewItem(item.a, kind)) |found| return found;
        }
    }
    return null;
}
