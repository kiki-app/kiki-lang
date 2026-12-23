//! Source text and file-store abstraction.
//!
//! `kiki-lang` talks to files through `FileStore` and `Source` rather than a specific backing
//! repository. Standalone callers (the CLI, tests, external embedders) use the built-in
//! `MemStore`; collaborative hosts supply a `FileStore` adapter backed by their own store.

const std = @import("std");
pub const MemStore = @import("mem_store.zig").MemStore;

pub const FileId = u32;

/// Stable 64-bit byte identity across edits. `root` (0) is the sentinel meaning no position.
pub const Atom = packed struct(u64) {
    event: u32 = 0,
    offset: u32 = 0,

    pub const root: Atom = .{ .event = 0, .offset = 0 };

    pub fn format(self: Atom, writer: *std.Io.Writer) !void {
        try writer.print("{d}.{d}", .{ self.event, self.offset });
    }
};

pub const Error = error{
    OutOfMemory,
    FileNotFound,
    FileExists,
    InvalidPath,
    OutOfBounds,
    AccessDenied,
    StoreError,
};

pub const Run = struct {
    pos: u32,
    bytes: []const u8,
};

/// Stack-allocated run iterator with no heap allocation.
pub const RunIter = struct {
    state: [48]u8 align(8) = undefined,
    next_fn: *const fn (state: *[48]u8) ?Run,

    pub fn next(self: *RunIter) ?Run {
        return self.next_fn(&self.state);
    }
};

pub const FileInfo = struct {
    id: FileId,
    path: []const u8,
    mode: u32 = 0o100644,
    conflict: bool = false,
};

pub const FileTimes = struct {
    id: FileId,
    created_at_ms: ?u64 = null,
    modified_at_ms: ?u64 = null,
};

pub const Change = struct {
    seq: u64,
    kind: Kind,
    file: FileId,
    new_path: []const u8 = "",

    pub const Kind = enum(u8) {
        create_file = 1,
        rename_file = 2,
        delete_file = 3,
        content = 4,
    };
};

pub const FileStore = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        createFile: *const fn (ptr: *anyopaque, path: []const u8, mode: u32) Error!FileId,
        deleteFile: *const fn (ptr: *anyopaque, id: FileId) Error!void,
        renameFile: *const fn (ptr: *anyopaque, id: FileId, new_path: []const u8) Error!void,
        fileExists: *const fn (ptr: *anyopaque, id: FileId) bool,
        listFiles: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator) Error![]FileInfo,
        listFileTimes: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator) Error![]FileTimes,
        changeSeq: *const fn (ptr: *anyopaque) u64,
        changesSince: *const fn (ptr: *anyopaque, since: u64, allocator: std.mem.Allocator) Error![]Change,
        freeChanges: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, changes: []Change) void,

        fileLen: *const fn (ptr: *anyopaque, id: FileId) Error!u32,
        filePath: *const fn (ptr: *anyopaque, id: FileId, allocator: std.mem.Allocator) Error![]u8,
        fileRuns: *const fn (ptr: *anyopaque, id: FileId, start: u32, end: u32) Error!RunIter,
        fileRead: *const fn (ptr: *anyopaque, id: FileId, buf: []u8, start: u32) Error!usize,
        fileCopy: *const fn (ptr: *anyopaque, id: FileId, allocator: std.mem.Allocator, start: u32, end: u32) Error![]u8,
        fileRender: *const fn (ptr: *anyopaque, id: FileId, allocator: std.mem.Allocator) Error![]u8,
        filePosToAtom: *const fn (ptr: *anyopaque, id: FileId, pos: u32) Error!?Atom,
        fileAtomToPos: *const fn (ptr: *anyopaque, id: FileId, atom: Atom) Error!?u32,
        filePosToLine: *const fn (ptr: *anyopaque, id: FileId, pos: u32) Error!u32,
        fileLineToPos: *const fn (ptr: *anyopaque, id: FileId, line: u32) Error!?u32,
        fileContentWithheld: *const fn (ptr: *anyopaque, id: FileId) Error!bool,
        fileInsert: *const fn (ptr: *anyopaque, id: FileId, pos: u32, bytes: []const u8) Error!void,
        fileDelete: *const fn (ptr: *anyopaque, id: FileId, pos: u32, length: u32) Error!void,
    };

    pub fn eql(a: FileStore, b: FileStore) bool {
        return a.ptr == b.ptr and a.vtable == b.vtable;
    }

    pub fn createFile(self: FileStore, path: []const u8, mode: u32) Error!File {
        const id = try self.vtable.createFile(self.ptr, path, mode);
        return .{ .store = self, .id = id };
    }

    pub fn openFile(self: FileStore, id: FileId) Error!File {
        if (!self.vtable.fileExists(self.ptr, id)) return error.FileNotFound;
        return .{ .store = self, .id = id };
    }

    pub fn openFileConst(self: FileStore, id: FileId) Error!Source {
        if (!self.vtable.fileExists(self.ptr, id)) return error.FileNotFound;
        return .{ .store = self, .id = id };
    }

    pub fn deleteFile(self: FileStore, id: FileId) Error!void {
        return self.vtable.deleteFile(self.ptr, id);
    }

    pub fn renameFile(self: FileStore, id: FileId, new_path: []const u8) Error!void {
        return self.vtable.renameFile(self.ptr, id, new_path);
    }

    pub fn listFiles(self: FileStore, allocator: std.mem.Allocator) Error![]FileInfo {
        return self.vtable.listFiles(self.ptr, allocator);
    }

    pub fn listFileTimes(self: FileStore, allocator: std.mem.Allocator) Error![]FileTimes {
        return self.vtable.listFileTimes(self.ptr, allocator);
    }

    pub fn changeSeq(self: FileStore) u64 {
        return self.vtable.changeSeq(self.ptr);
    }

    pub fn changesSince(self: FileStore, since: u64, allocator: std.mem.Allocator) Error![]Change {
        return self.vtable.changesSince(self.ptr, since, allocator);
    }

    pub fn freeChanges(self: FileStore, allocator: std.mem.Allocator, changes: []Change) void {
        self.vtable.freeChanges(self.ptr, allocator, changes);
    }

    /// True when `file` has no recorded edits since `since_seq`, ignoring edits to other files.
    pub fn fileUnchangedSince(self: FileStore, file: FileId, since_seq: u64, allocator: std.mem.Allocator) Error!bool {
        if (self.changeSeq() == since_seq) return true;
        const changes = try self.changesSince(since_seq, allocator);
        defer self.freeChanges(allocator, changes);
        for (changes) |change| {
            if (change.file == file) return false;
        }
        return true;
    }
};

