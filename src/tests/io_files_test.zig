//! Tests for CSV/JSON reads, URL/mounted reads, files provider, env, and args.

const std = @import("std");
const value_format = @import("../runtime/value_format.zig");
const render = @import("../render/render.zig");
const output_mod = @import("../render/output.zig");
const workspace_mod = @import("../workspace/workspace.zig");
const parse = @import("../compiler/parse.zig");
const format = @import("../compiler/format.zig");
const diagnostic = @import("../compiler/diagnostic.zig");
const syntax = @import("../ir/syntax.zig");
const obj_mod = @import("../runtime/object.zig");
const scheduler_mod = @import("../runtime/scheduler.zig");
const helpers = @import("helpers.zig");

const expectFormat = helpers.expectFormat;

test "read-table parses CSV and reacts to repo edits" {
    const doc = "> :|Name = string Age = int| read-table \"d.csv\"\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const data = try ws.repo.createFile("d.csv", 0o100644);
    try data.insert(0, "Name,Age\nAlice,30\n");
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();

    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var before: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer before.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &before.writer);
    try std.testing.expect(std.mem.find(u8, before.written(), "Alice  30") != null);

    const len = try data.len();
    try data.delete(0, len);
    try data.insert(0, "Name,Age\nAlice,99\n");
    try ws.refreshReads();
    try ws.runToIdle();

    var after: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer after.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &after.writer);
    try std.testing.expect(std.mem.find(u8, after.written(), "Alice  99") != null);
}

test "read-table url suspends and resumes without importing into repo" {
    const UrlFixture = struct {
        ready: bool = false,
        calls: usize = 0,

        fn readUrl(context: ?*anyopaque, _: std.mem.Allocator, uri: []const u8) anyerror!workspace_mod.ReadUrlResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            try std.testing.expectEqualStrings("kiki/city.csv", uri);
            if (!self.ready) return .pending;
            return .{ .ready = "City,Number\nTokyo,1000\n" };
        }
    };

    const doc = "> read-table \"kiki/city.csv\"\n";
    var fixture: UrlFixture = .{};
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    _ = ws.setHost(.{ .context = &fixture, .read_url = UrlFixture.readUrl, .mounted_roots = &.{"kiki"} });

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();

    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(workspace_mod.Workspace.RunResult.idle, try ws.run(100_000));
    try std.testing.expectEqual(@as(usize, 1), ws.runtime.scheduler.externalReadCount());
    try std.testing.expect(fixture.calls > 0);

    fixture.ready = true;
    try ws.refreshExternalReads();
    try ws.runToIdle();
    try std.testing.expectEqual(@as(usize, 0), ws.runtime.scheduler.externalReadCount());

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "Tokyo   1000") != null);

    const files = try ws.repo.listFiles(std.testing.allocator);
    defer std.testing.allocator.free(files);
    for (files) |file| {
        try std.testing.expect(!std.mem.eql(u8, file.path, "kiki/city.csv"));
    }
}

test "read-table loads bundled content roots through the URL reader" {
    const UrlFixture = struct {
        calls: usize = 0,

        fn readUrl(context: ?*anyopaque, _: std.mem.Allocator, uri: []const u8) anyerror!workspace_mod.ReadUrlResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            try std.testing.expectEqualStrings("test/data/people.csv", uri);
            return .{ .ready = "Name,Age\nAlice,30\n" };
        }
    };

    const doc = "> read-table \"test/data/people.csv\"\n";
    var fixture: UrlFixture = .{};
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    _ = ws.setHost(.{ .context = &fixture, .read_url = UrlFixture.readUrl, .mounted_roots = &.{"test"} });

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();

    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();
    try std.testing.expect(fixture.calls > 0);

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "Alice  30") != null);
}

