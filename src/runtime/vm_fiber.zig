//! Fiber execution context, call frames, handler stacks, runtime errors, and VM status.

const std = @import("std");
const Code = @import("bytecode.zig").Code;
const bytecode = @import("bytecode.zig");
const obj_mod = @import("object.zig");
const page_memory = @import("page_memory.zig");

pub const CellId = bytecode.CellId;
pub const SourceMap = bytecode.SourceMap;
pub const Prototype = bytecode.Prototype;

// Execution Context (Fiber & Stack)
pub const Frame = struct {
    proto: *const Prototype,
    ip: [*]const Code,
    ip_start: [*]const Code,
    bp: usize,
};

pub const TraceFrame = struct {
    function_name: []const u8,
    cell_id: ?CellId,
    origin: ?u64,
    ip_offset: usize,
};

pub const RuntimeError = struct {
    pub const Tag = enum {
        stack_overflow,
        undefined_slot,
        null_pointer,
        invalid_continuation_state,
        invalid_instruction,
        internal_error,
        assert_failed,
        unhandled_effect, // payload[0] carries the effect symbol id
        unresolved_external,
        io_error,
        read_not_found,
        read_invalid_url,
        read_forbidden,
        read_network_error,
        read_failed,
        csv_error,
        table_mutation_error,
        decimal_overflow,
        div_by_zero,
        missing_value,
        native_failed,
        wait_cycle,
        step_limit,
        out_of_memory,
    };

    tag: Tag,
    message: []const u8,
    /// The failing instruction's own account, when it has one; borrowed from the fiber.
    detail: []const u8 = "",
    trace: []TraceFrame,
    payload: [2]u64 = .{ 0, 0 }, // assert_failed carries (expected, got)
    allocator: std.mem.Allocator,

    pub fn deinit(self: *RuntimeError) void {
        self.allocator.free(self.trace);
    }

    pub fn describe(tag: Tag) []const u8 {
        return switch (tag) {
            .stack_overflow => "stack overflow",
            .undefined_slot => "reference to an undefined slot",
            .null_pointer => "null pointer dereference",
            .invalid_continuation_state => "resuming a continuation that is already completed or failed",
            .invalid_instruction => "invalid instruction",
            .internal_error => "internal execution error",
            .assert_failed => "assertion failed",
            .unhandled_effect => "unhandled effect",
            .unresolved_external => "unresolved external value",
            .io_error => "io error",
            .read_not_found => "read target not found",
            .read_invalid_url => "invalid read url",
            .read_forbidden => "read blocked by host policy",
            .read_network_error => "network read failed",
            .read_failed => "read failed",
            .csv_error => "the file does not read as a table",
            .table_mutation_error => "table mutation could not be applied",
            .step_limit => "it ran too long and was stopped",
            .decimal_overflow => "number does not fit in decimal's 16 significant digits",
            .div_by_zero => "division by zero",
            .missing_value => "a value it uses is missing",
            .native_failed => "an operation cannot use the values it was given",
            .wait_cycle => "cells wait on each other's values",
            .out_of_memory => "out of memory",
        };
    }
};

/// One installed handler. The marks snapshot the pushing frame's state so abort can unwind
/// to the handle point; the pad is the instruction after pop-handler; continuation is the
/// sliced remainder of the handled block once a general handler has captured it.
pub const HandlerEntry = struct {
    effect: u64,
    closure: u64,
    frame_sp: u32,
    val_sp: u32,
    dest: bytecode.Register,
    inlineable: bool,
    active: bool = true,
    pad_ip: [*]const Code,
    continuation: ?*Fiber = null,
};

/// A running handler invocation in this fiber. cont == null marks an inline invocation
/// (resume injects locally); otherwise resume goes through the scheduler.
pub const HandlerCall = struct {
    frame_sp: u32,
    val_sp: u32,
    entry_index: u32,
    cont: ?*Fiber,
};

/// A resumable row-mapping frame pushed by `col-apply` (scalar fallback) or `table-apply`.
/// Runs the row closure on the fiber's own stack so handlers, cooperative budgets, slot
/// suspension, and delimited continuations compose uniformly without host-stack recursion.
pub const MapFrame = struct {
    pub const Source = union(enum) {
        columns: []const *obj_mod.Column,
        table: *obj_mod.Table,
    };

    frame_sp: u32,
    val_sp: u32,
    dest: bytecode.Register,
    closure: *obj_mod.ClosureObject,
    output_vec: *obj_mod.Vector,
    row_idx: u32,
    len: u32,
    source: Source,
    mask: ?*obj_mod.Column = null,
};

