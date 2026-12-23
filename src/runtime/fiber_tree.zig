//! Delimited-continuation fiber tree: a root fiber plus every handler and captured continuation
//! fiber spawned under it, and the active fiber to step next. Shared by reactive cell evaluation
//! and imperative task execution.

const std = @import("std");
const vm_mod = @import("vm.zig");
const VM = vm_mod.VM;
const Fiber = vm_mod.Fiber;
const bytecode = @import("bytecode.zig");
const Prototype = bytecode.Prototype;
const obj_mod = @import("object.zig");
const page_memory = @import("page_memory.zig");

pub const FiberTree = struct {
    /// Owns every fiber allocated for this tree (root, handlers, continuations).
    fibers: std.ArrayList(*Fiber) = .empty,
    /// Non-owning pointer to the root fiber of the current evaluation step.
    root: ?*Fiber = null,
    /// Non-owning pointer to the fiber to resume next; null resumes `root`.
    active: ?*Fiber = null,

    pub fn isRunning(self: *const FiberTree) bool {
        return self.root != null;
    }

    pub fn current(self: *const FiberTree) ?*Fiber {
        return self.active orelse self.root;
    }

    /// Starts a root fiber running `proto` and records it in this tree.
    pub fn startProto(
        self: *FiberTree,
        allocator: std.mem.Allocator,
        heap_alloc: std.mem.Allocator,
        proto: *const Prototype,
    ) !*Fiber {
        const fiber = try Fiber.initWithHeap(
            allocator,
            heap_alloc,
            proto,
            vm_mod.default_val_limit,
            vm_mod.default_frame_limit,
        );
        errdefer fiber.deinit();
        try self.fibers.append(allocator, fiber);
        self.root = fiber;
        self.active = null;
        return fiber;
    }

    /// Spawns a closure fiber as the current root (used by imperative task steps).
    pub fn startClosure(
        self: *FiberTree,
        allocator: std.mem.Allocator,
        heap_alloc: std.mem.Allocator,
        closure_bits: u64,
        args: []const u64,
    ) !*Fiber {
        const fiber = try self.spawnClosure(allocator, heap_alloc, closure_bits, args);
        self.root = fiber;
        self.active = null;
        return fiber;
    }

    /// Clears the active step pointers while keeping previous fibers' arenas alive until `deinit`
    /// (chained tasks may still reference closures or values allocated in an earlier step).
    pub fn clearCurrent(self: *FiberTree) void {
        self.root = null;
        self.active = null;
    }

    /// Spawns a fiber running a closure: args land in the leading param registers and the
    /// closure's captures right after, mirroring the call convention.
    pub fn spawnClosure(
        self: *FiberTree,
        allocator: std.mem.Allocator,
        heap_alloc: std.mem.Allocator,
        closure_bits: u64,
        args: []const u64,
    ) !*Fiber {
        const closure = obj_mod.ptrFromInt(*obj_mod.ClosureObject, closure_bits);
        const fiber = try Fiber.initWithHeap(
            allocator,
            heap_alloc,
            closure.proto,
            vm_mod.default_val_limit,
            vm_mod.default_frame_limit,
        );
        errdefer fiber.deinit();
        for (args, 0..) |arg, index| fiber.val_stack[index] = arg;
        const cap_len = closure.captures_len;
        if (cap_len > 0) {
            const base = closure.proto.num_params - cap_len;
            @memcpy(fiber.val_stack[base..][0..cap_len], closure.capturesPtr()[0..cap_len]);
        }
        try self.fibers.append(allocator, fiber);
        return fiber;
    }

    pub const StepEvent = union(enum) {
        /// Advanced within the tree (yielded, resumed continuation, entered a user handler,
        /// or landed a non-root completion).
        progressed: usize,
        completed: struct { value: u64, executed: usize },
        failed: struct { err: vm_mod.RuntimeError, executed: usize },
        stack_overflow: usize,
        suspended_slot: struct { fiber: *Fiber, slot: u16, executed: usize },
        unhandled_effect: struct {
            fiber: *Fiber,
            effect_id: u64,
            payload: u64,
            payload2: u64,
            payload_is_object: bool,
            payload2_is_object: bool,
            executed: usize,
        },
    };

    /// Executes one VM slice on the active fiber and handles internal tree transitions
    /// (non-root completion landing, continuation resumes, and user `handle` dispatch).
    /// Shared by reactive cell evaluation and imperative task execution.
    pub fn step(
        self: *FiberTree,
        allocator: std.mem.Allocator,
        heap_alloc: std.mem.Allocator,
        vm: *VM,
        budget: usize,
    ) !StepEvent {
        const fiber = self.current().?;
        const status = try vm.resumeFiber(fiber, budget);
        const executed = fiber.last_executed_count;
        return switch (status) {
            .yielded => .{ .progressed = executed },
            .completed => |val| if (landCompletion(vm, fiber, val)) |next| blk: {
                self.active = next;
                break :blk .{ .progressed = executed };
            } else .{ .completed = .{ .value = val, .executed = executed } },
            .resume_request => |req| blk: {
                vm.injectValue(req.target_fiber, req.resume_val);
                self.active = req.target_fiber;
                break :blk .{ .progressed = executed };
            },
            .failed => |err| .{ .failed = .{ .err = err, .executed = executed } },
            .suspended_slot => |ss| blk: {
                self.active = ss.fiber;
                break :blk .{ .suspended_slot = .{ .fiber = ss.fiber, .slot = ss.slot, .executed = executed } };
            },
            .suspended_effect => |eff| blk: {
                const handled = self.startUserHandler(allocator, heap_alloc, eff.fiber, eff.effect_id, eff.payload) catch |err| switch (err) {
                    error.StackOverflow => break :blk .{ .stack_overflow = executed },
                    else => return err,
                };
                if (handled) |next| {
                    self.active = next;
                    break :blk .{ .progressed = executed };
                }
                self.active = eff.fiber;
                break :blk .{ .unhandled_effect = .{
                    .fiber = eff.fiber,
                    .effect_id = eff.effect_id,
                    .payload = eff.payload,
                    .payload2 = eff.payload2,
                    .payload_is_object = eff.payload_is_object,
                    .payload2_is_object = eff.payload2_is_object,
                    .executed = executed,
                } };
            },
        };
    }

    /// Routes a completed fiber's value inside the tree: a captured continuation hands it to
    /// its awaiter, and a handler that finished without resuming lands it at its entry in the
    /// owning fiber. Null for the root, whose value completes the step.
    pub fn landCompletion(vm: *VM, fiber: *Fiber, val: u64) ?*Fiber {
        if (fiber.awaiter) |awaiter| {
            vm.injectValue(awaiter, val);
            return awaiter;
        }
        if (fiber.handler_entry_owner) |owner| {
            owner.abortToEntry(fiber.handler_entry_index, val);
            return owner;
        }
        return null;
    }

    /// Starts the nearest active `handle` for an effect `performer` raised and returns the fiber
    /// to run next; null when no handler in the tree takes the effect, leaving it to built-ins.
    pub fn startUserHandler(
        self: *FiberTree,
        allocator: std.mem.Allocator,
        heap_alloc: std.mem.Allocator,
        performer: *Fiber,
        effect_id: u64,
        payload: u64,
    ) !?*Fiber {
        var owner: ?*Fiber = performer;
        var entry_index: usize = 0;
        const handler_owner = outer: while (owner) |candidate| : (owner = candidate.parent) {
            var index = candidate.handlers.items.len;
            while (index > 0) {
                index -= 1;
                const entry = candidate.handlers.items[index];
                if (entry.active and entry.effect == effect_id) {
                    entry_index = index;
                    break :outer candidate;
                }
            }
        } else return null;

        if (handler_owner == performer) {
            // Inline-able entries are handled in the VM; reaching here in the owning fiber
            // means the handler needs its continuation captured (or the perform was a builtin
            // trap site).
            const entry = handler_owner.handlers.items[entry_index];
            const cont: ?*Fiber = if (entry.inlineable)
                null
            else
                try self.sliceContinuation(allocator, heap_alloc, handler_owner, entry_index);
            try handler_owner.pushHandlerInvocation(entry_index, payload, cont);
            return handler_owner;
        }
        // The performer is a captured continuation. If an outer non-inlineable handler has not
        // yet captured its own continuation, slice the owner so resuming `performer` routes the
        // outer handled body's completion back to this handler.
        const entry = &handler_owner.handlers.items[entry_index];
        if (entry.continuation == null and !entry.inlineable) {
            _ = try self.sliceContinuation(allocator, heap_alloc, handler_owner, entry_index);
            try handler_owner.pushHandlerInvocation(entry_index, payload, performer);
            return handler_owner;
        }
        entry.active = false;
        const handler = try self.spawnClosure(allocator, heap_alloc, entry.closure, &.{
            payload,
            obj_mod.intFromPtr(performer),
        });
        handler.parent = handler_owner;
        handler.handler_entry_owner = handler_owner;
        handler.handler_entry_index = @intCast(entry_index);
        handler.awaiter = if (entry.continuation) |k| k.awaiter else null;
        return handler;
    }

    /// Captures the rest of a handled block: the frames from the handle point down to the
    /// performing instruction copy into a new fiber with rebased bps, together with the handler
    /// entries and invocations they contain. The owner is truncated to the handle point.
    fn sliceContinuation(
        self: *FiberTree,
        allocator: std.mem.Allocator,
        heap_alloc: std.mem.Allocator,
        owner: *Fiber,
        entry_index: usize,
    ) !*Fiber {
        const entry = owner.handlers.items[entry_index];
        const base_frame: usize = entry.frame_sp - 1;
        const base_bp = owner.frame_stack[base_frame].bp;

        const k = try Fiber.initWithHeap(
            allocator,
            heap_alloc,
            owner.proto,
            vm_mod.default_val_limit,
            vm_mod.default_frame_limit,
        );
        errdefer k.deinit();

        const frame_count = owner.frame_sp - base_frame;
        try k.ensureFrames(frame_count);
        try k.ensureVals(owner.val_sp - base_bp);

        const moved_handlers = owner.handlers.items.len - (entry_index + 1);
        var moved_calls: usize = 0;
        for (owner.handler_calls.items) |call| {
            if (call.entry_index > entry_index) moved_calls += 1;
        }
        var moved_maps: usize = 0;
        for (owner.map_frames.items) |mf| {
            if (mf.frame_sp >= entry.frame_sp) moved_maps += 1;
        }
        try k.handlers.ensureUnusedCapacity(k.stack_allocator, moved_handlers);
        try k.handler_calls.ensureUnusedCapacity(k.stack_allocator, moved_calls);
        try k.map_frames.ensureUnusedCapacity(k.stack_allocator, moved_maps);
        try self.fibers.ensureUnusedCapacity(allocator, 1);

        // No fallible operations past this point: owner mutation is atomic.
        for (0..frame_count) |index| {
            var copied = owner.frame_stack[base_frame + index];
            copied.bp -= base_bp;
            k.frame_stack[index] = copied;
        }
        k.frame_sp = frame_count;
        const val_count = owner.val_sp - base_bp;
        @memcpy(k.val_stack[0..val_count], owner.val_stack[base_bp..][0..val_count]);
        k.val_sp = val_count;
        k.status = .suspended;
        k.parent = owner;

        for (owner.handlers.items[entry_index + 1 ..]) |moved| {
            var rebased = moved;
            rebased.frame_sp -= @intCast(base_frame);
            rebased.val_sp -= @intCast(base_bp);
            if (rebased.continuation) |inner_k| {
                inner_k.parent = k;
                if (inner_k.awaiter == owner) inner_k.awaiter = k;
            }
            k.handlers.appendAssumeCapacity(rebased);
        }
        owner.handlers.shrinkRetainingCapacity(entry_index + 1);

        var call_index: usize = 0;
        while (call_index < owner.handler_calls.items.len) {
            const call = owner.handler_calls.items[call_index];
            if (call.entry_index > entry_index) {
                var rebased = call;
                rebased.frame_sp -= @intCast(base_frame);
                rebased.val_sp -= @intCast(base_bp);
                rebased.entry_index -= @intCast(entry_index + 1);
                k.handler_calls.appendAssumeCapacity(rebased);
                _ = owner.handler_calls.orderedRemove(call_index);
            } else {
                call_index += 1;
            }
        }

        var map_index: usize = 0;
        while (map_index < owner.map_frames.items.len) {
            const mf = owner.map_frames.items[map_index];
            if (mf.frame_sp >= entry.frame_sp) {
                var rebased = mf;
                rebased.frame_sp -= @intCast(base_frame);
                rebased.val_sp -= @intCast(base_bp);
                k.map_frames.appendAssumeCapacity(rebased);
                _ = owner.map_frames.orderedRemove(map_index);
            } else {
                map_index += 1;
            }
        }

        owner.frame_sp = entry.frame_sp;
        owner.val_sp = entry.val_sp;
        owner.handlers.items[entry_index].continuation = k;
        self.fibers.appendAssumeCapacity(k);
        return k;
    }

    pub fn deinit(self: *FiberTree, allocator: std.mem.Allocator) void {
        self.deinitTracked(allocator, null);
    }

    pub fn deinitTracked(self: *FiberTree, allocator: std.mem.Allocator, ledger: ?*page_memory.MemoryLedger) void {
        for (self.fibers.items) |fiber| fiber.deinitTracked(ledger);
        self.fibers.deinit(allocator);
        self.* = .{};
    }
};