pub const Source = struct {
    store: FileStore,
    id: FileId,

    pub fn len(self: Source) Error!u32 {
        return self.store.vtable.fileLen(self.store.ptr, self.id);
    }

    pub fn path(self: Source, allocator: std.mem.Allocator) Error![]u8 {
        return self.store.vtable.filePath(self.store.ptr, self.id, allocator);
    }

    pub fn runs(self: Source, start: u32, end: u32) Error!RunIter {
        return self.store.vtable.fileRuns(self.store.ptr, self.id, start, end);
    }

    pub fn read(self: Source, buf: []u8, start: u32) Error!usize {
        return self.store.vtable.fileRead(self.store.ptr, self.id, buf, start);
    }

    pub fn copy(self: Source, allocator: std.mem.Allocator, start: u32, end: u32) Error![]u8 {
        return self.store.vtable.fileCopy(self.store.ptr, self.id, allocator, start, end);
    }

    pub fn render(self: Source, allocator: std.mem.Allocator) Error![]u8 {
        return self.store.vtable.fileRender(self.store.ptr, self.id, allocator);
    }

    pub fn posToAtom(self: Source, pos: u32) Error!?Atom {
        return self.store.vtable.filePosToAtom(self.store.ptr, self.id, pos);
    }

    pub fn atomToPos(self: Source, atom: Atom) Error!?u32 {
        return self.store.vtable.fileAtomToPos(self.store.ptr, self.id, atom);
    }

    pub fn posToLine(self: Source, pos: u32) Error!u32 {
        return self.store.vtable.filePosToLine(self.store.ptr, self.id, pos);
    }

    pub fn lineToPos(self: Source, line: u32) Error!?u32 {
        return self.store.vtable.fileLineToPos(self.store.ptr, self.id, line);
    }

    pub fn contentWithheld(self: Source) Error!bool {
        return self.store.vtable.fileContentWithheld(self.store.ptr, self.id);
    }
};

pub const File = struct {
    store: FileStore,
    id: FileId,

    pub fn asConst(self: File) Source {
        return .{ .store = self.store, .id = self.id };
    }

    pub fn len(self: File) Error!u32 {
        return self.asConst().len();
    }

    pub fn path(self: File, allocator: std.mem.Allocator) Error![]u8 {
        return self.asConst().path(allocator);
    }

    pub fn render(self: File, allocator: std.mem.Allocator) Error![]u8 {
        return self.asConst().render(allocator);
    }

    pub fn insert(self: File, pos: u32, bytes: []const u8) Error!void {
        return self.store.vtable.fileInsert(self.store.ptr, self.id, pos, bytes);
    }

    pub fn delete(self: File, pos: u32, length: u32) Error!void {
        return self.store.vtable.fileDelete(self.store.ptr, self.id, pos, length);
    }
};

