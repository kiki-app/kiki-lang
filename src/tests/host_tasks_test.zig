//! Tests for host capabilities, tasks, stdin/stdout, and reactive scheduling.

const std = @import("std");
const table_view = @import("../runtime/table_view.zig");
const value_format = @import("../runtime/value_format.zig");
const render = @import("../render/render.zig");
const workspace_mod = @import("../workspace/workspace.zig");
const format = @import("../compiler/format.zig");
const diagnostic = @import("../compiler/diagnostic.zig");
const obj_mod = @import("../runtime/object.zig");
const scheduler_mod = @import("../runtime/scheduler.zig");

const TestHost = struct {
    slow_ready: bool = false,
    suffix: []const u8 = "",
    buffer: [128]u8 = undefined,

    fn callback(context: ?*anyopaque, allocator: std.mem.Allocator, mode: scheduler_mod.HostCallMode, op: []const u8, payload: []const u8) anyerror!scheduler_mod.HostResult {
        const self: *TestHost = @ptrCast(@alignCast(context.?));
        _ = allocator;
        _ = mode;
        if (std.mem.eql(u8, op, "slow") and !self.slow_ready) return .pending;
        const text = std.mem.print(&self.buffer, "{s}:{s}{s}", .{ op, payload, self.suffix }) catch unreachable;
        return .{ .ready = text };
    }
};

test "a query row calling a function that reads an unready value waits for it" {
    // f's read of k is carried by its closure, so the select cell starts before k is ready. The
    // row's load cannot park inside the batched call; the cell drops the run and starts over
    // when k commits, instead of failing with an internal error.
    const doc =
        \\> k = length (io.host "slow" "")
        \\> f = fn :int v -> v * k
        \\> t = |A| 1 2
        \\> t |> select B = (f A) |> aggregate sum B
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    var host: TestHost = .{};
    _ = ws.setHost(.{ .context = &host, .call = TestHost.callback });

    const file = try ws.repo.createFile("main.ki", 0o100644);
    try file.insert(0, doc);
    const source = file.asConst();
    var artifact = try ws.update(&source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(workspace_mod.Workspace.RunResult.idle, try ws.run(100_000));
    const id = artifact.cells.items[3].id;
    try std.testing.expect(ws.cellFailure(id) == null);
    try std.testing.expectEqual(@as(?u64, null), ws.cellValue(id));

    // "slow:" is five bytes, so the rows sum to 1 * 5 + 2 * 5.
    host.slow_ready = true;
    try ws.refreshExternalReads();
    try ws.runToIdle();
    try std.testing.expect(ws.cellFailure(id) == null);
    try std.testing.expectEqual(@as(?u64, 15), ws.cellValue(id));
}

test "missing host capability is terminal, visible, and does not spin" {
    const doc = "> greeting = io.host \"echo\" \"hi\"\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const file = try ws.repo.createFile("main.ki", 0o100644);
    try file.insert(0, doc);
    const source = file.asConst();
    var artifact = try ws.update(&source);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const external = ws.cellExternalHostRead(artifact.cells.items[0].id).?;
    try std.testing.expectEqual(scheduler_mod.ExternalValueState.unavailable, external.state);
    try std.testing.expectEqualStrings("Host capability is unavailable", external.message);
    try std.testing.expectEqual(@as(usize, 0), ws.runtime.scheduler.externalReadCount());
}

test "host performs a capability call in a cell" {
    const doc = "> greeting = io.host \"echo\" \"hi\"\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    var fake: TestHost = .{};
    _ = ws.setHost(.{ .context = &fake, .call = TestHost.callback });

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const bits = ws.cellValue(artifact.cells.items[0].id).?;
    try std.testing.expectEqualStrings("echo:hi", obj_mod.ptrFromInt(*obj_mod.StringObject, bits).asSlice());
}

test "a task runs a host action when forced" {
    const doc = "> act = task (print (io.host \"create-repo\" \"name=x\"))\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    var fake: TestHost = .{};
    _ = ws.setHost(.{ .context = &fake, .call = TestHost.callback });

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const cell = artifact.cells.items[0];
    try std.testing.expectEqualStrings("", ws.taskOutput(cell.id));
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runTask(cell.id));
    try std.testing.expectEqualStrings("create-repo:name=x\n", ws.taskOutput(cell.id));
}

test "a host-supplied std module wraps host capabilities as typed verbs" {
    const host_source =
        \\# std/testhost
        \\
        \\The summary for a query.
        \\> export summary = fn q -> !host {op = "app/summary" payload = q}
        \\
        \\Opens a path.
        \\> export open = fn p -> task (!host {op = "app/open" payload = p})
        \\
    ;
    const doc = "> testhost.summary \"\"\n> act = testhost.open \"a.ki\"\n";
    var ws = try workspace_mod.Workspace.initOwnedWithOptions(std.testing.allocator, .{
        .host_modules = &.{.{ .path = "std/testhost", .alias = "testhost", .source = host_source }},
    });
    defer ws.deinit();
    var fake: TestHost = .{};
    _ = ws.setHost(.{ .context = &fake, .call = TestHost.callback });

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const read_bits = ws.cellValue(artifact.cells.items[0].id).?;
    const read_text = obj_mod.ptrFromInt(*obj_mod.StringObject, read_bits).asSlice();
    try std.testing.expectEqualStrings("app/summary:", read_text);

    const act = artifact.cells.items[1].id;
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runTask(act));
    try std.testing.expectEqualStrings("app/open:a.ki\n", ws.taskOutput(act));
}

