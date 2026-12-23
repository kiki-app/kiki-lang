//! Lightweight in-memory `FileStore` with piece-table byte runs and stable `Atom` identities.
//!
//! Used by `Workspace.initOwned`, the standalone `kiki` CLI, `kiki-lang`'s system std repo,
//! unit tests, and external embedders that do not need collaborative CRDT storage.

const std = @import("std");
const source_mod = @import("source.zig");

const FileId = source_mod.FileId;
const Atom = source_mod.Atom;
const Error = source_mod.Error;
const Run = source_mod.Run;
const RunIter = source_mod.RunIter;
const FileInfo = source_mod.FileInfo;
const FileTimes = source_mod.FileTimes;
const Change = source_mod.Change;
const FileStore = source_mod.FileStore;
const Source = source_mod.Source;
const File = source_mod.File;

const Piece = struct {
    event: u32,
    offset: u32,
    pool_start: u32,
    len: u32,
};

const MemFile = struct {
    id: FileId,
    path: []u8,
    mode: u32,
    deleted: bool = false,
    withheld: bool = false,
    created_at_ms: ?u64 = null,
    modified_at_ms: ?u64 = null,
    pool: std.ArrayList(u8) = .empty,
    pieces: std.ArrayList(Piece) = .empty,
    total_len: u32 = 0,

    fn deinit(self: *MemFile, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        self.pool.deinit(allocator);
        self.pieces.deinit(allocator);
    }

    fn insert(self: *MemFile, allocator: std.mem.Allocator, event: u32, pos: u32, bytes: []const u8) Error!void {
        if (pos > self.total_len) return error.OutOfBounds;
        if (bytes.len == 0) return;

        const insert_len = std.math.cast(u32, bytes.len) orelse return error.OutOfBounds;
        const new_total = std.math.add(u32, self.total_len, insert_len) catch return error.OutOfBounds;
        const pool_start = std.math.cast(u32, self.pool.items.len) orelse return error.OutOfBounds;
        _ = std.math.add(u32, pool_start, insert_len) catch return error.OutOfBounds;

        // Pre-reserve both buffers so an OOM cannot leave `pieces` or `pool` half-mutated.
        try self.pool.ensureUnusedCapacity(allocator, bytes.len);
        try self.pieces.ensureUnusedCapacity(allocator, 2);

        self.pool.appendSliceAssumeCapacity(bytes);
        const new_piece: Piece = .{
            .event = event,
            .offset = 0,
            .pool_start = pool_start,
            .len = insert_len,
        };

        var cur: u32 = 0;
        var idx: usize = 0;
        while (idx < self.pieces.items.len) : (idx += 1) {
            const p = self.pieces.items[idx];
            if (pos == cur) {
                self.pieces.insertAssumeCapacity(idx, new_piece);
                self.total_len = new_total;
                return;
            }
            if (pos < cur + p.len) {
                const split = pos - cur;
                const left: Piece = .{
                    .event = p.event,
                    .offset = p.offset,
                    .pool_start = p.pool_start,
                    .len = split,
                };
                const right: Piece = .{
                    .event = p.event,
                    .offset = p.offset + split,
                    .pool_start = p.pool_start + split,
                    .len = p.len - split,
                };
                self.pieces.items[idx] = left;
                self.pieces.insertSliceAssumeCapacity(idx + 1, &.{ new_piece, right });
                self.total_len = new_total;
                return;
            }
            cur += p.len;
        }
        self.pieces.appendAssumeCapacity(new_piece);
        self.total_len = new_total;
    }

    fn delete(self: *MemFile, allocator: std.mem.Allocator, pos: u32, length: u32) Error!void {
        const end = std.math.add(u32, pos, length) catch return error.OutOfBounds;
        if (end > self.total_len) return error.OutOfBounds;
        if (length == 0) return;

        var next: std.ArrayList(Piece) = .empty;
        errdefer next.deinit(allocator);
        try next.ensureTotalCapacity(allocator, self.pieces.items.len + 1);

        var cur: u32 = 0;
        for (self.pieces.items) |p| {
            const p_end = cur + p.len;
            if (p_end <= pos or cur >= end) {
                next.appendAssumeCapacity(p);
            } else {
                if (cur < pos) {
                    const keep = pos - cur;
                    next.appendAssumeCapacity(.{
                        .event = p.event,
                        .offset = p.offset,
                        .pool_start = p.pool_start,
                        .len = keep,
                    });
                }
                if (p_end > end) {
                    const skip = end - cur;
                    next.appendAssumeCapacity(.{
                        .event = p.event,
                        .offset = p.offset + skip,
                        .pool_start = p.pool_start + skip,
                        .len = p.len - skip,
                    });
                }
            }
            cur = p_end;
        }

        self.pieces.deinit(allocator);
        self.pieces = next;
        self.total_len -= length;
    }

    fn posToAtom(self: *const MemFile, pos: u32) ?Atom {
        if (pos >= self.total_len) return null;
        var cur: u32 = 0;
        for (self.pieces.items) |p| {
            if (pos < cur + p.len) {
                return .{ .event = p.event, .offset = p.offset + (pos - cur) };
            }
            cur += p.len;
        }
        return null;
    }

    fn atomToPos(self: *const MemFile, atom: Atom) ?u32 {
        if (atom == Atom.root) return null;
        var cur: u32 = 0;
        for (self.pieces.items) |p| {
            if (p.event == atom.event and atom.offset >= p.offset and atom.offset < p.offset + p.len) {
                return cur + (atom.offset - p.offset);
            }
            cur += p.len;
        }
        return null;
    }
};

