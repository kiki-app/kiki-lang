//! The tables the files provider answers with: a folder's listing and a workspace search.
//!
//! Row and target identity for both is an interned workspace path, kept here for the life of
//! the workspace, so a row key survives a refresh and a stale one names a path that simply no
//! longer exists. The scheduler decides when a listing is read and re-read; this module only
//! builds the table.

const std = @import("std");
const builtin = @import("builtin");
const source_mod = @import("../base/source.zig");
const obj_mod = @import("object.zig");
const temporal_mod = @import("temporal.zig");
const type_abi = @import("type_abi.zig");
const type_table = @import("type_table.zig");

const FilesTables = @This();

allocator: std.mem.Allocator,
/// Host-mounted read-only paths that share the file namespace with the repo. Borrowed: the
/// owner keeps the slices alive for the workspace lifetime.
catalog_paths: []const []const u8 = &.{},
/// Interned workspace paths. Ids are 1-based indexes into `paths`; 0 is invalid.
paths: std.ArrayList([]u8) = .empty,
path_ids: std.StringHashMapUnmanaged(u64) = .empty,
/// The folder and search-result schemas, built from their interned row types on first use.
files_schema: ?*obj_mod.Schema = null,
search_schema: ?*obj_mod.Schema = null,
/// The host's search executor behind `files.search`. The matcher lives host-side (the
/// language has no pattern engine); a host without one serves no matches.
search_callback: ?SearchFilesCallback = null,
search_context: ?*anyopaque = null,

/// One `files.search` request, decoded from the perform payload. `scope` is a file or folder
/// filter ("" = whole workspace), `layer` is "all", "source", or "display".
pub const SearchRequest = struct {
    pattern: []const u8,
    scope: []const u8 = "",
    regex: bool = false,
    layer: []const u8 = "all",
};

/// One search match produced by the executor. Every slice is owned by the allocator the
/// callback received; the scheduler frees them after copying the rows into the result table.
pub const SearchResultRow = struct {
    path: []const u8,
    line: u32,
    layer: []const u8,
    match: []const u8,
    context: []const u8,
    target: []const u8,

    pub fn deinit(self: *const SearchResultRow, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.layer);
        allocator.free(self.match);
        allocator.free(self.context);
        allocator.free(self.target);
    }
};

/// The host-registered `files.search` executor: appends one row per match. The matcher lives
/// host-side; results must arrive sorted by (path, offset).
pub const SearchFilesCallback = *const fn (
    context: ?*anyopaque,
    allocator: std.mem.Allocator,
    request: SearchRequest,
    out: *std.ArrayList(SearchResultRow),
) anyerror!void;

pub fn deinit(self: *FilesTables) void {
    for (self.paths.items) |path| self.allocator.free(path);
    self.paths.deinit(self.allocator);
    self.path_ids.deinit(self.allocator);
    if (self.files_schema) |schema| obj_mod.release(@ptrCast(schema), self.allocator);
    if (self.search_schema) |schema| obj_mod.release(@ptrCast(schema), self.allocator);
    self.* = undefined;
}

/// Interns a workspace path into the files provider's identity domain. The same path
/// always yields the same id, so row keys survive listing refreshes.
pub fn internPath(self: *FilesTables, path: []const u8) !u64 {
    if (self.path_ids.get(path)) |id| return id;
    const copy = try self.allocator.dupe(u8, path);
    errdefer self.allocator.free(copy);
    try self.paths.append(self.allocator, copy);
    errdefer _ = self.paths.pop();
    const id: u64 = self.paths.items.len;
    try self.path_ids.put(self.allocator, copy, id);
    return id;
}

pub fn pathOf(self: *const FilesTables, id: u64) ?[]const u8 {
    if (id == 0 or id > self.paths.items.len) return null;
    return self.paths.items[@intCast(id - 1)];
}

fn decodeStringField(value: obj_mod.Value) ![]const u8 {
    if (!obj_mod.isHeapBits(value.bits)) return error.SearchRequestFailed;
    const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, value.bits);
    if (header.type_tag != .string) return error.SearchRequestFailed;
    return @as(*obj_mod.StringObject, @ptrCast(@alignCast(header))).asSlice();
}

