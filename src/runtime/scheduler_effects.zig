//! Host environment (`HostEnv`) and built-in effect dispatch: clock, time zones, random keys,
//! env, args, stdin/stdout, path resolution, file/URL reads, file writes, and table mutations.
//!
//! `HostEnv` owns all host callbacks and external process/workspace bindings independently of
//! `Scheduler` and `VM`.

const std = @import("std");
const builtin = @import("builtin");
const bytecode = @import("bytecode.zig");
const key_mod = @import("key.zig");
const obj_mod = @import("object.zig");
const table_ops = @import("table_ops.zig");
const temporal_mod = @import("temporal.zig");
const type_table = @import("type_table.zig");
const value_mod = @import("value.zig");
const vm_mod = @import("vm.zig");
const path_mod = @import("../base/path.zig");
const source_mod = @import("../base/source.zig");
const sym = @import("../base/symbol.zig");

pub const CellId = bytecode.CellId;
pub const key_len = key_mod.len;

/// A raw VM value paired with whether it holds a heap object pointer, so scheduler boundaries
/// cannot dereference a scalar as a durable object.
pub const TaggedBits = struct {
    bits: u64 = 0,
    is_object: bool = false,

    pub fn scalar(bits: u64) TaggedBits {
        return .{ .bits = bits, .is_object = false };
    }

    pub fn init(bits: u64, is_object: bool) TaggedBits {
        return .{ .bits = bits, .is_object = is_object };
    }

    pub fn heapPtr(self: TaggedBits) ?*anyopaque {
        if (!self.is_object or !obj_mod.isHeapBits(self.bits)) return null;
        return obj_mod.ptrFromInt(*anyopaque, self.bits);
    }

    pub fn heapBits(self: TaggedBits) ?u64 {
        if (!self.is_object or !obj_mod.isHeapBits(self.bits)) return null;
        return self.bits;
    }
};

pub const Failure = struct {
    tag: vm_mod.RuntimeError.Tag,
    origin: ?u64 = null,
    payload: [2]TaggedBits = .{ .{}, .{} }, // assert_failed carries (expected, got)
    /// Optional host-supplied detail, owned by the scheduler while the failure is stored.
    message: []const u8 = "",

    pub fn description(self: Failure) []const u8 {
        if (self.message.len != 0) return self.message;
        return vm_mod.RuntimeError.describe(self.tag);
    }
};

/// Picks the innermost stack-frame origin belonging to `cell_id`, so traps inside helper lambdas
/// report at the failing cell's call site while traps inside the cell itself pinpoint the sub-expression.
pub fn cellTraceOrigin(trace: []const vm_mod.TraceFrame, cell_id: CellId) ?u64 {
    for (trace) |frame| {
        if (frame.cell_id == cell_id) return frame.origin;
    }
    return null;
}

/// Unpacks a !host payload record into its {op, payload} strings.
pub fn hostEffectArgs(payload_bits: u64) ?struct { op: []const u8, payload: []const u8 } {
    const record = obj_mod.ptrFromInt(*obj_mod.Record, payload_bits);
    return .{
        .op = record.fieldString("op") orelse return null,
        .payload = record.fieldString("payload") orelse return null,
    };
}

pub const ReadUrlResult = union(enum) {
    pending,
    ready: []const u8,
    failed: ReadFailure,
};

pub const ReadFailure = enum {
    not_found,
    invalid_url,
    forbidden,
    network,
    failed,
};

pub const ReadUrlCallback = *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, uri: []const u8) anyerror!ReadUrlResult;

/// A host-backed value is queried reactively. It may already be ready, still checking, or have
/// reached a terminal unavailable/failed state.
pub const HostResult = union(enum) {
    pending,
    ready: []const u8,
    unavailable: []const u8,
    failed: []const u8,
};

