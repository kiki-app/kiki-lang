//! Imperative task run plans and task/view extraction helpers.
//!
//! Holds the data structures for explicit runs started by buttons, actions, or `main`
//! (`RunPlan`, `RunTaskResult`, `TaskTable`) and pure view/task flattening helpers. All
//! execution, effect dispatch, and external polling live in `scheduler.zig`.

const std = @import("std");
const bytecode = @import("bytecode.zig");
const FiberTree = @import("fiber_tree.zig").FiberTree;
const obj_mod = @import("object.zig");
const page_memory = @import("page_memory.zig");
const scheduler_effects = @import("scheduler_effects.zig");

const CellId = bytecode.CellId;
const OwnedTableSelection = scheduler_effects.OwnedTableSelection;
const TaskContext = scheduler_effects.TaskContext;

/// An in-flight explicit run: the fiber tree driving the current task, the task thunks still
/// queued behind it (a list cell runs in order), durable closures retained for the life of the
/// run, and what it is parked on when suspended.
pub const RunPlan = struct {
    tree: FiberTree = .{},
    queue: std.ArrayList(u64) = .empty,
    /// Durable objects retained by this run (queued/started task closures) so reactive cell
    /// updates cannot free them while the run is in flight or parked.
    retained: std.ArrayList(*anyopaque) = .empty,
    task_steps: u64 = 0,
    checked_slot_reads: usize = 0,
    waiting: Waiting = .input,
    table_selection: ?OwnedTableSelection = null,

    pub const Waiting = union(enum) {
        input,
        /// A pending host read or action; `collection` is set when the wait is a !host-table
        /// read, whose reply builds the collection's typed table rather than a blob;
        /// `is_mutation` is set for a pending host table mutation.
        host: struct { op: []u8, payload: []u8, collection: ?u32 = null, is_mutation: bool = false },
        /// A pending async URL or mounted-root read (`!read`).
        url: []u8,
        table_mutation,
    };

    pub fn retainDurable(self: *RunPlan, allocator: std.mem.Allocator, bits: u64) !void {
        if (!obj_mod.isHeapBits(bits)) return;
        const ptr = obj_mod.ptrFromInt(*anyopaque, bits);
        const hdr = @as(*const obj_mod.ObjectHeader, @ptrCast(@alignCast(ptr)));
        if (hdr.owner != .durable) return;
        try self.retained.append(allocator, ptr);
        obj_mod.retain(ptr);
    }

    pub fn enqueueFlattened(self: *RunPlan, allocator: std.mem.Allocator, bits: u64) !bool {
        const start = self.queue.items.len;
        if (!try flattenTasks(allocator, bits, &self.queue)) return false;
        errdefer self.queue.shrinkRetainingCapacity(start);
        for (self.queue.items[start..]) |item| {
            try self.retainDurable(allocator, item);
        }
        return true;
    }

    pub fn setContext(self: *RunPlan, allocator: std.mem.Allocator, context: TaskContext) !void {
        const selection = context.table_selection orelse return;
        const row_keys = if (selection.row_keys.len == 0)
            @constCast(&[_]u64{})
        else
            try allocator.dupe(u64, selection.row_keys);
        self.table_selection = .{ .source = selection.source, .row_keys = row_keys };
    }

    pub fn queueHasFiberOwned(self: *const RunPlan) bool {
        for (self.queue.items) |bits| {
            if (!obj_mod.isHeapBits(bits)) continue;
            const hdr = obj_mod.ptrFromInt(*const obj_mod.ObjectHeader, bits);
            if (hdr.owner == .fiber) return true;
        }
        return false;
    }

    pub fn deinit(self: *RunPlan, allocator: std.mem.Allocator, ledger: ?*page_memory.MemoryLedger) void {
        self.tree.deinitTracked(allocator, ledger);
        self.queue.deinit(allocator);
        for (self.retained.items) |ptr| obj_mod.releaseTracked(ptr, allocator, ledger);
        self.retained.deinit(allocator);
        if (self.table_selection) |selection| {
            if (selection.row_keys.len != 0) allocator.free(selection.row_keys);
        }
        switch (self.waiting) {
            .input, .table_mutation => {},
            .host => |wait| {
                allocator.free(wait.op);
                allocator.free(wait.payload);
            },
            .url => |uri| allocator.free(uri),
        }
        self.* = .{};
    }
};