test "an exported fn calls into a module the doc never names" {
    const host_source =
        \\# std/testhost
        \\
        \\Opens a path.
        \\> export open = fn p -> io.host "app/open" p
        \\
    ;
    const doc = "> testhost.open \"a.ki\"\n";
    var ws = try workspace_mod.Workspace.initOwnedWithOptions(std.testing.allocator, .{
        .host_modules = &.{.{ .path = "std/testhost", .alias = "testhost", .source = host_source }},
    });
    defer ws.deinit();
    var fake: TestHost = .{};
    _ = ws.setHost(.{ .context = &fake, .call = TestHost.callback });

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const bits = ws.cellValue(artifact.cells.items[0].id).?;
    try std.testing.expectEqualStrings("app/open:a.ki", obj_mod.ptrFromInt(*obj_mod.StringObject, bits).asSlice());
}

test "an exported fn calls a local helper that performs into an unnamed module" {
    const host_source =
        \\# std/testhost
        \\
        \\> to-host = fn p -> io.host "app/open" p
        \\
        \\Opens a path.
        \\> export open = fn p -> to-host p
        \\
    ;
    const doc = "> testhost.open \"b.ki\"\n";
    var ws = try workspace_mod.Workspace.initOwnedWithOptions(std.testing.allocator, .{
        .host_modules = &.{.{ .path = "std/testhost", .alias = "testhost", .source = host_source }},
    });
    defer ws.deinit();
    var fake: TestHost = .{};
    _ = ws.setHost(.{ .context = &fake, .call = TestHost.callback });

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const bits = ws.cellValue(artifact.cells.items[0].id).?;
    try std.testing.expectEqualStrings("app/open:b.ki", obj_mod.ptrFromInt(*obj_mod.StringObject, bits).asSlice());
}

test "a computed pure library value export evaluates at the reference" {
    const host_source =
        \\# std/testhost
        \\
        \\> export answer = concat "a" "b"
        \\
    ;
    const doc = "> testhost.answer\n";
    var ws = try workspace_mod.Workspace.initOwnedWithOptions(std.testing.allocator, .{
        .host_modules = &.{.{ .path = "std/testhost", .alias = "testhost", .source = host_source }},
    });
    defer ws.deinit();
    var fake: TestHost = .{};
    _ = ws.setHost(.{ .context = &fake, .call = TestHost.callback });

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const bits = ws.cellValue(artifact.cells.items[0].id).?;
    try std.testing.expectEqualStrings("ab", obj_mod.ptrFromInt(*obj_mod.StringObject, bits).asSlice());
}

test "a pure literal library value export evaluates at the reference" {
    const host_source =
        \\# std/testhost
        \\
        \\> export answer = "plain"
        \\
    ;
    const doc = "> testhost.answer\n";
    var ws = try workspace_mod.Workspace.initOwnedWithOptions(std.testing.allocator, .{
        .host_modules = &.{.{ .path = "std/testhost", .alias = "testhost", .source = host_source }},
    });
    defer ws.deinit();
    var fake: TestHost = .{};
    _ = ws.setHost(.{ .context = &fake, .call = TestHost.callback });

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const bits = ws.cellValue(artifact.cells.items[0].id).?;
    try std.testing.expectEqualStrings("plain", obj_mod.ptrFromInt(*obj_mod.StringObject, bits).asSlice());
}

test "an effectful library value export performs and refreshes at the reference" {
    const host_source =
        \\# std/testhost
        \\
        \\The account summary.
        \\> export summary = io.host "app/x" ""
        \\
    ;
    const doc = "> testhost.summary\n";
    var ws = try workspace_mod.Workspace.initOwnedWithOptions(std.testing.allocator, .{
        .host_modules = &.{.{ .path = "std/testhost", .alias = "testhost", .source = host_source }},
    });
    defer ws.deinit();
    var fake: TestHost = .{};
    _ = ws.setHost(.{ .context = &fake, .call = TestHost.callback });

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const id = artifact.cells.items[0].id;
    try std.testing.expectEqualStrings("app/x:", obj_mod.ptrFromInt(*obj_mod.StringObject, ws.cellValue(id).?).asSlice());

    fake.suffix = "!";
    try ws.refreshHostReads();
    try ws.runToIdle();
    try std.testing.expectEqualStrings("app/x:!", obj_mod.ptrFromInt(*obj_mod.StringObject, ws.cellValue(id).?).asSlice());
}

test "a task library value export runs at the referencing cell" {
    const host_source =
        \\# std/testhost
        \\
        \\Runs an app action.
        \\> export go = task (print (io.host "act" "p"))
        \\
    ;
    const doc = "> testhost.go\n";
    var ws = try workspace_mod.Workspace.initOwnedWithOptions(std.testing.allocator, .{
        .host_modules = &.{.{ .path = "std/testhost", .alias = "testhost", .source = host_source }},
    });
    defer ws.deinit();
    var fake: TestHost = .{};
    _ = ws.setHost(.{ .context = &fake, .call = TestHost.callback });

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const id = artifact.cells.items[0].id;
    var buf: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try ws.types.format(artifact.cells.items[0].ty, &writer);
    try std.testing.expectEqualStrings(":(task (task void))", writer.buffered());
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runTask(id));
    try std.testing.expectEqualStrings("act:p\n", ws.taskOutput(id));
}

