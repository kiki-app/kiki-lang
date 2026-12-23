//! Workspace file catalog provider for `files.list` / `files.search`.
//! Maps table mutations on file rows to create, rename, and delete plans; directories are
//! synthesized rows and reject mutation.

const std = @import("std");
const table_plan = @import("table_plan.zig");
const source_mod = @import("../base/source.zig");
const obj = @import("../runtime/object.zig");
const FilesTables = @import("../runtime/files_tables.zig");
const scheduler_mod = @import("../runtime/scheduler.zig");

pub const rowType = FilesTables.rowType;
pub const searchRowType = FilesTables.searchRowType;
pub const insertRowType = FilesTables.insertRowType;
pub const registerFacts = FilesTables.registerFacts;

/// Path-shaped so hosts can apply it through their own file-operation boundary (the editor's
/// workspace file ops); the default `apply` resolves paths against the repo directly.
pub const Plan = struct {
    creates: [][]u8 = &.{},
    deletes: [][]u8 = &.{},
    renames: []Rename = &.{},

    pub const Rename = struct { from: []u8, to: []u8 };

    pub fn deinit(self: *Plan, allocator: std.mem.Allocator) void {
        for (self.creates) |path| allocator.free(path);
        allocator.free(self.creates);
        for (self.deletes) |path| allocator.free(path);
        allocator.free(self.deletes);
        for (self.renames) |rename| {
            allocator.free(rename.from);
            allocator.free(rename.to);
        }
        allocator.free(self.renames);
        self.* = undefined;
    }
};

/// Validates one typed files mutation against the current repo and returns the file operations.
/// Returns null and sets `reason` (static string) when the request is invalid (stale row
/// identity, invalid name, collision, or synthesized directory row).
pub fn plan(
    allocator: std.mem.Allocator,
    repo: source_mod.FileStore,
    listings: *const FilesTables,
    mutation: scheduler_mod.TableMutation,
    reason: *[]const u8,
) !?Plan {
    reason.* = "the files plan rejected an unexpected request shape";
    const source_id = mutation.target.source;
    if (source_id.executor != .files) return null;
    const prefix = listings.pathOf(source_id.target) orelse {
        reason.* = "that folder is no longer listed";
        return null;
    };

    if (mutation.kind == .insert and listings.isSystemFolder(prefix)) {
        reason.* = system_folder_reason;
        return null;
    }

    const infos = try repo.listFiles(allocator);
    defer allocator.free(infos);

    return switch (mutation.kind) {
        .insert => planInsert(allocator, prefix, infos, mutation, reason),
        .delete => planDelete(allocator, repo, listings, infos, mutation, reason),
        .update => planUpdate(allocator, repo, listings, infos, mutation, reason),
    };
}

pub fn apply(allocator: std.mem.Allocator, repo: source_mod.FileStore, plan_value: *const Plan) !void {
    for (plan_value.creates) |path| _ = try repo.createFile(path, 0o100644);
    for (plan_value.renames) |rename| {
        const file = (try fileByPath(allocator, repo, rename.from)) orelse return error.StaleFilesPlan;
        _ = try repo.renameFile(file, rename.to);
    }
    for (plan_value.deletes) |path| {
        const file = (try fileByPath(allocator, repo, path)) orelse return error.StaleFilesPlan;
        _ = try repo.deleteFile(file);
    }
}

fn fileByPath(allocator: std.mem.Allocator, repo: source_mod.FileStore, path: []const u8) !?source_mod.FileId {
    const infos = try repo.listFiles(allocator);
    defer allocator.free(infos);
    for (infos) |info| {
        if (std.mem.eql(u8, info.path, path)) return info.id;
    }
    return null;
}

const system_folder_reason = "system folders are read-only; new files go in your own folders";

fn validName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    if (std.mem.findAny(u8, name, "/\n\r") != null) return false;
    return true;
}

/// Insert paths may include subdirectories (`notes/todo`); every path segment must pass `validName`.
fn validInsertPath(path: []const u8) bool {
    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |segment| {
        if (!validName(segment)) return false;
    }
    return true;
}

fn childPath(allocator: std.mem.Allocator, prefix: []const u8, name: []const u8) ![]u8 {
    if (prefix.len == 0) return allocator.dupe(u8, name);
    return allocator.print("{s}/{s}", .{ prefix, name });
}

/// Creation policy for every insert lane: a bare name becomes a Kiki document. The suffix is
/// executor policy rather than an authoring convention, so the authored folder template and the
/// generic draft row produce the same file for the same input.
fn insertPath(allocator: std.mem.Allocator, prefix: []const u8, name: []const u8) ![]u8 {
    const leaf = if (std.mem.findScalarLast(u8, name, '/')) |slash| name[slash + 1 ..] else name;
    if (std.mem.findScalar(u8, leaf, '.') != null) return childPath(allocator, prefix, name);
    const with_suffix = try allocator.print("{s}.ki", .{name});
    defer allocator.free(with_suffix);
    return childPath(allocator, prefix, with_suffix);
}