/// The `files.search` payload record: pattern plus an optional options record, decoded by
/// field name (record layout is structural).
fn decodeSearchRequest(payload: u64) !SearchRequest {
    if (!obj_mod.isHeapBits(payload)) return error.SearchRequestFailed;
    const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, payload);
    if (header.type_tag != .record) return error.SearchRequestFailed;
    const record = @as(*obj_mod.Record, @ptrCast(@alignCast(header)));
    var request: SearchRequest = .{ .pattern = "" };
    if (record.fieldValue("pattern")) |v| request.pattern = try decodeStringField(v);
    if (record.fieldValue("options")) |field_value| {
        if (!obj_mod.isHeapBits(field_value.bits)) return error.SearchRequestFailed;
        const options_header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, field_value.bits);
        if (options_header.type_tag != .record) return error.SearchRequestFailed;
        const options = @as(*obj_mod.Record, @ptrCast(@alignCast(options_header)));
        if (options.fieldValue("scope")) |v| request.scope = try decodeStringField(v);
        if (options.fieldValue("regex")) |v| request.regex = v.asBool();
        if (options.fieldValue("layer")) |v| request.layer = try decodeStringField(v);
    }
    return request;
}

pub fn buildSearchTable(self: *FilesTables, heap: std.mem.Allocator, maybe_types: ?*type_table.Table, payload: u64) !*obj_mod.Table {
    const request = try decodeSearchRequest(payload);
    var rows: std.ArrayList(SearchResultRow) = .empty;
    defer {
        for (rows.items) |row| row.deinit(self.allocator);
        rows.deinit(self.allocator);
    }
    if (self.search_callback) |callback| {
        try callback(self.search_context, self.allocator, request, &rows);
    }

    if (self.search_schema == null) {
        const types = maybe_types orelse return error.NoTypes;
        const row_ty = try searchRowType(types);
        self.search_schema = try type_abi.buildRowSchema(types, self.allocator, row_ty);
    }
    const schema = self.search_schema.?;
    const n: u32 = @intCast(rows.items.len);

    var columns: [6]?*obj_mod.Column = @splat(null);
    defer for (columns) |maybe_column| {
        if (maybe_column) |column| obj_mod.release(column, heap);
    };
    const strings = try self.allocator.alloc([]const u8, rows.items.len);
    defer self.allocator.free(strings);
    for (0..schema.fields_len) |slot| {
        const field_name = schema.fieldName(slot);
        if (std.mem.eql(u8, field_name, "line")) {
            const vector = try obj_mod.Vector.initFlat(heap, .int64, n);
            for (rows.items, 0..) |row, index| vector.dataPtr(i64)[index] = row.line;
            columns[slot] = try obj_mod.Column.fromVector(heap, vector);
            continue;
        }
        for (rows.items, 0..) |row, index| {
            strings[index] = if (std.mem.eql(u8, field_name, "path"))
                row.path
            else if (std.mem.eql(u8, field_name, "layer"))
                row.layer
            else if (std.mem.eql(u8, field_name, "match"))
                row.match
            else if (std.mem.eql(u8, field_name, "context"))
                row.context
            else
                row.target;
        }
        const vector = try obj_mod.Vector.initFlatString(heap, strings);
        columns[slot] = try obj_mod.Column.fromVector(heap, vector);
    }

    var final_columns: [6]*obj_mod.Column = undefined;
    for (0..schema.fields_len) |slot| final_columns[slot] = columns[slot].?;
    return obj_mod.Table.initLiteral(
        heap,
        schema,
        rows.items.len,
        final_columns[0..schema.fields_len],
        null,
        .{},
    );
}

const ListingEntry = struct {
    name: []const u8,
    path: []const u8,
    dir: bool,
    system: bool,
    workspace: bool,
    locked: bool,
    size: ?u64,
    created_at_ms: ?u64 = null,
    modified_at_ms: ?u64 = null,
};