const MemRunIter = struct {
    file: *const MemFile,
    piece_idx: u32,
    cur_pos: u32,
    start: u32,
    end: u32,

    fn next(raw: *[48]u8) ?Run {
        const self: *MemRunIter = @ptrCast(@alignCast(raw));
        while (self.piece_idx < self.file.pieces.items.len) {
            const p = self.file.pieces.items[self.piece_idx];
            const p_start = self.cur_pos;
            const p_end = p_start + p.len;
            self.piece_idx += 1;
            self.cur_pos = p_end;
            if (p_end <= self.start) continue;
            if (p_start >= self.end) return null;
            const lo = @max(p_start, self.start);
            const hi = @min(p_end, self.end);
            const slice_start = p.pool_start + (lo - p_start);
            return .{
                .pos = lo,
                .bytes = self.file.pool.items[slice_start .. slice_start + (hi - lo)],
            };
        }
        return null;
    }
};

comptime {
    std.debug.assert(@sizeOf(MemRunIter) <= 48);
    std.debug.assert(@alignOf(MemRunIter) <= 8);
}

const RecordedChange = struct {
    seq: u64,
    kind: Change.Kind,
    file: FileId,
    new_path: []u8,
};

const ReservedChange = struct {
    path_copy: []u8,

    fn cancel(self: ReservedChange, allocator: std.mem.Allocator) void {
        if (self.path_copy.len > 0) allocator.free(self.path_copy);
    }
};