/// Resumable state for a multi-chunk `col-apply` yielding cooperatively between fixed-size
/// batches. Output chunk vectors live on the fiber heap; only the `Chunk` list uses `fiber.allocator`.
pub const BatchState = struct {
    frame_sp: u32,
    row_pos: u32,
    out_chunks: std.ArrayList(obj_mod.Chunk) = .empty,
};

/// Default stack growth limits for scheduler-owned fibers: a runaway recursion fails with a
/// graceful stack overflow at the limit instead of exhausting process memory, while ordinary
/// deep recursion is bounded by memory, not by a fixed preallocation.
pub const default_val_limit: usize = 1 << 23;
pub const default_frame_limit: usize = 1 << 21;
/// Nesting cap for resumable query-row `MapFrame`s: each active query frame retains tables and
/// output vectors in the fiber arena, so bounding query nesting catches cyclic query recursion
/// as `stack_overflow` long before it exhausts `page_memory_limit`.
pub const default_map_limit: usize = 1 << 14;

/// A warning a run leaves on its cell without failing it: a read that set lines aside.
pub const Note = struct {
    origin: ?u64,
    kind: Kind = .set_aside,
    /// What the page's reader sees: for `columns`, `diagnostic_code.read_columns_prefix` and
    /// then the written type of the read's columns.
    message: []u8,

    pub const Kind = enum(u8) {
        /// Lines a read left out of its table.
        set_aside,
        /// A read with no written type found these columns in its file.
        columns,
    };
};