pub const RunTaskResult = enum { not_task, done, awaiting_input, pending_host, pending_mutation };

pub const TaskRunner = struct {
    /// Explicitly forced task runs currently parked on !stdin, a host/URL call, or a staged mutation.
    parked_runs: std.AutoHashMapUnmanaged(CellId, RunPlan) = .empty,
    /// Maximum instructions one task run may execute across its slices and resumes; null = unbounded.
    step_limit: ?u64 = null,

    pub fn deinit(self: *TaskRunner, allocator: std.mem.Allocator, ledger: ?*page_memory.MemoryLedger) void {
        var it = self.parked_runs.valueIterator();
        while (it.next()) |plan| {
            var owned = plan.*;
            owned.deinit(allocator, ledger);
        }
        self.parked_runs.deinit(allocator);
    }

    pub fn hasParked(self: *const TaskRunner) bool {
        return self.parked_runs.count() > 0;
    }

    pub fn isParked(self: *const TaskRunner, cell_id: CellId) bool {
        return self.parked_runs.contains(cell_id);
    }

    pub fn isExternalParked(self: *const TaskRunner, cell_id: CellId) bool {
        const parked = self.parked_runs.get(cell_id) orelse return false;
        return parked.waiting == .host or parked.waiting == .url;
    }

    pub fn awaitingInput(self: *const TaskRunner, cell_id: CellId) bool {
        const parked = self.parked_runs.get(cell_id) orelse return false;
        return parked.waiting == .input;
    }

    pub fn parkedExternalCount(self: *const TaskRunner) usize {
        var count: usize = 0;
        var it = self.parked_runs.valueIterator();
        while (it.next()) |parked| {
            if (parked.waiting == .host or parked.waiting == .url) count += 1;
        }
        return count;
    }

    pub fn collectParkedExternalRuns(self: *const TaskRunner, allocator: std.mem.Allocator, out: *std.ArrayList(CellId)) !void {
        var it = self.parked_runs.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.waiting == .host or entry.value_ptr.waiting == .url) {
                try out.append(allocator, entry.key_ptr.*);
            }
        }
    }

    pub fn releaseParkedRun(
        self: *TaskRunner,
        allocator: std.mem.Allocator,
        ledger: ?*page_memory.MemoryLedger,
        cell_id: CellId,
    ) bool {
        const removed = self.parked_runs.fetchRemove(cell_id) orelse return false;
        var owned = removed.value;
        owned.deinit(allocator, ledger);
        return true;
    }
};

/// Flattens a task value into thunk bits: a task thunk (a niladic closure) appends itself; a
/// list appends each element in order. False when the value is not runnable.
pub fn flattenTasks(allocator: std.mem.Allocator, bits: u64, out: *std.ArrayList(u64)) std.mem.Allocator.Error!bool {
    return flattenTasksImpl(allocator, bits, out, true);
}

fn flattenTasksImpl(allocator: std.mem.Allocator, bits: u64, out: *std.ArrayList(u64), allow_schedule: bool) std.mem.Allocator.Error!bool {
    if (!obj_mod.isHeapBits(bits)) return false;
    const start_len = out.items.len;
    const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, bits);
    switch (header.type_tag) {
        .closure => {
            const closure = obj_mod.ptrFromInt(*obj_mod.ClosureObject, bits);
            if (closure.proto.num_params != closure.captures_len) return false;
            try out.append(allocator, bits);
            return true;
        },
        .vector, .column => {
            const seq = obj_mod.ptrFromInt(*anyopaque, bits);
            if (obj_mod.seqInfo(seq).data_type != .record) return false;
            for (0..obj_mod.seqInfo(seq).len) |i| {
                const elem = obj_mod.seqElement(*obj_mod.Record, obj_mod.seqResolve(seq, i));
                if (!try flattenTasksImpl(allocator, obj_mod.intFromPtr(elem), out, allow_schedule)) {
                    out.shrinkRetainingCapacity(start_len);
                    return false;
                }
            }
            return true;
        },
        .view => {
            const view = obj_mod.ptrFromInt(*obj_mod.ViewObject, bits);
            const mark: obj_mod.Mark = @fromBackingInt(view.mark);
            if (mark == .button or (mark == .schedule and allow_schedule)) {
                if (view.param == 0) return false;
                return flattenTasksImpl(allocator, view.param, out, allow_schedule);
            }
            if (mark == .col or mark == .row or mark == .grid) {
                var any = false;
                for (view.items()) |item| {
                    if (@as(obj_mod.ViewItemKind, @fromBackingInt(item.kind)) != .view) continue;
                    if (item.a == 0) continue;
                    if (try flattenTasksImpl(allocator, item.a, out, false)) any = true;
                }
                return any;
            }
            return false;
        },
        else => return false,
    }
}

