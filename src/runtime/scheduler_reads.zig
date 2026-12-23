//! External source dependency tracker (`SourceTracker`) outside the reactive slot graph.

const std = @import("std");
const bytecode = @import("bytecode.zig");
const source_mod = @import("../base/source.zig");

pub const CellId = bytecode.CellId;

/// Something outside the slot graph that a cell's run can read and that can change under it.
pub const SourceKey = union(enum) {
    /// A file of the io repo.
    file: source_mod.FileId,
    /// A path the io repo did not hold: a failing read of a missing file, or a bundled-content
    /// path served by the read-url fallback. A repo change that creates the path moves it, so
    /// the first write to a missing (or bundled-shadowed) path wakes the cells that asked.
    path: []const u8,
    /// One `!host` operation, by name. The host names the operations whose facts changed.
    host: []const u8,
    /// The io repo's listing (`!list-files`, a file search): any repo change moves it, and an
    /// unchanged listing cuts off downstream.
    dir,
    /// The host clock (`!today`, `!now`): moved when the host zone's day changes. A task's
    /// clock reads are never recorded, so a task does not re-run on a date change.
    clock,

    pub const Context = struct {
        pub fn hash(_: Context, key: SourceKey) u64 {
            var hasher = std.hash.Wyhash.init(0);
            std.hash.autoHash(&hasher, std.meta.activeTag(key));
            switch (key) {
                .file => |file| std.hash.autoHash(&hasher, file),
                .path, .host => |text| hasher.update(text),
                .dir, .clock => {},
            }
            return hasher.final();
        }

        pub fn eql(_: Context, a: SourceKey, b: SourceKey) bool {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            return switch (a) {
                .file => |file| file == b.file,
                .path => |text| std.mem.eql(u8, text, b.path),
                .host => |text| std.mem.eql(u8, text, b.host),
                .dir, .clock => true,
            };
        }
    };
};

/// One source a cell's last committed run read. The key's text is owned by `SourceTracker`,
/// which never drops an entry.
pub const SourceRead = struct {
    key: SourceKey,
    version: u64,
};

pub const Source = struct {
    version: u64 = 0,
    readers: std.ArrayList(CellId) = .empty,
};

pub const SourceMap = std.HashMapUnmanaged(SourceKey, Source, SourceKey.Context, std.hash_map.default_max_load_percentage);

pub const SourceBump = struct {
    key: SourceKey,
    version: u64,
    readers: []const CellId,
};

/// Tracks external source versions and reader sets outside the slot graph, decoupled from
/// `Scheduler` and `VM`. Bumping a source returns its reader list so the scheduler can drive
/// invalidation through its own narrow hook.
pub const SourceTracker = struct {
    map: SourceMap = .empty,
    reads_seq: u64 = 0,

    pub fn deinit(self: *SourceTracker, allocator: std.mem.Allocator) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.readers.deinit(allocator);
            switch (entry.key_ptr.*) {
                .path, .host => |text| allocator.free(text),
                .file, .dir, .clock => {},
            }
        }
        self.map.deinit(allocator);
    }

    pub fn resetSeq(self: *SourceTracker, seq: u64) void {
        self.reads_seq = seq;
    }

    pub fn isStale(self: *const SourceTracker, repo: ?source_mod.FileStore) bool {
        const store = repo orelse return false;
        return store.changeSeq() != self.reads_seq;
    }

    /// Notes that `cell_id`'s run read `key` at the source's current version and registers the
    /// cell as its reader. A read already noted by this run keeps its first version.
    pub fn recordRead(
        self: *SourceTracker,
        allocator: std.mem.Allocator,
        cell_id: CellId,
        cell_reads: *std.ArrayList(SourceRead),
        key: SourceKey,
    ) !void {
        const context: SourceKey.Context = .{};
        for (cell_reads.items) |existing| {
            if (context.eql(existing.key, key)) return;
        }
        const gop = try self.map.getOrPut(allocator, key);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{};
            errdefer _ = self.map.remove(key);
            switch (key) {
                .path => |text| gop.key_ptr.* = .{ .path = try allocator.dupe(u8, text) },
                .host => |text| gop.key_ptr.* = .{ .host = try allocator.dupe(u8, text) },
                .file, .dir, .clock => {},
            }
        }
        const already_reader = for (gop.value_ptr.readers.items) |reader| {
            if (reader == cell_id) break true;
        } else false;
        if (!already_reader) try gop.value_ptr.readers.ensureUnusedCapacity(allocator, 1);
        try cell_reads.append(allocator, .{ .key = gop.key_ptr.*, .version = gop.value_ptr.version });
        if (!already_reader) gop.value_ptr.readers.appendAssumeCapacity(cell_id);
    }

    /// Forgets what `cell_id`'s last run read, detaching it from every tracked source.
    pub fn clearCellReads(
        self: *SourceTracker,
        cell_id: CellId,
        cell_reads: *std.ArrayList(SourceRead),
    ) void {
        for (cell_reads.items) |read| {
            const source = self.map.getPtr(read.key) orelse continue;
            for (source.readers.items, 0..) |reader, index| {
                if (reader == cell_id) {
                    _ = source.readers.swapRemove(index);
                    break;
                }
            }
        }
        cell_reads.clearRetainingCapacity();
    }

    /// Whether nothing in `cell_reads` has moved since those reads were recorded.
    pub fn readsFresh(self: *const SourceTracker, cell_reads: []const SourceRead) bool {
        for (cell_reads) |read| {
            const source = self.map.getPtr(read.key) orelse return false;
            if (source.version != read.version) return false;
        }
        return true;
    }

    /// Bumps one source's version and returns its current readers, or null if untracked.
    pub fn bump(self: *SourceTracker, key: SourceKey) ?SourceBump {
        const entry = self.map.getEntry(key) orelse return null;
        entry.value_ptr.version += 1;
        return .{
            .key = entry.key_ptr.*,
            .version = entry.value_ptr.version,
            .readers = entry.value_ptr.readers.items,
        };
    }

    /// Bumps every `.host` source and appends each bumped source's descriptor to `out`.
    pub fn bumpAllHostSources(
        self: *SourceTracker,
        allocator: std.mem.Allocator,
        out: *std.ArrayList(SourceBump),
    ) !void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            if (entry.key_ptr.* != .host) continue;
            entry.value_ptr.version += 1;
            try out.append(allocator, .{
                .key = entry.key_ptr.*,
                .version = entry.value_ptr.version,
                .readers = entry.value_ptr.readers.items,
            });
        }
    }

    /// Reconciles `repo` changes since `reads_seq`, bumping affected file, created-path, and
    /// directory sources and appending all affected readers to `out_readers`.
    pub fn collectMovedRepoReaders(
        self: *SourceTracker,
        allocator: std.mem.Allocator,
        repo: source_mod.FileStore,
        out_readers: *std.ArrayList(CellId),
    ) !void {
        const current = repo.changeSeq();
        if (current == self.reads_seq) return;
        const changes = try repo.changesSince(self.reads_seq, allocator);
        defer repo.freeChanges(allocator, changes);
        for (changes) |change| {
            if (self.bump(.{ .file = change.file })) |moved| {
                try out_readers.appendSlice(allocator, moved.readers);
            }
        }
        for (changes) |change| {
            if (change.new_path.len != 0) {
                if (self.bump(.{ .path = change.new_path })) |moved| {
                    try out_readers.appendSlice(allocator, moved.readers);
                }
            }
        }
        self.reads_seq = current;
        if (changes.len > 0) {
            if (self.bump(.dir)) |moved| {
                try out_readers.appendSlice(allocator, moved.readers);
            }
        }
    }
};