test "a task result type threads through and unifies parametrically" {
    const host_source =
        \\# std/testhost
        \\
        \\Fetches a string.
        \\> export go = task (io.host "fetch" "q")
        \\
    ;
    const doc =
        \\> testhost.go
        \\> type-of testhost.go => :(task string)
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwnedWithOptions(std.testing.allocator, .{
        .host_modules = &.{.{ .path = "std/testhost", .alias = "testhost", .source = host_source }},
    });
    defer ws.deinit();
    var fake: TestHost = .{};
    _ = ws.setHost(.{ .context = &fake, .call = TestHost.callback });

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const id = artifact.cells.items[0].id;
    var buf: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try ws.types.format(artifact.cells.items[0].ty, &writer);
    try std.testing.expectEqualStrings(":(task string)", writer.buffered());
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runTask(id));
}

test "a library value export whose body calls a local performing helper evaluates" {
    const host_source =
        \\# std/testhost
        \\
        \\> fetch = fn q -> io.host "look" q
        \\
        \\The summary.
        \\> export summary = fetch "q1"
        \\
    ;
    const doc = "> testhost.summary\n";
    var ws = try workspace_mod.Workspace.initOwnedWithOptions(std.testing.allocator, .{
        .host_modules = &.{.{ .path = "std/testhost", .alias = "testhost", .source = host_source }},
    });
    defer ws.deinit();
    var fake: TestHost = .{};
    _ = ws.setHost(.{ .context = &fake, .call = TestHost.callback });

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const bits = ws.cellValue(artifact.cells.items[0].id).?;
    try std.testing.expectEqualStrings("look:q1", obj_mod.ptrFromInt(*obj_mod.StringObject, bits).asSlice());
}

test "a handler intercepts an effectful library value export at the reference" {
    const host_source =
        \\# std/testhost
        \\
        \\The summary.
        \\> export summary = io.host "app/x" ""
        \\
    ;
    const doc =
        \\> handle !host p -> resume "mocked"
        \\  testhost.summary
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwnedWithOptions(std.testing.allocator, .{
        .host_modules = &.{.{ .path = "std/testhost", .alias = "testhost", .source = host_source }},
    });
    defer ws.deinit();
    var fake: TestHost = .{};
    _ = ws.setHost(.{ .context = &fake, .call = TestHost.callback });

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const bits = ws.cellValue(artifact.cells.items[0].id).?;
    try std.testing.expectEqualStrings("mocked", obj_mod.ptrFromInt(*obj_mod.StringObject, bits).asSlice());
}

test "an effectful source-module value export inlines at the importer" {
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    var fake: TestHost = .{};
    _ = ws.setHost(.{ .context = &fake, .call = TestHost.callback });

    const a = try ws.repo.createFile("a.ki", 0o100644);
    try a.insert(0, "> export summary = io.host \"src\" \"q\"\n");
    const b = try ws.repo.createFile("b.ki", 0o100644);
    try b.insert(0, "> m = import \"a\"\n> handle !host p -> resume \"mocked\"\n  m.summary\n");
    const b_source = b.asConst();

    var artifact = try ws.update(&b_source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const bits = ws.cellValue(artifact.cells.items[1].id).?;
    try std.testing.expectEqualStrings("mocked", obj_mod.ptrFromInt(*obj_mod.StringObject, bits).asSlice());
}

test "a value of an exported named table type reads through verbs at the importer" {
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const a = try ws.repo.createFile("till.ki", 0o100644);
    try a.insert(0, "> export layout = :|Item = string Qty = int|\n> export sales = :layout |Item Qty| Beans 2 Tea 5\n");
    const b = try ws.repo.createFile("report.ki", 0o100644);
    try b.insert(0, "> till = import \"till\"\n> till.sales |> filter Qty > 3 |> aggregate sum Qty\n");
    const b_source = b.asConst();

    var artifact = try ws.update(&b_source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const bits = ws.cellValue(artifact.cells.items[1].id).?;
    try std.testing.expectEqual(@as(u64, 5), bits);
}

test "a task value export from a source module flows through its slot and runs" {
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const a = try ws.repo.createFile("tools.ki", 0o100644);
    try a.insert(0, "> export publish = print \"released\"\n");
    const b = try ws.repo.createFile("commands.ki", 0o100644);
    try b.insert(0, "> m = import \"tools\"\n> m.publish\n");
    const b_source = b.asConst();

    var artifact = try ws.update(&b_source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const cell = artifact.cells.items[1];
    try std.testing.expect(ws.types.isTask(cell.ty));
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runTask(cell.id));
    try std.testing.expectEqualStrings("released\n", ws.taskOutput(cell.id));
}

test "math.pi evaluates as an inlined std value export" {
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, "> math.pi\n");
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const cell = artifact.cells.items[0];
    const bits = ws.cellValue(cell.id).?;
    var buf: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try value_format.formatValue(&ws.types, cell.ty, bits, .utc, &writer);
    try std.testing.expectEqualStrings("3.141592653589793", writer.buffered());
}

test "refreshHostReads re-fires a resolved host read" {
    const doc = "> greeting = io.host \"echo\" \"hi\"\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    var fake: TestHost = .{};
    _ = ws.setHost(.{ .context = &fake, .call = TestHost.callback });

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const id = artifact.cells.items[0].id;
    const first = ws.cellValue(id).?;
    try std.testing.expectEqualStrings("echo:hi", obj_mod.ptrFromInt(*obj_mod.StringObject, first).asSlice());

    fake.suffix = "!";
    try ws.runToIdle();
    try std.testing.expectEqualStrings("echo:hi", obj_mod.ptrFromInt(*obj_mod.StringObject, ws.cellValue(id).?).asSlice());

    try ws.refreshHostReads();
    try ws.runToIdle();
    const second = ws.cellValue(id).?;
    try std.testing.expectEqualStrings("echo:hi!", obj_mod.ptrFromInt(*obj_mod.StringObject, second).asSlice());
}

test "runTaskAt forces one element of a task list" {
    const doc = "> acts = [(task (print \"ra\")) (task (print \"rb\"))]\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const cell = artifact.cells.items[0];
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runAction(.{ .cell_at = .{ .id = cell.id, .index = 1 } }, .{}));
    try std.testing.expectEqualStrings("rb\n", ws.taskOutput(cell.id));
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runAction(.{ .cell_at = .{ .id = cell.id, .index = 0 } }, .{}));
    try std.testing.expectEqualStrings("ra\n", ws.taskOutput(cell.id));
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.not_task, try ws.runAction(.{ .cell_at = .{ .id = cell.id, .index = 5 } }, .{}));
}

