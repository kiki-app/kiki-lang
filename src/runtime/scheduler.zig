//! Cooperative reactive dataflow scheduler.
//!
//! Dependencies are derived from prototype slot reads/writes. Byte-equal prototype updates keep
//! running fibers alive, and equal slot writes skip bumping versions so downstream cells do not
//! re-run. Single-threaded: all entry points execute on the host thread while fibers are suspended.

const std = @import("std");
const scheduler_reads = @import("scheduler_reads.zig");
const scheduler_tasks = @import("scheduler_tasks.zig");
const scheduler_params = @import("scheduler_params.zig");
const scheduler_effects = @import("scheduler_effects.zig");
const vm_mod = @import("vm.zig");
const VM = vm_mod.VM;
pub const Fiber = vm_mod.Fiber;
pub const FiberTree = @import("fiber_tree.zig").FiberTree;
const bytecode = @import("bytecode.zig");
const Prototype = bytecode.Prototype;
const obj_mod = @import("object.zig");
const value_mod = @import("value.zig");
const source_mod = @import("../base/source.zig");
const type_table = @import("type_table.zig");
const value_format = @import("value_format.zig");
const FilesTables = @import("files_tables.zig");
const HostTables = @import("host_tables.zig");
const page_memory_mod = @import("page_memory.zig");
pub const PageMemory = page_memory_mod.PageMemory;

pub const ParamStore = scheduler_params.ParamStore;
pub const ParamSubmitResult = scheduler_params.ParamSubmitResult;
pub const ParamDraft = scheduler_params.ParamDraft;
pub const OwnedParamDraft = scheduler_params.OwnedParamDraft;
pub const ParamDecoration = scheduler_params.ParamDecoration;
pub const ParamKey = scheduler_params.ParamKey;
pub const ParamInvalidation = scheduler_params.ParamInvalidation;

pub const HostEnv = scheduler_effects.HostEnv;
pub const ReadUrlResult = scheduler_effects.ReadUrlResult;
pub const ReadFailure = scheduler_effects.ReadFailure;
pub const ReadUrlCallback = scheduler_effects.ReadUrlCallback;
pub const HostResult = scheduler_effects.HostResult;
pub const HostCallMode = scheduler_effects.HostCallMode;
pub const HostCallback = scheduler_effects.HostCallback;
pub const EnvResult = scheduler_effects.EnvResult;
pub const EnvCallback = scheduler_effects.EnvCallback;
pub const ClockCallback = scheduler_effects.ClockCallback;
pub const RandomCallback = scheduler_effects.RandomCallback;
pub const ResolveZoneCallback = scheduler_effects.ResolveZoneCallback;
pub const TableMutation = scheduler_effects.TableMutation;
pub const TableMutationResult = scheduler_effects.TableMutationResult;
pub const TableMutationCallback = scheduler_effects.TableMutationCallback;
pub const TableMutationOutcome = scheduler_effects.TableMutationOutcome;
pub const Host = scheduler_effects.Host;
pub const TableSelection = scheduler_effects.TableSelection;
pub const OwnedTableSelection = scheduler_effects.OwnedTableSelection;
pub const TaskContext = scheduler_effects.TaskContext;
pub const unpackTableMutation = scheduler_effects.unpackTableMutation;
pub const performTableSelection = scheduler_effects.performTableSelection;

pub const SourceTracker = scheduler_reads.SourceTracker;
pub const SourceKey = scheduler_reads.SourceKey;
pub const SourceRead = scheduler_reads.SourceRead;

pub const CellId = bytecode.CellId;

pub const Priority = enum { low, high };

pub const TaggedBits = scheduler_effects.TaggedBits;
pub const Failure = scheduler_effects.Failure;
pub const cellTraceOrigin = scheduler_effects.cellTraceOrigin;

pub const TaskRunner = scheduler_tasks.TaskRunner;
pub const RunPlan = scheduler_tasks.RunPlan;
pub const RunTaskResult = scheduler_tasks.RunTaskResult;

pub const CellStatus = union(enum) {
    pending,
    running,
    completed: u64,
    failed: Failure,
    blocked: CellId,
    awaiting_input,
};

pub const StatusCallback = *const fn (context: ?*anyopaque, cell_id: CellId, status: CellStatus) void;

pub const HostCollection = HostTables.Collection;
pub const SearchRequest = FilesTables.SearchRequest;
pub const SearchResultRow = FilesTables.SearchResultRow;
pub const SearchFilesCallback = FilesTables.SearchFilesCallback;

/// Pull-side view of a cell for display: value is the last committed value (kept while
/// stale or re-running, so the host can grey it out instead of blanking the cell).
pub const CellView = struct {
    value: ?u64,
    state: State,
    version: u64 = 0,

    pub const State = enum { fresh, stale, running, failed, blocked };
};

pub const ExternalValueState = enum {
    checking,
    unavailable,
    failed,
};

/// Borrowed description of a cell waiting on a host-backed value. Embedders render this state;
/// all lifecycle ownership stays in the scheduler.
pub const ExternalHostRead = struct {
    op: []const u8,
    payload: []const u8,
    state: ExternalValueState,
    message: []const u8,
};

const slice_size: usize = 100;

/// A computable unit that returns a value.
pub const Cell = struct {
    /// Reactive cell evaluation lifecycle state.
    pub const EvalState = union(enum) {
        stale,
        running,
        /// Parked waiting on a slot to commit.
        waiting_slot: u16,
        /// Parked waiting on an external URL or host read (always holds a live fiber).
        waiting_external: ExternalRead,
        /// Dirty and blocked on an upstream failed or blocked cell.
        blocked,
        fresh,
        /// Reactive evaluation failed. `stale` is true when an upstream change invalidated it
        /// and it is awaiting re-execution while retaining the previous failure for display.
        failed: struct {
            failure: Failure,
            stale: bool = false,
        },
    };

    proto: *Prototype,
    eval: FiberTree = .{},
    state: EvalState = .stale,
    value: ?TaggedBits = null,
    /// Warnings the run that produced `value` left, such as lines a read set aside.
    notes: std.ArrayList(vm_mod.Note) = .empty,
    /// The value's generation, from the scheduler's `value_generation`: never reused, so a
    /// host can key derived state (embedded views, measured heights, a value it holds while the
    /// cell is uncompiled) on (cell, version) across edits, reinstalls and removals.
    version: u64 = 0,
    queued: bool = false,
    priority: Priority = .low,
    input_versions: []u64 = &.{},
    start_versions: []u64 = &.{},
    /// The slot reads the last committed run actually performed beyond the declared
    /// read_slots (closure-carried reads), each with the version it read at. They register
    /// the cell as a reader for invalidation and gate the skip-recommit fast path.
    recorded_reads: []RecordedRead = &.{},
    /// What the last committed run read outside the slot graph, each at the version it read.
    /// A source that moves re-fires its readers, and a run that finds every one unmoved skips.
    source_reads: std.ArrayList(SourceRead) = .empty,
    /// The day `set today` pins this cell's `!today` and `!now` to; null reads the host clock.
    clock: struct {
        pinned: ?i64 = null,
        committed: ?i64 = null,
        start: ?i64 = null,
    } = .{},
    /// Output and failure of the last explicitly forced task. Separate from reactive `state.failed`
    /// so an action can fail without invalidating or discarding its cell's committed UI value.
    task: struct {
        output: std.ArrayList(u8) = .empty,
        failure: ?Failure = null,
    } = .{},
    module: source_mod.ModuleId = 0,

    pub fn isDirty(self: Cell) bool {
        return switch (self.state) {
            .fresh => false,
            .failed => |f| f.stale,
            else => true,
        };
    }

    pub fn failureValue(self: Cell) ?Failure {
        return switch (self.state) {
            .failed => |f| f.failure,
            else => null,
        };
    }

    pub fn waitingSlot(self: Cell) ?u16 {
        return switch (self.state) {
            .waiting_slot => |slot| slot,
            else => null,
        };
    }

    pub fn externalRead(self: Cell) ?ExternalRead {
        return switch (self.state) {
            .waiting_external => |read| read,
            else => null,
        };
    }

    pub fn externalReadPtr(self: *Cell) ?*ExternalRead {
        return switch (self.state) {
            .waiting_external => |*read| read,
            else => null,
        };
    }
};

const RecordedRead = struct {
    slot: u16,
    version: u64,
};

const ExternalRead = struct {
    fiber: *Fiber,
    /// The url for a read wait; the payload for a host wait.
    uri: []u8,
    /// Set for a !host wait: the operation name; uri then holds the payload.
    host_op: ?[]u8 = null,
    /// Set for a !host-table wait: the collection whose typed table the reply bytes build.
    collection: ?u32 = null,
    state: ExternalValueState = .checking,
    message: []const u8 = "",
};

/// Scheduler-only metadata for a slot in the dataflow graph. The hot value/version/ready/
/// is_object fields live once in `Scheduler.slot_values` (borrowed directly by `VM.slots`).
const SlotMeta = struct {
    hash: u64 = 0,
    writer: ?CellId = null,
    readers: std.ArrayList(CellId) = .empty,
    /// Cells whose running fiber suspended on a load of this slot while it was unready;
    /// woken (value injected, re-enqueued) when the slot commits.
    waiters: std.ArrayList(CellId) = .empty,
};

const Queue = struct {
    items: std.ArrayList(CellId) = .empty,
    head: usize = 0,

    fn ensureUnusedCapacity(self: *Queue, allocator: std.mem.Allocator, additional: usize) !void {
        try self.items.ensureUnusedCapacity(allocator, additional);
    }

    fn pushAssumeCapacity(self: *Queue, id: CellId) void {
        self.items.appendAssumeCapacity(id);
    }

    fn push(self: *Queue, allocator: std.mem.Allocator, id: CellId) !void {
        try self.items.append(allocator, id);
    }

    fn pop(self: *Queue) ?CellId {
        if (self.head >= self.items.items.len) {
            self.items.clearRetainingCapacity();
            self.head = 0;
            return null;
        }
        const id = self.items.items[self.head];
        self.head += 1;
        if (self.head == self.items.items.len) {
            self.items.clearRetainingCapacity();
            self.head = 0;
        } else if (self.head >= 64 and self.head * 2 >= self.items.items.len) {
            const remaining = self.items.items.len - self.head;
            std.mem.copyForwards(CellId, self.items.items[0..remaining], self.items.items[self.head..]);
            self.items.shrinkRetainingCapacity(remaining);
            self.head = 0;
        }
        return id;
    }

    fn len(self: *const Queue) usize {
        return self.items.items.len - self.head;
    }

    fn deinit(self: *Queue, allocator: std.mem.Allocator) void {
        self.items.deinit(allocator);
    }
};