test "a repo write to a bundled path shadows the URL reader and wakes it" {
    const UrlFixture = struct {
        fn readUrl(_: ?*anyopaque, _: std.mem.Allocator, uri: []const u8) anyerror!workspace_mod.ReadUrlResult {
            try std.testing.expectEqualStrings("demo/last-click.txt", uri);
            return .{ .ready = "nothing clicked yet" };
        }
    };

    const doc = "> io.decode (io.read-file \"demo/last-click.txt\")\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    _ = ws.setHost(.{ .context = null, .read_url = UrlFixture.readUrl, .mounted_roots = &.{"demo"} });

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();

    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var before: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer before.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &before.writer);
    try std.testing.expect(std.mem.find(u8, before.written(), "nothing clicked yet") != null);

    // A workspace write to the same path (what a table button's task performs) creates the
    // repo shadow; the pending-path dependency re-fires the reader, and the repo-first
    // resolution serves the shadow instead of the bundled content.
    const shadow = try ws.repo.createFile("demo/last-click.txt", 0o100644);
    try shadow.insert(0, "Queries");
    try ws.refreshReads();
    try ws.runToIdle();

    var after: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer after.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &after.writer);
    try std.testing.expect(std.mem.find(u8, after.written(), "Queries") != null);
}

test "a failing read of a missing file wakes when the path is created" {
    const doc = "> io.decode (io.read-file \"scratch.txt\")\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();

    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var runtime: diagnostic.List = .empty;
    defer runtime.deinit(std.testing.allocator);
    try ws.collectRuntimeDiagnostics(&artifact, &runtime);
    try std.testing.expectEqual(@as(usize, 1), runtime.items.len);
    try std.testing.expectEqual(diagnostic.Code.read_not_found, runtime.items[0].code);

    // Creating the path satisfies the failed read: the missing-file dependency re-fires the
    // reader instead of leaving it failed until an unrelated recompute.
    const file = try ws.repo.createFile("scratch.txt", 0o100644);
    try file.insert(0, "hello");
    try ws.refreshReads();
    try ws.runToIdle();

    var after: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer after.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &after.writer);
    try std.testing.expect(std.mem.find(u8, after.written(), "hello") != null);
}

test "read-table url failure reports not found" {
    const UrlFixture = struct {
        fn readUrl(_: ?*anyopaque, _: std.mem.Allocator, uri: []const u8) anyerror!workspace_mod.ReadUrlResult {
            try std.testing.expectEqualStrings("kiki/missing.csv", uri);
            return .{ .failed = .not_found };
        }
    };

    const doc = "> read-table \"kiki/missing.csv\"\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    _ = ws.setHost(.{ .context = null, .read_url = UrlFixture.readUrl, .mounted_roots = &.{"kiki"} });

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();

    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var runtime: diagnostic.List = .empty;
    defer runtime.deinit(std.testing.allocator);
    try ws.collectRuntimeDiagnostics(&artifact, &runtime);
    try std.testing.expectEqual(@as(usize, 1), runtime.items.len);
    try std.testing.expectEqual(diagnostic.Code.read_not_found, runtime.items[0].code);
}

test "a typed read filters on its decimal column" {
    const doc =
        \\> people = :|Name = string Age = decimal| read-table "d.csv"
        \\> people |> filter Age > 18
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const data = try ws.repo.createFile("d.csv", 0o100644);
    try data.insert(0, "Name,Age\nAlice,30.5\nBob,17\n");
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();

    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "Name") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "Age") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "Alice 30.5") != null);
}

test "list-files renders direct children with dirs before files" {
    const doc = "> files.list \"\"\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const a = try ws.repo.createFile("a.txt", 0o100644);
    try a.insert(0, "aaa");
    _ = try ws.repo.createFile("notes/b.ki", 0o100644);
    _ = try ws.repo.createFile("notes/deep/c.txt", 0o100644);
    const quoted = try ws.repo.createFile("x,y.txt", 0o100644);
    try quoted.insert(0, "z");
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();

    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &out.writer);
    const text = out.written();
    try std.testing.expect(std.mem.find(u8, text, "name") != null);
    try std.testing.expect(std.mem.find(u8, text, "kind") != null);
    try std.testing.expect(std.mem.find(u8, text, "size") != null);
    try std.testing.expect(std.mem.find(u8, text, "origin") != null);
    try std.testing.expect(std.mem.find(u8, text, "created") != null);
    try std.testing.expect(std.mem.find(u8, text, "modified") != null);
    try std.testing.expect(std.mem.find(u8, text, "notes") != null);
    try std.testing.expect(std.mem.find(u8, text, "dir") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"a.txt\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "file") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"x,y.txt\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"main.ki\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "b.ki") == null);
    const dir_at = std.mem.find(u8, text, "notes").?;
    const file_at = std.mem.find(u8, text, "\"a.txt\"").?;
    try std.testing.expect(dir_at < file_at);
}