/// The validation core shared by runtime rows and host drafts: normalized paths, collision
/// checks against the current listing and the batch itself, and the user-facing reason on
/// rejection.
fn appendInsertName(
    allocator: std.mem.Allocator,
    prefix: []const u8,
    infos: []const source_mod.FileInfo,
    creates: *std.ArrayList([]u8),
    name: []const u8,
    reason: *[]const u8,
) !bool {
    const trimmed = std.mem.trim(u8, name, " ");
    if (!validInsertPath(trimmed)) {
        reason.* = "a file needs a name, with a name for each folder before it";
        return false;
    }
    const path = try insertPath(allocator, prefix, trimmed);
    if (pathTaken(infos, creates.items, path)) {
        allocator.free(path);
        reason.* = "that file already exists";
        return false;
    }
    errdefer allocator.free(path);
    try creates.append(allocator, path);
    return true;
}

fn pathTaken(infos: []const source_mod.FileInfo, paths: []const []u8, candidate: []const u8) bool {
    for (infos) |info| {
        if (std.mem.eql(u8, info.path, candidate)) return true;
    }
    for (paths) |path| {
        if (std.mem.eql(u8, path, candidate)) return true;
    }
    return false;
}

fn planInsert(
    allocator: std.mem.Allocator,
    prefix: []const u8,
    infos: []const source_mod.FileInfo,
    mutation: scheduler_mod.TableMutation,
    reason: *[]const u8,
) !?Plan {
    const rows = table_plan.RowSequence.init(mutation.rows) orelse return null;
    var creates: std.ArrayList([]u8) = .empty;
    errdefer {
        for (creates.items) |path| allocator.free(path);
        creates.deinit(allocator);
    }
    for (0..rows.len()) |row| {
        const name = rows.stringField(row, "name") orelse return null;
        if (!try appendInsertName(allocator, prefix, infos, &creates, name, reason)) return null;
    }
    return .{ .creates = try creates.toOwnedSlice(allocator) };
}

/// The host draft lane: the generic `+ Add row` footer confirms with field text rather than
/// runtime rows. Same target resolution, normalization, and collision reasons as the task lane.
pub fn planInsertNames(
    allocator: std.mem.Allocator,
    repo: source_mod.FileStore,
    listings: *const FilesTables,
    source: obj.TableSource,
    names: []const []const u8,
    reason: *[]const u8,
) !?Plan {
    reason.* = "the files plan rejected an unexpected request shape";
    if (source.executor != .files) return null;
    const prefix = listings.pathOf(source.target) orelse {
        reason.* = "that folder is no longer listed";
        return null;
    };
    if (listings.isSystemFolder(prefix)) {
        reason.* = system_folder_reason;
        return null;
    }
    const infos = try repo.listFiles(allocator);
    defer allocator.free(infos);
    var creates: std.ArrayList([]u8) = .empty;
    errdefer {
        for (creates.items) |path| allocator.free(path);
        creates.deinit(allocator);
    }
    for (names) |name| {
        if (!try appendInsertName(allocator, prefix, infos, &creates, name, reason)) return null;
    }
    return .{ .creates = try creates.toOwnedSlice(allocator) };
}

/// The host selection lane: a rendered listing's selected rows arrive as row keys rather than
/// a runtime selector table. Same identity resolution and rejection reasons as the task lane.
pub fn planDeleteKeys(
    allocator: std.mem.Allocator,
    repo: source_mod.FileStore,
    listings: *const FilesTables,
    source: obj.TableSource,
    keys: []const u64,
    reason: *[]const u8,
) !?Plan {
    reason.* = "the files plan rejected an unexpected request shape";
    if (source.executor != .files or !source.isSelector()) return null;
    if (listings.pathOf(source.target) == null) {
        reason.* = "that folder is no longer listed";
        return null;
    }
    const infos = try repo.listFiles(allocator);
    defer allocator.free(infos);
    const paths = (try keyPaths(allocator, repo, listings, infos, keys, .expand, reason)) orelse return null;
    return .{ .deletes = paths };
}