pub const Scheduler = struct {
    allocator: std.mem.Allocator,
    vm: VM,
    cells: std.AutoHashMap(CellId, Cell),
    /// Imperative task execution and parked runs (`scheduler_tasks.zig`).
    tasks: TaskRunner = .{},
    /// The last value generation handed out (`Cell.version`).
    value_generation: u64 = 0,
    /// Per-slot value, version, ready, and object metadata; borrowed by `VM.slots`.
    slot_values: std.ArrayList(vm_mod.Slot) = .empty,
    slot_meta: std.ArrayList(SlotMeta) = .empty,
    high: Queue = .{},
    low: Queue = .{},
    on_status_change: ?StatusCallback = null,
    callback_ctx: ?*anyopaque = null,
    /// Mutable: the runtime interns provider row types when it constructs typed provider
    /// tables (the files listing); the VM keeps its const view.
    types: ?*type_table.Table = null,
    /// Per-page runtime memory ceiling (live fiber arenas + stacks + live durable values for one
    /// module); null disables the cap. Defaults to 512 MiB so runaway allocations fail the cell
    /// cleanly instead of exhausting WebAssembly's 4 GiB heap.
    page_memory_limit: ?usize = page_memory_mod.default_limit,
    ledger: ?*page_memory_mod.MemoryLedger = null,
    page_memory: std.AutoHashMapUnmanaged(source_mod.ModuleId, *PageMemory) = .empty,

    // Collaborating subsystems decoupled from the core reactive dataflow graph:
    /// Reactive control overrides, validation, and rejected drafts (`scheduler_params.zig`).
    params: ParamStore,
    /// External source versions and reader sets outside the slot graph (`scheduler_reads.zig`).
    sources: SourceTracker = .{},
    /// Host callbacks, repos, stdio, clock, time zones, and randomness (`scheduler_effects.zig`).
    env: HostEnv = .{},
    /// Folder listings and workspace search, and host collections.
    files: FilesTables,
    host_tables: HostTables,

    pub fn init(allocator: std.mem.Allocator) Scheduler {
        return .{
            .allocator = allocator,
            .vm = VM.init(allocator),
            .cells = std.AutoHashMap(CellId, Cell).init(allocator),
            .params = ParamStore.init(allocator),
            .files = .{ .allocator = allocator },
            .host_tables = .{ .allocator = allocator },
        };
    }

    pub fn setTaskStepLimit(self: *Scheduler, limit: ?u64) void {
        self.tasks.step_limit = limit;
    }

    pub fn setPageMemoryLimit(self: *Scheduler, limit: ?usize) void {
        self.page_memory_limit = limit;
        if (self.ledger) |l| l.limit = limit;
    }

    fn ensureLedger(self: *Scheduler) !*page_memory_mod.MemoryLedger {
        if (self.ledger) |l| return l;
        const l = try page_memory_mod.MemoryLedger.create(self.allocator, self.page_memory_limit);
        self.ledger = l;
        return l;
    }

    fn ensurePageMemory(self: *Scheduler, module: source_mod.ModuleId) !*PageMemory {
        const entry = try self.page_memory.getOrPut(self.allocator, module);
        if (!entry.found_existing) {
            errdefer _ = self.page_memory.remove(module);
            const ledger = try self.ensureLedger();
            entry.value_ptr.* = try ledger.addPage();
        }
        return entry.value_ptr.*;
    }

    pub fn pageArenaAllocator(self: *Scheduler, module: source_mod.ModuleId) !std.mem.Allocator {
        return (try self.ensurePageMemory(module)).arenaAllocator();
    }

    fn taskOutputAllocator(self: *Scheduler, module: source_mod.ModuleId) std.mem.Allocator {
        if (self.page_memory.get(module)) |pm| return pm.durableBufferAllocator();
        return self.allocator;
    }

    /// Returns the committed value bits of `slot` when it is ready; null otherwise.
    pub fn readySlotValue(self: *const Scheduler, slot: u16) ?u64 {
        if (slot >= self.slot_values.items.len) return null;
        const entry = self.slot_values.items[slot];
        if (!entry.ready) return null;
        return entry.value;
    }

    fn slotTaggedBits(self: *const Scheduler, slot: u16) TaggedBits {
        const entry = self.slot_values.items[slot];
        return TaggedBits.init(entry.value, entry.is_object);
    }

    fn releaseDurable(self: *Scheduler, ptr: *anyopaque) void {
        obj_mod.releaseTracked(ptr, self.allocator, self.ledger);
    }

    pub fn deinit(self: *Scheduler) void {
        self.tasks.deinit(self.allocator, self.ledger);
        var it = self.cells.valueIterator();
        while (it.next()) |cell| {
            self.deinitCell(cell);
            self.allocator.free(cell.recorded_reads);
        }
        self.cells.deinit();
        self.params.deinit();
        self.sources.deinit(self.allocator);
        self.env.deinit(self.allocator);
        self.files.deinit();
        self.host_tables.deinit();
        for (self.slot_values.items, self.slot_meta.items) |entry, *meta| {
            if (TaggedBits.init(entry.value, entry.is_object).heapPtr()) |ptr| {
                self.releaseDurable(ptr);
            }
            meta.readers.deinit(self.allocator);
            meta.waiters.deinit(self.allocator);
        }
        self.slot_values.deinit(self.allocator);
        self.slot_meta.deinit(self.allocator);
        self.high.deinit(self.allocator);
        self.low.deinit(self.allocator);
        self.vm.deinit();
        self.page_memory.deinit(self.allocator);
        if (self.ledger) |l| {
            l.release();
            self.ledger = null;
        }
    }

    pub fn hasParkedRun(self: *const Scheduler) bool {
        return self.tasks.hasParked();
    }

    /// Cancels every live reactive fiber that read `slot`, whether declared in `read_slots`
    /// or loaded dynamically through a closure, so no live fiber retains a displaced durable.
    pub fn cancelSlotReaders(self: *Scheduler, slot: u16) void {
        var it = self.cells.valueIterator();
        while (it.next()) |cell| {
            const fiber = cell.eval.root orelse continue;
            const reads_slot = std.mem.indexOfScalar(u16, cell.proto.read_slots, slot) != null or
                fiber.slot_reads.contains(slot);
            if (reads_slot) self.releaseReactiveFibers(cell);
        }
    }

    pub fn setStatusCallback(self: *Scheduler, callback: ?StatusCallback, context: ?*anyopaque) void {
        self.on_status_change = callback;
        self.callback_ctx = context;
    }

    pub fn setRepo(self: *Scheduler, repo: source_mod.FileStore) void {
        self.env.repo = repo;
        self.sources.resetSeq(repo.changeSeq());
    }

    pub fn setTypes(self: *Scheduler, types: *type_table.Table) void {
        self.types = types;
        self.vm.setTypes(types);
    }

    pub fn todayOf(self: *const Scheduler, cell_id: CellId) ?i64 {
        return self.env.todayFor(self.pinnedDay(cell_id));
    }

    pub fn performStdout(self: *Scheduler, cell_id: CellId, payload: u64) !u64 {
        try self.performStdoutText(cell_id, obj_mod.ptrFromInt(*obj_mod.StringObject, payload).asSlice());
        return 0;
    }

    pub fn performStdoutText(self: *Scheduler, cell_id: CellId, line: []const u8) !void {
        try self.env.writeStdoutLine(line);
        if (self.cells.getPtr(cell_id)) |cell| {
            const out_alloc = (try self.ensurePageMemory(cell.module)).durableBufferAllocator();
            try cell.task.output.appendSlice(out_alloc, line);
            try cell.task.output.append(out_alloc, '\n');
        }
    }

    pub fn refreshExternalReads(self: *Scheduler) !void {
        var parked_externals: std.ArrayList(CellId) = .empty;
        defer parked_externals.deinit(self.allocator);
        try self.tasks.collectParkedExternalRuns(self.allocator, &parked_externals);
        for (parked_externals.items) |cell_id| try self.pollParkedExternalRun(cell_id);

        var ready: std.ArrayList(CellId) = .empty;
        defer ready.deinit(self.allocator);

        var it = self.cells.iterator();
        while (it.next()) |entry| {
            const cell = entry.value_ptr;
            const pending_read = cell.externalRead() orelse continue;
            if (pending_read.state != .checking) continue;
            const result = if (pending_read.host_op) |op|
                self.env.hostCall(self.allocator, .read, op, pending_read.uri) catch |err|
                    HostResult{ .failed = @errorName(err) }
            else blk: {
                const url_res = self.env.readUrl(self.allocator, pending_read.uri) catch |err| {
                    try self.fail(entry.key_ptr.*, .{ .tag = tagForReadError(err) });
                    continue;
                };
                break :blk switch (url_res) {
                    .pending => HostResult.pending,
                    .ready => |bytes| HostResult{ .ready = bytes },
                    .failed => |failure| {
                        try self.fail(entry.key_ptr.*, .{ .tag = tagForReadFailure(failure) });
                        continue;
                    },
                };
            };
            switch (result) {
                .pending => {},
                .ready => |bytes| {
                    // A collection wait resumes with its typed provider table (empty when the
                    // reply is malformed); every other external read resumes with the raw
                    // reply blob.
                    const resumed: u64 = if (pending_read.collection) |collection|
                        obj_mod.intFromPtr(self.host_tables.buildTable(
                            pending_read.fiber.heapAllocator(),
                            self.types,
                            collection,
                            bytes,
                        ) catch |err| if (err == error.OutOfMemory) {
                            try self.fail(entry.key_ptr.*, .{ .tag = .out_of_memory });
                            continue;
                        } else self.host_tables.emptyTable(pending_read.fiber.heapAllocator(), self.types, collection) catch |empty_err| {
                            try self.fail(entry.key_ptr.*, .{ .tag = if (empty_err == error.OutOfMemory) .out_of_memory else .io_error });
                            continue;
                        })
                    else
                        obj_mod.intFromPtr(obj_mod.StringObject.init(pending_read.fiber.heapAllocator(), bytes) catch |err| {
                            try self.fail(entry.key_ptr.*, .{ .tag = if (err == error.OutOfMemory) .out_of_memory else .io_error });
                            continue;
                        });
                    try ready.ensureUnusedCapacity(self.allocator, 1);
                    self.vm.injectValue(pending_read.fiber, resumed);
                    cell.eval.active = pending_read.fiber;
                    ready.appendAssumeCapacity(entry.key_ptr.*);
                },
                // A terminally failed collection read resolves as the empty table rather than
                // a dead parked cell; other reads keep the visible failed/unavailable state.
                .unavailable, .failed => |message| {
                    if (pending_read.collection) |collection| {
                        const table = self.host_tables.emptyTable(pending_read.fiber.heapAllocator(), self.types, collection) catch |err| {
                            try self.fail(entry.key_ptr.*, .{ .tag = if (err == error.OutOfMemory) .out_of_memory else .io_error });
                            continue;
                        };
                        try ready.ensureUnusedCapacity(self.allocator, 1);
                        self.vm.injectValue(pending_read.fiber, obj_mod.intFromPtr(table));
                        cell.eval.active = pending_read.fiber;
                        ready.appendAssumeCapacity(entry.key_ptr.*);
                    } else if (result == .unavailable) {
                        try self.setExternalState(cell, .unavailable, message);
                    } else {
                        try self.setExternalState(cell, .failed, message);
                    }
                },
            }
        }

        for (ready.items) |cell_id| {
            const cell = self.cells.getPtr(cell_id) orelse continue;
            self.clearExternalRead(cell);
            cell.state = .running;
            try self.enqueue(cell_id);
        }
    }

    /// Re-fires every cell whose committed value read `!host`: the caller could not name what
    /// changed, so every resolved host read is stale: the safe default. A terminal external value
    /// returns to checking.
    pub fn refreshHostReads(self: *Scheduler) !void {
        var bumps: std.ArrayList(scheduler_reads.SourceBump) = .empty;
        defer bumps.deinit(self.allocator);
        try self.sources.bumpAllHostSources(self.allocator, &bumps);
        var stale: std.ArrayList(CellId) = .empty;
        defer stale.deinit(self.allocator);
        for (bumps.items) |moved| {
            try self.collectHostReaders(moved.key, moved.version, moved.readers, &stale);
        }
        try self.refire(stale.items);
    }

    /// Re-fires only the readers of the named host ops: the host names which of its facts
    /// changed, so unrelated host reads keep their committed values and cut-off.
    pub fn bumpHostReads(self: *Scheduler, ops: []const []const u8) !void {
        var stale: std.ArrayList(CellId) = .empty;
        defer stale.deinit(self.allocator);
        for (ops) |op| {
            const moved = self.sources.bump(.{ .host = op }) orelse continue;
            try self.collectHostReaders(moved.key, moved.version, moved.readers, &stale);
        }
        try self.refire(stale.items);
    }

    // A reader still waiting on the host goes back to checking and resumes when the reply
    // lands; one parked in a task is left alone; the rest re-run.
    fn collectHostReaders(self: *Scheduler, key: SourceKey, version: u64, readers: []const CellId, stale: *std.ArrayList(CellId)) !void {
        const context: SourceKey.Context = .{};
        for (readers) |reader| {
            const cell = self.cells.getPtr(reader) orelse continue;
            if (cell.externalRead()) |read| {
                if (read.host_op != null) {
                    try self.setExternalState(cell, .checking, "");
                    for (cell.source_reads.items) |*recorded| {
                        if (context.eql(recorded.key, key)) recorded.version = version;
                    }
                }
                continue;
            }
            if (self.tasks.isParked(reader)) continue;
            try stale.append(self.allocator, reader);
        }
    }

    /// Pins the day a cell's `!today` and `!now` read (`set today`); null returns the cell to
    /// the host clock. A cell whose code did not change keeps its committed value through
    /// setCell, so a pin that moved re-fires it.
    pub fn pinCellClock(self: *Scheduler, cell_id: CellId, days: ?i64) !void {
        const cell = self.cells.getPtr(cell_id) orelse return;
        if (cell.clock.pinned == days) return;
        cell.clock.pinned = days;
        const reads_clock = for (cell.source_reads.items) |read| {
            if (read.key == .clock) break true;
        } else false;
        if (!reads_clock) return;
        self.releaseReactiveFibers(cell);
        self.markStale(cell_id);
        try self.tryFire(cell_id);
    }

    pub fn pinnedDay(self: *const Scheduler, cell_id: CellId) ?i64 {
        const cell = self.cells.getPtr(cell_id) orelse return null;
        return cell.clock.pinned;
    }

    /// Whether a cell's clock reads can be served: by its pin, else by the host's clock.
    pub fn hasClock(self: *const Scheduler, cell_id: CellId) bool {
        return self.env.hasClock(self.pinnedDay(cell_id));
    }

    /// Re-fires every reactive cell that read the clock: the host calls this when its wall
    /// clock crosses the host zone's day boundary.
    pub fn bumpClockReads(self: *Scheduler) !void {
        const moved = self.sources.bump(.clock) orelse return;
        var stale: std.ArrayList(CellId) = .empty;
        defer stale.deinit(self.allocator);
        for (moved.readers) |reader| {
            if (!self.cells.contains(reader)) continue;
            if (self.tasks.isParked(reader)) continue;
            try stale.append(self.allocator, reader);
        }
        try self.refire(stale.items);
    }

    /// True when the io repo has changes the scheduler has not reconciled: a settled document
    /// should tick once more so refreshReads can wake its readers.
    pub fn readsStale(self: *const Scheduler) bool {
        return self.sources.isStale(self.env.repo);
    }

    pub fn refreshReads(self: *Scheduler) !void {
        const repo = self.env.repo orelse return;
        var stale: std.ArrayList(CellId) = .empty;
        defer stale.deinit(self.allocator);
        try self.sources.collectMovedRepoReaders(self.allocator, repo, &stale);
        try self.refire(stale.items);
    }

    fn refire(self: *Scheduler, cells: []const CellId) !void {
        for (cells) |cell_id| {
            self.markStale(cell_id);
            try self.tryFire(cell_id);
        }
    }

    fn resetCellTaskState(self: *Scheduler, cell_id: CellId) void {
        _ = self.tasks.releaseParkedRun(self.allocator, self.ledger, cell_id);
        if (self.cells.getPtr(cell_id)) |cell| {
            self.releaseTaskFailure(cell);
            cell.task.output.clearRetainingCapacity();
        }
    }

    fn cellValueHeapBits(self: *const Scheduler, cell_id: CellId) ?u64 {
        const cell = self.cells.get(cell_id) orelse return null;
        return (cell.value orelse return null).heapBits();
    }

    pub fn runTask(self: *Scheduler, cell_id: CellId) !RunTaskResult {
        return self.runTaskWithContext(cell_id, .{});
    }

    pub fn runTaskWithContext(self: *Scheduler, cell_id: CellId, context: TaskContext) !RunTaskResult {
        const repo = self.env.repo orelse return error.NoRepo;
        const bits = self.cellValueHeapBits(cell_id) orelse return .not_task;
        self.resetCellTaskState(cell_id);
        var plan: RunPlan = .{};
        errdefer plan.deinit(self.allocator, self.ledger);
        if (!try plan.enqueueFlattened(self.allocator, bits)) {
            plan.deinit(self.allocator, self.ledger);
            return .not_task;
        }
        try plan.setContext(self.allocator, context);
        return self.runPlan(cell_id, repo, &plan);
    }

    pub fn runTaskAt(self: *Scheduler, cell_id: CellId, index: usize) !RunTaskResult {
        return self.runTaskAtWithContext(cell_id, index, .{});
    }

    pub fn runTaskAtWithContext(self: *Scheduler, cell_id: CellId, index: usize, context: TaskContext) !RunTaskResult {
        const repo = self.env.repo orelse return error.NoRepo;
        const bits = self.cellValueHeapBits(cell_id) orelse return .not_task;
        const elem_bits = scheduler_tasks.taskElementAt(bits, index) orelse return .not_task;
        self.resetCellTaskState(cell_id);
        var plan: RunPlan = .{};
        errdefer plan.deinit(self.allocator, self.ledger);
        if (!try plan.enqueueFlattened(self.allocator, elem_bits)) {
            plan.deinit(self.allocator, self.ledger);
            return .not_task;
        }
        try plan.setContext(self.allocator, context);
        return self.runPlan(cell_id, repo, &plan);
    }

    pub fn runViewTaskWithContext(
        self: *Scheduler,
        cell_id: CellId,
        view_bits: u64,
        action_index: usize,
        context: TaskContext,
    ) !RunTaskResult {
        const repo = self.env.repo orelse return error.NoRepo;
        var remaining = action_index;
        const elem_bits = scheduler_tasks.tableCellButtonAt(view_bits, &remaining) orelse return .not_task;
        self.resetCellTaskState(cell_id);
        var plan: RunPlan = .{};
        errdefer plan.deinit(self.allocator, self.ledger);
        if (!try plan.enqueueFlattened(self.allocator, elem_bits)) {
            plan.deinit(self.allocator, self.ledger);
            return .not_task;
        }
        try plan.setContext(self.allocator, context);
        return self.runPlan(cell_id, repo, &plan);
    }

    pub fn runMain(self: *Scheduler, cell_id: CellId) !RunTaskResult {
        const repo = self.env.repo orelse return error.NoRepo;
        const bits = self.cellValueHeapBits(cell_id) orelse return .not_task;
        if (obj_mod.ptrFromInt(*obj_mod.ObjectHeader, bits).type_tag != .closure) {
            return self.runTaskWithContext(cell_id, .{});
        }
        const cell = self.cells.get(cell_id) orelse return .not_task;
        self.resetCellTaskState(cell_id);
        var plan: RunPlan = .{};
        errdefer plan.deinit(self.allocator, self.ledger);
        try plan.retainDurable(self.allocator, bits);
        const root = plan.tree.startClosure(self.allocator, try self.pageArenaAllocator(cell.module), bits, &.{}) catch |err| switch (err) {
            error.OutOfMemory => {
                plan.deinit(self.allocator, self.ledger);
                try self.failTask(cell_id, .{ .tag = .out_of_memory });
                return .done;
            },
            else => return err,
        };
        root.retain_slot_reads = true;
        plan.checked_slot_reads = 0;
        return self.runPlan(cell_id, repo, &plan);
    }

    pub fn submitInput(self: *Scheduler, cell_id: CellId, line: []const u8) !bool {
        const repo = self.env.repo orelse return error.NoRepo;
        const parked = self.tasks.parked_runs.get(cell_id) orelse return false;
        if (parked.waiting != .input) return false;
        var plan = self.tasks.parked_runs.fetchRemove(cell_id).?.value;
        errdefer plan.deinit(self.allocator, self.ledger);
        const performer = plan.tree.active.?;
        const str = obj_mod.StringObject.init(performer.heapAllocator(), line) catch {
            plan.deinit(self.allocator, self.ledger);
            try self.failTask(cell_id, .{ .tag = .out_of_memory });
            return true;
        };
        const boxed = value_mod.boxOptionalValue(performer.heapAllocator(), .string, obj_mod.Value.fromObject(str)) catch {
            plan.deinit(self.allocator, self.ledger);
            try self.failTask(cell_id, .{ .tag = .out_of_memory });
            return true;
        };
        self.vm.injectValue(performer, boxed);
        _ = try self.runPlan(cell_id, repo, &plan);
        return true;
    }

    pub fn submitTableMutation(self: *Scheduler, cell_id: CellId, outcome: TableMutationOutcome) !RunTaskResult {
        const repo = self.env.repo orelse return error.NoRepo;
        const parked = self.tasks.parked_runs.get(cell_id) orelse return .not_task;
        if (parked.waiting != .table_mutation) return .not_task;
        var plan = self.tasks.parked_runs.fetchRemove(cell_id).?.value;
        errdefer plan.deinit(self.allocator, self.ledger);
        if (outcome == .rejected) {
            plan.deinit(self.allocator, self.ledger);
            try self.failTask(cell_id, .{
                .tag = .table_mutation_error,
                .message = outcome.rejected orelse "the host could not apply the planned table mutation",
            });
            return .done;
        }
        plan.waiting = .input;
        self.vm.injectValue(plan.tree.active.?, 0);
        return self.runPlan(cell_id, repo, &plan);
    }

    fn pollParkedExternalRun(self: *Scheduler, cell_id: CellId) !void {
        const repo = self.env.repo orelse return;
        const parked = self.tasks.parked_runs.getPtr(cell_id) orelse return;
        switch (parked.waiting) {
            .host => |wait| {
                const result = self.env.hostCall(self.allocator, .read, wait.op, wait.payload) catch |err|
                    HostResult{ .failed = @errorName(err) };
                switch (result) {
                    .pending => return,
                    .ready => |bytes| {
                        var plan = (self.tasks.parked_runs.fetchRemove(cell_id) orelse return).value;
                        errdefer plan.deinit(self.allocator, self.ledger);
                        const op = plan.waiting.host.op;
                        const payload = plan.waiting.host.payload;
                        const collection = plan.waiting.host.collection;
                        const is_mutation = plan.waiting.host.is_mutation;
                        plan.waiting = .input;
                        defer self.allocator.free(op);
                        defer self.allocator.free(payload);

                        const performer = plan.tree.active.?;
                        const resumed: u64 = if (is_mutation) blk: {
                            if (bytes.len > 0) self.performStdoutText(cell_id, bytes) catch |err| {
                                plan.deinit(self.allocator, self.ledger);
                                try self.failTask(cell_id, .{ .tag = if (err == error.OutOfMemory) .out_of_memory else .io_error });
                                return;
                            };
                            self.bumpHostReads(&.{op}) catch {};
                            break :blk 0;
                        } else if (collection) |id|
                            obj_mod.intFromPtr(self.host_tables.buildTable(performer.heapAllocator(), self.types, id, bytes) catch |err| {
                                plan.deinit(self.allocator, self.ledger);
                                try self.failTask(cell_id, .{ .tag = if (err == error.OutOfMemory) .out_of_memory else .io_error });
                                return;
                            })
                        else
                            obj_mod.intFromPtr(obj_mod.StringObject.init(performer.heapAllocator(), bytes) catch |err| {
                                plan.deinit(self.allocator, self.ledger);
                                try self.failTask(cell_id, .{ .tag = if (err == error.OutOfMemory) .out_of_memory else .io_error });
                                return;
                            });
                        self.vm.injectValue(performer, resumed);
                        _ = try self.runPlan(cell_id, repo, &plan);
                    },
                    .unavailable, .failed => |message| {
                        var plan = (self.tasks.parked_runs.fetchRemove(cell_id) orelse return).value;
                        plan.deinit(self.allocator, self.ledger);
                        try self.failTask(cell_id, .{ .tag = .io_error, .message = message });
                    },
                }
            },
            .url => |uri| {
                const read_res = self.env.readUrl(self.allocator, uri) catch |err| {
                    var plan = (self.tasks.parked_runs.fetchRemove(cell_id) orelse return).value;
                    plan.deinit(self.allocator, self.ledger);
                    try self.failTask(cell_id, .{ .tag = tagForReadError(err) });
                    return;
                };
                switch (read_res) {
                    .pending => return,
                    .ready => |bytes| {
                        var plan = (self.tasks.parked_runs.fetchRemove(cell_id) orelse return).value;
                        errdefer plan.deinit(self.allocator, self.ledger);
                        const owned_uri = plan.waiting.url;
                        plan.waiting = .input;
                        defer self.allocator.free(owned_uri);

                        const performer = plan.tree.active.?;
                        const blob = obj_mod.StringObject.init(performer.heapAllocator(), bytes) catch |err| {
                            plan.deinit(self.allocator, self.ledger);
                            try self.failTask(cell_id, .{ .tag = if (err == error.OutOfMemory) .out_of_memory else .io_error });
                            return;
                        };
                        self.vm.injectValue(performer, obj_mod.intFromPtr(blob));
                        _ = try self.runPlan(cell_id, repo, &plan);
                    },
                    .failed => |failure| {
                        var plan = (self.tasks.parked_runs.fetchRemove(cell_id) orelse return).value;
                        plan.deinit(self.allocator, self.ledger);
                        try self.failTask(cell_id, .{ .tag = tagForReadFailure(failure) });
                    },
                }
            },
            .input, .table_mutation => {},
        }
    }

    const TaskDriveResult = union(enum) {
        completed: u64,
        failed,
        parked_input,
        parked_host: struct { op: []u8, payload: []u8, collection: ?u32 = null, is_mutation: bool = false },
        parked_url: []u8,
        parked_mutation,
    };

    fn runPlan(self: *Scheduler, cell_id: CellId, repo: source_mod.FileStore, plan: *RunPlan) !RunTaskResult {
        while (true) {
            if (!plan.tree.isRunning()) {
                if (plan.queue.items.len == 0) break;
                const bits = plan.queue.orderedRemove(0);
                const module = self.cells.get(cell_id).?.module;
                const root = plan.tree.startClosure(self.allocator, try self.pageArenaAllocator(module), bits, &.{}) catch |err| switch (err) {
                    error.OutOfMemory => {
                        plan.deinit(self.allocator, self.ledger);
                        try self.failTask(cell_id, .{ .tag = .out_of_memory });
                        return .done;
                    },
                    else => return err,
                };
                root.retain_slot_reads = true;
                plan.checked_slot_reads = 0;
            }
            switch (try self.driveTask(cell_id, repo, plan)) {
                .parked_input => {
                    try self.tasks.parked_runs.put(self.allocator, cell_id, plan.*);
                    plan.* = .{};
                    self.notify(cell_id, .awaiting_input);
                    return .awaiting_input;
                },
                .parked_host => |wait| {
                    plan.waiting = .{ .host = .{
                        .op = wait.op,
                        .payload = wait.payload,
                        .collection = wait.collection,
                        .is_mutation = wait.is_mutation,
                    } };
                    try self.tasks.parked_runs.put(self.allocator, cell_id, plan.*);
                    plan.* = .{};
                    return .pending_host;
                },
                .parked_url => |uri| {
                    plan.waiting = .{ .url = uri };
                    try self.tasks.parked_runs.put(self.allocator, cell_id, plan.*);
                    plan.* = .{};
                    return .pending_host;
                },
                .parked_mutation => {
                    plan.waiting = .table_mutation;
                    try self.tasks.parked_runs.put(self.allocator, cell_id, plan.*);
                    plan.* = .{};
                    return .pending_mutation;
                },
                .failed => {
                    plan.deinit(self.allocator, self.ledger);
                    return .done;
                },
                .completed => |val| {
                    const result_is_object = plan.tree.root.?.proto.result_is_object;
                    if (result_is_object and obj_mod.isHeapBits(val)) {
                        const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, val);
                        if (header.type_tag == .string) {
                            const text = obj_mod.ptrFromInt(*obj_mod.StringObject, val).asSlice();
                            if (text.len > 0) {
                                _ = self.performStdout(cell_id, val) catch |err| {
                                    plan.deinit(self.allocator, self.ledger);
                                    try self.failTask(cell_id, .{ .tag = if (err == error.OutOfMemory) .out_of_memory else .io_error });
                                    return .done;
                                };
                            }
                        } else {
                            _ = try plan.enqueueFlattened(self.allocator, val);
                        }
                    }
                    // Reclaim the finished step's fiber arenas and stacks immediately whenever no
                    // queued closure lives in them (the common case for durable button/task lists).
                    if (!plan.queueHasFiberOwned()) {
                        plan.tree.deinitTracked(self.allocator, self.ledger);
                    } else {
                        plan.tree.clearCurrent();
                    }
                },
            }
        }
        plan.deinit(self.allocator, self.ledger);
        try self.refreshReads();
        return .done;
    }

    fn driveTask(self: *Scheduler, cell_id: CellId, repo: source_mod.FileStore, plan: *RunPlan) !TaskDriveResult {
        const root = plan.tree.root.?;
        const module = self.cells.get(cell_id).?.module;
        const table_selection: ?*const OwnedTableSelection = if (plan.table_selection) |*selection| selection else null;
        while (true) {
            const heap_alloc = try self.pageArenaAllocator(module);
            const event = self.stepTree(&plan.tree, cell_id, heap_alloc, 1 << 20) catch |err| switch (err) {
                error.OutOfMemory => {
                    try self.failTask(cell_id, .{ .tag = .out_of_memory });
                    return .failed;
                },
                else => return err,
            };
            const executed: usize = switch (event) {
                .progressed => |n| n,
                .completed => |c| c.executed,
                .failed => |f| f.executed,
                .stack_overflow => |n| n,
                .suspended_slot => |s| s.executed,
                .unhandled_effect => |e| e.executed,
            };
            if (self.tasks.step_limit) |limit| {
                plan.task_steps += executed;
                if (plan.task_steps > limit) {
                    try self.failTask(cell_id, .{ .tag = .step_limit });
                    return .failed;
                }
            }
            if (root.slot_reads.count() != plan.checked_slot_reads) {
                plan.checked_slot_reads = root.slot_reads.count();
                if (try self.paramDraftForFiber(root)) |draft| {
                    try self.failTask(cell_id, .{ .tag = .io_error, .message = draft.message });
                    return .failed;
                }
            }
            switch (event) {
                .progressed => {},
                .completed => |c| return .{ .completed = c.value },
                .suspended_slot => |ss| {
                    // An unready slot may have just been invalidated (e.g. by `!reset-state`) or
                    // not yet settled: drive any pending reactive work before resolving it.
                    if (self.pending() > 0) _ = try self.run(1 << 20);
                    if (ss.slot < self.slot_values.items.len and self.slot_values.items[ss.slot].ready) {
                        const entry = self.slot_values.items[ss.slot];
                        const read = try root.slot_reads.getOrPut(root.allocator, ss.slot);
                        if (!read.found_existing or read.value_ptr.* != entry.version) {
                            read.value_ptr.* = entry.version;
                            if (entry.is_object and obj_mod.isHeapBits(entry.value)) {
                                try root.retainSlotRead(obj_mod.ptrFromInt(*anyopaque, entry.value));
                            }
                        }
                        if (try self.paramDraftForSlot(ss.slot)) |draft| {
                            try self.failTask(cell_id, .{ .tag = .io_error, .message = draft.message });
                            return .failed;
                        }
                        plan.checked_slot_reads = root.slot_reads.count();
                        self.vm.injectValue(ss.fiber, entry.value);
                        plan.tree.active = ss.fiber;
                    } else {
                        if (try self.paramDraftForSlot(ss.slot)) |draft| {
                            try self.failTask(cell_id, .{ .tag = .io_error, .message = draft.message });
                            return .failed;
                        }
                        try self.failTask(cell_id, .{ .tag = .unresolved_external });
                        return .failed;
                    }
                },
                .stack_overflow => {
                    try self.failTask(cell_id, .{ .tag = .stack_overflow });
                    return .failed;
                },
                .failed => |f| {
                    try self.failTask(cell_id, .{
                        .tag = f.err.tag,
                        .origin = cellTraceOrigin(f.err.trace, cell_id),
                        .payload = .{ TaggedBits.scalar(f.err.payload[0]), TaggedBits.scalar(f.err.payload[1]) },
                        .message = f.err.detail,
                    });
                    return .failed;
                },
                .unhandled_effect => |eff| {
                    const outcome = try self.serviceEffect(
                        .{ .task = .{ .repo = repo, .plan = plan, .table_selection = table_selection } },
                        cell_id,
                        eff.fiber,
                        eff.effect_id,
                        eff.payload,
                        eff.payload2,
                        eff.payload_is_object,
                        eff.payload2_is_object,
                    );
                    switch (outcome) {
                        .inject => |answer| self.vm.injectValue(eff.fiber, answer),
                        .parked_input => return .parked_input,
                        .parked_host => |w| return .{ .parked_host = .{
                            .op = w.op,
                            .payload = w.payload,
                            .collection = w.collection,
                            .is_mutation = w.is_mutation,
                        } },
                        .parked_url => |uri| return .{ .parked_url = uri },
                        .parked_mutation => return .parked_mutation,
                        .parked_reactive => unreachable,
                        .failed => |failure| {
                            try self.failTask(cell_id, failure);
                            return .failed;
                        },
                    }
                },
            }
        }
    }

    fn stepTree(
        self: *Scheduler,
        tree: *FiberTree,
        cell_id: CellId,
        heap_alloc: std.mem.Allocator,
        budget: usize,
    ) !FiberTree.StepEvent {
        self.vm.slots = self.slot_values.items;
        self.vm.params = &self.params;
        self.vm.active_cell_id = cell_id;
        defer {
            self.vm.slots = &.{};
            self.vm.active_cell_id = null;
        }
        return tree.step(self.allocator, heap_alloc, &self.vm, budget);
    }

    /// Discards a parked run (the user dismissed the input prompt).
    pub fn cancelInput(self: *Scheduler, cell_id: CellId) bool {
        return self.tasks.releaseParkedRun(self.allocator, self.ledger, cell_id);
    }

    pub fn awaitingInput(self: *const Scheduler, cell_id: CellId) bool {
        return self.tasks.awaitingInput(cell_id);
    }

    /// The !stdout output accumulated by a cell's last explicit run.
    pub fn taskOutput(self: *const Scheduler, cell_id: CellId) []const u8 {
        const cell = self.cells.get(cell_id) orelse return "";
        return cell.task.output.items;
    }

    /// Failure from the most recent explicit run. Reactive evaluation failures remain available
    /// through cellFailure; keeping the channels separate preserves the committed action value.
    pub fn taskFailure(self: *const Scheduler, cell_id: CellId) ?Failure {
        const cell = self.cells.get(cell_id) orelse return null;
        return cell.task.failure;
    }

    // Parameters: delegates to `ParamStore` and applies slot invalidations through one hook.
    fn applyParamInvalidation(self: *Scheduler, inv: ParamInvalidation) !void {
        if (inv.displaced_object) |old| self.releaseDurable(old);
        if (!inv.bump_slot or inv.slot >= self.slot_values.items.len) return;
        self.slot_values.items[inv.slot].version += 1;
        self.cancelSlotReaders(inv.slot);
        if (inv.refire_readers) {
            try self.refire(self.slot_meta.items[inv.slot].readers.items);
        }
    }

    pub fn registerParam(
        self: *Scheduler,
        key: ParamKey,
        slot: u16,
        elem: type_table.TypeId,
        decoration: ParamDecoration,
    ) !void {
        if (try self.params.register(key, slot, elem, decoration)) |inv| {
            try self.applyParamInvalidation(inv);
        }
    }

    pub fn unregisterParam(self: *Scheduler, key: ParamKey) void {
        if (self.params.unregister(key)) |displaced| {
            self.releaseDurable(displaced);
        }
    }

    /// Whether a slot has no live writer, readers, waiters, or registered params and can safely
    /// be returned to `Linkage` for reuse.
    pub fn canRecycleSlot(self: *const Scheduler, slot: u16) bool {
        if (slot >= self.slot_meta.items.len) return true;
        const meta = &self.slot_meta.items[slot];
        return meta.writer == null and
            meta.readers.items.len == 0 and
            meta.waiters.items.len == 0 and
            !self.params.usesSlot(slot);
    }

    pub fn setParamOverrideText(self: *Scheduler, key: ParamKey, text: []const u8) !ParamSubmitResult {
        const outcome = try self.params.setOverrideText(key, text, self.types, self.paramWidgetView(key));
        if (outcome.invalidation) |inv| try self.applyParamInvalidation(inv);
        return outcome.result;
    }

    pub fn setParamOverride(self: *Scheduler, key: ParamKey, bits: u64) !void {
        if (self.params.setOverride(key, bits)) |inv| try self.applyParamInvalidation(inv);
    }

    pub fn clearParamOverride(self: *Scheduler, key: ParamKey) !void {
        if (self.params.clearOverride(key)) |inv| try self.applyParamInvalidation(inv);
    }

    pub fn paramOverride(self: *const Scheduler, key: ParamKey) ?u64 {
        return self.params.overrideOf(key);
    }

    pub fn paramDraft(self: *const Scheduler, key: ParamKey) ?ParamDraft {
        return self.params.draftOf(key);
    }

    pub fn paramDraftForEffect(self: *const Scheduler, cell_id: CellId, effect_id: u64) ?ParamDraft {
        return self.params.draftForEffect(cell_id, effect_id);
    }

    pub fn paramWidgetView(self: *const Scheduler, key: ParamKey) ?value_format.RuntimeWidgetView {
        const slot_id = self.params.slotOf(key) orelse return null;
        const bits = self.readySlotValue(slot_id) orelse return null;
        if (bits == 0) return null;
        return value_format.runtimeWidgetView(bits);
    }

    /// The rejected draft that blocks an explicit run reading `root_slot`, directly or through
    /// the formulas it reads.
    pub fn paramDraftForSlot(self: *Scheduler, root_slot: u16) !?ParamDraft {
        if (self.params.entries.count() == 0) return null;
        var visited = std.AutoHashMap(u16, void).init(self.allocator);
        defer visited.deinit();
        var stack: std.ArrayList(u16) = .empty;
        defer stack.deinit(self.allocator);
        try stack.append(self.allocator, root_slot);
        return self.walkParamDrafts(&stack, &visited);
    }

    pub fn paramDraftForFiber(self: *Scheduler, fiber: *Fiber) !?ParamDraft {
        if (self.params.entries.count() == 0 or fiber.slot_reads.count() == 0) return null;
        var visited = std.AutoHashMap(u16, void).init(self.allocator);
        defer visited.deinit();
        var stack: std.ArrayList(u16) = .empty;
        defer stack.deinit(self.allocator);
        var reads = fiber.slot_reads.keyIterator();
        while (reads.next()) |slot_ptr| {
            try stack.append(self.allocator, slot_ptr.*);
        }
        return self.walkParamDrafts(&stack, &visited);
    }

    fn walkParamDrafts(
        self: *Scheduler,
        slots_to_visit: *std.ArrayList(u16),
        visited: *std.AutoHashMap(u16, void),
    ) !?ParamDraft {
        var blocking: ?ParamDraft = null;
        while (slots_to_visit.pop()) |slot_id| {
            if (visited.contains(slot_id)) continue;
            try visited.put(slot_id, {});

            var params = self.params.entries.iterator();
            while (params.next()) |entry| {
                const param = entry.value_ptr;
                if (param.slot != slot_id) continue;
                if (param.draft == null) try self.params.rejectUnmetRequirement(entry.key_ptr.*, self.paramWidgetView(entry.key_ptr.*));
                if (param.draft) |draft| {
                    if (blocking == null) blocking = .{ .text = draft.text, .message = draft.message };
                }
            }

            if (slot_id >= self.slot_meta.items.len) continue;
            const writer_id = self.slot_meta.items[slot_id].writer orelse continue;
            const writer = self.cells.get(writer_id) orelse continue;
            for (writer.proto.read_slots) |read_slot| try slots_to_visit.append(self.allocator, read_slot);
            for (writer.recorded_reads) |read| try slots_to_visit.append(self.allocator, read.slot);
        }
        return blocking;
    }

    pub fn paramResume(self: *const Scheduler, fiber: *Fiber, cell_id: CellId, effect_id: u64, payload: u64) !?u64 {
        return self.params.resumeValue(cell_id, effect_id, payload, fiber.heapAllocator());
    }

    pub const Builtin = scheduler_effects.Builtin;

    /// Notes that the cell's run read `key`, at the source's current version, and registers
    /// the cell as its reader.
    pub fn recordSourceRead(self: *Scheduler, cell_id: CellId, cell: *Cell, key: SourceKey) !void {
        return self.sources.recordRead(self.allocator, cell_id, &cell.source_reads, key);
    }

    /// Forgets what the cell's last run read, before the next run records its own.
    fn clearSourceReads(self: *Scheduler, cell: *Cell, cell_id: CellId) void {
        self.sources.clearCellReads(cell_id, &cell.source_reads);
    }

    /// Whether nothing the cell's last run read has moved since.
    fn sourceReadsFresh(self: *const Scheduler, cell: *const Cell) bool {
        return self.sources.readsFresh(cell.source_reads.items);
    }

    /// Appends the path of every file a cell of one of `modules` read on its last run: a
    /// workspace file (by its path in the io repo) or a path the repo did not hold, served as
    /// bundled content. A path already in `out` is not repeated; each appended path is owned.
    pub fn filesReadBy(self: *const Scheduler, allocator: std.mem.Allocator, modules: []const source_mod.ModuleId, out: *std.ArrayList([]u8)) !void {
        const infos: []source_mod.FileInfo = if (self.env.repo) |repo| try repo.listFiles(allocator) else &.{};
        defer allocator.free(infos);
        var it = self.cells.iterator();
        while (it.next()) |entry| {
            const module = @as(source_mod.CellId, @bitCast(entry.key_ptr.*)).module;
            if (std.mem.findScalar(source_mod.ModuleId, modules, module) == null) continue;
            for (entry.value_ptr.source_reads.items) |read| switch (read.key) {
                .file => |file| for (infos) |info| {
                    if (info.id == file) try appendPathOnce(allocator, out, info.path);
                },
                .path => |path| try appendPathOnce(allocator, out, path),
                .host, .dir, .clock => {},
            };
        }
    }

    fn appendPathOnce(allocator: std.mem.Allocator, out: *std.ArrayList([]u8), path: []const u8) !void {
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, path)) return;
        }
        const owned = try allocator.dupe(u8, path);
        errdefer allocator.free(owned);
        try out.append(allocator, owned);
    }

    pub fn notify(self: *Scheduler, cell_id: CellId, status: CellStatus) void {
        if (self.on_status_change) |cb| cb(self.callback_ctx, cell_id, status);
    }

    pub fn pending(self: *const Scheduler) usize {
        return self.high.len() + self.low.len();
    }

    pub fn externalReadCount(self: *const Scheduler) usize {
        var count: usize = 0;
        var it = self.cells.valueIterator();
        while (it.next()) |cell| {
            if (cell.externalRead()) |read| {
                if (read.state == .checking) count += 1;
            }
        }
        return count + self.tasks.parkedExternalCount();
    }

    pub fn value(self: *const Scheduler, cell_id: CellId) ?u64 {
        const cell = self.cells.get(cell_id) orelse return null;
        return if (cell.value) |v| v.bits else null;
    }

    pub fn cellView(self: *const Scheduler, cell_id: CellId) ?CellView {
        const cell = self.cells.get(cell_id) orelse return null;
        // A run parked on a host/URL reply is in flight: the cell reads .running so its region can
        // show pending feedback until the reply lands. A run parked on !stdin stays .fresh:
        // the input prompt publishes from the fresh value.
        const ext_parked = self.tasks.isExternalParked(cell_id);
        const state: CellView.State = switch (cell.state) {
            .failed => .failed,
            .running, .waiting_external => .running,
            .waiting_slot => if (cell.eval.isRunning() or ext_parked) .running else .stale,
            .fresh => if (ext_parked) .running else .fresh,
            .blocked => if (ext_parked) .running else .blocked,
            .stale => if (ext_parked) .running else .stale,
        };
        return .{ .value = if (cell.value) |v| v.bits else null, .state = state, .version = cell.version };
    }

    pub fn contains(self: *const Scheduler, cell_id: CellId) bool {
        return self.cells.contains(cell_id);
    }

    pub fn cellProto(self: *const Scheduler, cell_id: CellId) ?*const Prototype {
        const cell = self.cells.get(cell_id) orelse return null;
        return cell.proto;
    }

    pub fn cellFailure(self: *const Scheduler, cell_id: CellId) ?Failure {
        const cell = self.cells.get(cell_id) orelse return null;
        return cell.failureValue();
    }

    /// The warnings the run behind the cell's committed value left.
    pub fn cellNotes(self: *const Scheduler, cell_id: CellId) []const vm_mod.Note {
        const cell = self.cells.getPtr(cell_id) orelse return &.{};
        return cell.notes.items;
    }

    pub fn cellExternalHostRead(self: *const Scheduler, cell_id: CellId) ?ExternalHostRead {
        const cell = self.cells.get(cell_id) orelse return null;
        const read = cell.externalRead() orelse return null;
        return .{
            .op = read.host_op orelse return null,
            .payload = read.uri,
            .state = read.state,
            .message = read.message,
        };
    }

    /// Registers or replaces a cell. Takes ownership of proto. Replacing a cell with
    /// byte-equal code keeps the old prototype and any live fiber untouched.
    pub fn setCell(self: *Scheduler, cell_id: CellId, proto: *Prototype) !void {
        if (self.cells.getPtr(cell_id)) |existing| {
            if (existing.proto.eql(proto)) {
                proto.release(self.allocator);
                return;
            }
        }
        for (proto.read_slots) |slot| try self.ensureSlot(slot);
        for (proto.write_slots) |slot| try self.ensureSlot(slot);
        const input_versions = try self.allocator.alloc(u64, proto.read_slots.len);
        var versions_owned = true;
        errdefer if (versions_owned) self.allocator.free(input_versions);
        const start_versions = try self.allocator.alloc(u64, proto.read_slots.len);
        errdefer if (versions_owned) self.allocator.free(start_versions);
        try self.cells.ensureUnusedCapacity(1);

        var priority: Priority = .low;
        var queued = false;
        // A reinstalled cell presents its last version and clock pin until it commits a new one.
        var version: u64 = 0;
        var today: ?i64 = null;
        var old_proto: ?*Prototype = null;
        defer if (old_proto) |prev| prev.release(self.allocator);
        if (self.cells.getPtr(cell_id)) |cell| {
            priority = cell.priority;
            queued = cell.queued;
            version = cell.version;
            today = cell.clock.pinned;
            old_proto = cell.proto;
            self.detach(cell_id, cell.proto);
            self.clearRecordedReads(cell_id, cell);
            self.clearSourceReads(cell, cell_id);
            cell.source_reads.deinit(self.allocator);
            self.releaseReactiveFibers(cell);
            self.releaseParkedRun(cell_id);
            cell.task.output.deinit(self.taskOutputAllocator(cell.module));
            self.releaseCellValue(cell);
            self.releaseCellFailure(cell);
            self.releaseTaskFailure(cell);
            self.allocator.free(cell.input_versions);
            self.allocator.free(cell.start_versions);
            cell.* = .{
                .module = @as(source_mod.CellId, @bitCast(cell_id)).module,
                .proto = proto,
                .priority = priority,
                .queued = queued,
                .version = version,
                .clock = .{ .pinned = today },
                .input_versions = input_versions,
                .start_versions = start_versions,
            };
        } else {
            self.cells.putAssumeCapacity(cell_id, .{
                .module = @as(source_mod.CellId, @bitCast(cell_id)).module,
                .proto = proto,
                .priority = priority,
                .queued = queued,
                .version = version,
                .clock = .{ .pinned = today },
                .input_versions = input_versions,
                .start_versions = start_versions,
            });
        }
        versions_owned = false;

        for (proto.write_slots) |slot| {
            try self.configureSlot(slot, proto.slotIsObject(slot));
        }
        try self.attach(cell_id, proto);
        if (old_proto) |prev| {
            for (prev.write_slots) |slot| {
                if (self.slot_meta.items[slot].writer == null) self.clearOrphanedSlot(slot);
            }
        }
        self.clearReadyAll(proto.write_slots);
        self.notify(cell_id, .pending);
        try self.tryFire(cell_id);
    }

    fn nextValueGeneration(self: *Scheduler) u64 {
        self.value_generation += 1;
        return self.value_generation;
    }

    fn clearOrphanedSlot(self: *Scheduler, slot: u16) void {
        const val = &self.slot_values.items[slot];
        val.version += 1;
        self.cancelSlotReaders(slot);
        if (TaggedBits.init(val.value, val.is_object).heapPtr()) |ptr| self.releaseDurable(ptr);
        val.value = 0;
        self.slot_meta.items[slot].hash = 0;
    }

    fn deinitCell(self: *Scheduler, cell: *Cell) void {
        self.releaseReactiveFibers(cell);
        cell.task.output.deinit(self.taskOutputAllocator(cell.module));
        self.releaseCellValue(cell);
        self.releaseCellFailure(cell);
        self.releaseTaskFailure(cell);
        cell.proto.release(self.allocator);
        self.allocator.free(cell.input_versions);
        self.allocator.free(cell.start_versions);
        cell.source_reads.deinit(self.allocator);
    }

    pub fn removeCell(self: *Scheduler, cell_id: CellId) void {
        const removed = self.cells.fetchRemove(cell_id) orelse return;
        var cell = removed.value;
        self.detach(cell_id, cell.proto);
        for (cell.proto.write_slots) |slot| {
            if (self.slot_meta.items[slot].writer == null) self.clearOrphanedSlot(slot);
        }
        self.clearRecordedReads(cell_id, &cell);
        self.clearSourceReads(&cell, cell_id);
        self.releaseParkedRun(cell_id);
        self.deinitCell(&cell);
    }

    /// Releases the committed value and the notes its run left.
    fn releaseCellValue(self: *Scheduler, cell: *Cell) void {
        for (cell.notes.items) |note| self.allocator.free(note.message);
        cell.notes.clearAndFree(self.allocator);
        if (cell.value) |*v| {
            if (v.heapPtr()) |ptr| self.releaseDurable(ptr);
            v.is_object = false;
        }
    }

    /// Releases durable (expected, got) payloads promoted for an assert failure and clears it.
    fn releaseFailurePayloads(self: *Scheduler, failure: Failure) void {
        if (failure.tag == .assert_failed) {
            for (failure.payload) |item| {
                if (item.heapPtr()) |ptr| self.releaseDurable(ptr);
            }
        }
        if (failure.message.len != 0) self.allocator.free(failure.message);
    }

    fn releaseCellFailure(self: *Scheduler, cell: *Cell) void {
        const failure = cell.failureValue() orelse return;
        self.releaseFailurePayloads(failure);
        cell.state = .stale;
    }

    pub fn releaseTaskFailure(self: *Scheduler, cell: *Cell) void {
        const failure = cell.task.failure orelse return;
        self.releaseFailurePayloads(failure);
        cell.task.failure = null;
    }

    /// A slot whose value representation flips between scalar and object loses its committed
    /// value: readers mid-flight are doomed (the version bumps), and the old object is freed
    /// only after they are cancelled.
    fn configureSlot(self: *Scheduler, slot: u16, is_object: bool) !void {
        const val = &self.slot_values.items[slot];
        if (val.is_object == is_object) return;
        self.clearReadyAll(&[_]u16{slot});
        const old = TaggedBits.init(val.value, val.is_object);
        val.value = 0;
        val.is_object = is_object;
        val.version += 1;
        self.slot_meta.items[slot].hash = 0;
        self.cancelSlotReaders(slot);
        try self.wakeReaders(slot, true);
        if (old.heapPtr()) |ptr| self.releaseDurable(ptr);
    }

    pub fn setPriority(self: *Scheduler, cell_id: CellId, priority: Priority) !void {
        const cell = self.cells.getPtr(cell_id) orelse return;
        if (cell.priority == priority) return;
        cell.priority = priority;
        if (priority != .high) return;
        if (cell.queued) try self.high.push(self.allocator, cell_id);
        for (cell.proto.read_slots) |slot| {
            if (!self.slot_values.items[slot].ready) {
                if (self.slot_meta.items[slot].writer) |writer| try self.setPriority(writer, .high);
            }
        }
    }

    pub fn run(self: *Scheduler, budget: usize) !usize {
        var executed: usize = 0;
        while (executed < budget) {
            const cell_id = self.popQueued() orelse break;
            const cell = self.cells.getPtr(cell_id) orelse continue;
            if (!cell.queued) continue;
            cell.queued = false;
            if (!cell.isDirty()) continue;

            if (!cell.eval.isRunning()) {
                if (!self.inputsReady(cell)) continue;
                if (cell.value != null and self.versionsMatch(cell.proto, cell.input_versions) and
                    self.recordedVersionsMatch(cell) and self.sourceReadsFresh(cell) and
                    cell.clock.committed == cell.clock.pinned)
                {
                    try self.commitSkip(cell_id);
                    continue;
                }
                for (cell.proto.read_slots, 0..) |slot, index| {
                    cell.start_versions[index] = self.slot_values.items[slot].version;
                }
                cell.clock.start = cell.clock.pinned;
                self.clearSourceReads(cell, cell_id);
                self.releaseCellFailure(cell);
                cell.state = .running;
                _ = cell.eval.startProto(self.allocator, try self.pageArenaAllocator(cell.module), cell.proto) catch |err| switch (err) {
                    error.OutOfMemory => {
                        try self.fail(cell_id, .{ .tag = .out_of_memory });
                        continue;
                    },
                    else => return err,
                };
                self.notify(cell_id, .running);
            }

            const heap_alloc = try self.pageArenaAllocator(cell.module);
            const event = self.stepTree(&cell.eval, cell_id, heap_alloc, @min(slice_size, budget - executed)) catch |err| switch (err) {
                error.OutOfMemory => {
                    try self.fail(cell_id, .{ .tag = .out_of_memory });
                    continue;
                },
                else => return err,
            };
            executed += switch (event) {
                .progressed => |n| n,
                .completed => |c| c.executed,
                .failed => |f| f.executed,
                .stack_overflow => |n| n,
                .suspended_slot => |s| s.executed,
                .unhandled_effect => |e| e.executed,
            };

            switch (event) {
                .progressed => try self.enqueue(cell_id),
                .completed => |c| {
                    self.commit(cell_id, c.value) catch |err| switch (err) {
                        error.OutOfMemory => {
                            try self.fail(cell_id, .{ .tag = .out_of_memory });
                            continue;
                        },
                        error.StackOverflow => {
                            try self.fail(cell_id, .{ .tag = .stack_overflow });
                            continue;
                        },
                    };
                },
                .stack_overflow => try self.fail(cell_id, .{ .tag = .stack_overflow }),
                .failed => |f| try self.fail(cell_id, .{
                    .tag = f.err.tag,
                    .origin = cellTraceOrigin(f.err.trace, cell_id),
                    .payload = .{ TaggedBits.scalar(f.err.payload[0]), TaggedBits.scalar(f.err.payload[1]) },
                    .message = f.err.detail,
                }),
                // The fiber loaded a slot that is not ready yet (a closure-carried read the
                // declared read_slots cannot see): park until the slot's writer commits.
                .suspended_slot => |ss| {
                    cell.state = .{ .waiting_slot = ss.slot };
                    try self.slot_meta.items[ss.slot].waiters.append(self.allocator, cell_id);
                },
                .unhandled_effect => |eff| {
                    const outcome = try self.serviceEffect(
                        .{ .reactive = cell },
                        cell_id,
                        eff.fiber,
                        eff.effect_id,
                        eff.payload,
                        eff.payload2,
                        eff.payload_is_object,
                        eff.payload2_is_object,
                    );
                    switch (outcome) {
                        .inject => |resumed| {
                            self.vm.injectValue(eff.fiber, resumed);
                            cell.eval.active = eff.fiber;
                            try self.enqueue(cell_id);
                        },
                        .parked_reactive => {},
                        .failed => |failure| try self.fail(cell_id, failure),
                        .parked_input, .parked_host, .parked_url, .parked_mutation => unreachable,
                    }
                },
            }
        }
        if (self.pending() == 0) {
            try self.failStalledCells();
        }
        return executed;
    }

    /// At quiesce (queue drained, every setCell of the update applied) a cell that never fired
    /// because one of its read slots has no registered writer would wait forever: no commit will
    /// ever mark that slot ready. Fail it with a named error instead.
    fn failStalledCells(self: *Scheduler) !void {
        var stalled: std.ArrayList(CellId) = .empty;
        defer stalled.deinit(self.allocator);
        var it = self.cells.iterator();
        while (it.next()) |entry| {
            const cell = entry.value_ptr;
            if (cell.eval.isRunning() or !cell.isDirty() or cell.state == .failed) continue;
            if (cell.state == .waiting_external or self.tasks.isParked(entry.key_ptr.*)) continue;
            for (cell.proto.read_slots) |slot| {
                if (!self.slot_values.items[slot].ready and self.slot_meta.items[slot].writer == null) {
                    try stalled.append(self.allocator, entry.key_ptr.*);
                    break;
                }
            }
        }
        for (stalled.items) |cell_id| try self.fail(cell_id, .{ .tag = .unresolved_external });

        var waiting: std.ArrayList(struct { id: CellId, outcome: WaitOutcome }) = .empty;
        defer waiting.deinit(self.allocator);
        var wit = self.cells.iterator();
        while (wit.next()) |entry| {
            const cell_id = entry.key_ptr.*;
            const cell = entry.value_ptr;
            const root_slot = cell.waitingSlot() orelse continue;
            if (try self.classifyWaiter(cell_id, root_slot)) |outcome| {
                try waiting.append(self.allocator, .{ .id = cell_id, .outcome = outcome });
            }
        }
        for (waiting.items) |stuck| switch (stuck.outcome) {
            .fail => |tag| try self.fail(stuck.id, .{ .tag = tag }),
            .block => |info| {
                const waiter = self.cells.getPtr(stuck.id) orelse continue;
                self.releaseReactiveFibers(waiter);
                try self.ensureDynamicReader(info.slot, stuck.id, waiter);
                waiter.state = .blocked;
                self.notify(stuck.id, .{ .blocked = info.blocker });
                try self.notifyBlocked(info.blocker, &.{stuck.id});
            },
        };
    }

    const WaitOutcome = union(enum) {
        fail: vm_mod.RuntimeError.Tag,
        block: struct { slot: u16, blocker: CellId },
    };

    fn classifyWaiter(self: *Scheduler, root_id: CellId, root_slot: u16) !?WaitOutcome {
        const Visit = enum { visiting, done };
        var state = std.AutoHashMap(CellId, Visit).init(self.allocator);
        defer state.deinit();
        try state.put(root_id, .visiting);

        const Step = struct {
            cell_id: CellId,
            exiting: bool = false,
            slot: u16 = 0,
        };
        var stack: std.ArrayList(Step) = .empty;
        defer stack.deinit(self.allocator);
        try stack.append(self.allocator, .{ .cell_id = root_id, .slot = root_slot });

        var has_external = false;
        var blocked_by: ?CellId = null;
        var missing = false;

        while (stack.pop()) |step| {
            if (step.exiting) {
                try state.put(step.cell_id, .done);
                continue;
            }
            const writer_id = self.slot_meta.items[step.slot].writer orelse {
                missing = true;
                continue;
            };
            if (state.get(writer_id)) |visit| {
                if (visit == .visiting) return .{ .fail = .wait_cycle };
                continue;
            }
            const writer = self.cells.getPtr(writer_id) orelse {
                missing = true;
                continue;
            };
            if (writer.state == .failed or writer.state == .blocked) {
                if (blocked_by == null) blocked_by = writer_id;
                continue;
            }
            if (writer.state == .waiting_external or self.tasks.isParked(writer_id)) {
                has_external = true;
                continue;
            }
            try state.put(writer_id, .visiting);
            try stack.append(self.allocator, .{ .cell_id = writer_id, .exiting = true });
            if (writer.waitingSlot()) |next_slot| {
                try stack.append(self.allocator, .{ .cell_id = writer_id, .slot = next_slot });
            }
            for (writer.proto.read_slots) |read_slot| {
                if (!self.slot_values.items[read_slot].ready) {
                    try stack.append(self.allocator, .{ .cell_id = writer_id, .slot = read_slot });
                }
            }
        }
        if (has_external) return null;
        if (missing) return .{ .fail = .unresolved_external };
        if (blocked_by) |blocker| return .{ .block = .{ .slot = root_slot, .blocker = blocker } };
        return null;
    }

    // Unified effect servicing (reactive cells & imperative tasks)

    const ExecPolicy = union(enum) {
        reactive: *Cell,
        task: struct {
            repo: source_mod.FileStore,
            plan: *RunPlan,
            table_selection: ?*const OwnedTableSelection,
        },
    };

    const EffectOutcome = union(enum) {
        inject: u64,
        parked_reactive,
        parked_input,
        parked_host: struct { op: []u8, payload: []u8, collection: ?u32 = null, is_mutation: bool = false },
        parked_url: []u8,
        parked_mutation,
        failed: Failure,
    };

    fn serviceEffect(
        self: *Scheduler,
        policy: ExecPolicy,
        cell_id: CellId,
        fiber: *Fiber,
        effect_id: u64,
        payload: u64,
        payload2: u64,
        payload_is_object: bool,
        payload2_is_object: bool,
    ) !EffectOutcome {
        const unhandled: Failure = .{ .tag = .unhandled_effect, .payload = .{ TaggedBits.scalar(effect_id), .{} } };
        const effect = Builtin.of(effect_id) orelse {
            if (policy == .task) {
                if (self.paramDraftForEffect(cell_id, effect_id)) |draft| {
                    return .{ .failed = .{ .tag = .io_error, .message = draft.message } };
                }
            }
            const resumed = self.paramResume(fiber, cell_id, effect_id, payload) catch |err|
                return .{ .failed = .{ .tag = if (err == error.OutOfMemory) .out_of_memory else .io_error } };
            if (resumed) |val| return .{ .inject = val };
            return .{ .failed = unhandled };
        };

        switch (effect) {
            .assert_failed => return .{ .failed = .{
                .tag = .assert_failed,
                .origin = vm_mod.VM.fiberOrigin(fiber),
                .payload = .{
                    TaggedBits.init(payload2, payload2_is_object),
                    TaggedBits.init(payload, payload_is_object),
                },
            } },
            .read => return self.serviceReadEffect(policy, cell_id, fiber, payload),
            .list_files => {
                const repo = switch (policy) {
                    .reactive => self.env.repo orelse return .{ .failed = .{ .tag = .io_error } },
                    .task => |t| t.repo,
                };
                const table = self.listFilesTable(repo, cell_id, fiber, payload) catch |err|
                    return .{ .failed = .{ .tag = if (err == error.OutOfMemory) .out_of_memory else .io_error } };
                if (policy == .reactive) try self.recordSourceRead(cell_id, policy.reactive, .dir);
                return .{ .inject = table };
            },
            .search_files => {
                const table = self.files.buildSearchTable(fiber.heapAllocator(), self.types, payload) catch |err|
                    return .{ .failed = .{ .tag = if (err == error.OutOfMemory) .out_of_memory else .io_error } };
                if (policy == .reactive) try self.recordSourceRead(cell_id, policy.reactive, .dir);
                return .{ .inject = obj_mod.intFromPtr(table) };
            },
            .host_table => return self.serviceHostCollectionEffect(policy, cell_id, fiber, payload),
            .host => return self.serviceHostEffect(policy, cell_id, fiber, payload),
            .args, .env, .resolve, .new_key, .today, .now => {
                if (policy == .reactive and (effect == .today or effect == .now)) {
                    self.recordSourceRead(cell_id, policy.reactive, .clock) catch {};
                }
                const reply = self.env.immediateReply(
                    self.allocator,
                    cell_id,
                    self.pinnedDay(cell_id),
                    fiber.heapAllocator(),
                    effect,
                    payload,
                ) orelse return .{ .failed = unhandled };
                const resumed = reply catch |err|
                    return .{ .failed = .{ .tag = if (err == error.OutOfMemory) .out_of_memory else .io_error } };
                return .{ .inject = resumed };
            },
            .stdin, .stdout, .write, .table_insert, .table_update, .table_delete, .table_selection, .reset_state => {
                const task = switch (policy) {
                    .reactive => return .{ .failed = unhandled },
                    .task => |t| t,
                };
                const answer: anyerror!u64 = switch (effect) {
                    .stdin => if (self.env.stdin_source == null) return .parked_input else self.env.readStdin(fiber.heapAllocator()),
                    .stdout => self.performStdout(cell_id, payload),
                    .write => self.env.performWrite(self.allocator, task.repo, cell_id, payload),
                    .table_insert, .table_update, .table_delete => return self.serviceTaskMutation(cell_id, effect_id, payload),
                    .table_selection => if (task.table_selection) |selection|
                        scheduler_effects.performTableSelection(fiber.heapAllocator(), payload, selection)
                    else
                        return .{ .failed = unhandled },
                    .reset_state => blk: {
                        const target_module: source_mod.ModuleId = @truncate(payload >> 32);
                        const target_symbol: u32 = @truncate(payload);
                        const key: ParamKey = .{
                            .module = if (target_module != source_mod.no_module) target_module else @as(source_mod.CellId, @bitCast(cell_id)).module,
                            .symbol = target_symbol,
                        };
                        try self.clearParamOverride(key);
                        task.plan.checked_slot_reads = 0;
                        break :blk 0;
                    },
                    else => unreachable,
                };
                return .{ .inject = answer catch |err|
                    return .{ .failed = .{ .tag = if (err == error.OutOfMemory) .out_of_memory else .io_error } } };
            },
        }
    }

    fn serviceReadEffect(
        self: *Scheduler,
        policy: ExecPolicy,
        cell_id: CellId,
        fiber: *Fiber,
        payload: u64,
    ) !EffectOutcome {
        const repo = switch (policy) {
            .reactive => self.env.repo orelse return .{ .failed = .{ .tag = .io_error } },
            .task => |t| t.repo,
        };
        const written = obj_mod.ptrFromInt(*obj_mod.StringObject, payload).asSlice();
        const path = (try self.env.resolveCellPath(self.allocator, cell_id, written)) orelse
            return .{ .failed = .{ .tag = .read_not_found } };
        defer self.allocator.free(path);
        // The repo resolves first, so a workspace write shadows same-named bundled content:
        // the read-only demo/std roots behave as copy-on-write scratch, and a reader re-fired
        // through its pending path (refreshReads) finds the file the write just created.
        const resolved = try scheduler_effects.HostEnv.resolveFile(self.allocator, repo, path);
        if (resolved == null and self.env.host.read_url != null and self.env.isReadUrl(path)) {
            if (policy == .reactive) try self.recordSourceRead(cell_id, policy.reactive, .{ .path = path });
            return self.serviceReadUrlEffect(policy, fiber, path);
        }
        const file_id = resolved orelse (self.env.bridgeFile(self.allocator, repo, path) catch |err|
            return .{ .failed = .{ .tag = tagForReadError(err) } }) orelse {
            // A reactive read of a missing file is a live dependency: the first write creating the
            // path re-runs this reader instead of leaving it failed forever.
            if (policy == .reactive) self.recordSourceRead(cell_id, policy.reactive, .{ .path = path }) catch {};
            return .{ .failed = .{ .tag = .read_not_found } };
        };
        if (policy == .reactive) try self.recordSourceRead(cell_id, policy.reactive, .{ .file = file_id });
        const content = blk: {
            const const_file = repo.openFileConst(file_id) catch
                return .{ .failed = .{ .tag = .io_error } };
            break :blk const_file.render(self.allocator) catch
                return .{ .failed = .{ .tag = .io_error } };
        };
        defer self.allocator.free(content);
        const blob = obj_mod.StringObject.init(fiber.heapAllocator(), content) catch |err|
            return .{ .failed = .{ .tag = if (err == error.OutOfMemory) .out_of_memory else .io_error } };
        return .{ .inject = obj_mod.intFromPtr(blob) };
    }

    fn serviceReadUrlEffect(self: *Scheduler, policy: ExecPolicy, fiber: *Fiber, uri: []const u8) !EffectOutcome {
        const read_result = self.env.readUrl(self.allocator, uri) catch |err|
            return .{ .failed = .{ .tag = tagForReadError(err) } };
        switch (read_result) {
            .pending => switch (policy) {
                .reactive => |cell| {
                    self.clearExternalRead(cell);
                    cell.state = .{ .waiting_external = .{
                        .fiber = fiber,
                        .uri = try self.allocator.dupe(u8, uri),
                    } };
                    return .parked_reactive;
                },
                .task => return .{ .parked_url = try self.allocator.dupe(u8, uri) },
            },
            .ready => |bytes| {
                const blob = obj_mod.StringObject.init(fiber.heapAllocator(), bytes) catch |err|
                    return .{ .failed = .{ .tag = if (err == error.OutOfMemory) .out_of_memory else .io_error } };
                return .{ .inject = obj_mod.intFromPtr(blob) };
            },
            .failed => |failure| return .{ .failed = .{ .tag = tagForReadFailure(failure) } },
        }
    }

    fn serviceHostCollectionEffect(
        self: *Scheduler,
        policy: ExecPolicy,
        cell_id: CellId,
        fiber: *Fiber,
        payload: u64,
    ) !EffectOutcome {
        const raw: i64 = @bitCast(payload);
        if (raw < 0 or raw >= self.host_tables.collections.len) return .{ .failed = .{ .tag = .io_error } };
        const id: u32 = @intCast(raw);
        const collection = self.host_tables.collections[id];
        if (policy == .reactive) try self.recordSourceRead(cell_id, policy.reactive, .{ .host = collection.op });
        const result = self.env.hostCall(self.allocator, .read, collection.op, "") catch {
            if (policy == .reactive) {
                const table = self.host_tables.emptyTable(fiber.heapAllocator(), self.types, id) catch |err|
                    return .{ .failed = .{ .tag = if (err == error.OutOfMemory) .out_of_memory else .io_error } };
                return .{ .inject = obj_mod.intFromPtr(table) };
            }
            return .{ .failed = .{ .tag = .io_error } };
        };
        switch (result) {
            .ready => |bytes| {
                const table = self.host_tables.buildTable(fiber.heapAllocator(), self.types, id, bytes) catch |err| {
                    if (err == error.OutOfMemory) return .{ .failed = .{ .tag = .out_of_memory } };
                    if (policy == .reactive) {
                        const empty = self.host_tables.emptyTable(fiber.heapAllocator(), self.types, id) catch |empty_err|
                            return .{ .failed = .{ .tag = if (empty_err == error.OutOfMemory) .out_of_memory else .io_error } };
                        return .{ .inject = obj_mod.intFromPtr(empty) };
                    }
                    return .{ .failed = .{ .tag = .io_error } };
                };
                return .{ .inject = obj_mod.intFromPtr(table) };
            },
            .pending => switch (policy) {
                .reactive => |cell| {
                    try self.parkExternalHostReadFor(cell, fiber, collection.op, "", id, .checking, "");
                    return .parked_reactive;
                },
                .task => return self.parkTaskHost(collection.op, "", id, false),
            },
            .unavailable, .failed => |message| switch (policy) {
                .reactive => {
                    const table = self.host_tables.emptyTable(fiber.heapAllocator(), self.types, id) catch |err|
                        return .{ .failed = .{ .tag = if (err == error.OutOfMemory) .out_of_memory else .io_error } };
                    return .{ .inject = obj_mod.intFromPtr(table) };
                },
                .task => return .{ .failed = .{ .tag = .io_error, .message = message } },
            },
        }
    }

    fn serviceHostEffect(
        self: *Scheduler,
        policy: ExecPolicy,
        cell_id: CellId,
        fiber: *Fiber,
        payload_bits: u64,
    ) !EffectOutcome {
        const args = scheduler_effects.hostEffectArgs(payload_bits) orelse return .{ .failed = .{ .tag = .io_error } };
        const mode: HostCallMode = switch (policy) {
            .reactive => |cell| blk: {
                try self.recordSourceRead(cell_id, cell, .{ .host = args.op });
                break :blk .read;
            },
            .task => .action,
        };
        const result = self.env.hostCall(self.allocator, mode, args.op, args.payload) catch |err| {
            switch (policy) {
                .reactive => |cell| {
                    try self.parkExternalHostRead(cell, fiber, args.op, args.payload, .failed, @errorName(err));
                    return .parked_reactive;
                },
                .task => return .{ .failed = .{ .tag = .io_error } },
            }
        };
        switch (result) {
            .ready => |bytes| {
                const blob = obj_mod.StringObject.init(fiber.heapAllocator(), bytes) catch |err|
                    return .{ .failed = .{ .tag = if (err == error.OutOfMemory) .out_of_memory else .io_error } };
                return .{ .inject = obj_mod.intFromPtr(blob) };
            },
            .pending => switch (policy) {
                .reactive => |cell| {
                    try self.parkExternalHostRead(cell, fiber, args.op, args.payload, .checking, "");
                    return .parked_reactive;
                },
                .task => return self.parkTaskHost(args.op, args.payload, null, false),
            },
            .unavailable => |message| switch (policy) {
                .reactive => |cell| {
                    try self.parkExternalHostRead(cell, fiber, args.op, args.payload, .unavailable, message);
                    return .parked_reactive;
                },
                .task => return .{ .failed = .{ .tag = .io_error, .message = message } },
            },
            .failed => |message| switch (policy) {
                .reactive => |cell| {
                    try self.parkExternalHostRead(cell, fiber, args.op, args.payload, .failed, message);
                    return .parked_reactive;
                },
                .task => return .{ .failed = .{ .tag = .io_error, .message = message } },
            },
        }
    }

    fn serviceTaskMutation(self: *Scheduler, cell_id: CellId, effect_id: u64, payload: u64) !EffectOutcome {
        const mutation = scheduler_effects.unpackTableMutation(cell_id, effect_id, payload) catch
            return .{ .failed = .{ .tag = .table_mutation_error } };
        if (mutation.target.source.executor == .host) {
            const call = self.host_tables.mutationEnvelope(mutation) catch |err|
                return .{ .failed = .{ .tag = if (err == error.OutOfMemory) .out_of_memory else .table_mutation_error } };
            defer self.allocator.free(call.payload);
            const reply = self.env.hostCall(self.allocator, .action, call.op, call.payload) catch
                return .{ .failed = .{ .tag = .io_error } };
            switch (reply) {
                .ready => |bytes| {
                    if (bytes.len > 0) self.performStdoutText(cell_id, bytes) catch |err|
                        return .{ .failed = .{ .tag = if (err == error.OutOfMemory) .out_of_memory else .io_error } };
                    self.bumpHostReads(&.{call.op}) catch {};
                    return .{ .inject = 0 };
                },
                .pending => return self.parkTaskHost(call.op, call.payload, null, true),
                .unavailable, .failed => |message| return .{ .failed = .{ .tag = .io_error, .message = message } },
            }
        }
        const outcome = self.env.mutateTable(mutation) orelse
            return .{ .failed = .{ .tag = .table_mutation_error } };
        switch (outcome catch TableMutationResult{ .rejected = null }) {
            .applied => return .{ .inject = 0 },
            .pending => return .parked_mutation,
            .rejected => |message| return .{ .failed = .{
                .tag = .table_mutation_error,
                .message = message orelse "",
            } },
        }
    }

    fn parkTaskHost(
        self: *Scheduler,
        op: []const u8,
        payload: []const u8,
        collection: ?u32,
        is_mutation: bool,
    ) !EffectOutcome {
        const owned_op = try self.allocator.dupe(u8, op);
        errdefer self.allocator.free(owned_op);
        const owned_payload = try self.allocator.dupe(u8, payload);
        return .{ .parked_host = .{
            .op = owned_op,
            .payload = owned_payload,
            .collection = collection,
            .is_mutation = is_mutation,
        } };
    }

    pub fn listFilesTable(self: *Scheduler, repo: source_mod.FileStore, cell_id: CellId, fiber: *Fiber, payload: u64) !u64 {
        const written = obj_mod.ptrFromInt(*obj_mod.StringObject, payload).asSlice();
        const path = (try self.env.resolveCellPath(self.allocator, cell_id, written)) orelse return error.FileNotFound;
        defer self.allocator.free(path);
        return obj_mod.intFromPtr(try self.files.buildListingTable(fiber.heapAllocator(), self.types, self.env.io, repo, path));
    }

    fn tagForReadFailure(failure: ReadFailure) vm_mod.RuntimeError.Tag {
        return switch (failure) {
            .not_found => .read_not_found,
            .invalid_url => .read_invalid_url,
            .forbidden => .read_forbidden,
            .network => .read_network_error,
            .failed => .read_failed,
        };
    }

    fn tagForReadError(err: anyerror) vm_mod.RuntimeError.Tag {
        return switch (err) {
            error.FileNotFound => .read_not_found,
            else => .io_error,
        };
    }

    /// Wakes cells whose fibers parked on a load of this slot: the now-committed value is
    /// injected as the load's result, the read recorded in the run's root fiber, and the
    /// cell re-enqueued. Stale waiter entries (since re-parked) are skipped via the
    /// waiting_slot check.
    fn wakeSlotWaitersAssumeCapacity(self: *Scheduler, slot: u16) void {
        const meta = &self.slot_meta.items[slot];
        if (meta.waiters.items.len == 0) return;
        const val = self.slot_values.items[slot];
        var waiters = meta.waiters;
        meta.waiters = .empty;
        defer waiters.deinit(self.allocator);
        for (waiters.items) |waiter_id| {
            const cell = self.cells.getPtr(waiter_id) orelse continue;
            if (cell.waitingSlot() != slot) continue;
            const fiber = cell.eval.current() orelse {
                cell.state = .stale;
                self.enqueueAssumeCapacity(waiter_id);
                continue;
            };
            cell.state = .running;
            self.vm.injectValue(fiber, val.value);
            const root = fiber.writeRoot();
            const read = root.slot_reads.getOrPutAssumeCapacity(slot);
            if (!read.found_existing) read.value_ptr.* = val.version;
            self.enqueueAssumeCapacity(waiter_id);
        }
    }

    fn wakeSlotWaiters(self: *Scheduler, slot: u16) !void {
        const meta = &self.slot_meta.items[slot];
        if (meta.waiters.items.len == 0) return;
        const val = self.slot_values.items[slot];
        var waiters = meta.waiters;
        meta.waiters = .empty;
        defer waiters.deinit(self.allocator);
        for (waiters.items) |waiter_id| {
            const cell = self.cells.getPtr(waiter_id) orelse continue;
            if (cell.waitingSlot() != slot) continue;
            const fiber = cell.eval.current() orelse {
                cell.state = .stale;
                try self.enqueue(waiter_id);
                continue;
            };
            cell.state = .running;
            self.vm.injectValue(fiber, val.value);
            const root = fiber.writeRoot();
            const read = try root.slot_reads.getOrPut(root.allocator, slot);
            if (!read.found_existing) read.value_ptr.* = val.version;
            try self.enqueue(waiter_id);
        }
    }

    /// Prepares the cell's new recorded-read slice and reserves capacity in each slot's reader list
    /// before the infallible commit swap so OOM cannot leave slots partially updated.
    fn prepareRecordedReads(self: *Scheduler, cell_id: CellId, cell: *const Cell) ![]RecordedRead {
        const fiber = cell.eval.root orelse return &.{};
        var list: std.ArrayList(RecordedRead) = .empty;
        errdefer list.deinit(self.allocator);
        var reads = fiber.slot_reads.iterator();
        outer: while (reads.next()) |entry| {
            const slot = entry.key_ptr.*;
            for (cell.proto.read_slots) |declared| {
                if (declared == slot) continue :outer;
            }
            try list.append(self.allocator, .{ .slot = slot, .version = entry.value_ptr.* });
            const readers = &self.slot_meta.items[slot].readers;
            const seen = for (readers.items) |existing| {
                if (existing == cell_id) break true;
            } else false;
            if (!seen) try readers.ensureUnusedCapacity(self.allocator, 1);
        }
        return list.toOwnedSlice(self.allocator);
    }

    fn installRecordedReadsAssumeCapacity(self: *Scheduler, cell_id: CellId, cell: *Cell, new_reads: []RecordedRead) void {
        self.clearRecordedReads(cell_id, cell);
        for (new_reads) |read| {
            const readers = &self.slot_meta.items[read.slot].readers;
            const seen = for (readers.items) |existing| {
                if (existing == cell_id) break true;
            } else false;
            if (!seen) readers.appendAssumeCapacity(cell_id);
        }
        cell.recorded_reads = new_reads;
    }

    /// Ensures `cell_id` is registered as a dynamic reader of `slot` so a later commit wakes it.
    fn ensureDynamicReader(self: *Scheduler, slot: u16, cell_id: CellId, cell: *Cell) !void {
        if (std.mem.indexOfScalar(u16, cell.proto.read_slots, slot) != null) return;
        for (cell.recorded_reads) |recorded| {
            if (recorded.slot == slot) return;
        }
        const readers = &self.slot_meta.items[slot].readers;
        const already_reader = std.mem.indexOfScalar(CellId, readers.items, cell_id) != null;
        if (!already_reader) try readers.ensureUnusedCapacity(self.allocator, 1);
        const grown = try self.allocator.realloc(cell.recorded_reads, cell.recorded_reads.len + 1);
        grown[grown.len - 1] = .{ .slot = slot, .version = self.slot_values.items[slot].version };
        cell.recorded_reads = grown;
        if (!already_reader) readers.appendAssumeCapacity(cell_id);
    }

    fn releaseReactiveFibers(self: *Scheduler, cell: *Cell) void {
        self.clearExternalRead(cell);
        switch (cell.state) {
            .running, .waiting_slot => cell.state = .stale,
            else => {},
        }
        cell.eval.deinitTracked(self.allocator, self.ledger);
    }

    pub fn releaseParkedRun(self: *Scheduler, cell_id: CellId) void {
        _ = self.tasks.releaseParkedRun(self.allocator, self.ledger, cell_id);
    }

    pub fn clearExternalRead(self: *Scheduler, cell: *Cell) void {
        if (cell.externalRead()) |pending_read| {
            self.allocator.free(pending_read.uri);
            if (pending_read.host_op) |op| self.allocator.free(op);
            if (pending_read.message.len != 0) self.allocator.free(pending_read.message);
            cell.state = .stale;
        }
    }

    pub fn parkExternalHostRead(
        self: *Scheduler,
        cell: *Cell,
        fiber: *Fiber,
        op: []const u8,
        payload: []const u8,
        state: ExternalValueState,
        message: []const u8,
    ) !void {
        return self.parkExternalHostReadFor(cell, fiber, op, payload, null, state, message);
    }

    pub fn parkExternalHostReadFor(
        self: *Scheduler,
        cell: *Cell,
        fiber: *Fiber,
        op: []const u8,
        payload: []const u8,
        collection: ?u32,
        state: ExternalValueState,
        message: []const u8,
    ) !void {
        const owned_payload = try self.allocator.dupe(u8, payload);
        errdefer self.allocator.free(owned_payload);
        const owned_op = try self.allocator.dupe(u8, op);
        errdefer self.allocator.free(owned_op);
        const owned_message: []const u8 = if (message.len == 0)
            ""
        else
            try self.allocator.dupe(u8, message);
        errdefer if (owned_message.len != 0) self.allocator.free(owned_message);

        self.clearExternalRead(cell);
        cell.state = .{ .waiting_external = .{
            .fiber = fiber,
            .uri = owned_payload,
            .host_op = owned_op,
            .collection = collection,
            .state = state,
            .message = owned_message,
        } };
    }

    fn setExternalState(
        self: *Scheduler,
        cell: *Cell,
        state: ExternalValueState,
        message: []const u8,
    ) !void {
        const read = cell.externalReadPtr() orelse return;
        const owned_message: []const u8 = if (message.len == 0)
            ""
        else
            try self.allocator.dupe(u8, message);
        if (read.message.len != 0) self.allocator.free(read.message);
        read.message = owned_message;
        read.state = state;
    }

    /// Committing moves heap values out of the dying fiber heap into durable storage: each
    /// written object slot is content-hashed for cut-off (hash match confirmed by deep
    /// equality, so a collision can never alias a wrong value) and promoted only when the
    /// value changed; displaced durable values are released after doomed readers are
    /// cancelled.
    fn commit(self: *Scheduler, cell_id: CellId, val: u64) !void {
        const cell = self.cells.getPtr(cell_id).?;

        if (!self.versionsMatch(cell.proto, cell.start_versions) or
            !self.sourceReadsFresh(cell) or
            cell.clock.start != cell.clock.pinned)
        {
            self.releaseReactiveFibers(cell);
            try self.tryFire(cell_id);
            return;
        }
        if (cell.eval.root) |fiber| {
            var reads = fiber.slot_reads.iterator();
            while (reads.next()) |entry| {
                if (self.slot_values.items[entry.key_ptr.*].version != entry.value_ptr.*) {
                    self.releaseReactiveFibers(cell);
                    try self.tryFire(cell_id);
                    return;
                }
            }
        }

        const pm = try self.ensurePageMemory(cell.module);
        var memo = obj_mod.PromoteMemo.init(self.allocator);
        defer memo.deinit();
        var displaced: std.ArrayList(u64) = .empty;
        defer {
            for (displaced.items) |old| {
                if (obj_mod.isHeapBits(old)) self.releaseDurable(obj_mod.ptrFromInt(*anyopaque, old));
            }
            displaced.deinit(self.allocator);
        }

        // Classify every write slot before promoting so we know the exact bytes being replaced
        // and can roll back cleanly if any bounded promotion hits `page_memory_limit`.
        const StagedSlot = struct {
            slot: u16,
            kind: enum { unchanged, cleared, scalar_changed, object_promoted },
            bits: u64 = 0,
            hash: u64 = 0,
            promoted: bool = false,
        };
        const staged = try self.allocator.alloc(StagedSlot, cell.proto.write_slots.len);
        defer self.allocator.free(staged);
        errdefer for (staged) |entry| {
            if (entry.promoted and obj_mod.isHeapBits(entry.bits)) {
                self.releaseDurable(obj_mod.ptrFromInt(*anyopaque, entry.bits));
            }
        };

        var replaced_roots: std.ArrayList(*anyopaque) = .empty;
        defer replaced_roots.deinit(self.allocator);
        if (cell.value) |v| {
            if (v.heapPtr()) |ptr| try replaced_roots.append(self.allocator, ptr);
        }

        if (cell.proto.result_is_object) stampTableViewProducer(val, cell_id);
        const written: ?*std.AutoHashMapUnmanaged(u16, u64) =
            if (cell.eval.root) |fiber| &fiber.slot_writes else null;
        for (cell.proto.write_slots, 0..) |slot, i| {
            const slot_val = self.slot_values.items[slot];
            const slot_meta = self.slot_meta.items[slot];
            const stored = if (written) |writes|
                (writes.get(slot) orelse slot_val.value)
            else
                slot_val.value;
            if (slot_val.is_object) stampTableViewProducer(stored, cell_id);
            staged[i] = .{ .slot = slot, .kind = .unchanged };
            if (slot_val.is_object) {
                if (stored == 0) {
                    if (slot_val.value != 0) {
                        staged[i].kind = .cleared;
                        if (obj_mod.isHeapBits(slot_val.value)) {
                            try replaced_roots.append(self.allocator, obj_mod.ptrFromInt(*anyopaque, slot_val.value));
                        }
                    }
                } else if (stored != slot_val.value) {
                    const hash = obj_mod.hashValue(obj_mod.ptrFromInt(*anyopaque, stored));
                    if (slot_val.value != 0 and hash == slot_meta.hash and
                        obj_mod.reactiveValuesEqual(stored, slot_val.value))
                    {
                        try memo.put(@intCast(stored), obj_mod.ptrFromInt(*anyopaque, slot_val.value));
                    } else {
                        staged[i] = .{
                            .slot = slot,
                            .kind = .object_promoted,
                            .bits = stored,
                            .hash = hash,
                        };
                        if (obj_mod.isHeapBits(slot_val.value)) {
                            try replaced_roots.append(self.allocator, obj_mod.ptrFromInt(*anyopaque, slot_val.value));
                        }
                    }
                }
            } else if (stored != slot_val.value) {
                staged[i] = .{ .slot = slot, .kind = .scalar_changed, .bits = stored };
            }
        }

        const replacing = obj_mod.exclusiveBytes(self.allocator, replaced_roots.items, pm.slot);

        // Bounded promotion phase: `CountingAllocator` updates `pm.committed_used` live and
        // enforces `page_memory_limit` across all new durable bytes (changed slots + cell result)
        // before any shared state mutates; errdefers roll `pm.committed_used` back on OOM.
        for (staged) |*entry| {
            if (entry.kind != .object_promoted) continue;
            var slot_counter = page_memory_mod.CountingAllocator.initBounded(self.allocator, pm, replacing);
            const promoted = try obj_mod.promote(
                slot_counter.allocator(),
                obj_mod.ptrFromInt(*anyopaque, entry.bits),
                &memo,
            );
            entry.bits = obj_mod.intFromPtr(promoted);
            entry.promoted = true;
        }

        var cell_counter = page_memory_mod.CountingAllocator.initBounded(self.allocator, pm, replacing);
        var result = val;
        const result_is_heap = cell.proto.result_is_object and obj_mod.isHeapBits(val);
        if (result_is_heap) {
            const promoted = try obj_mod.promote(cell_counter.allocator(), obj_mod.ptrFromInt(*anyopaque, val), &memo);
            result = obj_mod.intFromPtr(promoted);
        }
        errdefer if (result_is_heap and obj_mod.isHeapBits(result))
            self.releaseDurable(obj_mod.ptrFromInt(*anyopaque, result));

        var new_notes: std.ArrayList(vm_mod.Note) = .empty;
        errdefer {
            for (new_notes.items) |note| self.allocator.free(note.message);
            new_notes.deinit(self.allocator);
        }
        const notes_changed = if (cell.eval.root) |fiber|
            !notesEqual(cell.notes.items, fiber.notes.items)
        else
            cell.notes.items.len != 0;
        if (cell.eval.root) |fiber| {
            try new_notes.ensureTotalCapacity(self.allocator, fiber.notes.items.len);
            for (fiber.notes.items) |note| {
                const message = try self.allocator.dupe(u8, note.message);
                errdefer self.allocator.free(message);
                new_notes.appendAssumeCapacity(.{ .origin = note.origin, .kind = note.kind, .message = message });
            }
        }
        try displaced.ensureUnusedCapacity(self.allocator, staged.len + 1);
        var new_recorded = try self.prepareRecordedReads(cell_id, cell);
        errdefer self.allocator.free(new_recorded);

        var total_wakes: usize = 0;
        for (staged) |entry| {
            const meta = &self.slot_meta.items[entry.slot];
            total_wakes += meta.readers.items.len + meta.waiters.items.len;
            for (meta.waiters.items) |waiter_id| {
                const waiter = self.cells.getPtr(waiter_id) orelse continue;
                if (waiter.waitingSlot() != entry.slot) continue;
                if (waiter.eval.current()) |waiter_fiber| {
                    const root = waiter_fiber.writeRoot();
                    try root.slot_reads.ensureUnusedCapacity(root.allocator, 1);
                }
            }
        }
        try self.high.ensureUnusedCapacity(self.allocator, total_wakes);
        try self.low.ensureUnusedCapacity(self.allocator, total_wakes);

        // Infallible commit phase: install promoted slots, value, and notes.
        for (staged) |*entry| {
            const slot_val = &self.slot_values.items[entry.slot];
            const meta = &self.slot_meta.items[entry.slot];
            var bumped = false;
            switch (entry.kind) {
                .unchanged => {},
                .cleared => {
                    displaced.appendAssumeCapacity(slot_val.value);
                    slot_val.value = 0;
                    meta.hash = 0;
                    slot_val.version += 1;
                    bumped = true;
                },
                .object_promoted => {
                    if (slot_val.value != 0) displaced.appendAssumeCapacity(slot_val.value);
                    slot_val.value = entry.bits;
                    meta.hash = entry.hash;
                    slot_val.version += 1;
                    entry.promoted = false;
                    bumped = true;
                },
                .scalar_changed => {
                    slot_val.value = entry.bits;
                    slot_val.version += 1;
                    bumped = true;
                },
            }
            slot_val.ready = true;
            if (bumped) self.cancelSlotReaders(entry.slot);
            self.wakeReadersAssumeCapacity(entry.slot, bumped);
            self.wakeSlotWaitersAssumeCapacity(entry.slot);
        }
        self.installRecordedReadsAssumeCapacity(cell_id, cell, new_recorded);
        new_recorded = &.{};

        // Infallible commit point: install promoted value and notes.
        const old_bits = if (cell.value) |v| v.bits else null;
        if (cell.value) |v| {
            if (v.heapPtr()) |ptr| self.releaseDurable(ptr);
        }
        cell.value = TaggedBits.init(result, result_is_heap);
        for (cell.notes.items) |note| self.allocator.free(note.message);
        cell.notes.deinit(self.allocator);
        cell.notes = new_notes;
        new_notes = .empty;
        cell.clock.committed = cell.clock.start;
        @memcpy(cell.input_versions, cell.start_versions);
        if (old_bits != result or notes_changed) {
            cell.version = self.nextValueGeneration();
        }

        self.releaseReactiveFibers(cell);
        cell.state = .fresh;
        self.notify(cell_id, .{ .completed = result });
    }

    fn notesEqual(a: []const vm_mod.Note, b: []const vm_mod.Note) bool {
        if (a.len != b.len) return false;
        for (a, b) |na, nb| {
            if (na.origin != nb.origin or na.kind != nb.kind or !std.mem.eql(u8, na.message, nb.message)) return false;
        }
        return true;
    }

    fn commitSkip(self: *Scheduler, cell_id: CellId) !void {
        const cell = self.cells.getPtr(cell_id).?;
        cell.state = .fresh;
        for (cell.proto.write_slots) |slot| {
            self.slot_values.items[slot].ready = true;
            try self.wakeReaders(slot, false);
            try self.wakeSlotWaiters(slot);
        }
        self.notify(cell_id, .{ .completed = cell.value.?.bits });
    }

    fn promoteFailure(self: *Scheduler, module: source_mod.ModuleId, old_failure: ?Failure, failure_in: Failure) !Failure {
        var failure = failure_in;
        var promoted = [_]bool{ false, false };
        errdefer for (failure.payload, 0..) |item, index| {
            if (promoted[index]) {
                if (item.heapPtr()) |ptr| self.releaseDurable(ptr);
            }
        };
        if (failure.tag == .assert_failed) {
            const pm = try self.ensurePageMemory(module);
            var old_roots_buf: [2]*anyopaque = undefined;
            var old_roots_len: usize = 0;
            if (old_failure) |old| {
                if (old.tag == .assert_failed) {
                    for (old.payload) |item| {
                        if (item.heapPtr()) |ptr| {
                            old_roots_buf[old_roots_len] = ptr;
                            old_roots_len += 1;
                        }
                    }
                }
            }
            const replacing = obj_mod.exclusiveBytes(self.allocator, old_roots_buf[0..old_roots_len], pm.slot);
            var counter = page_memory_mod.CountingAllocator.initBounded(self.allocator, pm, replacing);
            var memo = obj_mod.PromoteMemo.init(self.allocator);
            defer memo.deinit();
            var overflowed = false;
            for (&failure.payload, 0..) |*item, index| {
                const ptr = item.heapPtr() orelse continue;
                const dur = obj_mod.promote(counter.allocator(), ptr, &memo) catch |err| switch (err) {
                    error.OutOfMemory, error.StackOverflow => {
                        overflowed = true;
                        break;
                    },
                };
                item.bits = obj_mod.intFromPtr(dur);
                promoted[index] = true;
            }
            if (overflowed) {
                for (&failure.payload, 0..) |*item, index| {
                    if (promoted[index]) {
                        if (item.heapPtr()) |ptr| self.releaseDurable(ptr);
                        promoted[index] = false;
                    }
                    item.* = .{};
                }
            }
        }
        if (failure.message.len != 0)
            failure.message = self.allocator.dupe(u8, failure.message) catch "";
        promoted = .{ false, false };
        return failure;
    }

    pub fn failTask(self: *Scheduler, cell_id: CellId, failure_in: Failure) !void {
        const cell = self.cells.getPtr(cell_id).?;
        // Assertion payloads may be owned by the dying task fiber. Promote them before the
        // caller's plan deinit destroys the task fibers, without touching reactive fibers.
        const promoted = try self.promoteFailure(cell.module, cell.task.failure, failure_in);
        self.releaseTaskFailure(cell);
        cell.task.failure = promoted;
        self.notify(cell_id, .{ .failed = promoted });
    }

    pub fn fail(self: *Scheduler, cell_id: CellId, failure_in: Failure) !void {
        const cell = self.cells.getPtr(cell_id).?;
        // Promote an assert's (expected, got) payloads out of the dying fiber heap into durable
        // storage before the fibers are released, so the diagnostic can format them afterwards.
        const promoted = try self.promoteFailure(cell.module, cell.failureValue(), failure_in);
        self.releaseReactiveFibers(cell);
        self.releaseCellFailure(cell);
        cell.state = .{ .failed = .{ .failure = promoted, .stale = false } };
        const had_value = cell.value != null;
        self.releaseCellValue(cell);
        cell.value = null;
        if (had_value) cell.version = self.nextValueGeneration();
        self.notify(cell_id, .{ .failed = promoted });
        // Cells parked on this cell's slots would wait forever: release and mark them
        // blocked, register them as dynamic readers so recovery wakes them, and propagate
        // `.blocked` to their own downstream readers.
        var blocked_waiters: std.ArrayList(CellId) = .empty;
        defer blocked_waiters.deinit(self.allocator);
        for (cell.proto.write_slots) |slot| {
            const meta = &self.slot_meta.items[slot];
            if (meta.waiters.items.len == 0) continue;
            var waiters = meta.waiters;
            meta.waiters = .empty;
            defer waiters.deinit(self.allocator);
            for (waiters.items) |waiter_id| {
                const waiter = self.cells.getPtr(waiter_id) orelse continue;
                if (waiter.waitingSlot() != slot) continue;
                self.releaseReactiveFibers(waiter);
                try self.ensureDynamicReader(slot, waiter_id, waiter);
                waiter.state = .blocked;
                self.notify(waiter_id, .{ .blocked = cell_id });
                try blocked_waiters.append(self.allocator, waiter_id);
            }
        }
        try self.notifyBlocked(cell_id, blocked_waiters.items);
    }

    fn notifyBlocked(self: *Scheduler, failed_id: CellId, extra_roots: []const CellId) !void {
        var visited = std.AutoHashMap(CellId, void).init(self.allocator);
        defer visited.deinit();
        var stack: std.ArrayList(CellId) = .empty;
        defer stack.deinit(self.allocator);

        try stack.append(self.allocator, failed_id);
        for (extra_roots) |root| {
            if (!visited.contains(root)) {
                try visited.put(root, {});
                try stack.append(self.allocator, root);
            }
        }
        while (stack.pop()) |id| {
            const cell = self.cells.getPtr(id) orelse continue;
            for (cell.proto.write_slots) |slot| {
                for (self.slot_meta.items[slot].readers.items) |reader| {
                    if (visited.contains(reader)) continue;
                    try visited.put(reader, {});
                    if (self.cells.getPtr(reader)) |reader_cell| {
                        if (reader_cell.state == .stale) reader_cell.state = .blocked;
                    }
                    self.notify(reader, .{ .blocked = failed_id });
                    try stack.append(self.allocator, reader);
                }
            }
        }
    }

    /// A bumped commit makes every live reader fiber with stale start versions provably
    /// doomed (versions only move forward, so its commit-time check must fail); cancel it
    /// now instead of letting it burn budget until that discard.
    fn wakeReadersAssumeCapacity(self: *Scheduler, slot: u16, bumped: bool) void {
        for (self.slot_meta.items[slot].readers.items) |reader| {
            if (bumped) {
                if (self.cells.getPtr(reader)) |cell| {
                    if (cell.state == .failed) cell.state.failed.stale = true;
                    if (cell.eval.isRunning() and !self.versionsMatch(cell.proto, cell.start_versions)) {
                        self.releaseReactiveFibers(cell);
                    }
                }
            }
            self.tryFireAssumeCapacity(reader);
        }
    }

    fn wakeReaders(self: *Scheduler, slot: u16, bumped: bool) !void {
        for (self.slot_meta.items[slot].readers.items) |reader| {
            if (bumped) {
                if (self.cells.getPtr(reader)) |cell| {
                    if (cell.state == .failed) cell.state.failed.stale = true;
                    if (cell.eval.isRunning() and !self.versionsMatch(cell.proto, cell.start_versions)) {
                        self.releaseReactiveFibers(cell);
                    }
                }
            }
            try self.tryFire(reader);
        }
    }

    fn tryFireAssumeCapacity(self: *Scheduler, cell_id: CellId) void {
        const cell = self.cells.getPtr(cell_id) orelse return;
        if (!cell.isDirty() or cell.queued or cell.eval.isRunning()) return;
        if (!self.inputsReady(cell)) return;
        self.enqueueAssumeCapacity(cell_id);
    }

    fn enqueueAssumeCapacity(self: *Scheduler, cell_id: CellId) void {
        const cell = self.cells.getPtr(cell_id).?;
        cell.queued = true;
        switch (cell.priority) {
            .high => self.high.pushAssumeCapacity(cell_id),
            .low => self.low.pushAssumeCapacity(cell_id),
        }
    }

    pub fn tryFire(self: *Scheduler, cell_id: CellId) !void {
        const cell = self.cells.getPtr(cell_id) orelse return;
        if (!cell.isDirty() or cell.queued or cell.eval.isRunning()) return;
        if (!self.inputsReady(cell)) return;
        try self.enqueue(cell_id);
    }

    pub fn enqueue(self: *Scheduler, cell_id: CellId) !void {
        const cell = self.cells.getPtr(cell_id).?;
        cell.queued = true;
        switch (cell.priority) {
            .high => try self.high.push(self.allocator, cell_id),
            .low => try self.low.push(self.allocator, cell_id),
        }
    }

    fn popQueued(self: *Scheduler) ?CellId {
        return self.high.pop() orelse self.low.pop();
    }

    fn inputsReady(self: *const Scheduler, cell: *const Cell) bool {
        for (cell.proto.read_slots) |slot| {
            if (!self.slot_values.items[slot].ready) return false;
        }
        return true;
    }

    fn versionsMatch(self: *const Scheduler, proto: *const Prototype, versions: []const u64) bool {
        for (proto.read_slots, 0..) |slot, index| {
            if (self.slot_values.items[slot].version != versions[index]) return false;
        }
        return true;
    }

    fn recordedVersionsMatch(self: *const Scheduler, cell: *const Cell) bool {
        for (cell.recorded_reads) |read| {
            if (self.slot_values.items[read.slot].version != read.version) return false;
        }
        return true;
    }

    /// Unregisters and frees the reader registrations of the cell's last recorded reads
    /// (recorded reads only ever name undeclared slots, so a declared registration survives).
    fn clearRecordedReads(self: *Scheduler, cell_id: CellId, cell: *Cell) void {
        for (cell.recorded_reads) |read| {
            const readers = &self.slot_meta.items[read.slot].readers;
            for (readers.items, 0..) |existing, index| {
                if (existing == cell_id) {
                    _ = readers.swapRemove(index);
                    break;
                }
            }
        }
        self.allocator.free(cell.recorded_reads);
        cell.recorded_reads = &.{};
    }

    pub fn markStale(self: *Scheduler, cell_id: CellId) void {
        const cell = self.cells.getPtr(cell_id) orelse return;
        if (cell.isDirty()) return;
        switch (cell.state) {
            .failed => |*f| f.stale = true,
            else => cell.state = .stale,
        }
        self.notify(cell_id, .pending);
        self.clearReadyAll(cell.proto.write_slots);
    }

    fn clearReadyAll(self: *Scheduler, slots: []const u16) void {
        for (slots) |slot| {
            const val = &self.slot_values.items[slot];
            if (!val.ready) continue;
            val.ready = false;
            for (self.slot_meta.items[slot].readers.items) |reader| self.markStale(reader);
        }
    }

    fn attach(self: *Scheduler, cell_id: CellId, proto: *const Prototype) !void {
        for (proto.read_slots) |slot| {
            const readers = &self.slot_meta.items[slot].readers;
            for (readers.items) |existing| {
                if (existing == cell_id) break;
            } else try readers.append(self.allocator, cell_id);
        }
        for (proto.write_slots) |slot| {
            const meta = &self.slot_meta.items[slot];
            std.debug.assert(meta.writer == null or meta.writer == cell_id);
            meta.writer = cell_id;
        }
    }

    fn detach(self: *Scheduler, cell_id: CellId, proto: *const Prototype) void {
        for (proto.read_slots) |slot| {
            const readers = &self.slot_meta.items[slot].readers;
            for (readers.items, 0..) |existing, index| {
                if (existing == cell_id) {
                    _ = readers.swapRemove(index);
                    break;
                }
            }
        }
        for (proto.write_slots) |slot| {
            const meta = &self.slot_meta.items[slot];
            if (meta.writer == cell_id) meta.writer = null;
        }
        self.clearReadyAll(proto.write_slots);
    }

    fn ensureSlot(self: *Scheduler, slot: u16) !void {
        const needed = @as(usize, slot) + 1;
        try self.slot_values.ensureTotalCapacity(self.allocator, needed);
        try self.slot_meta.ensureTotalCapacity(self.allocator, needed);
        while (self.slot_values.items.len < needed) {
            self.slot_values.appendAssumeCapacity(.{});
            self.slot_meta.appendAssumeCapacity(.{});
        }
    }
};

/// Records the producing cell on a newly built `TableView` before promotion so nested placements
/// (`row [picks]`, `col [picks]`) retain the producing cell's identity for table actions.
fn stampTableViewProducer(bits: u64, id: CellId) void {
    if (!obj_mod.isHeapBits(bits)) return;
    const view = obj_mod.ViewObject.fromBits(bits) orelse return;
    if (view.header.owner != .fiber) return;
    if (!view.markKind().isTableView() or view.count == 0) return;
    const item = &view.items()[0];
    if (item.origin != 0) return;
    const cid: source_mod.CellId = @bitCast(id);
    item.origin = @bitCast(cid.atom);
    item.len = cid.module;
}