test "list-files of a subdirectory collapses deeper paths to dir rows" {
    const doc = "> files.list \"notes/\"\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    _ = try ws.repo.createFile("notes/b.ki", 0o100644);
    _ = try ws.repo.createFile("notes/deep/c.txt", 0o100644);
    _ = try ws.repo.createFile("notes/deep/d.txt", 0o100644);
    _ = try ws.repo.createFile("other/e.txt", 0o100644);
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();

    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &out.writer);
    const text = out.written();
    try std.testing.expect(std.mem.find(u8, text, "deep") != null);
    try std.testing.expect(std.mem.find(u8, text, "dir") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"b.ki\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "file") != null);
    try std.testing.expect(std.mem.find(u8, text, "c.txt") == null);
    try std.testing.expect(std.mem.find(u8, text, "other") == null);
}

test "list-files reacts to file creation via refreshReads" {
    const doc = "> files.list \"\"\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();

    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var before: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer before.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &before.writer);
    try std.testing.expect(std.mem.find(u8, before.written(), "new.txt") == null);

    const created = try ws.repo.createFile("new.txt", 0o100644);
    try created.insert(0, "hi");
    try ws.refreshReads();
    try ws.runToIdle();

    var after: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer after.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &after.writer);
    try std.testing.expect(std.mem.find(u8, after.written(), "\"new.txt\" \"new.txt\" file workspace") != null);
}

test "list-files targets the io repo when one is set" {
    const doc = "> files.list \"\"\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    var data_ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer data_ws.deinit();

    const real = try data_ws.repo.createFile("real.txt", 0o100644);
    try real.insert(0, "abc");
    ws.setIoRepo(data_ws.repo);
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();

    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var before: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer before.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &before.writer);
    try std.testing.expect(std.mem.find(u8, before.written(), "\"real.txt\" \"real.txt\" file workspace") != null);
    try std.testing.expect(std.mem.find(u8, before.written(), "main.ki") == null);

    _ = try data_ws.repo.createFile("more.txt", 0o100644);
    try ws.refreshReads();
    try ws.runToIdle();

    var after: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer after.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &after.writer);
    try std.testing.expect(std.mem.find(u8, after.written(), "more.txt") != null);
}

test "list-files includes mounted system paths and recorded timestamps" {
    const doc = "> files.list \"\"\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const file = try ws.repo.createFile("notes.txt", 0o100644);
    try file.insert(0, "hello");
    _ = try ws.repo.createFile("std/custom.ki", 0o100644);
    try ws.owned_repo.?.setFileTimes(file.id, 1_718_985_600_000, 1_718_985_661_000);
    const system_paths = [_][]const u8{ "doc/index.ki", "std/index.ki", "changelog.ki" };
    ws.runtime.scheduler.files.catalog_paths = &system_paths;

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &out.writer);
    const text = out.written();
    try std.testing.expect(std.mem.find(u8, text, "notes.txt") != null);
    try std.testing.expect(std.mem.find(u8, text, "workspace") != null);
    try std.testing.expect(std.mem.find(u8, text, "2024-06-21T16:01:01") != null);
    try std.testing.expect(std.mem.find(u8, text, "dir  system") != null);
    try std.testing.expect(std.mem.find(u8, text, "mixed") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"changelog.ki\" \"changelog.ki\" file system") != null);
}