test "runTaskAt forces one button of a ui list" {
    const doc = "> rows = [(button \"a\" (task (print \"ba\"))) (button \"b\" (task (print \"bb\")))]\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const cell = artifact.cells.items[0];
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runAction(.{ .cell_at = .{ .id = cell.id, .index = 1 } }, .{}));
    try std.testing.expectEqualStrings("bb\n", ws.taskOutput(cell.id));
}

test "an explicit task failure preserves its committed action value" {
    const doc = "> button \"Fail\" (parse.int \"nope\")\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const cell = artifact.cells.items[0];
    const committed = ws.cellValue(cell.id).?;
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runAction(.{ .cell_at = .{ .id = cell.id, .index = 0 } }, .{}));
    try std.testing.expectEqual(committed, ws.cellValue(cell.id).?);
    try std.testing.expectEqual(scheduler_mod.CellView.State.fresh, ws.cellView(cell.id).?.state);
    try std.testing.expect(ws.cellFailure(cell.id) == null);
    try std.testing.expect(ws.taskFailure(cell.id) != null);

    // The preserved task value remains runnable; starting the next run clears the previous
    // action failure before recording the new result.
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runAction(.{ .cell_at = .{ .id = cell.id, .index = 0 } }, .{}));
    try std.testing.expectEqual(committed, ws.cellValue(cell.id).?);
    try std.testing.expect(ws.taskFailure(cell.id) != null);
}

test "runTableActionTask routes independent view.table button columns by stable identity" {
    const doc =
        "> t = |a b| 1 2 3 4\n" ++
        "> s = t |> view.table a plus = (button \"p\" (print (a + b))) minus = (button \"m\" (print (a - b)))\n" ++
        "> s\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const cell = artifact.cells.items[2];
    const table = table_view.RuntimeTableView.init(&ws.types, cell.ty, ws.cellValue(cell.id).?).?;
    const first_row = table.rowKey(0).?;
    const second_row = table.rowKey(1).?;
    const data_column = table.columnKey(&ws.types, 0).?;
    const plus_column = table.columnKey(&ws.types, 1).?;
    const minus_column = table.columnKey(&ws.types, 2).?;
    // Row 1 (a=3, b=4), column 2 (`minus`) prints 3 - 4.
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runAction(.{ .table_action = .{ .id = cell.id, .ty = cell.ty, .row_key = second_row, .column_key = minus_column } }, .{}));
    try std.testing.expectEqualStrings("-1\n", ws.taskOutput(cell.id));
    // Row 0, column 1 (`plus`) prints 1 + 2.
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runAction(.{ .table_action = .{ .id = cell.id, .ty = cell.ty, .row_key = first_row, .column_key = plus_column } }, .{}));
    try std.testing.expectEqualStrings("3\n", ws.taskOutput(cell.id));
    // A data column and unknown row/column identities all decline.
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.not_task, try ws.runAction(.{ .table_action = .{ .id = cell.id, .ty = cell.ty, .row_key = first_row, .column_key = data_column } }, .{}));
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.not_task, try ws.runAction(.{ .table_action = .{ .id = cell.id, .ty = cell.ty, .row_key = 999, .column_key = minus_column } }, .{}));
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.not_task, try ws.runAction(.{ .table_action = .{ .id = cell.id, .ty = cell.ty, .row_key = first_row, .column_key = 999 } }, .{}));
}

test "table projections reject widgets while scalar widgets and computed data remain distinct" {
    const doc =
        "> dark = state (toggle false)\n" ++
        "> tasks = |Task Rank| A 2 B 1 C 3\n" ++
        "> plain = tasks |> select Task Flag = false\n" ++
        "> plain\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);

    try ws.runToIdle();
    const plain_cell = artifact.cells.items[3];
    const plain = table_view.RuntimeTableView.init(&ws.types, plain_cell.ty, ws.cellValue(plain_cell.id).?).?;
    try std.testing.expectEqualStrings("A", plain.cellString(0, 0).?);
    try std.testing.expect(!obj_mod.seqElement(bool, plain.cell(1, 0).?.ref));

    var bad_ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer bad_ws.deinit();
    const bad_file = try bad_ws.repo.createFile("bad.ki", 0o100644);
    try bad_file.insert(
        0,
        "> tasks = |Task| A B\n" ++
            "> tasks |> select Task Selected = (state \"x\")\n",
    );
    const bad_src = bad_file.asConst();
    var bad_artifact = try bad_ws.update(&bad_src);
    defer bad_artifact.deinit(std.testing.allocator);
    const diagnostics = bad_artifact.check.?.diagnostics.items;
    try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
    try std.testing.expectEqual(diagnostic.Code.state_table_column, diagnostics[0].code);
}