pub const Fiber = struct {
    allocator: std.mem.Allocator,
    /// Page-tracked allocator for stacks and execution side-tables (val/frame stacks, handlers,
    /// map frames, batch chunks) so deep recursion and wide tables count against `PageMemory`.
    stack_allocator: std.mem.Allocator,
    heap: obj_mod.FiberHeap,
    proto: *const Prototype,
    val_stack: []u64,
    val_sp: usize = 0,
    val_limit: usize,
    frame_stack: []Frame,
    frame_sp: usize = 0,
    frame_limit: usize,
    status: Status = .ready,
    result: ?u64 = null,
    err: ?RuntimeError = null,
    err_payload: [2]u64 = .{ 0, 0 },
    last_executed_count: usize = 0,
    // Effect handlers: handle installs an entry; performs search this fiber's entries, then
    // the parent chain. Sliced continuations and spawned handler fibers deliver their
    // terminal value to the awaiter. For a spawned handler fiber, handler_entry_owner/index
    // name the entry it serves (for masking, re-arming, and landing-pad delivery).
    parent: ?*Fiber = null,
    awaiter: ?*Fiber = null,
    handlers: std.ArrayList(HandlerEntry) = .empty,
    handler_calls: std.ArrayList(HandlerCall) = .empty,
    map_frames: std.ArrayList(MapFrame) = .empty,
    batch_state: ?BatchState = null,
    handler_entry_owner: ?*Fiber = null,
    handler_entry_index: u32 = 0,
    // Slot writes stay buffered in the run's root fiber until the scheduler commits them,
    // so shared slots only ever hold committed durable values: a discarded run can never
    // leave an uncommitted fiber-arena pointer visible to other cells.
    slot_writes: std.AutoHashMapUnmanaged(u16, u64) = .empty,
    // The slots this run actually read, each with the version it read at (first read wins).
    // The scheduler validates these at commit and drives invalidation from them, so reads
    // hidden inside closures flowing through slots are as visible as declared ones.
    slot_reads: std.AutoHashMapUnmanaged(u16, u64) = .empty,
    /// When true (imperative task roots), durable object values loaded from slots are retained in
    /// `retained_durables` so the task stays safe across parks and mid-task reactive updates
    /// without globally pinning unrelated displaced durables.
    retain_slot_reads: bool = false,
    retained_durables: std.ArrayList(*anyopaque) = .empty,
    // Warnings the run leaves on its cell, kept in the root fiber like slot writes; each
    // message is owned by the root's allocator.
    notes: std.ArrayList(Note) = .empty,
    // The failing instruction's own account of the failure, when it has one (the column a
    // read's file lacks); owned by this fiber's allocator.
    err_detail: []u8 = "",

    pub const Status = enum {
        ready,
        running,
        suspended,
        completed,
        failed,
    };

    /// Stacks start small and grow on demand up to the given limits, so a fiber costs
    /// little until it actually recurses deep.
    pub fn init(allocator: std.mem.Allocator, proto: *const Prototype, val_limit: usize, frame_limit: usize) !*Fiber {
        return Fiber.initWithHeap(allocator, allocator, proto, val_limit, frame_limit);
    }

    pub fn initWithHeap(
        allocator: std.mem.Allocator,
        heap_allocator: std.mem.Allocator,
        proto: *const Prototype,
        val_limit: usize,
        frame_limit: usize,
    ) !*Fiber {
        if (val_limit < proto.max_registers or frame_limit == 0) return error.StackOverflow;

        const val_stack = try heap_allocator.alloc(u64, @min(val_limit, @max(@as(usize, proto.max_registers), 64)));
        errdefer heap_allocator.free(val_stack);

        const frame_stack = try heap_allocator.alloc(Frame, @min(frame_limit, 16));
        errdefer heap_allocator.free(frame_stack);

        const self = try allocator.create(Fiber);
        self.* = .{
            .allocator = allocator,
            .stack_allocator = heap_allocator,
            .heap = obj_mod.FiberHeap.init(heap_allocator),
            .proto = proto,
            .val_stack = val_stack,
            .val_limit = val_limit,
            .frame_stack = frame_stack,
            .frame_limit = frame_limit,
        };

        self.frame_stack[0] = Frame{
            .proto = proto,
            .ip = proto.code.ptr,
            .ip_start = proto.code.ptr,
            .bp = 0,
        };
        self.frame_sp = 1;

        @memset(self.val_stack[0..proto.max_registers], 0);
        self.val_sp = proto.max_registers;

        return self;
    }

    pub fn retainSlotRead(self: *Fiber, ptr: *anyopaque) !void {
        try self.retained_durables.append(self.allocator, ptr);
        obj_mod.retain(ptr);
    }

    pub fn releaseRetained(self: *Fiber, ledger: ?*page_memory.MemoryLedger) void {
        for (self.retained_durables.items) |ptr| {
            obj_mod.releaseTracked(ptr, self.allocator, ledger);
        }
        self.retained_durables.clearRetainingCapacity();
    }

    pub fn deinit(self: *Fiber) void {
        self.deinitTracked(null);
    }

    pub fn deinitTracked(self: *Fiber, ledger: ?*page_memory.MemoryLedger) void {
        self.releaseRetained(ledger);
        self.retained_durables.deinit(self.allocator);
        self.slot_writes.deinit(self.allocator);
        self.slot_reads.deinit(self.allocator);
        for (self.notes.items) |note| self.allocator.free(note.message);
        self.notes.deinit(self.allocator);
        if (self.err_detail.len != 0) self.allocator.free(self.err_detail);
        if (self.batch_state) |*bs| {
            bs.out_chunks.deinit(self.stack_allocator);
            self.batch_state = null;
        }
        self.map_frames.deinit(self.stack_allocator);
        self.handler_calls.deinit(self.stack_allocator);
        self.handlers.deinit(self.stack_allocator);
        self.heap.deinit();
        self.stack_allocator.free(self.val_stack);
        self.stack_allocator.free(self.frame_stack);
        if (self.err) |*e| {
            e.deinit();
        }
        self.allocator.destroy(self);
    }

    /// Grows the value stack toward val_limit. Callers index the stack through the fiber, so
    /// relocation is safe; only raw pointers into the old buffer (a runLoop `frame` pointer
    /// never points here) could dangle.
    pub fn ensureVals(self: *Fiber, needed: usize) !void {
        if (needed <= self.val_stack.len) return;
        if (needed > self.val_limit) return error.StackOverflow;
        const new_len = @min(self.val_limit, @max(self.val_stack.len *| 2, needed));
        self.val_stack = try self.stack_allocator.realloc(self.val_stack, new_len);
    }

    /// Grows the frame stack toward frame_limit. Relocates frames, so any held `*Frame`
    /// (runLoop's `frame`) must be refreshed from frame_stack afterwards.
    pub fn ensureFrames(self: *Fiber, needed: usize) !void {
        if (needed <= self.frame_stack.len) return;
        if (needed > self.frame_limit) return error.StackOverflow;
        const new_len = @min(self.frame_limit, @max(self.frame_stack.len *| 2, needed));
        self.frame_stack = try self.stack_allocator.realloc(self.frame_stack, new_len);
    }

    /// The root of this fiber's parent chain. Handler fibers and sliced continuations buffer
    /// slot writes there, so one run has one write set regardless of which fiber stores.
    pub fn writeRoot(self: *Fiber) *Fiber {
        var fiber = self;
        while (fiber.parent) |parent| fiber = parent;
        return fiber;
    }

    /// Calls a handler closure on top of the current stack: payload and continuation in the
    /// param registers, captures after, and a HandlerCall recording the restore point. The
    /// entry stays masked while its handler runs so it cannot catch its own effect.
    pub fn pushHandlerInvocation(
        self: *Fiber,
        entry_index: usize,
        payload: u64,
        cont: ?*Fiber,
    ) !void {
        const closure_obj = obj_mod.ptrFromInt(*obj_mod.ClosureObject, self.handlers.items[entry_index].closure);
        const proto = closure_obj.proto;
        try self.ensureFrames(self.frame_sp + 1);
        const new_bp = self.val_sp;
        try self.ensureVals(new_bp + proto.max_registers);

        try self.handler_calls.append(self.stack_allocator, .{
            .frame_sp = @intCast(self.frame_sp),
            .val_sp = @intCast(self.val_sp),
            .entry_index = @intCast(entry_index),
            .cont = cont,
        });
        self.handlers.items[entry_index].active = false;

        self.frame_stack[self.frame_sp] = .{
            .proto = proto,
            .ip = proto.code.ptr,
            .ip_start = proto.code.ptr,
            .bp = new_bp,
        };
        self.frame_sp += 1;
        @memset(self.val_stack[new_bp .. new_bp + proto.max_registers], 0);
        self.val_stack[new_bp] = payload;
        self.val_stack[new_bp + 1] = if (cont) |k| @intFromPtr(k) else 0;
        const cap_len = closure_obj.captures_len;
        if (cap_len > 0) {
            const base = proto.num_params - cap_len;
            const captures = closure_obj.capturesPtr();
            for (0..cap_len) |i| self.val_stack[new_bp + base + i] = captures[i];
        }
        self.val_sp = new_bp + proto.max_registers;
    }

    /// Unwinds to a handler entry's handle point, delivering the handle expression's value
    /// at the landing pad. Used by abort (handler returns without resuming).
    pub fn abortToEntry(self: *Fiber, entry_index: usize, val: u64) void {
        const entry = self.handlers.items[entry_index];
        self.frame_sp = entry.frame_sp;
        self.val_sp = entry.val_sp;
        self.handlers.shrinkRetainingCapacity(entry_index);
        while (self.handler_calls.items.len > 0 and
            self.handler_calls.items[self.handler_calls.items.len - 1].frame_sp >= entry.frame_sp)
        {
            _ = self.handler_calls.pop();
        }
        while (self.map_frames.items.len > 0 and
            self.map_frames.items[self.map_frames.items.len - 1].frame_sp >= entry.frame_sp)
        {
            _ = self.map_frames.pop();
        }
        if (self.batch_state) |*bs| {
            if (bs.frame_sp >= entry.frame_sp) {
                bs.out_chunks.deinit(self.stack_allocator);
                self.batch_state = null;
            }
        }
        const frame = &self.frame_stack[self.frame_sp - 1];
        self.setReg(frame.bp, entry.dest, val);
        frame.ip = entry.pad_ip;
    }

    pub fn heapAllocator(self: *Fiber) std.mem.Allocator {
        return self.heap.allocator();
    }

    pub inline fn getReg(self: *const Fiber, bp: usize, reg: bytecode.Register) u64 {
        return self.val_stack[bp + reg];
    }

    pub inline fn setReg(self: *Fiber, bp: usize, reg: bytecode.Register, val: u64) void {
        self.val_stack[bp + reg] = val;
    }
};

// VM Runner & Interface
/// Per-slot committed state owned by the scheduler and borrowed by the VM on `load-slot`
/// to suspend on unready slots, record read versions, and retain object reads in tasks.
pub const Slot = struct {
    value: u64 = 0,
    version: u64 = 0,
    ready: bool = false,
    is_object: bool = false,
};

pub const VMStatus = union(enum) {
    yielded,
    suspended_effect: struct {
        effect_id: u64,
        payload: u64,
        payload2: u64 = 0,
        payload_is_object: bool = false,
        payload2_is_object: bool = false,
        fiber: *Fiber,
    },
    suspended_slot: struct {
        slot: u16,
        fiber: *Fiber,
    },
    resume_request: struct {
        target_fiber: *Fiber,
        resume_val: u64,
        caller_fiber: *Fiber,
    },
    completed: u64,
    failed: RuntimeError,
};