test "list-files aggregates workspace folder size and timestamps from descendants" {
    const doc = "> files.list \"\" |> filter name == \"notes\" |> select size created modified\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const a = try ws.repo.createFile("notes/a.txt", 0o100644);
    try a.insert(0, "hello"); // 5 bytes
    try ws.owned_repo.?.setFileTimes(a.id, 1_718_985_600_000, 1_718_985_600_000);

    const b = try ws.repo.createFile("notes/deep/b.txt", 0o100644);
    try b.insert(0, "world!!"); // 7 bytes
    try ws.owned_repo.?.setFileTimes(b.id, 1_718_985_661_000, 1_718_985_661_000);

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &out.writer);
    const text = out.written();
    try std.testing.expect(std.mem.find(u8, text, "12") != null);
    try std.testing.expect(std.mem.find(u8, text, "2024-06-21T16:00:00") != null);
    try std.testing.expect(std.mem.find(u8, text, "2024-06-21T16:01:01") != null);
}

test "files insert into a system folder rejects" {
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const system_paths = [_][]const u8{ "doc/index.ki", "std/index.ki", "changelog.ki" };
    ws.runtime.scheduler.files.catalog_paths = &system_paths;

    // Any folder under a catalog root is host-owned; the root and user folders are not, and a
    // root-level catalog file defines no folder root.
    try std.testing.expect(ws.runtime.scheduler.files.isSystemFolder("std"));
    try std.testing.expect(ws.runtime.scheduler.files.isSystemFolder("std/sub"));
    try std.testing.expect(!ws.runtime.scheduler.files.isSystemFolder(""));
    try std.testing.expect(!ws.runtime.scheduler.files.isSystemFolder("notes"));
    try std.testing.expect(!ws.runtime.scheduler.files.isSystemFolder("changelog.ki"));

    var reason: []const u8 = "";
    const target = try ws.runtime.scheduler.files.internPath("std");
    const rejected = try ws.authoring().planFilesInsertNames(obj_mod.TableSource.files(target), &.{"custom.ki"}, &reason);
    try std.testing.expect(rejected == null);
    try std.testing.expect(std.mem.find(u8, reason, "system folders") != null);

    const root_target = try ws.runtime.scheduler.files.internPath("");
    var root_plan = (try ws.authoring().planFilesInsertNames(obj_mod.TableSource.files(root_target), &.{"custom.ki"}, &reason)) orelse
        return error.TestExpectedPlan;
    defer root_plan.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), root_plan.creates.len);
}

test "select concat grows past the inline string width" {
    const doc =
        \\> t = |Name| alpha beta
        \\> long = t |> select n = (concat "a-quite-long-prefix/" Name)
        \\> long.n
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

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "a-quite-long-prefix/alpha") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "a-quite-long-prefix/beta") != null);
}

test "folder-view entries survive names past the inline string width" {
    const doc =
        \\> catalog = files.list ""
        \\> suffix = fn k -> if k == "dir" -> "/" else -> ""
        \\> entries = catalog |> select n = (concat name (suffix kind))
        \\> entries.n
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    _ = try ws.repo.createFile("My Report (final).pdf", 0o100644);
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();

    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var runtime: diagnostic.List = .empty;
    defer runtime.deinit(std.testing.allocator);
    try ws.collectRuntimeDiagnostics(&artifact, &runtime);
    try std.testing.expectEqual(@as(usize, 0), runtime.items.len);

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "My Report (final).pdf") != null);
}

test "write-file builds a task that runs on demand and updates reactive reads" {
    const doc =
        \\> write-file "out.txt" (io.encode "new")
        \\> io.read-file "out.txt"
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const out = try ws.repo.createFile("out.txt", 0o100644);
    try out.insert(0, "old");
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();

    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var before: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer before.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &before.writer);
    try std.testing.expect(std.mem.find(u8, before.written(), "b\"old\"") != null);

    for (artifact.cells.items) |cell| {
        if (ws.types.isTask(cell.ty)) _ = try ws.runTask(cell.id);
    }
    try ws.runToIdle();

    var after: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer after.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &after.writer);
    try std.testing.expect(std.mem.find(u8, after.written(), "b\"new\"") != null);
}