/// Builds the mounted catalog's direct children as a typed provider table stamped with the
/// files source: interned folder target, interned per-entry path row keys, and the canonical
/// folder schema. Durable files carry size and activity timestamps; workspace folders aggregate
/// descendant size, earliest created, and latest modified timestamps; mounted system entries
/// leave unavailable metadata null. A durable change turns a copy-on-write system
/// file into a workspace entry.
pub fn buildListingTable(
    self: *FilesTables,
    heap: std.mem.Allocator,
    maybe_types: ?*type_table.Table,
    maybe_io: ?std.Io,
    repo: source_mod.FileStore,
    raw_path: []const u8,
) !*obj_mod.Table {
    var prefix = std.mem.trim(u8, raw_path, "/");
    if (std.mem.eql(u8, prefix, ".")) prefix = "";
    const infos = try repo.listFiles(self.allocator);
    defer self.allocator.free(infos);
    const times = try repo.listFileTimes(self.allocator);
    defer self.allocator.free(times);
    var times_by_file: std.AutoHashMapUnmanaged(source_mod.FileId, source_mod.FileTimes) = .empty;
    defer times_by_file.deinit(self.allocator);
    try times_by_file.ensureTotalCapacity(self.allocator, @intCast(times.len));
    for (times) |file_times| times_by_file.putAssumeCapacity(file_times.id, file_times);

    var entries: std.ArrayList(ListingEntry) = .empty;
    defer entries.deinit(self.allocator);
    var entry_by_path = std.StringHashMap(usize).init(self.allocator);
    defer entry_by_path.deinit();
    for (infos) |info| {
        const child = listingChild(prefix, info.path) orelse continue;
        const file_times = times_by_file.get(info.id);
        const changed = if (file_times) |metadata|
            metadata.created_at_ms != null or metadata.modified_at_ms != null
        else
            false;
        const system = self.isCatalogPath(info.path) and !changed;
        const const_file = try repo.openFileConst(info.id);
        // A file whose content this reader may not read is locked; a folder is locked when
        // every file under it is, so a reader who can open nothing inside sees it as such.
        const locked = try const_file.contentWithheld();
        const file_size: ?u64 = if (system or locked) null else try const_file.len();
        const file_created: ?u64 = if (system) null else if (file_times) |metadata| metadata.created_at_ms else null;
        const file_modified: ?u64 = if (system) null else if (file_times) |metadata| metadata.modified_at_ms else null;
        const existing = try entry_by_path.getOrPut(child.path);
        if (existing.found_existing) {
            // A directory may combine mounted and workspace descendants. Preserve both facts:
            // callers need to distinguish a pure workspace folder from a mounted namespace
            // that also contains workspace overrides.
            const entry = &entries.items[existing.value_ptr.*];
            entry.system = entry.system or system;
            entry.workspace = entry.workspace or !system;
            entry.locked = entry.locked and locked;
            if (child.dir) {
                if (file_size) |sz| entry.size = (entry.size orelse 0) + sz;
                if (file_created) |ts| {
                    entry.created_at_ms = if (entry.created_at_ms) |prev| @min(prev, ts) else ts;
                }
                if (file_modified) |ts| {
                    entry.modified_at_ms = if (entry.modified_at_ms) |prev| @max(prev, ts) else ts;
                }
            }
            continue;
        }
        existing.value_ptr.* = entries.items.len;
        try entries.append(self.allocator, .{
            .name = child.name,
            .path = child.path,
            .dir = child.dir,
            .system = system,
            .workspace = !system,
            .locked = locked,
            .size = file_size,
            .created_at_ms = file_created,
            .modified_at_ms = file_modified,
        });
    }
    for (self.catalog_paths) |path| {
        const child = listingChild(prefix, path) orelse continue;
        const existing = try entry_by_path.getOrPut(child.path);
        if (existing.found_existing) {
            // An exact copy-on-write file is wholly workspace-owned. A directory, however,
            // still represents the mounted descendants alongside any workspace descendants.
            if (child.dir) {
                entries.items[existing.value_ptr.*].system = true;
                // Mounted content is readable, so the folder has something to open.
                entries.items[existing.value_ptr.*].locked = false;
            }
            continue;
        }
        existing.value_ptr.* = entries.items.len;
        try entries.append(self.allocator, .{
            .name = child.name,
            .path = child.path,
            .dir = child.dir,
            .system = true,
            .workspace = false,
            .locked = false,
            .size = null,
        });
    }
    // On a host with a file system (the CLI), the working directory is the workspace: its
    // entries under the prefix list too, as reads bridge its files. Dotfiles stay hidden.
    var bridged = std.heap.ArenaAllocator.init(self.allocator);
    defer bridged.deinit();
    try self.bridgeDirectoryEntries(maybe_io, bridged.allocator(), prefix, &entries, &entry_by_path);
    std.mem.sort(ListingEntry, entries.items, {}, listingLessThan);

    if (self.files_schema == null) {
        const types = maybe_types orelse return error.NoTypes;
        const row_ty = try rowType(types);
        self.files_schema = try type_abi.buildRowSchema(types, self.allocator, row_ty);
    }
    const schema = self.files_schema.?;
    const target_id = try self.internPath(prefix);
    const n: u32 = @intCast(entries.items.len);

    var columns: [8]?*obj_mod.Column = @splat(null);
    defer for (columns) |maybe_column| {
        if (maybe_column) |column| obj_mod.release(column, heap);
    };
    const strings = try self.allocator.alloc([]const u8, entries.items.len);
    defer self.allocator.free(strings);
    for (0..schema.fields_len) |slot| {
        const field_name = schema.fieldName(slot);
        if (std.mem.eql(u8, field_name, "name") or std.mem.eql(u8, field_name, "path") or
            std.mem.eql(u8, field_name, "kind") or std.mem.eql(u8, field_name, "origin"))
        {
            for (entries.items, 0..) |entry, row| {
                strings[row] = if (std.mem.eql(u8, field_name, "name"))
                    entry.name
                else if (std.mem.eql(u8, field_name, "path"))
                    entry.path
                else if (std.mem.eql(u8, field_name, "kind"))
                    (if (entry.dir) "dir" else "file")
                else if (entry.system and entry.workspace)
                    "mixed"
                else if (entry.system)
                    "system"
                else
                    "workspace";
            }
            const vector = try obj_mod.Vector.initFlatString(heap, strings);
            columns[slot] = try obj_mod.Column.fromVector(heap, vector);
        } else if (std.mem.eql(u8, field_name, "locked")) {
            const vector = try obj_mod.Vector.initFlat(heap, .boolean, n);
            const words = vector.dataPtr(u64);
            for (entries.items, 0..) |entry, row| {
                if (entry.locked) words[row / 64] |= @as(u64, 1) << @as(u6, @intCast(row % 64));
            }
            columns[slot] = try obj_mod.Column.fromVector(heap, vector);
        } else {
            const vector = try obj_mod.Vector.initFlatNullable(heap, .int64, n);
            for (entries.items, 0..) |entry, row| {
                const us_per_ms: u64 = @intCast(temporal_mod.us_per_ms);
                const cell_value: ?u64 = if (std.mem.eql(u8, field_name, "size"))
                    entry.size
                else if (std.mem.eql(u8, field_name, "created"))
                    (if (entry.created_at_ms) |ms| ms *| us_per_ms else null)
                else if (entry.modified_at_ms) |ms|
                    ms *| us_per_ms
                else
                    null;
                if (cell_value) |present| {
                    vector.dataPtr(i64)[row] = @intCast(@min(present, @as(u64, std.math.maxInt(i64))));
                } else {
                    vector.setNull(row);
                }
            }
            columns[slot] = try obj_mod.Column.fromVector(heap, vector);
        }
    }

    const key_vector = try obj_mod.Vector.initFlat(heap, .int64, n);
    var key_vec_owned = true;
    errdefer if (key_vec_owned) obj_mod.release(key_vector, heap);
    for (entries.items, 0..) |entry, row| {
        key_vector.dataPtr(i64)[row] = @bitCast(try self.internPath(entry.path));
    }
    key_vec_owned = false;
    const row_keys = try obj_mod.Column.fromVector(heap, key_vector);
    defer obj_mod.release(row_keys, heap);

    var final_columns: [8]*obj_mod.Column = undefined;
    for (0..schema.fields_len) |slot| final_columns[slot] = columns[slot].?;
    return obj_mod.Table.initLiteral(
        heap,
        schema,
        entries.items.len,
        final_columns[0..schema.fields_len],
        row_keys,
        obj_mod.TableSource.files(target_id),
    );
}

