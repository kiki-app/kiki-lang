//! Shared test helpers for integration suites under `src/tests/`.

const std = @import("std");
const source_mod = @import("../base/source.zig");
const diagnostic = @import("../compiler/diagnostic.zig");
const format = @import("../compiler/format.zig");
const parse = @import("../compiler/parse.zig");
const workspace_mod = @import("../workspace/workspace.zig");
const render = @import("../render/render.zig");

const Workspace = workspace_mod.Workspace;
const Artifact = workspace_mod.Artifact;

pub fn addTestSource(workspace: *Workspace, text: []const u8) !source_mod.Source {
    const infos = try workspace.repo.listFiles(std.testing.allocator);
    defer std.testing.allocator.free(infos);
    var name_buf: [32]u8 = undefined;
    const name = if (infos.len == 0)
        "test.ki"
    else
        std.fmt.bufPrint(&name_buf, "test-{d}.ki", .{infos.len}) catch unreachable;
    const file = try workspace.repo.createFile(name, 0o100644);
    try file.insert(0, text);
    return file.asConst();
}

pub fn updateAndRun(workspace: *Workspace, source: *const source_mod.Source) !Artifact {
    var artifact = try workspace.update(source);
    errdefer artifact.deinit(workspace.allocator);
    try workspace.runToIdle();
    return artifact;
}

pub fn repoHasPath(workspace: *Workspace, path: []const u8) !bool {
    const infos = try workspace.repo.listFiles(std.testing.allocator);
    defer std.testing.allocator.free(infos);
    for (infos) |info| {
        if (std.mem.eql(u8, info.path, path)) return true;
    }
    return false;
}

pub fn hasDiagnostic(artifact: *const Artifact, code: diagnostic.Code) bool {
    for (artifact.stageDiagnostics()) |list| {
        for (list) |item| {
            if (item.code == code) return true;
        }
    }
    return false;
}

pub fn expectRender(source: []const u8, expected: []const u8) !void {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try render.renderSource(std.testing.allocator, null, source, "text", &output.writer);
    try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, output.written(), "\n"));
}

pub fn expectFormat(source: []const u8, expected: []const u8) !void {
    var diagnostics: diagnostic.List = .empty;
    defer diagnostics.deinit(std.testing.allocator);
    var tree = try parse.parseRaw(std.testing.allocator, source, &diagnostics);
    defer tree.deinit();

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try format.formatDocument(std.testing.allocator, &tree, source, &out.writer);
    try std.testing.expectEqualStrings(expected, out.written());
}