test "task arguments are lazy: an io.read-file argument reads at run time" {
    const doc =
        \\> write-file "copy.txt" (io.read-file "src.txt")
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const source = try ws.repo.createFile("src.txt", 0o100644);
    try source.insert(0, "first");
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();

    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    // The source changes after the task is built; running it must read the current content.
    try source.delete(0, 5);
    try source.insert(0, "second");

    for (artifact.cells.items) |cell| {
        if (ws.types.isTask(cell.ty)) _ = try ws.runTask(cell.id);
    }

    const infos = try ws.repo.listFiles(std.testing.allocator);
    defer std.testing.allocator.free(infos);
    for (infos) |info| {
        if (!std.mem.eql(u8, info.path, "copy.txt")) continue;
        const copy = try ws.repo.openFileConst(info.id);
        const content = try copy.render(std.testing.allocator);
        defer std.testing.allocator.free(content);
        try std.testing.expectEqualStrings("second", content);
        return;
    }
    return error.TestUnexpectedResult;
}

test "running a button cell runs its task" {
    const doc = "> button \"Go\" (print \"clicked\")\n";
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

    var ran = false;
    for (artifact.cells.items) |cell| {
        if (cell.ty != .view) continue;
        try std.testing.expect((try ws.runTask(cell.id)) == .done);
        ran = true;
    }
    try std.testing.expect(ran);
    try std.testing.expectEqualStrings("clicked\n", sink.written());
}

test "a button is a view whose mark payload is its task" {
    const doc =
        \\> button "Create" (1 + 1)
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

    var saw_button = false;
    for (artifact.cells.items) |cell| {
        if (cell.ty != .view) continue;
        const view = ws.cellView(cell.id) orelse continue;
        const bits = view.value orelse continue;
        const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, bits);
        try std.testing.expect(header.type_tag == .view);
        const v = obj_mod.ptrFromInt(*obj_mod.ViewObject, bits);
        try std.testing.expectEqual(obj_mod.Mark.button, @as(obj_mod.Mark, @fromBackingInt(v.mark)));
        try std.testing.expect(v.param != 0);
        var buf: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try value_format.formatValue(&ws.types, .view, bits, .utc, &writer);
        try std.testing.expectEqualStrings("[button Create]", writer.buffered());
        saw_button = true;
    }
    try std.testing.expect(saw_button);
}

test "action policy wrappers preserve confirmation and revoke disabled authority" {
    const doc =
        \\> button "Run" (print "ran") |> enabled false "Complete the form first."
        \\> button "Deploy" (print "deployed") |> confirm "Deploy now?"
        \\> button "Continue" (print "continued") |> enabled true "Unavailable."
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

    var saw_disabled = false;
    var saw_confirm = false;
    var saw_active = false;
    for (artifact.cells.items) |cell| {
        if (cell.ty != .view) continue;
        const cell_view = ws.cellView(cell.id) orelse continue;
        const value = cell_view.value orelse continue;
        var flow = try output_mod.buildFlowValue(
            std.testing.allocator,
            &ws,
            doc,
            &src,
            &artifact,
            cell.id,
            cell_view.version,
            value,
        );
        defer flow.deinit(std.testing.allocator);
        if (flow.flow.nodes.len != 1) continue;
        switch (flow.flow.nodes[0].content) {
            .element => |element| switch (element.kind) {
                .disabled => {
                    try std.testing.expectEqualStrings("Complete the form first.", element.parameter);
                    try std.testing.expectEqual(@as(usize, 1), element.children.len);
                    try std.testing.expect(element.children[0].content == .leaf);
                    try std.testing.expect(element.children[0].content.leaf.action == .none);
                    saw_disabled = true;
                },
                .confirm => {
                    try std.testing.expectEqualStrings("Deploy now?", element.parameter);
                    try std.testing.expectEqual(@as(usize, 1), element.children.len);
                    try std.testing.expect(element.children[0].content == .leaf);
                    try std.testing.expect(element.children[0].content.leaf.action == .runtime);
                    saw_confirm = true;
                },
                else => {},
            },
            .leaf => |leaf| if (std.mem.eql(u8, leaf.label, "Continue")) {
                try std.testing.expect(leaf.action == .runtime);
                saw_active = true;
            },
            else => {},
        }
    }
    try std.testing.expect(saw_disabled);
    try std.testing.expect(saw_confirm);
    try std.testing.expect(saw_active);
}