/// How a host call is being used: a `read` is a reactive query the host may serve from a cache
/// keyed by op+payload; an `action` is a task-run side effect that must reach the host every
/// time, so a cached earlier reply for the same key must not satisfy it. Re-polls of an
/// in-flight pending call are reads either way: dedup of concurrent calls stays with the host.
pub const HostCallMode = enum { read, action };

pub const HostCallback = *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, mode: HostCallMode, op: []const u8, payload: []const u8) anyerror!HostResult;

pub const EnvResult = union(enum) {
    missing,
    borrowed: []const u8,
    owned: []u8,
};

pub const EnvCallback = *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, name: []const u8) anyerror!EnvResult;

/// The host's wall clock, microseconds since the Unix epoch (UTC). Backs !today and !now;
/// a host that supplies no clock leaves those effects unhandled.
pub const ClockCallback = *const fn (context: ?*anyopaque) i64;

/// Sixty-four random bits from the host. Backs !new-key when the scheduler has no `Io` to draw
/// from (for example on a freestanding target); until installed, the effect stays unhandled.
pub const RandomCallback = *const fn (context: ?*anyopaque) u64;

/// Resolves an IANA zone name ("Asia/Tokyo") to a host rule table. `HostEnv` copies what it
/// caches, so the callback's storage only needs to live for the call. A host without zone data
/// returns null and named document zones degrade to UTC.
pub const ResolveZoneCallback = *const fn (context: ?*anyopaque, name: []const u8) ?temporal_mod.Zone;

pub const TableMutation = struct {
    /// The task cell performing the mutation. A host that applies it asynchronously resumes
    /// this cell with the result, whichever activation or resumed run produced the request.
    producer: CellId,
    kind: Kind,
    target: *obj_mod.Table,
    rows: *obj_mod.ObjectHeader,
    row_type: type_table.TypeId,
    /// Update only: the closed partial record broadcast over the selected rows.
    patch: ?*obj_mod.Record = null,

    pub const Kind = enum { insert, delete, update };
};

/// Structural writes cross one host boundary. The language owns the typed request; a Workspace
/// applies it to its repository, while an editor host may apply the same plan as one undoable
/// transaction. An asynchronous host parks the task until that transaction reports its result.
pub const TableMutationResult = union(enum) {
    applied,
    pending,
    /// Optional user-facing detail ("that file already exists"). Static or executor-owned
    /// text; the failure path copies what it keeps.
    rejected: ?[]const u8,
};

pub const TableMutationCallback = *const fn (context: ?*anyopaque, mutation: TableMutation) anyerror!TableMutationResult;

/// How a pending mutation ended: applied, or rejected with the executor's reason when it has one.
pub const TableMutationOutcome = union(enum) {
    applied,
    rejected: ?[]const u8,
};

/// What the embedding host answers for a running workspace: reads of urls and mounted files,
/// `!host` capability calls, and table writes it wants to stage itself. Each capability is
/// optional. They travel as one value with one context because a host that runs several
/// documents on one scheduler has to name the document it is running for, and must be able to
/// do that, and undo it, in one step.
pub const Host = struct {
    context: ?*anyopaque = null,
    read_url: ?ReadUrlCallback = null,
    /// Workspace-relative root prefixes (e.g. `"doc"`, `"std"`) served read-only through
    /// `read_url` when absent from the file store.
    mounted_roots: []const []const u8 = &.{},
    call: ?HostCallback = null,
    /// Null leaves table writes to the workspace's own executor, which applies them directly.
    mutate_table: ?TableMutationCallback = null,
};

/// Interaction state captured by the host at one task invocation. The source identifies a
/// literal/query lineage; row keys are opaque identities from any rendered preserving projection.
pub const TableSelection = struct {
    source: obj_mod.TableSource = .none,
    row_keys: []const u64 = &.{},
};

pub const OwnedTableSelection = struct {
    source: obj_mod.TableSource,
    row_keys: []u64,
};

pub const TaskContext = struct {
    table_selection: ?TableSelection = null,
};