test "view.table tones vary per row through conditional arms" {
    const doc =
        "> t = |A| 1 5\n" ++
        "> t |> view.table A S = (danger \"x\")\n" ++
        "> t |> view.table A S = (if A > 2 -> danger \"big\" else -> warning \"small\")\n" ++
        "> t |> view.table A S = (if A > 2 -> danger \"big\" else -> \"small\")\n" ++
        "> t |> view.table A S = (if A < 2 -> \"small\" if A < 9 -> success \"mid\" else -> \"big\")\n" ++
        "> alarm = fn x -> danger (bold x)\n" ++
        "> t |> view.table A S = (if A > 2 -> alarm \"big\" else -> \"small\")\n" ++
        "> t |> view.table A S = (if A > 2 -> (if A > 4 -> info \"huge\" else -> \"big\") else -> warning \"small\")\n" ++
        "> t |> view.table A S = (if A > 2 -> danger (show (10 / A)) else -> \"small\")\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const Expect = struct { cell: usize, rows: [2]obj_mod.Mark };
    const expectations = [_]Expect{
        .{ .cell = 1, .rows = .{ .danger, .danger } },
        .{ .cell = 2, .rows = .{ .warning, .danger } },
        .{ .cell = 3, .rows = .{ .none, .danger } },
        .{ .cell = 4, .rows = .{ .none, .success } },
        .{ .cell = 6, .rows = .{ .none, .danger } },
        .{ .cell = 7, .rows = .{ .warning, .info } },
        .{ .cell = 8, .rows = .{ .none, .danger } },
    };
    for (expectations) |expected| {
        const cell = artifact.cells.items[expected.cell];
        const table = table_view.RuntimeTableView.init(&ws.types, cell.ty, ws.cellValue(cell.id).?).?;
        for (expected.rows, 0..) |mark, row| {
            const actual: obj_mod.Mark = if (table.cellView(1, row)) |v| v.markKind() else .none;
            try std.testing.expectEqual(mark, actual);
        }
    }
}

test "bound view.table combines conditional styles and actions" {
    const doc =
        "> contacts = |Name :bool Active| Ada true Grace false\n" ++
        "> roster = contacts |> view.table Name = (if Active -> bold Name else -> dim Name) Active Under = (underline Name) Strike = (strikethrough Name) Contact = (button \"Contact\" (print Name))\n" ++
        "> roster\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const cell = artifact.cells.items[2];
    const table = table_view.RuntimeTableView.init(&ws.types, cell.ty, ws.cellValue(cell.id).?).?;
    try std.testing.expectEqual(@as(usize, 5), table.columnCount());
    try std.testing.expectEqual(obj_mod.Mark.bold, table.cellView(0, 0).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.dim, table.cellView(0, 1).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.underline, table.cellView(2, 0).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.strikethrough, table.cellView(3, 0).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.button, table.cellView(4, 1).?.markKind());
    try std.testing.expectEqual(
        scheduler_mod.RunTaskResult.done,
        try ws.runAction(.{ .table_action = .{
            .id = cell.id,
            .ty = cell.ty,
            .row_key = table.rowKey(1).?,
            .column_key = table.columnKey(&ws.types, 4).?,
        } }, .{}),
    );
    try std.testing.expectEqualStrings("Grace\n", ws.taskOutput(cell.id));
}

test "rich-text cannot be a state" {
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, "> draft = state (rich-text ~ hello)\n> saved = rich-text ~ hello\n");
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    const diagnostics = artifact.check.?.diagnostics.items;
    try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
    try std.testing.expectEqual(diagnostic.Code.state_rich_text, diagnostics[0].code);
}

test "runTableActionTask invokes a view.table button closing over helper parameters" {
    const doc =
        "> t = |Name Rank| Alice 2 Bob 1 Cara 3\n" ++
        "> make = fn suffix -> t |> filter Rank >= 1 |> sort Name |> view.table Name Open = (button \"Open \\(Name)\" (print \"picked \\(Name)\\(suffix)\"))\n" ++
        "> s = make \"!\"\n" ++
        "> s\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const cell = artifact.cells.items[3];
    const bits = ws.cellValue(cell.id).?;
    const table = table_view.RuntimeTableView.init(&ws.types, cell.ty, bits).?;
    try std.testing.expectEqual(obj_mod.Mark.button, table.cellView(1, 1).?.markKind());
    const row_key = table.rowKey(1).?;
    const column_key = table.columnKey(&ws.types, 1).?;
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runAction(.{ .table_action = .{ .id = cell.id, .ty = cell.ty, .row_key = row_key, .column_key = column_key } }, .{}));
    try std.testing.expectEqualStrings("picked Bob!\n", ws.taskOutput(cell.id));
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.not_task, try ws.runAction(.{ .table_action = .{ .id = cell.id, .ty = cell.ty, .row_key = row_key, .column_key = 1 } }, .{}));
}