fn isCatalogPath(self: *const FilesTables, path: []const u8) bool {
    for (self.catalog_paths) |catalog_path| {
        if (std.mem.eql(u8, path, catalog_path)) return true;
    }
    return false;
}

/// Whether a folder prefix lies under a mounted catalog root: the first segment of any
/// catalog path that names a folder. Such folders are host-owned: the files executor refuses
/// to create files there, and hosts skip the insert affordance. The root is never system;
/// root-level catalog files (no '/') define no folder root.
pub fn isSystemFolder(self: *const FilesTables, prefix: []const u8) bool {
    if (prefix.len == 0) return false;
    const root = prefix[0 .. std.mem.findScalar(u8, prefix, '/') orelse prefix.len];
    for (self.catalog_paths) |catalog_path| {
        if (catalog_path.len > root.len and catalog_path[root.len] == '/' and
            std.mem.startsWith(u8, catalog_path, root)) return true;
    }
    return false;
}

const ListingChild = struct {
    name: []const u8,
    path: []const u8,
    dir: bool,
};

/// Appends the working directory's files and folders under `prefix` that the repo and the
/// catalog did not already list. Names are copied into `arena`; the iterator reuses its own.
fn bridgeDirectoryEntries(
    self: *FilesTables,
    maybe_io: ?std.Io,
    arena: std.mem.Allocator,
    prefix: []const u8,
    entries: *std.ArrayList(ListingEntry),
    entry_by_path: *std.StringHashMap(usize),
) !void {
    if (comptime builtin.target.os.tag == .freestanding) return;
    const io = maybe_io orelse return;
    var dir = std.Io.Dir.cwd().openDir(io, if (prefix.len == 0) "." else prefix, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer dir.close(io);
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file and entry.kind != .directory) continue;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        const path = if (prefix.len == 0)
            try arena.dupe(u8, entry.name)
        else
            try std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, entry.name });
        const existing = try entry_by_path.getOrPut(path);
        if (existing.found_existing) continue;
        existing.value_ptr.* = entries.items.len;
        const size: ?u64 = if (entry.kind == .file) blk: {
            const stat = dir.statFile(io, entry.name, .{}) catch break :blk null;
            break :blk stat.size;
        } else null;
        try entries.append(self.allocator, .{
            .name = path[path.len - entry.name.len ..],
            .path = path,
            .dir = entry.kind == .directory,
            .system = false,
            .workspace = true,
            .locked = false,
            .size = size,
        });
    }
}