/// The effects the scheduler answers itself. A reactive run and a task each switch over
/// every one, so a new built-in gets an answer or a stated refusal in both. Their
/// signatures, as source may perform them, are declared in compiler/builtin_effects.zig.
pub const Builtin = enum {
    host,
    read,
    env,
    args,
    stdin,
    today,
    now,
    resolve,
    new_key,
    write,
    stdout,
    list_files,
    search_files,
    host_table,
    table_insert,
    table_update,
    table_delete,
    table_selection,
    reset_state,
    assert_failed,

    pub fn symbol(self: Builtin) sym.Symbol {
        return switch (self) {
            .host => .host,
            .read => .read,
            .env => .env,
            .args => .args,
            .stdin => .stdin,
            .today => .today,
            .now => .now,
            .resolve => .resolve,
            .new_key => .@"new-key",
            .write => .write,
            .stdout => .stdout,
            .list_files => .@"list-files",
            .search_files => .@"search-files",
            .host_table => .@"host-table",
            .table_insert => .@"table-insert",
            .table_update => .@"table-update",
            .table_delete => .@"table-delete",
            .table_selection => .@"table-selection",
            .reset_state => .@"reset-state",
            .assert_failed => .@"assert-failed",
        };
    }

    pub fn of(effect_id: u64) ?Builtin {
        inline for (comptime std.enums.values(Builtin)) |effect| {
            if (effect_id == effect.symbol().value()) return effect;
        }
        return null;
    }
};