const TestEnv = struct {
    fn callback(_: ?*anyopaque, _: std.mem.Allocator, name: []const u8) anyerror!workspace_mod.EnvResult {
        if (std.mem.eql(u8, name, "KIKI_TOKEN")) return .{ .borrowed = "secret-token" };
        return .missing;
    }
};

test "io.args reads host program arguments" {
    const doc = "> got = io.args\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    ws.env().process_args = &.{ "input.csv", "out.csv" };

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const bits = ws.cellValue(artifact.cells.items[0].id).?;
    const vec = obj_mod.ptrFromInt(*obj_mod.Vector, bits);
    try std.testing.expectEqual(@as(u32, 2), vec.len);
    const values = vec.dataPtr(obj_mod.StringView);
    try std.testing.expectEqualStrings("input.csv", values[0].asSlice(vec.stringBase()));
    try std.testing.expectEqualStrings("out.csv", values[1].asSlice(vec.stringBase()));
}

test "env reads host values and returns null when missing" {
    const doc =
        \\> token = io.env "KIKI_TOKEN" or-else "missing"
        \\> absent = io.env "KIKI_ABSENT" or-else "missing"
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    ws.env().setEnvCallback(TestEnv.callback, null);

    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const token_bits = ws.cellValue(artifact.cells.items[0].id).?;
    try std.testing.expectEqualStrings("secret-token", obj_mod.ptrFromInt(*obj_mod.StringObject, token_bits).asSlice());
    const absent_bits = ws.cellValue(artifact.cells.items[1].id).?;
    try std.testing.expectEqualStrings("missing", obj_mod.ptrFromInt(*obj_mod.StringObject, absent_bits).asSlice());
}

test "write-table serializes a table to CSV in the repo" {
    const doc =
        \\> src = :|Name = string Age = int| read-table "people.csv"
        \\> io.write-table "out.csv" src
        \\
    ;
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const people = try ws.repo.createFile("people.csv", 0o100644);
    try people.insert(0, "Name,Age\nAlice,30\nBob,25\n");
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();

    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    for (artifact.cells.items) |cell| {
        if (ws.types.isTask(cell.ty)) _ = try ws.runTask(cell.id);
    }

    const infos = try ws.repo.listFiles(std.testing.allocator);
    defer std.testing.allocator.free(infos);
    var out_id: ?@TypeOf(infos[0].id) = null;
    for (infos) |info| {
        if (std.mem.eql(u8, info.path, "out.csv")) out_id = info.id;
    }
    const out = try ws.repo.openFileConst(out_id.?);
    const content = try out.render(std.testing.allocator);
    defer std.testing.allocator.free(content);
    try std.testing.expectEqualStrings("Name,Age\nAlice,30\nBob,25\n", content);
}

test "a list of tasks runs each task in order" {
    const doc = "> main = [(print \"a\") (print \"b\") (print \"c\")]\n";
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
    try std.testing.expectEqualStrings("a\nb\nc\n", sink.written());
}

test "static table column presentations resolve from the checked tree without evaluation" {
    const source =
        "> budget = |Item (Cost |> format.money \"USD\") (Done |> format.check) (Tag |> plain)| Lunch 12.50 true urgent\n" ++
        "> bare = |Name Age| Alice 30\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const file = try ws.repo.createFile("fmt.ki", 0o100644);
    try file.insert(0, source);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    const tree = &artifact.parse.tree;
    var decorated: ?syntax.NodeId = null;
    var plain: ?syntax.NodeId = null;
    for (0..tree.nodes.items.len) |index| {
        const id: syntax.NodeId = @intCast(index);
        if (tree.node(id).tag != .table) continue;
        if (decorated == null) decorated = id else plain = id;
    }
    const decorated_atom = tree.nodeAtom(decorated.?);
    const plain_atom = tree.nodeAtom(plain.?);

    const cost = output_mod.staticPresentationForTableColumn(&ws, &artifact, decorated_atom, 1).?;
    try std.testing.expectEqual(.money, cost.spec.format);
    try std.testing.expectEqualStrings("USD", &cost.money.?.currency);

    const done = output_mod.staticPresentationForTableColumn(&ws, &artifact, decorated_atom, 2).?;
    try std.testing.expectEqual(.check, done.spec.format);

    const tag = output_mod.staticPresentationForTableColumn(&ws, &artifact, decorated_atom, 3).?;
    try std.testing.expectEqual(.none, tag.spec.control);

    // The undecorated Item column and every column of an undecorated literal have no static
    // presentation; an out-of-range index is null rather than an error.
    try std.testing.expectEqual(null, output_mod.staticPresentationForTableColumn(&ws, &artifact, decorated_atom, 0));
    try std.testing.expectEqual(null, output_mod.staticPresentationForTableColumn(&ws, &artifact, decorated_atom, 9));
    try std.testing.expectEqual(null, output_mod.staticPresentationForTableColumn(&ws, &artifact, plain_atom, 0));
}