pub const MemStore = struct {
    allocator: std.mem.Allocator,
    files: std.ArrayList(*MemFile) = .empty,
    next_event: u32 = 1,
    seq: u64 = 0,
    changes: std.ArrayList(RecordedChange) = .empty,

    pub fn init(allocator: std.mem.Allocator) MemStore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MemStore) void {
        for (self.files.items) |f| {
            f.deinit(self.allocator);
            self.allocator.destroy(f);
        }
        self.files.deinit(self.allocator);
        for (self.changes.items) |c| {
            if (c.new_path.len > 0) self.allocator.free(c.new_path);
        }
        self.changes.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn store(self: *MemStore) FileStore {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Test / host helper: mark a file's content as withheld (access denied on read/write).
    pub fn setWithheld(self: *MemStore, id: FileId, withheld: bool) Error!void {
        const f = self.getLiveFile(id) orelse return error.FileNotFound;
        const change = try self.reserveChange("");
        f.withheld = withheld;
        self.commitChange(change, .content, id);
    }

    /// Test / host helper: set optional presentation timestamps on a file.
    pub fn setFileTimes(self: *MemStore, id: FileId, created_at_ms: ?u64, modified_at_ms: ?u64) Error!void {
        const f = self.getLiveFile(id) orelse return error.FileNotFound;
        f.created_at_ms = created_at_ms;
        f.modified_at_ms = modified_at_ms;
    }

    pub fn createFile(self: *MemStore, path: []const u8, mode: u32) Error!File {
        const id = try self.createFileId(path, mode);
        return .{ .store = self.store(), .id = id };
    }

    pub fn openFile(self: *MemStore, id: FileId) Error!File {
        if (self.getLiveFile(id) == null) return error.FileNotFound;
        return .{ .store = self.store(), .id = id };
    }

    pub fn openFileConst(self: *MemStore, id: FileId) Error!Source {
        if (self.getLiveFile(id) == null) return error.FileNotFound;
        return .{ .store = self.store(), .id = id };
    }

    pub fn deleteFile(self: *MemStore, id: FileId) Error!void {
        const f = self.getLiveFile(id) orelse return error.FileNotFound;
        const change = try self.reserveChange("");
        f.deleted = true;
        self.commitChange(change, .delete_file, id);
    }

    pub fn renameFile(self: *MemStore, id: FileId, new_path: []const u8) Error!void {
        if (new_path.len == 0) return error.InvalidPath;
        const f = self.getLiveFile(id) orelse return error.FileNotFound;
        if (std.mem.eql(u8, f.path, new_path)) return;
        if (self.hasLivePath(new_path, id)) return error.FileExists;

        const duped = try self.allocator.dupe(u8, new_path);
        errdefer self.allocator.free(duped);
        const change = try self.reserveChange(new_path);

        self.allocator.free(f.path);
        f.path = duped;
        self.commitChange(change, .rename_file, id);
    }

    pub fn listFiles(self: *MemStore, allocator: std.mem.Allocator) Error![]FileInfo {
        var out: std.ArrayList(FileInfo) = .empty;
        errdefer out.deinit(allocator);
        for (self.files.items) |f| {
            if (f.deleted) continue;
            try out.append(allocator, .{
                .id = f.id,
                .path = f.path,
                .mode = f.mode,
                .conflict = false,
            });
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn listFileTimes(self: *MemStore, allocator: std.mem.Allocator) Error![]FileTimes {
        var out: std.ArrayList(FileTimes) = .empty;
        errdefer out.deinit(allocator);
        for (self.files.items) |f| {
            if (f.deleted) continue;
            if (f.created_at_ms == null and f.modified_at_ms == null) continue;
            try out.append(allocator, .{
                .id = f.id,
                .created_at_ms = f.created_at_ms,
                .modified_at_ms = f.modified_at_ms,
            });
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn changeSeq(self: *const MemStore) u64 {
        return self.seq;
    }

    fn hasLivePath(self: *const MemStore, path: []const u8, ignore_id: FileId) bool {
        for (self.files.items) |other| {
            if (!other.deleted and other.id != ignore_id and std.mem.eql(u8, other.path, path)) {
                return true;
            }
        }
        return false;
    }

    fn createFileId(self: *MemStore, path: []const u8, mode: u32) Error!FileId {
        if (path.len == 0) return error.InvalidPath;
        if (self.hasLivePath(path, 0)) return error.FileExists;
        if (self.files.items.len + 1 >= source_mod.system_bit) return error.OutOfMemory;

        const id: FileId = @intCast(self.files.items.len + 1);
        const f = try self.allocator.create(MemFile);
        errdefer self.allocator.destroy(f);
        const duped_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(duped_path);
        try self.files.ensureUnusedCapacity(self.allocator, 1);
        const change = try self.reserveChange(path);

        f.* = .{
            .id = id,
            .path = duped_path,
            .mode = mode,
        };
        self.files.appendAssumeCapacity(f);
        self.commitChange(change, .create_file, id);
        return id;
    }

    fn getLiveFile(self: *const MemStore, id: FileId) ?*MemFile {
        if (id == 0 or id > self.files.items.len) return null;
        const f = self.files.items[id - 1];
        if (f.deleted) return null;
        return f;
    }

    fn reserveChange(self: *MemStore, new_path: []const u8) Error!ReservedChange {
        try self.changes.ensureUnusedCapacity(self.allocator, 1);
        const copy: []u8 = if (new_path.len > 0) try self.allocator.dupe(u8, new_path) else &.{};
        return .{ .path_copy = copy };
    }

    fn commitChange(self: *MemStore, reserved: ReservedChange, kind: Change.Kind, file: FileId) void {
        self.seq += 1;
        self.changes.appendAssumeCapacity(.{
            .seq = self.seq,
            .kind = kind,
            .file = file,
            .new_path = reserved.path_copy,
        });
    }

    // FileStore vtable implementation

    const vtable: FileStore.VTable = .{
        .createFile = vtCreateFile,
        .deleteFile = vtDeleteFile,
        .renameFile = vtRenameFile,
        .fileExists = vtFileExists,
        .listFiles = vtListFiles,
        .listFileTimes = vtListFileTimes,
        .changeSeq = vtChangeSeq,
        .changesSince = vtChangesSince,
        .freeChanges = vtFreeChanges,
        .fileLen = vtFileLen,
        .filePath = vtFilePath,
        .fileRuns = vtFileRuns,
        .fileRead = vtFileRead,
        .fileCopy = vtFileCopy,
        .fileRender = vtFileRender,
        .filePosToAtom = vtFilePosToAtom,
        .fileAtomToPos = vtFileAtomToPos,
        .filePosToLine = vtFilePosToLine,
        .fileLineToPos = vtFileLineToPos,
        .fileContentWithheld = vtFileContentWithheld,
        .fileInsert = vtFileInsert,
        .fileDelete = vtFileDelete,
    };

    fn fromPtr(ptr: *anyopaque) *MemStore {
        return @ptrCast(@alignCast(ptr));
    }

    fn vtCreateFile(ptr: *anyopaque, path: []const u8, mode: u32) Error!FileId {
        return fromPtr(ptr).createFileId(path, mode);
    }

    fn vtDeleteFile(ptr: *anyopaque, id: FileId) Error!void {
        return fromPtr(ptr).deleteFile(id);
    }

    fn vtRenameFile(ptr: *anyopaque, id: FileId, new_path: []const u8) Error!void {
        return fromPtr(ptr).renameFile(id, new_path);
    }

    fn vtFileExists(ptr: *anyopaque, id: FileId) bool {
        return fromPtr(ptr).getLiveFile(id) != null;
    }

    fn vtListFiles(ptr: *anyopaque, allocator: std.mem.Allocator) Error![]FileInfo {
        return fromPtr(ptr).listFiles(allocator);
    }

    fn vtListFileTimes(ptr: *anyopaque, allocator: std.mem.Allocator) Error![]FileTimes {
        return fromPtr(ptr).listFileTimes(allocator);
    }

    fn vtChangeSeq(ptr: *anyopaque) u64 {
        return fromPtr(ptr).seq;
    }

    fn vtChangesSince(ptr: *anyopaque, since: u64, allocator: std.mem.Allocator) Error![]Change {
        const self = fromPtr(ptr);
        var out: std.ArrayList(Change) = .empty;
        errdefer {
            for (out.items) |c| if (c.new_path.len > 0) allocator.free(c.new_path);
            out.deinit(allocator);
        }
        for (self.changes.items) |c| {
            if (c.seq <= since) continue;
            const path_copy: []const u8 = if (c.new_path.len > 0) try allocator.dupe(u8, c.new_path) else "";
            errdefer if (path_copy.len > 0) allocator.free(path_copy);
            try out.append(allocator, .{
                .seq = c.seq,
                .kind = c.kind,
                .file = c.file,
                .new_path = path_copy,
            });
        }
        return out.toOwnedSlice(allocator);
    }

    fn vtFreeChanges(_: *anyopaque, allocator: std.mem.Allocator, changes: []Change) void {
        for (changes) |c| {
            if (c.new_path.len > 0) allocator.free(c.new_path);
        }
        allocator.free(changes);
    }

    fn vtFileLen(ptr: *anyopaque, id: FileId) Error!u32 {
        const f = fromPtr(ptr).getLiveFile(id) orelse return error.FileNotFound;
        if (f.withheld) return error.AccessDenied;
        return f.total_len;
    }

    fn vtFilePath(ptr: *anyopaque, id: FileId, allocator: std.mem.Allocator) Error![]u8 {
        const f = fromPtr(ptr).getLiveFile(id) orelse return error.FileNotFound;
        return allocator.dupe(u8, f.path);
    }

    fn vtFileRuns(ptr: *anyopaque, id: FileId, start: u32, end: u32) Error!RunIter {
        const f = fromPtr(ptr).getLiveFile(id) orelse return error.FileNotFound;
        if (f.withheld) return error.AccessDenied;
        if (start > end or end > f.total_len) return error.OutOfBounds;
        var iter: RunIter = .{ .next_fn = MemRunIter.next };
        const state: *MemRunIter = @ptrCast(@alignCast(&iter.state));
        state.* = .{
            .file = f,
            .piece_idx = 0,
            .cur_pos = 0,
            .start = start,
            .end = end,
        };
        return iter;
    }

    fn vtFileRead(ptr: *anyopaque, id: FileId, buf: []u8, start: u32) Error!usize {
        const f = fromPtr(ptr).getLiveFile(id) orelse return error.FileNotFound;
        if (f.withheld) return error.AccessDenied;
        if (start > f.total_len) return error.OutOfBounds;
        const avail = f.total_len - start;
        const n: u32 = @intCast(@min(buf.len, avail));
        if (n == 0) return 0;
        var it = try vtFileRuns(ptr, id, start, start + n);
        var written: usize = 0;
        while (it.next()) |run| {
            @memcpy(buf[written .. written + run.bytes.len], run.bytes);
            written += run.bytes.len;
        }
        return written;
    }

    fn vtFileCopy(ptr: *anyopaque, id: FileId, allocator: std.mem.Allocator, start: u32, end: u32) Error![]u8 {
        const f = fromPtr(ptr).getLiveFile(id) orelse return error.FileNotFound;
        if (f.withheld) return error.AccessDenied;
        if (start > end or end > f.total_len) return error.OutOfBounds;
        const out = try allocator.alloc(u8, end - start);
        errdefer allocator.free(out);
        _ = try vtFileRead(ptr, id, out, start);
        return out;
    }

    fn vtFileRender(ptr: *anyopaque, id: FileId, allocator: std.mem.Allocator) Error![]u8 {
        const f = fromPtr(ptr).getLiveFile(id) orelse return error.FileNotFound;
        if (f.withheld) return error.AccessDenied;
        return vtFileCopy(ptr, id, allocator, 0, f.total_len);
    }

    fn vtFilePosToAtom(ptr: *anyopaque, id: FileId, pos: u32) Error!?Atom {
        const f = fromPtr(ptr).getLiveFile(id) orelse return error.FileNotFound;
        if (f.withheld) return error.AccessDenied;
        return f.posToAtom(pos);
    }

    fn vtFileAtomToPos(ptr: *anyopaque, id: FileId, atom: Atom) Error!?u32 {
        const f = fromPtr(ptr).getLiveFile(id) orelse return error.FileNotFound;
        if (f.withheld) return error.AccessDenied;
        return f.atomToPos(atom);
    }

    fn vtFilePosToLine(ptr: *anyopaque, id: FileId, pos: u32) Error!u32 {
        const f = fromPtr(ptr).getLiveFile(id) orelse return error.FileNotFound;
        if (f.withheld) return error.AccessDenied;
        const clamped = @min(pos, f.total_len);
        var it = try vtFileRuns(ptr, id, 0, clamped);
        var line: u32 = 0;
        while (it.next()) |run| {
            for (run.bytes) |b| if (b == '\n') {
                line += 1;
            };
        }
        return line;
    }

    fn vtFileLineToPos(ptr: *anyopaque, id: FileId, line: u32) Error!?u32 {
        const f = fromPtr(ptr).getLiveFile(id) orelse return error.FileNotFound;
        if (f.withheld) return error.AccessDenied;
        if (line == 0) return 0;
        var it = try vtFileRuns(ptr, id, 0, f.total_len);
        var cur_line: u32 = 0;
        while (it.next()) |run| {
            for (run.bytes, 0..) |b, i| {
                if (b == '\n') {
                    cur_line += 1;
                    if (cur_line == line) return run.pos + @as(u32, @intCast(i)) + 1;
                }
            }
        }
        return null;
    }

    fn vtFileContentWithheld(ptr: *anyopaque, id: FileId) Error!bool {
        const f = fromPtr(ptr).getLiveFile(id) orelse return error.FileNotFound;
        return f.withheld;
    }

    fn vtFileInsert(ptr: *anyopaque, id: FileId, pos: u32, bytes: []const u8) Error!void {
        const self = fromPtr(ptr);
        const f = self.getLiveFile(id) orelse return error.FileNotFound;
        if (f.withheld) return error.AccessDenied;
        if (bytes.len == 0) {
            if (pos > f.total_len) return error.OutOfBounds;
            return;
        }
        const change = try self.reserveChange("");
        errdefer change.cancel(self.allocator);
        try f.insert(self.allocator, self.next_event, pos, bytes);
        self.next_event += 1;
        self.commitChange(change, .content, id);
    }

    fn vtFileDelete(ptr: *anyopaque, id: FileId, pos: u32, length: u32) Error!void {
        const self = fromPtr(ptr);
        const f = self.getLiveFile(id) orelse return error.FileNotFound;
        if (f.withheld) return error.AccessDenied;
        if (length == 0) {
            if (pos > f.total_len) return error.OutOfBounds;
            return;
        }
        const change = try self.reserveChange("");
        errdefer change.cancel(self.allocator);
        try f.delete(self.allocator, pos, length);
        self.commitChange(change, .content, id);
    }
};

test "MemStore preserves stable atoms across inserts and deletes" {
    const allocator = std.testing.allocator;
    var mem = MemStore.init(allocator);
    defer mem.deinit();

    const file = try mem.createFile("doc.ki", 0o100644);
    try file.insert(0, "hello world");
    const src = file.asConst();
    const w_atom = (try src.posToAtom(6)).?;
    try std.testing.expectEqual(@as(?u32, 6), try src.atomToPos(w_atom));

    try file.insert(0, ">> ");
    try std.testing.expectEqual(@as(?u32, 9), try src.atomToPos(w_atom));

    try file.delete(3, 6); // delete "hello "
    try std.testing.expectEqual(@as(?u32, 3), try src.atomToPos(w_atom));

    const rendered = try src.render(allocator);
    defer allocator.free(rendered);
    try std.testing.expectEqualStrings(">> world", rendered);

    try file.delete(3, 1); // delete 'w'
    try std.testing.expectEqual(@as(?u32, null), try src.atomToPos(w_atom));
}

test "MemStore enforces unique live paths, no-op edits, and withheld access" {
    const allocator = std.testing.allocator;
    var mem = MemStore.init(allocator);
    defer mem.deinit();

    const f1 = try mem.createFile("a.ki", 0o100644);
    try std.testing.expectError(error.FileExists, mem.createFile("a.ki", 0o100644));

    const seq_before = mem.changeSeq();
    try f1.insert(0, "");
    try f1.delete(0, 0);
    try std.testing.expectEqual(seq_before, mem.changeSeq());

    try mem.setWithheld(f1.id, true);
    try std.testing.expectError(error.AccessDenied, f1.insert(0, "x"));
    try std.testing.expectError(error.AccessDenied, f1.asConst().render(allocator));

    try mem.deleteFile(f1.id);
    // Recreating a path after deletion succeeds.
    const f2 = try mem.createFile("a.ki", 0o100644);
    try std.testing.expect(f2.id != f1.id);
}