/// Host-provided external services (filesystem/repo, clock, zones, randomness, stdio, env,
/// host gateway, and table mutation executor) cleanly separated from the reactive dataflow graph.
pub const HostEnv = struct {
    io: ?std.Io = null,
    repo: ?source_mod.FileStore = null,
    /// The repo modules compile from, which may differ from the io repo (`Workspace.setIoRepo`):
    /// a cell's module id is a file of this repo, and its path is where a relative path the
    /// cell writes counts from.
    module_repo: ?source_mod.FileStore = null,
    host: Host = .{},
    /// The workspace's own table-write executor, used when the host stages none.
    table_executor: ?TableMutationCallback = null,
    table_executor_context: ?*anyopaque = null,
    print_sink: ?*std.Io.Writer = null,
    stdin_source: ?*std.Io.Reader = null,
    process_args: []const []const u8 = &.{},
    env_callback: ?EnvCallback = null,
    env_context: ?*anyopaque = null,
    clock_callback: ?ClockCallback = null,
    clock_context: ?*anyopaque = null,
    random_callback: ?RandomCallback = null,
    random_context: ?*anyopaque = null,
    /// The host's local time zone: `!today`'s day boundary and the default presentation zone
    /// for display formatting. Transition storage belongs to whoever set it (host lifetime).
    host_zone: temporal_mod.Zone = .utc,
    resolve_zone_callback: ?ResolveZoneCallback = null,
    resolve_zone_context: ?*anyopaque = null,
    /// Named zones resolved through the host, keyed by IANA name; names and transition tables
    /// are owned copies. Resolution happens on the mutable compile path, so const display reads
    /// stay pure lookups.
    named_zones: std.StringHashMapUnmanaged(temporal_mod.Zone) = .empty,

    pub fn deinit(self: *HostEnv, allocator: std.mem.Allocator) void {
        var zone_it = self.named_zones.iterator();
        while (zone_it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.transitions);
        }
        self.named_zones.deinit(allocator);
    }

    pub fn mutateTable(self: *const HostEnv, mutation: TableMutation) ?(anyerror!TableMutationResult) {
        if (self.host.mutate_table) |callback| return callback(self.host.context, mutation);
        const callback = self.table_executor orelse return null;
        return callback(self.table_executor_context, mutation);
    }

    pub fn setTableExecutor(self: *HostEnv, callback: TableMutationCallback, context: ?*anyopaque) void {
        self.table_executor = callback;
        self.table_executor_context = context;
    }

    pub fn setEnvCallback(self: *HostEnv, callback: ?EnvCallback, context: ?*anyopaque) void {
        self.env_callback = callback;
        self.env_context = context;
    }

    pub fn setClockCallback(self: *HostEnv, callback: ?ClockCallback, context: ?*anyopaque) void {
        self.clock_callback = callback;
        self.clock_context = context;
    }

    pub fn setRandomCallback(self: *HostEnv, callback: ?RandomCallback, context: ?*anyopaque) void {
        self.random_callback = callback;
        self.random_context = context;
    }

    pub fn setResolveZoneCallback(self: *HostEnv, callback: ?ResolveZoneCallback, context: ?*anyopaque) void {
        self.resolve_zone_callback = callback;
        self.resolve_zone_context = context;
    }

    pub fn setHost(self: *HostEnv, host: Host) Host {
        const previous = self.host;
        self.host = host;
        return previous;
    }

    /// Whether !new-key can be served: an installed callback wins, else the host `Io`.
    pub fn hasRandom(self: *const HostEnv) bool {
        return self.random_callback != null or self.io != null;
    }

    pub fn randomBits(self: *const HostEnv) !u64 {
        if (self.random_callback) |callback| return callback(self.random_context);
        const io = self.io orelse return error.NoRandom;
        var bytes: [8]u8 = undefined;
        io.random(&bytes);
        return std.mem.readInt(u64, &bytes, .little);
    }

    /// A fresh row key from the host's randomness; also what insert writes into an omitted key.
    pub fn newKey(self: *const HostEnv) ![key_mod.len]u8 {
        return key_mod.format(.{ try self.randomBits(), try self.randomBits() });
    }

    /// Resolves and caches a named zone through the host. A miss (no callback or a name the
    /// host does not know) caches nothing, so display falls back to UTC.
    pub fn ensureZoneResolved(self: *HostEnv, allocator: std.mem.Allocator, name: []const u8) !void {
        if (self.named_zones.contains(name)) return;
        const callback = self.resolve_zone_callback orelse return;
        const resolved = callback(self.resolve_zone_context, name) orelse return;
        const owned_name = try allocator.dupe(u8, name);
        errdefer allocator.free(owned_name);
        const owned_transitions = try allocator.dupe(temporal_mod.Zone.Transition, resolved.transitions);
        errdefer allocator.free(owned_transitions);
        try self.named_zones.put(allocator, owned_name, .{
            .base_offset_us = resolved.base_offset_us,
            .transitions = owned_transitions,
        });
    }

    pub fn zoneForName(self: *const HostEnv, name: []const u8) ?temporal_mod.Zone {
        return self.named_zones.get(name);
    }

    /// Registers a host-provided named zone for hosts without a synchronous resolve callback.
    /// Re-registration replaces the rules.
    pub fn registerNamedZone(self: *HostEnv, allocator: std.mem.Allocator, name: []const u8, zone: temporal_mod.Zone) !void {
        const owned_transitions = try allocator.dupe(temporal_mod.Zone.Transition, zone.transitions);
        errdefer allocator.free(owned_transitions);
        const owned: temporal_mod.Zone = .{
            .base_offset_us = zone.base_offset_us,
            .transitions = owned_transitions,
        };
        if (self.named_zones.getPtr(name)) |existing| {
            allocator.free(existing.transitions);
            existing.* = owned;
            return;
        }
        const owned_name = try allocator.dupe(u8, name);
        errdefer allocator.free(owned_name);
        try self.named_zones.put(allocator, owned_name, owned);
    }

    pub fn hasClock(self: *const HostEnv, pinned_day: ?i64) bool {
        return self.clock_callback != null or pinned_day != null;
    }

    pub fn todayFor(self: *const HostEnv, pinned_day: ?i64) ?i64 {
        if (pinned_day) |days| return days;
        const callback = self.clock_callback orelse return null;
        return temporal_mod.timestampDate(callback(self.clock_context), self.host_zone);
    }

    pub fn readToday(self: *const HostEnv, pinned_day: ?i64) !u64 {
        if (pinned_day) |days| return @bitCast(days);
        const callback = self.clock_callback orelse return error.NoClock;
        return @bitCast(temporal_mod.timestampDate(callback(self.clock_context), self.host_zone));
    }

    pub fn readNow(self: *const HostEnv, pinned_day: ?i64) !u64 {
        if (pinned_day) |days| return @bitCast(temporal_mod.instantFrom(days, 0, self.host_zone));
        const callback = self.clock_callback orelse return error.NoClock;
        return @bitCast(callback(self.clock_context));
    }

    pub fn readStdin(self: *const HostEnv, fiber_heap: std.mem.Allocator) !u64 {
        const reader = self.stdin_source orelse return error.NoStdin;
        const raw = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => return 0,
            else => return error.ReadFailed,
        };
        const line = std.mem.trimEnd(u8, raw, "\r\n");
        const string = try obj_mod.StringObject.init(fiber_heap, line);
        return value_mod.boxOptionalValue(fiber_heap, .string, obj_mod.Value.fromObject(string));
    }

    pub fn readArgs(self: *const HostEnv, fiber_heap: std.mem.Allocator) !u64 {
        const vec = try obj_mod.Vector.initFlatString(fiber_heap, self.process_args);
        return obj_mod.intFromPtr(vec);
    }

    pub fn readEnv(self: *const HostEnv, allocator: std.mem.Allocator, fiber_heap: std.mem.Allocator, payload: u64) !u64 {
        const name = obj_mod.ptrFromInt(*obj_mod.StringObject, payload).asSlice();
        const callback = self.env_callback orelse return 0;
        switch (try callback(self.env_context, allocator, name)) {
            .missing => return 0,
            .borrowed => |env_value| return boxEnvValue(fiber_heap, env_value),
            .owned => |env_value| {
                defer allocator.free(env_value);
                return boxEnvValue(fiber_heap, env_value);
            },
        }
    }

    pub fn readNewKey(self: *const HostEnv, fiber_heap: std.mem.Allocator) !u64 {
        const text = try self.newKey();
        const string = try obj_mod.StringObject.init(fiber_heap, &text);
        return obj_mod.intFromPtr(string);
    }

    pub fn hostCall(
        self: *const HostEnv,
        allocator: std.mem.Allocator,
        mode: HostCallMode,
        op: []const u8,
        payload: []const u8,
    ) !HostResult {
        const callback = self.host.call orelse
            return .{ .unavailable = "Host capability is unavailable" };
        return callback(self.host.context, allocator, mode, op, payload);
    }

    pub fn readUrl(self: *const HostEnv, allocator: std.mem.Allocator, uri: []const u8) !ReadUrlResult {
        const callback = self.host.read_url orelse return .{ .failed = .failed };
        return try callback(self.host.context, allocator, uri);
    }

    pub fn isReadUrl(self: *const HostEnv, path: []const u8) bool {
        if (std.mem.startsWith(u8, path, "http://") or std.mem.startsWith(u8, path, "https://")) return true;
        return self.isMountedPath(path);
    }

    /// Whether `path` lies under one of the host's configured read-only `mounted_roots`.
    pub fn isMountedPath(self: *const HostEnv, path: []const u8) bool {
        for (self.host.mounted_roots) |root| {
            if (isRootPath(path, root)) return true;
        }
        return false;
    }

    /// Reads a mounted file the repo does not hold through the host's read gateway. Null when
    /// the path is not mounted content or no gateway is installed. Ready bytes are borrowed.
    pub fn readMountedFile(self: *const HostEnv, allocator: std.mem.Allocator, path: []const u8) !?ReadUrlResult {
        if (self.host.read_url == null or !self.isMountedPath(path)) return null;
        return try self.readUrl(allocator, path);
    }

    /// The workspace path that `path`, written by the cell at `cell_id`, names: `./x` and
    /// `../x` count from the cell's page (path.zig). Null when a relative path has no page to
    /// count from (a system module's own cell) or climbs above the workspace. Owned.
    pub fn resolveCellPath(self: *const HostEnv, allocator: std.mem.Allocator, cell_id: CellId, path: []const u8) !?[]u8 {
        if (!path_mod.isRelative(path)) {
            if (std.mem.find(u8, path, "://") != null) return try allocator.dupe(u8, path);
            return path_mod.resolve(allocator, "", path) catch |err| switch (err) {
                error.EscapesWorkspace => null,
                error.OutOfMemory => error.OutOfMemory,
            };
        }
        const module = @as(source_mod.CellId, @bitCast(cell_id)).module;
        if (source_mod.isSystem(module)) return null;
        const repo = self.module_repo orelse self.repo orelse return null;
        const infos = try repo.listFiles(allocator);
        defer allocator.free(infos);
        const base = for (infos) |info| {
            if (info.id == module) break info.path;
        } else return null;
        return path_mod.resolve(allocator, base, path) catch |err| switch (err) {
            error.EscapesWorkspace => null,
            error.OutOfMemory => error.OutOfMemory,
        };
    }

    pub fn resolveFile(allocator: std.mem.Allocator, repo: source_mod.FileStore, path: []const u8) !?source_mod.FileId {
        const infos = try repo.listFiles(allocator);
        defer allocator.free(infos);
        for (infos) |info| {
            if (std.mem.eql(u8, info.path, path)) return info.id;
        }
        return null;
    }

    /// On the CLI the working directory is the workspace: a file the repo does not hold is read
    /// from disk at its path and seeded into the repo, for `!read` and `import` alike. Null when
    /// there is no host file system or nothing at the path.
    pub fn bridgeFile(self: *const HostEnv, allocator: std.mem.Allocator, repo: source_mod.FileStore, path: []const u8) !?source_mod.FileId {
        if (comptime builtin.target.os.tag == .freestanding) return null;
        const io = self.io orelse return null;
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.IsDir => return null,
            else => return err,
        };
        defer allocator.free(data);
        const file = try repo.createFile(path, 0o100644);
        try file.insert(0, data);
        return file.id;
    }

    pub fn readFileBlob(
        self: *const HostEnv,
        allocator: std.mem.Allocator,
        repo: source_mod.FileStore,
        cell_id: CellId,
        fiber_heap: std.mem.Allocator,
        payload: u64,
    ) !u64 {
        const written = obj_mod.ptrFromInt(*obj_mod.StringObject, payload).asSlice();
        const path = (try self.resolveCellPath(allocator, cell_id, written)) orelse return error.FileNotFound;
        defer allocator.free(path);
        const file_id = (try resolveFile(allocator, repo, path)) orelse
            (try self.bridgeFile(allocator, repo, path)) orelse return error.FileNotFound;
        const const_file = try repo.openFileConst(file_id);
        const content = try const_file.render(allocator);
        defer allocator.free(content);
        return obj_mod.intFromPtr(try obj_mod.StringObject.init(fiber_heap, content));
    }

    /// Services a !write effect: the payload is a {path, data} record (unpacked by field
    /// name), written to the workspace FileStore and mirrored to disk when host `Io` is attached.
    /// Resumes void.
    pub fn performWrite(
        self: *const HostEnv,
        allocator: std.mem.Allocator,
        repo: source_mod.FileStore,
        cell_id: CellId,
        payload: u64,
    ) !u64 {
        const record = obj_mod.ptrFromInt(*obj_mod.Record, payload);
        const data_slice = record.fieldString("data") orelse return error.WriteFailed;
        const path_slice = (try self.resolveCellPath(allocator, cell_id, record.fieldString("path") orelse return error.WriteFailed)) orelse
            return error.WriteFailed;
        defer allocator.free(path_slice);
        if (std.mem.find(u8, path_slice, "://") != null) return error.WriteFailed;
        if (try resolveFile(allocator, repo, path_slice)) |file_id| {
            const file = try repo.openFile(file_id);
            const len = try file.len();
            if (len > 0) try file.delete(0, len);
            try file.insert(0, data_slice);
        } else {
            const file = try repo.createFile(path_slice, 0o100644);
            try file.insert(0, data_slice);
        }
        try self.flushToDisk(allocator, path_slice, data_slice);
        return 0;
    }

    pub fn writeStdoutLine(self: *const HostEnv, line: []const u8) !void {
        if (self.print_sink) |sink| {
            try sink.writeAll(line);
            try sink.writeByte('\n');
        }
    }

    /// The reply to a built-in effect answered on the spot from `HostEnv`, with no parking and
    /// no dependency bookkeeping of its own; null when `effect` is not one or its source is absent.
    pub fn immediateReply(
        self: *const HostEnv,
        allocator: std.mem.Allocator,
        cell_id: CellId,
        pinned_day: ?i64,
        fiber_heap: std.mem.Allocator,
        effect: Builtin,
        payload: u64,
    ) ?anyerror!u64 {
        switch (effect) {
            .args => return self.readArgs(fiber_heap),
            .env => return self.readEnv(allocator, fiber_heap, payload),
            .resolve => return self.readResolvedPath(allocator, cell_id, fiber_heap, payload),
            .new_key => if (self.hasRandom()) return self.readNewKey(fiber_heap),
            .today => if (self.hasClock(pinned_day)) return self.readToday(pinned_day),
            .now => if (self.hasClock(pinned_day)) return self.readNow(pinned_day),
            else => {},
        }
        return null;
    }

    fn readResolvedPath(self: *const HostEnv, allocator: std.mem.Allocator, cell_id: CellId, fiber_heap: std.mem.Allocator, payload: u64) !u64 {
        const written = obj_mod.ptrFromInt(*obj_mod.StringObject, payload).asSlice();
        const path = (try self.resolveCellPath(allocator, cell_id, written)) orelse return error.FileNotFound;
        defer allocator.free(path);
        return obj_mod.intFromPtr(try obj_mod.StringObject.init(fiber_heap, path));
    }

    /// When host `Io` is attached, mirrors a store write to disk via a temp file and atomic rename.
    /// Without `Io` (e.g. freestanding hosts), the write stays in the `FileStore`.
    fn flushToDisk(self: *const HostEnv, allocator: std.mem.Allocator, path: []const u8, data: []const u8) !void {
        if (comptime builtin.target.os.tag == .freestanding) return;
        const io = self.io orelse return;
        const tmp = try allocator.print("{s}.tmp", .{path});
        defer allocator.free(tmp);
        const cwd = std.Io.Dir.cwd();
        try cwd.writeFile(io, .{ .sub_path = tmp, .data = data });
        errdefer cwd.deleteFile(io, tmp) catch {};
        try cwd.rename(tmp, cwd, path, io);
    }
};

