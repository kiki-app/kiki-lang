//! Workspace path policy shared by the compiler (imports) and runtime (reads, writes, listings).
//! Relative paths (`./x`, `../x`) resolve against the writing file's folder; other workspace paths
//! resolve from the workspace root. Climbing above the workspace root returns `EscapesWorkspace`.

const std = @import("std");

/// Whether `path` is written relative to the writing file's folder.
pub fn isRelative(path: []const u8) bool {
    return std.mem.eql(u8, path, ".") or std.mem.eql(u8, path, "..") or
        std.mem.startsWith(u8, path, "./") or std.mem.startsWith(u8, path, "../");
}

pub const Error = error{ OutOfMemory, EscapesWorkspace };

/// Resolves `path` written in `base` into a canonical workspace path.
/// Relative paths start from `base`'s folder; non-relative paths with `..` segments are folded
/// from the workspace root (rejecting traversal above root). A trailing `/` is preserved when
/// the result is non-empty. Caller owns the returned slice.
pub fn resolve(allocator: std.mem.Allocator, base: []const u8, path: []const u8) Error![]u8 {
    const relative = isRelative(path);
    if (!relative and !hasDotDotSegment(path)) return allocator.dupe(u8, path);

    var segments: std.ArrayList([]const u8) = .empty;
    defer segments.deinit(allocator);

    if (relative) {
        const dir_len = std.mem.lastIndexOfScalar(u8, base, '/') orelse 0;
        var base_it = std.mem.splitScalar(u8, base[0..dir_len], '/');
        while (base_it.next()) |segment| {
            if (segment.len > 0) try segments.append(allocator, segment);
        }
    }

    var path_it = std.mem.splitScalar(u8, path, '/');
    while (path_it.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".")) continue;
        if (std.mem.eql(u8, segment, "..")) {
            if (segments.items.len == 0) return error.EscapesWorkspace;
            _ = segments.pop();
            continue;
        }
        try segments.append(allocator, segment);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (segments.items, 0..) |segment, index| {
        if (index > 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, segment);
    }
    if (out.items.len > 0 and std.mem.endsWith(u8, path, "/")) try out.append(allocator, '/');
    return out.toOwnedSlice(allocator);
}

fn hasDotDotSegment(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return true;
    }
    return false;
}

fn expectResolved(expected: []const u8, base: []const u8, path: []const u8) !void {
    const resolved = try resolve(std.testing.allocator, base, path);
    defer std.testing.allocator.free(resolved);
    try std.testing.expectEqualStrings(expected, resolved);
}

test "relative paths count from the writing file's folder" {
    try expectResolved("demo/preschool/records", "demo/preschool/index.ki", "./records");
    try expectResolved("demo/landing/sales.csv", "demo/explore.ki", "./landing/sales.csv");
    try expectResolved("landing/sales.csv", "demo/explore.ki", "../landing/sales.csv");
    try expectResolved("demo/preschool/", "demo/preschool/index.ki", "./");
    try expectResolved("a", "index.ki", "./a");
    try expectResolved("", "index.ki", ".");
}

test "other paths are workspace paths as written, with .. folded" {
    try expectResolved("demo/preschool/records", "notes/a.ki", "demo/preschool/records");
    try expectResolved("std/list", "demo/x.ki", "std/list");
    try expectResolved("", "demo/x.ki", "");
    try expectResolved("b.ki", "demo/x.ki", "a/../b.ki");
}

test "a path above the workspace root is an error" {
    try std.testing.expectError(error.EscapesWorkspace, resolve(std.testing.allocator, "index.ki", "../a"));
    try std.testing.expectError(error.EscapesWorkspace, resolve(std.testing.allocator, "demo/x.ki", "../../a"));
    try std.testing.expectError(error.EscapesWorkspace, resolve(std.testing.allocator, "demo/x.ki", "a/../../secret"));
}