pub fn taskElementAt(bits: u64, index: usize) ?u64 {
    const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, bits);
    return switch (header.type_tag) {
        .vector, .column => blk: {
            const seq = obj_mod.ptrFromInt(*anyopaque, bits);
            if (obj_mod.seqInfo(seq).data_type != .record) return null;
            if (index >= obj_mod.seqInfo(seq).len) return null;
            const elem = obj_mod.seqElement(*obj_mod.Record, obj_mod.seqResolve(seq, index));
            break :blk obj_mod.intFromPtr(elem);
        },
        .view => blk: {
            const view = obj_mod.ptrFromInt(*obj_mod.ViewObject, bits);
            const mark: obj_mod.Mark = @fromBackingInt(view.mark);
            if (mark == .button or mark == .schedule) break :blk bits;
            var remaining = index;
            break :blk viewButtonAt(bits, &remaining);
        },
        else => bits,
    };
}

fn viewHasNonBlankLabel(view: *obj_mod.ViewObject) bool {
    for (view.items()) |item| switch (item.itemKind()) {
        .string => if (item.a != 0 and std.mem.trim(u8, obj_mod.ptrFromInt(*obj_mod.StringObject, item.a).asSlice(), " \t\r\n").len > 0) return true,
        .span => if (std.mem.trim(u8, item.spanText(), " \t\r\n").len > 0) return true,
        .view => if (item.a != 0) {
            if (obj_mod.ViewObject.fromBits(item.a)) |child| {
                if (viewHasNonBlankLabel(child)) return true;
            }
        },
        .value, .cell, .object, .control => return true,
    };
    return false;
}

/// The nth enabled button (depth-first) inside a table cell's view tree.
pub fn tableCellButtonAt(bits: u64, remaining: *usize) ?u64 {
    if (!obj_mod.isHeapBits(bits)) return null;
    if (obj_mod.ptrFromInt(*obj_mod.ObjectHeader, bits).type_tag != .view) return null;
    const view = obj_mod.ptrFromInt(*obj_mod.ViewObject, bits);
    const mark: obj_mod.Mark = @fromBackingInt(view.mark);
    if (mark == .disabled) return null;
    if (mark == .button or mark == .schedule) {
        if (!viewHasNonBlankLabel(view)) return null;
        if (remaining.* == 0) return bits;
        remaining.* -= 1;
        return null;
    }
    for (view.items()) |item| {
        if (@as(obj_mod.ViewItemKind, @fromBackingInt(item.kind)) != .view) continue;
        if (tableCellButtonAt(item.a, remaining)) |found| return found;
    }
    return null;
}

/// The nth button (depth-first) inside a view tree, decrementing remaining per button.
fn viewButtonAt(bits: u64, remaining: *usize) ?u64 {
    if (!obj_mod.isHeapBits(bits)) return null;
    if (obj_mod.ptrFromInt(*obj_mod.ObjectHeader, bits).type_tag != .view) return null;
    const view = obj_mod.ptrFromInt(*obj_mod.ViewObject, bits);
    const mark: obj_mod.Mark = @fromBackingInt(view.mark);
    if (mark == .button or mark == .schedule) {
        if (remaining.* == 0) return bits;
        remaining.* -= 1;
        return null;
    }
    for (view.items()) |item| {
        if (@as(obj_mod.ViewItemKind, @fromBackingInt(item.kind)) != .view) continue;
        if (viewButtonAt(item.a, remaining)) |found| return found;
    }
    return null;
}