fn listingChild(prefix: []const u8, path: []const u8) ?ListingChild {
    var rest = path;
    const base_len = if (prefix.len == 0) 0 else prefix.len + 1;
    if (prefix.len > 0) {
        if (!std.mem.startsWith(u8, path, prefix)) return null;
        if (path.len <= prefix.len or path[prefix.len] != '/') return null;
        rest = path[base_len..];
    }
    if (rest.len == 0) return null;
    if (std.mem.findScalar(u8, rest, '/')) |slash| {
        return .{
            .name = rest[0..slash],
            .path = path[0 .. base_len + slash],
            .dir = true,
        };
    }
    return .{ .name = rest, .path = path, .dir = false };
}

fn listingLessThan(_: void, a: ListingEntry, b: ListingEntry) bool {
    if (a.dir != b.dir) return a.dir;
    return std.mem.lessThan(u8, a.name, b.name);
}

/// The folder read row, written order. `size`/`created`/`modified` aggregate across workspace
/// descendants for directories and stay null for mounted system paths.
pub fn rowType(types: *type_table.Table) !type_table.TypeId {
    const int_opt = try types.intern(.{ .optional = .int });
    const ts_opt = try types.intern(.{ .optional = .timestamp });
    const fields = [_]type_table.Field{
        .{ .name = try types.internName("name"), .ty = .string },
        .{ .name = try types.internName("path"), .ty = .string },
        .{ .name = try types.internName("kind"), .ty = .string },
        .{ .name = try types.internName("origin"), .ty = .string },
        .{ .name = try types.internName("locked"), .ty = .bool },
        .{ .name = try types.internName("size"), .ty = int_opt },
        .{ .name = try types.internName("created"), .ty = ts_opt },
        .{ .name = try types.internName("modified"), .ty = ts_opt },
    };
    return types.intern(.{ .record = .{ .fields = &fields, .ordered = true } });
}

/// Insert/update input row for folder listings (`name` is the only writable field).
pub fn insertRowType(types: *type_table.Table) !type_table.TypeId {
    const fields = [_]type_table.Field{
        .{ .name = try types.internName("name"), .ty = .string },
    };
    return types.intern(.{ .record = .{ .fields = &fields } });
}

/// Interns the folder row type and registers its write facts.
pub fn registerFacts(types: *type_table.Table) !type_table.TypeId {
    const row = try rowType(types);
    if (types.tableFacts(row) == null) {
        const input_row = try insertRowType(types);
        try types.setTableFacts(row, .{
            .insert_row = input_row,
            .update_row = input_row,
            .can_delete = true,
        });
    }
    return row;
}

/// The search result row: one match per row. `layer` names the projection the match hit
/// ("source", "display", or "both"), `context` is the trimmed matched line, and `target` is a
/// `path:start..end` byte-range link for the one navigation verb. Read-only; search results
/// carry no mutation authority; navigation is not a mutation.
pub fn searchRowType(types: *type_table.Table) !type_table.TypeId {
    const fields = [_]type_table.Field{
        .{ .name = try types.internName("path"), .ty = .string },
        .{ .name = try types.internName("line"), .ty = .int },
        .{ .name = try types.internName("layer"), .ty = .string },
        .{ .name = try types.internName("match"), .ty = .string },
        .{ .name = try types.internName("context"), .ty = .string },
        .{ .name = try types.internName("target"), .ty = .string },
    };
    return types.intern(.{ .record = .{ .fields = &fields, .ordered = true } });
}