test "an empty table button cannot be invoked through its column" {
    const doc =
        "> t = |Name Kind| notes dir readme file\n" ++
        "> t |> view.table Name Action = (button (if Kind == \"dir\" -> \"\" else -> \"Download\") (print Name))\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const file = try ws.repo.createFile("main.ki", 0o100644);
    try file.insert(0, doc);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();
    const cell = artifact.cells.items[1];
    const table = table_view.RuntimeTableView.init(&ws.types, cell.ty, ws.cellValue(cell.id).?).?;
    const column = table.columnKey(&ws.types, 1).?;
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.not_task, try ws.runAction(.{ .table_action = .{ .id = cell.id, .ty = cell.ty, .row_key = table.rowKey(0).?, .column_key = column } }, .{}));
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runAction(.{ .table_action = .{ .id = cell.id, .ty = cell.ty, .row_key = table.rowKey(1).?, .column_key = column } }, .{}));
    try std.testing.expectEqualStrings("readme\n", ws.taskOutput(cell.id));
}

test "a row of buttons in view.table dispatches each enabled button by depth-first index" {
    const doc =
        "> t = |Name Kind| notes dir readme file\n" ++
        "> s = t |> sort Name |> view.table Name Action = (row [(button \"Rename\" (print \"rename \\(Name)\")) (if Kind == \"dir\" -> \"\" else -> button \"Download\" (print \"dl \\(Name)\")) (button \"Delete\" (print \"del \\(Name)\"))])\n" ++
        "> s\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const cell = artifact.cells.items[2];
    const bits = ws.cellValue(cell.id).?;
    const table = table_view.RuntimeTableView.init(&ws.types, cell.ty, bits).?;
    try std.testing.expectEqual(obj_mod.Mark.row, table.cellView(1, 0).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.row, table.cellView(1, 1).?.markKind());

    const col_key = table.columnKey(&ws.types, 1).?;
    const dir_row = table.rowKey(0).?;
    const file_row = table.rowKey(1).?;
    // Row 0 ("notes", dir): 2 enabled buttons -> 0 = Rename, 1 = Delete, 2 = none.
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runAction(.{ .table_action = .{ .id = cell.id, .ty = cell.ty, .row_key = dir_row, .column_key = col_key, .action_index = 1 } }, .{}));
    try std.testing.expectEqualStrings("del notes\n", ws.taskOutput(cell.id));
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.not_task, try ws.runAction(.{ .table_action = .{ .id = cell.id, .ty = cell.ty, .row_key = dir_row, .column_key = col_key, .action_index = 2 } }, .{}));
    // Row 1 ("readme", file): 3 enabled buttons -> 0 = Rename, 1 = Download, 2 = Delete.
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runAction(.{ .table_action = .{ .id = cell.id, .ty = cell.ty, .row_key = file_row, .column_key = col_key, .action_index = 1 } }, .{}));
    try std.testing.expectEqualStrings("dl readme\n", ws.taskOutput(cell.id));
}

test "a conditional table button arms only its button rows" {
    const doc =
        "> t = |Name Rank| Alice 2 Bob 1 Cara 3 Dan 0\n" ++
        "> s = t |> filter Rank > 0 |> sort Name |> view.table Name Rank Act = (if Rank == 1 -> success \"done\" if Rank == 2 -> button \"Start \\(Name)\" (print \"start \\(Name)\") else -> button \"Stop\" (print \"stop \\(Rank)\"))\n" ++
        "> s\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try ws.runToIdle();

    const cell = artifact.cells.items[2];
    const bits = ws.cellValue(cell.id).?;
    const table = table_view.RuntimeTableView.init(&ws.types, cell.ty, bits).?;
    // Alice (button), Bob (success "done"), Cara (button).
    try std.testing.expectEqual(obj_mod.Mark.button, table.cellView(2, 0).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.success, table.cellView(2, 1).?.markKind());
    try std.testing.expectEqual(obj_mod.Mark.button, table.cellView(2, 2).?.markKind());

    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try value_format.formatRuntimeTableCell(&ws.types, &table, 2, 1, .utc, &text.writer);
    try std.testing.expectEqualStrings("done", text.written());

    const column_key = table.columnKey(&ws.types, 2).?;
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.not_task, try ws.runAction(.{ .table_action = .{ .id = cell.id, .ty = cell.ty, .row_key = table.rowKey(1).?, .column_key = column_key } }, .{}));
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runAction(.{ .table_action = .{ .id = cell.id, .ty = cell.ty, .row_key = table.rowKey(2).?, .column_key = column_key } }, .{}));
    try std.testing.expectEqualStrings("stop 3\n", ws.taskOutput(cell.id));
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runAction(.{ .table_action = .{ .id = cell.id, .ty = cell.ty, .row_key = table.rowKey(0).?, .column_key = column_key } }, .{}));
    try std.testing.expectEqualStrings("start Alice\n", ws.taskOutput(cell.id));
}