pub const Cursor = struct {
    source: *const Source,
    start: u32,
    end_pos: u32,
    pos: u32,
    runs: RunIter,
    current: ?Run = null,
    exhausted: bool = false,

    pub fn init(source: *const Source, start: u32, end_pos: u32) !Cursor {
        return .{
            .source = source,
            .start = start,
            .end_pos = end_pos,
            .pos = start,
            .runs = try source.runs(start, end_pos),
        };
    }

    pub fn end(self: *const Cursor) u32 {
        return self.end_pos;
    }

    pub fn byte(self: *Cursor) !?u8 {
        return self.byteAt(self.pos);
    }

    pub fn peekByte(self: *Cursor, ahead: u32) !?u8 {
        const target = std.math.add(u32, self.pos, ahead) catch return null;
        return self.byteAt(target);
    }

    pub fn advance(self: *Cursor, len: u32) void {
        std.debug.assert(self.pos + len <= self.end_pos);
        self.pos += len;
    }

    pub fn byteAt(self: *Cursor, pos: u32) !?u8 {
        if (pos < self.start or pos >= self.end_pos) return null;

        if (self.current) |run| {
            if (runContains(run, pos)) return runByte(run, pos);
            if (pos < run.pos) try self.reset(pos);
        } else if (self.exhausted) {
            try self.reset(pos);
        }

        while (self.runs.next()) |run| {
            self.current = run;
            if (runContains(run, pos)) return runByte(run, pos);
            if (run.pos > pos) return null;
        }

        self.exhausted = true;
        return null;
    }

    pub fn matchAt(self: *Cursor, pos: u32, text: []const u8) !bool {
        if (pos < self.start or pos > self.end_pos) return false;
        if (text.len > self.end_pos - pos) return false;
        for (text, 0..) |expected, offset| {
            const byte_pos = pos + @as(u32, @intCast(offset));
            if (try self.byteAt(byte_pos) != expected) return false;
        }
        return true;
    }

    fn reset(self: *Cursor, pos: u32) !void {
        self.runs = try self.source.runs(pos, self.end_pos);
        self.current = null;
        self.exhausted = false;
    }
};

fn runContains(run: Run, pos: u32) bool {
    return pos >= run.pos and pos < run.pos + @as(u32, @intCast(run.bytes.len));
}

fn runByte(run: Run, pos: u32) u8 {
    return run.bytes[pos - run.pos];
}

test "source atoms roundtrip through mem store file" {
    var store = MemStore.init(std.testing.allocator);
    defer store.deinit();
    const file = try store.createFile("source.ki", 0o100644);
    try file.insert(0, "你好");

    const source = file.asConst();
    const atom = (try source.posToAtom(3)).?;
    try std.testing.expectEqual(@as(?u32, 3), try source.atomToPos(atom));
}

test "source cursor reads across runs" {
    var store = MemStore.init(std.testing.allocator);
    defer store.deinit();
    const file = try store.createFile("source.ki", 0o100644);
    try file.insert(0, "abc");
    try file.insert(1, "XYZ");

    const source = file.asConst();
    var c = try Cursor.init(&source, 1, 5);

    try std.testing.expectEqual(@as(?u8, 'X'), try c.byte());
    try std.testing.expectEqual(@as(?u8, 'Y'), try c.peekByte(1));
    c.advance(2);
    try std.testing.expectEqual(@as(?u8, 'Z'), try c.byte());
    try std.testing.expect(try c.matchAt(1, "XYZb"));
    try std.testing.expectEqual(@as(?u8, null), try c.byteAt(5));

    const text = try source.copy(std.testing.allocator, 1, 5);
    defer std.testing.allocator.free(text);

    try std.testing.expectEqualStrings("XYZb", text);
}

test "source cursor backtracks cleanly and guards overflow" {
    var store = MemStore.init(std.testing.allocator);
    defer store.deinit();
    const file = try store.createFile("cursor.ki", 0o100644);
    try file.insert(0, "ab");
    try file.insert(2, "cd");

    const source = file.asConst();
    var c = try Cursor.init(&source, 0, 4);
    try std.testing.expectEqual(@as(?u8, 'd'), try c.byteAt(3));
    try std.testing.expectEqual(@as(?u8, 'a'), try c.byteAt(0));
    try std.testing.expectEqual(@as(?u8, 'c'), try c.byteAt(2));
    try std.testing.expectEqual(@as(?u8, null), try c.peekByte(std.math.maxInt(u32)));
    try std.testing.expect(!try c.matchAt(3, "de"));
}

test {
    _ = MemStore;
}

/// A module is a file: a page of the workspace, or a file of the system store.
pub const ModuleId = FileId;
pub const no_module: ModuleId = 0;

/// Module ids of system modules (the prelude and std, held in the workspace's system store)
/// carry this bit; every other module id is a file of the workspace store.
pub const system_bit: ModuleId = 1 << 31;

pub fn isSystem(module: ModuleId) bool {
    return module & system_bit != 0;
}

/// A cell's identity: its module and the atom its expression starts at. The runtime carries it
/// as an opaque 128-bit key and reads the module from it to resolve a relative path.
pub const CellId = packed struct(u128) {
    module: ModuleId = no_module,
    atom: Atom = .root,
    _padding: u32 = 0,

    pub const none: CellId = .{};

    pub fn format(self: CellId, writer: *std.Io.Writer) !void {
        try writer.print("{d}.{f}", .{ self.module, self.atom });
    }
};