test "the scheduler and checker agree on every built-in effect" {
    const builtin_effects = @import("../compiler/builtin_effects.zig");
    for (builtin_effects.entries) |entry| {
        try std.testing.expect(scheduler_mod.Scheduler.Builtin.of(entry.tag.value()) != null);
    }
    for (std.enums.values(scheduler_mod.Scheduler.Builtin)) |effect| {
        try std.testing.expect(builtin_effects.find(effect.symbol().value()) != null);
    }
}

test "user code cannot perform internal assert-failed effect" {
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const file = try ws.repo.createFile("a.ki", 0o100644);
    try file.insert(0, "> :string (!assert-failed 42)\n");
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    const checked = artifact.check orelse return error.TestUnexpectedResult;
    try std.testing.expect(checked.diagnostics.items.len > 0);
    try std.testing.expectEqual(diagnostic.Code.internal_effect, checked.diagnostics.items[0].code);
}

test "multiline context set records parse and format cleanly" {
    const context_mod = @import("../compiler/context.zig");
    const raw =
        \\> set meta = {
        \\    title="Weekly Notes"
        \\    date=2026-03-01
        \\  }
        \\> set {
        \\    view='app
        \\    today=2026-03-01
        \\  }
        \\Hello.
    ;
    try expectFormat(raw,
        \\> set meta = {
        \\    title = "Weekly Notes"
        \\    date = 2026-03-01
        \\  }
        \\> set {
        \\    view = 'app
        \\    today = 2026-03-01
        \\  }
        \\Hello.
    );

    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const file = try ws.repo.createFile("meta.ki", 0o100644);
    try file.insert(0, raw);
    const src = file.asConst();
    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.parse.diagnostics.items.len);
    const authored = try context_mod.authored(std.testing.allocator, &artifact.parse.tree, &src, null);
    try std.testing.expectEqual(context_mod.View.app, authored.view);
    try std.testing.expect(authored.meta.title != null);
    try std.testing.expect(authored.meta.date != null);
    try std.testing.expect(authored.today != null);
}

test "formatter preserves seeded projection fields across single and multiline queries" {
    try expectFormat(
        \\> t |> select Name (Price |> format.money "USD") (Status |> bold)
        \\> t
        \\    |> extend
        \\        (Price |> format.money "USD")
        \\        (Status |> bold)
    ,
        \\> t |> select Name (Price |> format.money "USD") (Status |> bold)
        \\> t
        \\    |> extend
        \\        (Price |> format.money "USD")
        \\        (Status |> bold)
    );
}

test "io.read-file reacts to repo file edits via refreshReads" {
    const doc = "> io.read-file \"d.txt\"\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const data = try ws.repo.createFile("d.txt", 0o100644);
    try data.insert(0, "aaa");
    const main_file = try ws.repo.createFile("main.ki", 0o100644);
    try main_file.insert(0, doc);
    const src = main_file.asConst();

    var artifact = try ws.update(&src);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var before: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer before.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &before.writer);
    try std.testing.expect(std.mem.find(u8, before.written(), "b\"aaa\"") != null);

    try data.delete(0, 3);
    try data.insert(0, "bbbbb");
    try ws.refreshReads();
    try ws.runToIdle();

    var after: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer after.deinit();
    try render.renderDocument(&ws, doc, &src, &artifact, &.{}, "text", &after.writer);
    try std.testing.expect(std.mem.find(u8, after.written(), "b\"bbbbb\"") != null);
}