test "a row action mutates its table whatever its task reads first" {
    const doc =
        "> kids = |Id Child Stage| 1 Ada Wait 2 Ben Wait 3 Cy Wait\n" ++
        "> offer = fn id -> table.update kids (kids |> filter Id == id) {Stage = \"Offered\"}\n" ++
        "> remove = fn id -> table.delete kids (kids |> filter Id == id)\n" ++
        "> kids |> view.table Child Offer = (button \"Offer\" (offer Id)) Remove = (button \"Remove\" (remove Id)) Reset = (button \"Reset\" (table.update kids kids {Stage = \"Wait\"}))\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    const steps = [_]struct { row: usize, column: usize, kids: []const u8 }{
        .{ .row = 1, .column = 1, .kids = "1 Ada Wait 2 Ben Offered 3 Cy Wait" },
        .{ .row = 2, .column = 2, .kids = "1 Ada Wait 2 Ben Offered" },
        .{ .row = 0, .column = 3, .kids = "1 Ada Wait 2 Ben Wait" },
    };
    for (steps) |step| {
        var artifact = try ws.update(&src);
        defer artifact.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
        try std.testing.expectEqual(@as(usize, 0), artifact.emit.?.diagnostics.items.len);
        try ws.runToIdle();

        const cell = artifact.cells.items[3];
        const table = table_view.RuntimeTableView.init(&ws.types, cell.ty, ws.cellValue(cell.id).?).?;
        const row_key = table.rowKey(step.row).?;
        const column_key = table.columnKey(&ws.types, step.column).?;
        try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runAction(.{ .table_action = .{ .id = cell.id, .ty = cell.ty, .row_key = row_key, .column_key = column_key } }, .{}));
        try std.testing.expect(ws.taskFailure(cell.id) == null);

        const rendered = try src.render(std.testing.allocator);
        defer std.testing.allocator.free(rendered);
        const first_line = rendered[0..std.mem.findScalar(u8, rendered, '\n').?];
        try std.testing.expectEqualStrings(step.kids, first_line["> kids = |Id Child Stage| ".len..]);
    }
}

test "a pending host call parks the task run and resumes on refresh" {
    const doc = "> act = task (print (io.host \"slow\" \"q\"))\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    var fake: TestHost = .{};
    _ = ws.setHost(.{ .context = &fake, .call = TestHost.callback });

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const cell = artifact.cells.items[0];
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.pending_host, try ws.runTask(cell.id));
    try ws.refreshExternalReads();
    try std.testing.expectEqualStrings("", ws.taskOutput(cell.id));

    fake.slow_ready = true;
    try ws.refreshExternalReads();
    try std.testing.expectEqualStrings("slow:q\n", ws.taskOutput(cell.id));
}

test "cancelInput discards a parked run" {
    const doc = "> ask = print (concat \"got \" (io.read-line or-else \"\"))\n";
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
    try std.testing.expect(ws.cancelInput(cell.id));
    try std.testing.expect(!ws.awaitingInput(cell.id));
    try std.testing.expect(!try ws.submitInput(cell.id, "late"));
    try std.testing.expectEqualStrings("", ws.taskOutput(cell.id));
}

test "interactive main reads stdin and prints in order" {
    const doc =
        \\> main = fn ->
        \\    a = io.read-line or-else ""
        \\    b = io.read-line or-else ""
        \\    [(print (concat "hi " a)) (print b)]
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    var sink: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sink.deinit();
    ws.env().print_sink = &sink.writer;
    var stdin: std.Io.Reader = .fixed("Sam\nbye\n");
    ws.env().stdin_source = &stdin;

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    for (artifact.cells.items) |cell| {
        if (cell.name != 0 and std.mem.eql(u8, ws.symbols.name(cell.name), "main"))
            _ = try ws.runMain(cell.id);
    }
    try std.testing.expectEqualStrings("hi Sam\nbye\n", sink.written());
}

// A handler that works after it resumes needs its continuation captured, which the scheduler
// does, not the VM. A task runs its fiber tree the way a reactive cell does.
test "a task runs a handler that keeps working after it resumes" {
    const doc =
        \\> compute = fn n ->
        \\    handle !ask p -> 100 + resume (p + n)
        \\    !ask 1 + !ask 10
        \\> main = fn ->
        \\    n = parse.int (io.read-line or-else "0")
        \\    print (compute n)
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    var sink: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sink.deinit();
    ws.env().print_sink = &sink.writer;
    var stdin: std.Io.Reader = .fixed("5\n");
    ws.env().stdin_source = &stdin;

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    for (artifact.cells.items) |cell| {
        if (cell.name != 0 and std.mem.eql(u8, ws.symbols.name(cell.name), "main"))
            try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runMain(cell.id));
    }
    try std.testing.expectEqualStrings("221\n", sink.written());
}

test "a task parked inside a handler resumes in that handler" {
    const doc =
        \\> compute = fn n ->
        \\    handle !ask p -> 100 + resume (parse.int (io.read-line or-else "0") + p + n)
        \\    !ask 1 + !ask 10
        \\> main = fn -> print (compute 0)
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

    // With no stdin source each read parks the run; the line submitted lands in the handler.
    for (artifact.cells.items) |cell| {
        if (cell.name == 0 or !std.mem.eql(u8, ws.symbols.name(cell.name), "main")) continue;
        try std.testing.expectEqual(scheduler_mod.RunTaskResult.awaiting_input, try ws.runMain(cell.id));
        try std.testing.expect(try ws.submitInput(cell.id, "5"));
        try std.testing.expect(ws.awaitingInput(cell.id));
        try std.testing.expect(try ws.submitInput(cell.id, "7"));
        try std.testing.expect(!ws.awaitingInput(cell.id));
        try std.testing.expectEqualStrings("223\n", ws.taskOutput(cell.id));
    }
}

test "io.read-line returns null at stdin EOF" {
    const doc = "> main = fn -> print io.read-line\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    var sink: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sink.deinit();
    ws.env().print_sink = &sink.writer;
    var stdin: std.Io.Reader = .fixed("");
    ws.env().stdin_source = &stdin;

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    for (artifact.cells.items) |cell| {
        if (cell.name != 0 and std.mem.eql(u8, ws.symbols.name(cell.name), "main"))
            _ = try ws.runMain(cell.id);
    }
    try std.testing.expectEqualStrings("null\n", sink.written());
}