/// Resolves an identity-bearing selector's row keys to current durable workspace paths.
fn selectorPaths(
    allocator: std.mem.Allocator,
    repo: source_mod.FileStore,
    listings: *const FilesTables,
    infos: []const source_mod.FileInfo,
    mutation: scheduler_mod.TableMutation,
    folders: FolderRows,
    reason: *[]const u8,
) !?[][]u8 {
    if (mutation.rows.type_tag != .table) return null;
    const selected: *obj.Table = @ptrCast(@alignCast(mutation.rows));
    if (!selected.source.isSelector() or !selected.source.sameTarget(mutation.target.source)) return null;
    const keys = try allocator.alloc(u64, selected.row_count);
    defer allocator.free(keys);
    for (keys, 0..) |*key, row| {
        key.* = selected.rowKey(row);
    }
    return keyPaths(allocator, repo, listings, infos, keys, folders, reason);
}

/// What a folder row means to an operation: delete takes every file under it, while an
/// operation on one named resource (rename) has nothing to act on.
const FolderRows = enum { expand, stay };

/// Resolves listing row keys to current durable workspace paths. A file row is its own path; a
/// folder row is every workspace file under it, because that is all a folder is. A key naming a
/// mounted system path has no durable resource and rejects.
fn keyPaths(
    allocator: std.mem.Allocator,
    repo: source_mod.FileStore,
    listings: *const FilesTables,
    infos: []const source_mod.FileInfo,
    keys: []const u64,
    folders: FolderRows,
    reason: *[]const u8,
) !?[][]u8 {
    var paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (paths.items) |path| allocator.free(path);
        paths.deinit(allocator);
    }
    for (keys) |key| {
        const path = listings.pathOf(key) orelse {
            reason.* = "that entry is no longer listed";
            return null;
        };
        var matched = false;
        for (infos) |info| {
            const inside = info.path.len > path.len + 1 and info.path[path.len] == '/' and
                std.mem.startsWith(u8, info.path, path);
            if (!inside and !std.mem.eql(u8, info.path, path)) continue;
            if (inside and folders == .stay) {
                reason.* = "a folder is its files; rename or move those";
                return null;
            }
            matched = true;
            const file = try repo.openFileConst(info.id);
            if (try file.contentWithheld()) {
                reason.* = "locked files cannot be changed";
                return null;
            }
            const duplicate = for (paths.items) |seen| {
                if (std.mem.eql(u8, seen, info.path)) break true;
            } else false;
            if (duplicate) continue;
            try paths.append(allocator, try allocator.dupe(u8, info.path));
        }
        if (!matched) {
            reason.* = "only workspace entries can be changed; system entries stay";
            return null;
        }
    }
    return try paths.toOwnedSlice(allocator);
}

fn planDelete(
    allocator: std.mem.Allocator,
    repo: source_mod.FileStore,
    listings: *const FilesTables,
    infos: []const source_mod.FileInfo,
    mutation: scheduler_mod.TableMutation,
    reason: *[]const u8,
) !?Plan {
    const paths = (try selectorPaths(allocator, repo, listings, infos, mutation, .expand, reason)) orelse return null;
    return .{ .deletes = paths };
}

fn planUpdate(
    allocator: std.mem.Allocator,
    repo: source_mod.FileStore,
    listings: *const FilesTables,
    infos: []const source_mod.FileInfo,
    mutation: scheduler_mod.TableMutation,
    reason: *[]const u8,
) !?Plan {
    const patch = mutation.patch orelse return null;
    if (patch.schema.fields_len != 1 or !std.mem.eql(u8, patch.schema.fieldName(0), "name")) {
        reason.* = "only the name column of a listing can change";
        return null;
    }
    const value = patch.valuesPtr()[0];
    if (value.bits == 0) return null;
    const name = obj.ptrFromInt(*obj.StringObject, value.bits).asSlice();
    if (!validName(name)) {
        reason.* = "a file needs a name without '/'";
        return null;
    }

    const paths = (try selectorPaths(allocator, repo, listings, infos, mutation, .stay, reason)) orelse return null;
    defer {
        for (paths) |path| allocator.free(path);
        allocator.free(paths);
    }
    if (paths.len > 1) {
        reason.* = "one new name cannot rename several files";
        return null;
    }

    var renames: std.ArrayList(Plan.Rename) = .empty;
    errdefer {
        for (renames.items) |rename| {
            allocator.free(rename.from);
            allocator.free(rename.to);
        }
        renames.deinit(allocator);
    }
    for (paths) |old_path| {
        const dir_len = if (std.mem.findScalarLast(u8, old_path, '/')) |slash| slash else 0;
        const to = try childPath(allocator, old_path[0..dir_len], name);
        if (std.mem.eql(u8, to, old_path)) {
            allocator.free(to);
            continue;
        }
        if (pathTaken(infos, &.{}, to)) {
            allocator.free(to);
            reason.* = "that file already exists";
            return null;
        }
        errdefer allocator.free(to);
        try renames.append(allocator, .{ .from = try allocator.dupe(u8, old_path), .to = to });
    }
    return .{ .renames = try renames.toOwnedSlice(allocator) };
}