pub fn isRootPath(path: []const u8, root: []const u8) bool {
    const relative = if (std.mem.startsWith(u8, path, "/")) path[1..] else path;
    return std.mem.startsWith(u8, relative, root) and relative.len > root.len and relative[root.len] == '/';
}

fn boxEnvValue(fiber_heap: std.mem.Allocator, env_value: []const u8) !u64 {
    const string = try obj_mod.StringObject.init(fiber_heap, env_value);
    return value_mod.boxOptionalValue(fiber_heap, .string, obj_mod.Value.fromObject(string));
}

pub fn unpackTableMutation(producer: CellId, effect_id: u64, payload: u64) !TableMutation {
    if (!obj_mod.isHeapBits(payload)) return error.TableMutationFailed;
    const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, payload);
    if (header.type_tag != .record) return error.TableMutationFailed;
    const record = @as(*obj_mod.Record, @ptrCast(@alignCast(header)));
    const target_val = record.fieldValue("target") orelse return error.TableMutationFailed;
    if (!obj_mod.isHeapBits(target_val.bits)) return error.TableMutationFailed;
    const target_hdr = @as(*obj_mod.ObjectHeader, @ptrCast(@alignCast(target_val.asObject())));
    if (target_hdr.type_tag != .table) return error.TableMutationFailed;
    const target: *obj_mod.Table = @ptrCast(@alignCast(target_hdr));

    const rows_val = record.fieldValue("rows") orelse return error.TableMutationFailed;
    if (!obj_mod.isHeapBits(rows_val.bits)) return error.TableMutationFailed;
    const rows: *obj_mod.ObjectHeader = @ptrCast(@alignCast(rows_val.asObject()));

    const row_type_val = record.fieldValue("row-type") orelse return error.TableMutationFailed;
    if (row_type_val.asInt() < 0 or row_type_val.asInt() > std.math.maxInt(u32)) return error.TableMutationFailed;
    const row_type: type_table.TypeId = @fromBackingInt(@as(u32, @intCast(row_type_val.asInt())));

    var patch: ?*obj_mod.Record = null;
    if (record.fieldValue("patch")) |patch_val| {
        if (!obj_mod.isHeapBits(patch_val.bits)) return error.TableMutationFailed;
        const patch_hdr = @as(*obj_mod.ObjectHeader, @ptrCast(@alignCast(patch_val.asObject())));
        if (patch_hdr.type_tag != .record) return error.TableMutationFailed;
        patch = @ptrCast(@alignCast(patch_hdr));
    }

    const kind: TableMutation.Kind = if (effect_id == sym.Symbol.@"table-insert".value())
        .insert
    else if (effect_id == sym.Symbol.@"table-update".value())
        .update
    else
        .delete;
    if (kind == .update and patch == null) return error.TableMutationFailed;
    return .{
        .producer = producer,
        .kind = kind,
        .target = target,
        .rows = rows,
        .row_type = row_type,
        .patch = patch,
    };
}