test "io.read-line keeps an empty line distinct from EOF" {
    const doc = "> main = fn -> print io.read-line\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    var sink: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sink.deinit();
    ws.env().print_sink = &sink.writer;
    var stdin: std.Io.Reader = .fixed("\n");
    ws.env().stdin_source = &stdin;

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    for (artifact.cells.items) |cell| {
        if (cell.name != 0 and std.mem.eql(u8, ws.symbols.name(cell.name), "main"))
            _ = try ws.runMain(cell.id);
    }
    // An empty line is a present empty string, printed as its (empty) text; EOF prints null.
    try std.testing.expectEqualStrings("\n", sink.written());
}

test "runTask, runTaskAt, and runMain reject even scalar cells safely" {
    const doc = "> n = 42\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const cell = artifact.cells.items[0];
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.not_task, try ws.runTask(cell.id));
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.not_task, try ws.runAction(.{ .cell_at = .{ .id = cell.id, .index = 0 } }, .{}));
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.not_task, try ws.runMain(cell.id));
}

test "task returning an even scalar completes cleanly and releases task fibers across runs" {
    const doc = "> act = task 42\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const cell = artifact.cells.items[0];
    for (0..5) |_| {
        try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runTask(cell.id));
        try std.testing.expect(ws.taskFailure(cell.id) == null);
    }
    const runtime_cell = ws.runtime.scheduler.cells.get(@bitCast(cell.id)).?;
    try std.testing.expectEqual(@as(usize, 0), runtime_cell.eval.fibers.items.len);
    try std.testing.expect(!ws.runtime.scheduler.hasParkedRun());
}

test "scalar assert failure inside a task records assert_failed without dereferencing scalars" {
    const doc =
        \\> main = fn ->
        \\    2 => 4
        \\    print "after"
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

    for (artifact.cells.items) |cell| {
        if (cell.name != 0 and std.mem.eql(u8, ws.symbols.name(cell.name), "main")) {
            try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try ws.runMain(cell.id));
            const failure = ws.taskFailure(cell.id).?;
            try std.testing.expectEqual(.assert_failed, failure.tag);
            try std.testing.expectEqual(@as(u64, 4), failure.payload[0].bits);
            try std.testing.expectEqual(@as(u64, 2), failure.payload[1].bits);
        }
    }
}

test "string param override replaces durable cleanly while reactive readers re-run" {
    const doc =
        \\> label = state "first"
        \\> out = concat label "!"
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

    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(artifact.module, "label", "second"));
    // Run one small slice so the reader fiber is live when the override changes again.
    _ = try ws.runtime.scheduler.run(1);
    try std.testing.expectEqual(scheduler_mod.ParamSubmitResult.accepted, try ws.setParamOverrideText(artifact.module, "label", "third"));
    try ws.runToIdle();

    const out_cell = artifact.cells.items[1];
    const str = obj_mod.ptrFromInt(*obj_mod.StringObject, ws.cellValue(out_cell.id).?);
    try std.testing.expectEqualStrings("third!", str.asSlice());
}

test "async host table mutation parks, resumes with 0, and refreshes host readers" {
    const AsyncMutationHost = struct {
        ready: bool = false,
        reads: usize = 0,
        mutations: usize = 0,

        fn callback(context: ?*anyopaque, _: std.mem.Allocator, mode: scheduler_mod.HostCallMode, op: []const u8, payload: []const u8) anyerror!scheduler_mod.HostResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (std.mem.eql(u8, op, "items") and mode == .read and payload.len == 0) {
                self.reads += 1;
                return .{ .ready = if (self.ready) "key,Name\nk1,Ada\nk2,Ben\n" else "key,Name\nk1,Ada\n" };
            }
            if (std.mem.eql(u8, op, "items") and payload.len > 0) {
                self.mutations += 1;
                if (!self.ready) return .pending;
                return .{ .ready = "ok" };
            }
            return .{ .failed = "unexpected op" };
        }
    };

    const doc =
        \\> items = io.items
        \\> add = task (table.insert io.items (|Name| "Ben"))
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    try ws.registerHostCollection(.{
        .module = "io",
        .member = "items",
        .op = "items",
        .columns = &.{.{ .name = "Name", .ty = .string }},
        .insert = &.{"Name"},
    });
    var fake: AsyncMutationHost = .{};
    _ = ws.setHost(.{ .context = &fake, .call = AsyncMutationHost.callback });

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();
    try std.testing.expectEqual(@as(usize, 1), fake.reads);

    const add_cell = artifact.cells.items[1];
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.pending_host, try ws.runTask(add_cell.id));
    try std.testing.expectEqual(@as(usize, 1), ws.runtime.scheduler.externalReadCount());

    fake.ready = true;
    try ws.refreshExternalReads();
    try ws.runToIdle();
    try std.testing.expectEqual(@as(usize, 0), ws.runtime.scheduler.externalReadCount());
    try std.testing.expect(ws.taskFailure(add_cell.id) == null);
    // Initial reactive read (1), task target read (2), and post-mutation reactive refresh (3).
    try std.testing.expectEqual(@as(usize, 3), fake.reads);
    const items_cell = artifact.cells.items[0];
    const items_table = obj_mod.ptrFromInt(*obj_mod.Table, ws.cellValue(items_cell.id).?);
    try std.testing.expectEqual(@as(usize, 2), items_table.row_count);
}