/// Projects captured interaction keys onto the target value at the moment the task asks.
/// A different or identity-less source produces the typed empty table; matching rows retain
/// target order and all target column metadata through the ordinary compact kernel.
pub fn performTableSelection(
    fiber_heap: std.mem.Allocator,
    payload: u64,
    selection: *const OwnedTableSelection,
) !u64 {
    if (!obj_mod.isHeapBits(payload)) return error.InvalidTableSelection;
    const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, payload);
    if (header.type_tag != .table) return error.InvalidTableSelection;
    const target: *obj_mod.Table = @ptrCast(@alignCast(header));

    var selected_keys = std.AutoHashMap(u64, void).init(fiber_heap);
    defer selected_keys.deinit();
    const same_source = target.source.isSelector() and selection.source.isSelector() and
        target.source.sameTarget(selection.source);
    if (same_source) {
        for (selection.row_keys) |key| try selected_keys.put(key, {});
    }

    const row_count = std.math.cast(u32, target.row_count) orelse return error.InvalidTableSelection;
    const mask_vector = try obj_mod.Vector.initFlat(fiber_heap, .boolean, row_count);
    for (0..target.row_count) |row| {
        const key = target.rowKey(row);
        if (!selected_keys.contains(key)) continue;
        mask_vector.dataPtr(u64)[row / 64] |= @as(u64, 1) << @as(u6, @intCast(row % 64));
    }
    const mask = try obj_mod.Column.fromVector(fiber_heap, mask_vector);
    defer obj_mod.release(mask, fiber_heap);
    return obj_mod.intFromPtr(try table_ops.compactTable(fiber_heap, target, mask));
}
