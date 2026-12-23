//! Register-based virtual machine.

const std = @import("std");
const Code = @import("bytecode.zig").Code;
const obj_mod = @import("object.zig");
const decimal_mod = @import("decimal.zig");
const table_parse = @import("table_parse.zig");
const value_mod = @import("value.zig");
const vector_ops = @import("vector_ops.zig");
const sym = @import("../base/symbol.zig");
const bytecode = @import("bytecode.zig");
const native_ctx = @import("native_ctx.zig");
const native_mod = @import("native.zig");
const type_table = @import("type_table.zig");
const vm_fiber = @import("vm_fiber.zig");
const vm_batch = @import("vm_batch.zig");
const vm_kernels = @import("vm_kernels.zig");
const scheduler_params = @import("scheduler_params.zig");

pub const CellId = vm_fiber.CellId;
pub const SourceMap = vm_fiber.SourceMap;
pub const Prototype = vm_fiber.Prototype;
pub const Frame = vm_fiber.Frame;
pub const TraceFrame = vm_fiber.TraceFrame;
pub const RuntimeError = vm_fiber.RuntimeError;
pub const HandlerEntry = vm_fiber.HandlerEntry;
pub const HandlerCall = vm_fiber.HandlerCall;
pub const MapFrame = vm_fiber.MapFrame;
pub const default_val_limit = vm_fiber.default_val_limit;
pub const default_frame_limit = vm_fiber.default_frame_limit;
pub const Note = vm_fiber.Note;
pub const Fiber = vm_fiber.Fiber;
pub const Slot = vm_fiber.Slot;
pub const VMStatus = vm_fiber.VMStatus;

pub const VM = struct {
    allocator: std.mem.Allocator,
    /// Borrowed view of the scheduler's committed slot table.
    slots: []const Slot = &.{},
    /// Narrow context shared with native cores and batch evaluation.
    native_ctx: native_ctx.NativeContext,
    // Reactive state overrides and the currently running cell, supplied by the scheduler so a
    // local `handle !state cur` observes the live UI override rather than the static default.
    params: ?*const scheduler_params.ParamStore = null,
    active_cell_id: ?CellId = null,
    // Optional host-supplied binary columnar table decoder (`.kcl`).
    columnar_decoder: ?table_parse.ColumnarDecoder = null,

    // Initialization & Lifecycle
    pub fn init(allocator: std.mem.Allocator) VM {
        return .{
            .allocator = allocator,
            .native_ctx = .{ .allocator = allocator },
        };
    }

    pub fn deinit(self: *VM) void {
        self.native_ctx.deinit();
    }

    pub fn setTypes(self: *VM, types: ?*const type_table.Table) void {
        self.native_ctx.types = types;
    }

    // Fiber Execution API
    /// Resumes execution of a fiber under a cooperative instruction budget.
    pub fn resumeFiber(self: *VM, fiber: *Fiber, budget: usize) !VMStatus {
        if (fiber.status == .completed) return .{ .completed = fiber.result.? };
        if (fiber.status == .failed) return .{ .failed = fiber.err.? };

        fiber.status = .running;
        self.native_ctx.active_fiber = fiber;
        self.native_ctx.slots = self.slots;
        defer {
            self.native_ctx.active_fiber = null;
            self.native_ctx.slots = &.{};
        }
        const res = self.runLoop(fiber, budget) catch |err| {
            fiber.status = .failed;
            const r_err = self.buildRuntimeError(err, fiber);
            fiber.err = r_err;
            return .{ .failed = r_err };
        };

        switch (res) {
            .yielded => {
                fiber.status = .suspended;
                return .yielded;
            },
            .suspended_slot => |slot| {
                fiber.status = .suspended;
                return .{ .suspended_slot = .{ .slot = slot, .fiber = fiber } };
            },
            .suspended_effect => |eff| {
                fiber.status = .suspended;
                return .{ .suspended_effect = .{
                    .effect_id = eff.effect_id,
                    .payload = eff.payload,
                    .payload2 = eff.payload2,
                    .payload_is_object = eff.payload_is_object,
                    .payload2_is_object = eff.payload2_is_object,
                    .fiber = fiber,
                } };
            },
            .resume_request => |req| {
                fiber.status = .suspended;
                return .{ .resume_request = .{
                    .target_fiber = req.target_fiber,
                    .resume_val = req.resume_val,
                    .caller_fiber = fiber,
                } };
            },
            .completed => |val| {
                fiber.status = .completed;
                fiber.result = val;
                return .{ .completed = val };
            },
        }
    }

    /// Resumes a suspended fiber, injecting a value as the result of the suspending instruction (perform/resume).
    pub fn resumeFiberWithVal(self: *VM, fiber: *Fiber, val: u64, budget: usize) !VMStatus {
        if (fiber.status == .completed) return .{ .completed = fiber.result.? };
        if (fiber.status == .failed) return .{ .failed = fiber.err.? };

        self.injectValue(fiber, val);
        return self.resumeFiber(fiber, budget);
    }

    /// Writes a value into the target register of the instruction a fiber suspended on
    /// (perform, resume, call-native, div/mod), without running the fiber. No-op for
    /// instructions that do not write a result register (such as `assert`).
    pub fn injectValue(self: *VM, fiber: *Fiber, val: u64) void {
        _ = self;
        const frame = &fiber.frame_stack[fiber.frame_sp - 1];
        const inst = activeInst(frame);
        if (inst.tag.spec().writes_a) fiber.setReg(frame.bp, inst.a, val);
    }

    // Closure Execution (Row Mapping)
    inline fn maskRowActive(mask: ?*obj_mod.Column, row_idx: usize) bool {
        const m = mask orelse return true;
        const ref = obj_mod.seqResolve(m, row_idx);
        if (ref.vec.nullable != 0 and ref.isNull()) return false;
        return ref.get(bool);
    }

    inline fn writeInactiveCell(out_vec: *obj_mod.Vector, row_idx: usize) void {
        if (out_vec.nullable != 0) out_vec.setNull(row_idx);
    }

    fn loadMapRow(
        fiber_heap: std.mem.Allocator,
        fiber: *Fiber,
        mf: MapFrame,
        bp: usize,
    ) !void {
        switch (mf.source) {
            .columns => |cols| {
                for (cols, 0..) |col, col_idx| {
                    fiber.val_stack[bp + col_idx] = try value_mod.readColumnRegisterValue(fiber_heap, col, mf.row_idx);
                }
            },
            .table => |tbl| {
                const record = try value_mod.tableRowRecord(fiber_heap, tbl, mf.row_idx);
                fiber.val_stack[bp] = @intFromPtr(record);
            },
        }
        copyCaptures(fiber, mf.closure, bp);
    }

    /// Pushes a resumable `MapFrame` and the first active row's closure frame onto `fiber`, or
    /// immediately seals `output_vec` into `dest` when no active rows exist.
    fn pushMapFrame(
        fiber_heap: std.mem.Allocator,
        fiber: *Fiber,
        dest: bytecode.Register,
        closure: *obj_mod.ClosureObject,
        output_vec: *obj_mod.Vector,
        len: u32,
        source: MapFrame.Source,
        mask: ?*obj_mod.Column,
    ) !void {
        var first_row: u32 = 0;
        while (first_row < len and !maskRowActive(mask, first_row)) : (first_row += 1) {
            writeInactiveCell(output_vec, first_row);
        }
        if (first_row >= len) {
            const cur_frame = &fiber.frame_stack[fiber.frame_sp - 1];
            try vm_kernels.storeColumnVector(fiber_heap, fiber, cur_frame, dest, output_vec);
            return;
        }
        const saved_frame_sp = fiber.frame_sp;
        const saved_val_sp = fiber.val_sp;
        const proto = closure.proto;
        if (fiber.map_frames.items.len >= vm_fiber.default_map_limit) return error.StackOverflow;
        try fiber.ensureFrames(saved_frame_sp + 1);
        try fiber.ensureVals(saved_val_sp + proto.max_registers);

        const mf: MapFrame = .{
            .frame_sp = @intCast(saved_frame_sp),
            .val_sp = @intCast(saved_val_sp),
            .dest = dest,
            .closure = closure,
            .output_vec = output_vec,
            .row_idx = first_row,
            .len = len,
            .source = source,
            .mask = mask,
        };
        try fiber.map_frames.append(fiber.stack_allocator, mf);
        errdefer {
            _ = fiber.map_frames.pop();
            fiber.frame_sp = saved_frame_sp;
            fiber.val_sp = saved_val_sp;
        }

        fiber.frame_stack[saved_frame_sp] = .{
            .proto = proto,
            .ip = proto.code.ptr,
            .ip_start = proto.code.ptr,
            .bp = saved_val_sp,
        };
        fiber.frame_sp = saved_frame_sp + 1;
        fiber.val_sp = saved_val_sp + proto.max_registers;
        @memset(fiber.val_stack[saved_val_sp + proto.num_params .. saved_val_sp + proto.max_registers], 0);
        try loadMapRow(fiber_heap, fiber, mf, saved_val_sp);
    }

    pub fn evalBatch(
        self: *VM,
        allocator: std.mem.Allocator,
        proto: *const bytecode.Prototype,
        captures: []const u64,
        inputs: []const *const obj_mod.Vector,
    ) !*obj_mod.Vector {
        return vm_batch.evalBatch(&self.native_ctx, allocator, proto, captures, inputs);
    }

    /// Captured values occupy the registers right after the declared params.
    pub fn copyCaptures(fiber: *Fiber, closure_obj: *obj_mod.ClosureObject, bp: usize) void {
        const cap_len = closure_obj.captures_len;
        if (cap_len == 0) return;
        const base = closure_obj.proto.num_params - cap_len;
        const captures = closure_obj.capturesPtr();
        for (0..cap_len) |i| {
            fiber.val_stack[bp + base + i] = captures[i];
        }
    }

    const RunResult = union(enum) {
        yielded,
        suspended_slot: u16,
        suspended_effect: struct {
            effect_id: u64,
            payload: u64,
            payload2: u64 = 0,
            payload_is_object: bool = false,
            payload2_is_object: bool = false,
        },
        resume_request: struct {
            target_fiber: *Fiber,
            resume_val: u64,
        },
        completed: u64,
    };

    // Interpreter Engine
    pub fn runLoop(self: *VM, fiber: *Fiber, budget: usize) !RunResult {
        var instructions_executed: usize = 0;
        defer fiber.last_executed_count = instructions_executed;
        var frame = &fiber.frame_stack[fiber.frame_sp - 1];
        const fiber_heap = fiber.heapAllocator();

        // Helper to fetch the next instruction and increment counters inline
        const dispatch = struct {
            inline fn next(ip: *[*]const Code, ie: *usize, inst: *Code) Code.Tag {
                inst.* = ip.*[0];
                ip.* += 1;
                ie.* += 1;
                return inst.tag;
            }
        }.next;

        var inst: Code = undefined;

        sw: switch (dispatch(&frame.ip, &instructions_executed, &inst)) {
            .@"const" => {
                fiber.setReg(frame.bp, inst.a, frame.proto.constants[inst.getU32()]);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"const-string" => {
                const bytes = frame.proto.string_constants[inst.getU32()];
                const str = try obj_mod.StringObject.init(fiber_heap, bytes);
                fiber.setReg(frame.bp, inst.a, @intFromPtr(str));
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .move => {
                fiber.setReg(frame.bp, inst.a, fiber.getReg(frame.bp, inst.b));
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"load-slot" => {
                const slot: u16 = @intCast(inst.getU32());
                const root = fiber.writeRoot();
                if (root.slot_writes.get(slot)) |buffered| {
                    fiber.setReg(frame.bp, inst.a, buffered);
                } else {
                    if (slot >= self.slots.len) {
                        return error.UndefinedSlot;
                    }
                    const entry = self.slots[slot];
                    if (!entry.ready) {
                        return RunResult{ .suspended_slot = slot };
                    }
                    const read = try root.slot_reads.getOrPut(root.allocator, slot);
                    if (!read.found_existing) {
                        read.value_ptr.* = entry.version;
                        if (root.retain_slot_reads and entry.is_object and obj_mod.isHeapBits(entry.value)) {
                            try root.retainSlotRead(obj_mod.ptrFromInt(*anyopaque, entry.value));
                        }
                    } else if (root.retain_slot_reads and read.value_ptr.* != entry.version) {
                        read.value_ptr.* = entry.version;
                        if (entry.is_object and obj_mod.isHeapBits(entry.value)) {
                            try root.retainSlotRead(obj_mod.ptrFromInt(*anyopaque, entry.value));
                        }
                    }
                    fiber.setReg(frame.bp, inst.a, entry.value);
                }
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"store-slot" => {
                const slot: u16 = @intCast(inst.getU32());
                const root = fiber.writeRoot();
                try root.slot_writes.put(root.allocator, slot, fiber.getReg(frame.bp, inst.a));
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            inline .@"add-int",
            .@"sub-int",
            .@"mul-int",
            .@"add-float",
            .@"sub-float",
            .@"mul-float",
            .@"add-decimal",
            .@"sub-decimal",
            .@"mul-decimal",
            .@"eq-int",
            .@"lt-int",
            .@"le-int",
            .@"gt-int",
            .@"ge-int",
            .@"eq-float",
            .@"lt-float",
            .@"le-float",
            .@"gt-float",
            .@"ge-float",
            .@"eq-decimal",
            .@"lt-decimal",
            .@"le-decimal",
            .@"gt-decimal",
            .@"ge-decimal",
            .@"date-diff",
            .@"date-add",
            .@"time-add",
            .@"combine-datetime",
            .@"eq-value",
            .@"lt-value",
            .@"le-value",
            .@"gt-value",
            .@"ge-value",
            => |tag| {
                const lhs = fiber.getReg(frame.bp, inst.b);
                const rhs = fiber.getReg(frame.bp, inst.c);
                fiber.setReg(frame.bp, inst.a, try vector_ops.evalScalarBinary(tag, lhs, rhs));
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            inline .not,
            .@"neg-int",
            .@"neg-float",
            .@"neg-decimal",
            .@"int-to-float",
            .@"int-to-decimal",
            .@"decimal-to-float",
            .@"float-to-decimal",
            => |tag| {
                fiber.setReg(frame.bp, inst.a, try vector_ops.evalScalarUnary(tag, fiber.getReg(frame.bp, inst.b)));
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"div-int", .@"mod-int", .@"div-float", .@"div-decimal" => {
                const lhs = fiber.getReg(frame.bp, inst.b);
                const rhs = fiber.getReg(frame.bp, inst.c);
                fiber.setReg(frame.bp, inst.a, switch (inst.tag) {
                    .@"div-int" => if (rhs == 0) {
                        return RunResult{ .suspended_effect = .{
                            .effect_id = sym.Symbol.@"div-by-zero".value(),
                            .payload = 0,
                        } };
                    } else @bitCast(std.math.divTrunc(i64, @bitCast(lhs), @bitCast(rhs)) catch
                        @as(i64, std.math.minInt(i64))),
                    .@"mod-int" => if (rhs == 0) {
                        return RunResult{ .suspended_effect = .{
                            .effect_id = sym.Symbol.@"div-by-zero".value(),
                            .payload = 0,
                        } };
                    } else blk: {
                        const lhs_i: i64 = @bitCast(lhs);
                        const rhs_i: i64 = @bitCast(rhs);
                        const q = std.math.divTrunc(i64, lhs_i, rhs_i) catch break :blk @as(u64, 0);
                        break :blk @bitCast(lhs_i -% q *% rhs_i);
                    },
                    .@"div-float" => if (@as(f64, @bitCast(rhs)) == 0.0) {
                        return RunResult{ .suspended_effect = .{
                            .effect_id = sym.Symbol.@"div-by-zero".value(),
                            .payload = 0,
                        } };
                    } else @bitCast(@as(f64, @bitCast(lhs)) / @as(f64, @bitCast(rhs))),
                    .@"div-decimal" => decimal_mod.div(lhs, rhs) catch |err| switch (err) {
                        error.Overflow => return error.DecimalOverflow,
                        error.DivisionByZero => return RunResult{ .suspended_effect = .{
                            .effect_id = sym.Symbol.@"div-by-zero".value(),
                            .payload = 0,
                        } },
                    },
                    else => unreachable,
                });
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .unbox => {
                const val = fiber.getReg(frame.bp, inst.b);
                if (val == 0) {
                    return RunResult{ .suspended_effect = .{
                        .effect_id = sym.Symbol.null.value(),
                        .payload = 0,
                    } };
                }
                const variant = obj_mod.ptrFromInt(*obj_mod.Variant, val);
                fiber.setReg(frame.bp, inst.a, variant.payload);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"variant-tag" => {
                const val = fiber.getReg(frame.bp, inst.b);
                const tag = if (val & 1 == 1)
                    val >> 1
                else
                    @as(u64, obj_mod.ptrFromInt(*obj_mod.Variant, val).tag);
                fiber.setReg(frame.bp, inst.a, tag);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .assert => {
                if (fiber.getReg(frame.bp, inst.a) == 0) {
                    return RunResult{ .suspended_effect = .{
                        .effect_id = sym.Symbol.@"assert-failed".value(),
                        .payload = fiber.getReg(frame.bp, inst.b),
                        .payload2 = fiber.getReg(frame.bp, inst.c),
                        .payload_is_object = inst.auxGotIsObject(),
                        .payload2_is_object = inst.auxExpectedIsObject(),
                    } };
                }
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .jmp, .@"jmp-if-zero" => {
                const should_jump = (inst.tag == .jmp) or (fiber.getReg(frame.bp, inst.a) == 0);
                if (should_jump) {
                    const offset = inst.getI32();
                    const is_backward = offset < 0;
                    if (offset >= 0) {
                        frame.ip += @as(usize, @intCast(offset));
                    } else {
                        frame.ip -= @as(usize, @abs(offset));
                    }
                    if (is_backward and instructions_executed >= budget) {
                        return .yielded;
                    }
                }
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .call => {
                const callee_val = fiber.getReg(frame.bp, inst.a);
                if (callee_val == 0) return error.NullPointerDereference;
                const closure_obj = obj_mod.ptrFromInt(*obj_mod.ClosureObject, callee_val);
                const closure = closure_obj.proto;

                const new_bp = frame.bp + inst.b;
                try fiber.ensureFrames(fiber.frame_sp + 1);
                try fiber.ensureVals(new_bp + closure.max_registers);

                fiber.frame_stack[fiber.frame_sp] = Frame{
                    .proto = closure,
                    .ip = closure.code.ptr,
                    .ip_start = closure.code.ptr,
                    .bp = new_bp,
                };
                fiber.frame_sp += 1;
                frame = &fiber.frame_stack[fiber.frame_sp - 1];

                @memset(fiber.val_stack[new_bp + closure.num_params .. new_bp + closure.max_registers], 0);
                copyCaptures(fiber, closure_obj, new_bp);
                fiber.val_sp = new_bp + closure.max_registers;

                if (instructions_executed >= budget) {
                    return .yielded;
                }
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"tail-call" => {
                const callee_val = fiber.getReg(frame.bp, inst.a);
                if (callee_val == 0) return error.NullPointerDereference;
                const closure_obj = obj_mod.ptrFromInt(*obj_mod.ClosureObject, callee_val);
                const closure = closure_obj.proto;

                try fiber.ensureVals(frame.bp + closure.max_registers);

                const window = inst.b;
                const param_count = closure.num_params - closure_obj.captures_len;
                for (0..param_count) |i| {
                    fiber.val_stack[frame.bp + i] = fiber.val_stack[frame.bp + window + i];
                }
                @memset(fiber.val_stack[frame.bp + closure.num_params .. frame.bp + closure.max_registers], 0);
                copyCaptures(fiber, closure_obj, frame.bp);
                fiber.val_sp = frame.bp + closure.max_registers;

                frame.proto = closure;
                frame.ip = closure.code.ptr;
                frame.ip_start = closure.code.ptr;

                if (instructions_executed >= budget) {
                    return .yielded;
                }
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            // Direct self-recursion: the callee is the running frame's own prototype, so there is no
            // closure to dereference and (a top-level def captures nothing) no captures to copy. The
            // argument window is in A. These mirror call/tail-call otherwise.
            .@"call-self" => {
                const closure = frame.proto;
                const new_bp = frame.bp + inst.a;
                try fiber.ensureFrames(fiber.frame_sp + 1);
                try fiber.ensureVals(new_bp + closure.max_registers);

                fiber.frame_stack[fiber.frame_sp] = Frame{
                    .proto = closure,
                    .ip = closure.code.ptr,
                    .ip_start = closure.code.ptr,
                    .bp = new_bp,
                };
                fiber.frame_sp += 1;
                frame = &fiber.frame_stack[fiber.frame_sp - 1];

                @memset(fiber.val_stack[new_bp + closure.num_params .. new_bp + closure.max_registers], 0);
                fiber.val_sp = new_bp + closure.max_registers;

                if (instructions_executed >= budget) {
                    return .yielded;
                }
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"tail-call-self" => {
                const closure = frame.proto;
                try fiber.ensureVals(frame.bp + closure.max_registers);

                const window = inst.a;
                for (0..closure.num_params) |i| {
                    fiber.val_stack[frame.bp + i] = fiber.val_stack[frame.bp + window + i];
                }
                @memset(fiber.val_stack[frame.bp + closure.num_params .. frame.bp + closure.max_registers], 0);
                fiber.val_sp = frame.bp + closure.max_registers;

                frame.ip = closure.code.ptr;
                frame.ip_start = closure.code.ptr;

                if (instructions_executed >= budget) {
                    return .yielded;
                }
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .ret => {
                if (inst.a != 0) {
                    fiber.setReg(frame.bp, 0, fiber.getReg(frame.bp, inst.a));
                }
                const val = fiber.getReg(frame.bp, 0); // return value is always in r0
                // Returning from a handler invocation's root frame is abort: the handler
                // body's value becomes the handle expression's value at the landing pad.
                if (fiber.handler_calls.items.len > 0) {
                    const call = fiber.handler_calls.items[fiber.handler_calls.items.len - 1];
                    if (fiber.frame_sp - 1 == call.frame_sp) {
                        _ = fiber.handler_calls.pop();
                        fiber.abortToEntry(call.entry_index, val);
                        frame = &fiber.frame_stack[fiber.frame_sp - 1];
                        if (instructions_executed >= budget) return .yielded;
                        continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
                    }
                }
                // Pop any handlers installed by the exiting frame (e.g. an early `return` inside
                // a `handle` block before reaching `pop-handler`).
                while (fiber.handlers.items.len > 0 and fiber.handlers.items[fiber.handlers.items.len - 1].frame_sp >= fiber.frame_sp) {
                    _ = fiber.handlers.pop();
                }
                // Returning from a row-mapping closure writes the row result and advances to the
                // next row on the same fiber stack, or seals the output column when done.
                if (fiber.map_frames.items.len > 0) {
                    const mf = &fiber.map_frames.items[fiber.map_frames.items.len - 1];
                    if (fiber.frame_sp - 1 == mf.frame_sp) {
                        try value_mod.writeVectorRegisterValue(fiber_heap, &mf.output_vec, mf.row_idx, val, .borrow);
                        mf.row_idx += 1;
                        while (mf.row_idx < mf.len and !maskRowActive(mf.mask, mf.row_idx)) : (mf.row_idx += 1) {
                            writeInactiveCell(mf.output_vec, mf.row_idx);
                        }
                        if (mf.row_idx < mf.len) {
                            const closure = mf.closure;
                            const bp: usize = mf.val_sp;
                            try fiber.ensureVals(bp + closure.proto.max_registers);
                            frame = &fiber.frame_stack[mf.frame_sp];
                            frame.* = .{
                                .proto = closure.proto,
                                .ip = closure.proto.code.ptr,
                                .ip_start = closure.proto.code.ptr,
                                .bp = bp,
                            };
                            @memset(fiber.val_stack[bp + closure.proto.num_params .. bp + closure.proto.max_registers], 0);
                            try loadMapRow(fiber_heap, fiber, mf.*, bp);
                            fiber.val_sp = bp + closure.proto.max_registers;
                            if (instructions_executed >= budget) return .yielded;
                            continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
                        }
                        const finished = fiber.map_frames.pop().?;
                        fiber.frame_sp = finished.frame_sp;
                        fiber.val_sp = finished.val_sp;
                        frame = &fiber.frame_stack[fiber.frame_sp - 1];
                        try vm_kernels.storeColumnVector(fiber_heap, fiber, frame, finished.dest, finished.output_vec);
                        if (instructions_executed >= budget) return .yielded;
                        continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
                    }
                }
                fiber.frame_sp -= 1;
                if (fiber.frame_sp == 0) {
                    return .{ .completed = val };
                }
                const prev_frame = &fiber.frame_stack[fiber.frame_sp - 1];

                // Clear the rest of the callee frame registers, keeping r0 intact as the return value
                if (frame.proto.max_registers > 1) {
                    @memset(fiber.val_stack[frame.bp + 1 .. frame.bp + frame.proto.max_registers], 0);
                }
                fiber.val_sp = frame.bp + 1;
                frame = prev_frame;

                if (instructions_executed >= budget) {
                    return .yielded;
                }
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .perform => {
                const effect_id = fiber.getReg(frame.bp, inst.b);
                var payload = fiber.getReg(frame.bp, inst.c);
                if (self.params) |params| {
                    if (self.active_cell_id) |cell_id| {
                        if (try params.resumeValue(cell_id, effect_id, payload, fiber.heapAllocator())) |live| {
                            payload = live;
                        }
                    }
                }
                // An inlineable handler in this fiber runs as an ordinary call on top of
                // the performing frame; everything else goes to the scheduler.
                var index = fiber.handlers.items.len;
                while (index > 0) {
                    index -= 1;
                    const entry = fiber.handlers.items[index];
                    if (!entry.active or entry.effect != effect_id) continue;
                    if (!entry.inlineable) break;
                    try fiber.pushHandlerInvocation(index, payload, null);
                    frame = &fiber.frame_stack[fiber.frame_sp - 1];
                    if (instructions_executed >= budget) return .yielded;
                    continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
                }
                return RunResult{ .suspended_effect = .{
                    .effect_id = effect_id,
                    .payload = payload,
                } };
            },
            .@"resume" => {
                const resume_val = fiber.getReg(frame.bp, inst.c);
                if (fiber.handler_calls.items.len > 0) {
                    const call = fiber.handler_calls.items[fiber.handler_calls.items.len - 1];
                    if (fiber.frame_sp - 1 == call.frame_sp and call.cont == null) {
                        // Inline tail resume: pop the handler frame, re-arm the entry, and
                        // continue the suspended computation with the reply injected.
                        _ = fiber.handler_calls.pop();
                        fiber.handlers.items[call.entry_index].active = true;
                        fiber.frame_sp = call.frame_sp;
                        fiber.val_sp = call.val_sp;
                        frame = &fiber.frame_stack[fiber.frame_sp - 1];
                        const pending = activeInst(frame);
                        if (pending.tag.spec().writes_a) fiber.setReg(frame.bp, pending.a, resume_val);
                        if (instructions_executed >= budget) return .yielded;
                        continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
                    }
                    if (fiber.frame_sp - 1 == call.frame_sp) {
                        // General handler resuming its captured continuation: re-arm the
                        // entry and route the handled block's result to this resume.
                        const entry = &fiber.handlers.items[call.entry_index];
                        entry.active = true;
                        if (entry.continuation) |k| k.awaiter = fiber;
                    }
                } else if (fiber.handler_entry_owner) |owner| {
                    // Spawned handler fiber: same re-arm and re-pointing on its entry.
                    const entry = &owner.handlers.items[fiber.handler_entry_index];
                    entry.active = true;
                    if (entry.continuation) |k| k.awaiter = fiber;
                }

                const target_val = fiber.getReg(frame.bp, inst.b);
                if (target_val == 0) return error.NullPointerDereference;
                const target_fiber = obj_mod.ptrFromInt(*Fiber, target_val);
                if (target_fiber.status == .completed or target_fiber.status == .failed) {
                    return error.InvalidContinuationState;
                }
                return RunResult{ .resume_request = .{
                    .target_fiber = target_fiber,
                    .resume_val = resume_val,
                } };
            },
            .@"push-handler" => {
                const desc = frame.proto.descriptors[inst.getU32()].push_handler;
                const offset = desc.pad_offset;
                const pad_ip = if (offset >= 0)
                    frame.ip + @as(usize, @intCast(offset))
                else
                    frame.ip - @as(usize, @abs(offset));
                try fiber.handlers.append(fiber.stack_allocator, .{
                    .effect = fiber.getReg(frame.bp, desc.effect),
                    .closure = fiber.getReg(frame.bp, desc.handler),
                    .frame_sp = @intCast(fiber.frame_sp),
                    .val_sp = @intCast(fiber.val_sp),
                    .dest = inst.a,
                    .inlineable = desc.inlineable,
                    .pad_ip = pad_ip,
                });
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"pop-handler" => {
                const val = fiber.getReg(frame.bp, inst.b);
                if (fiber.handlers.items.len == 0) {
                    // A sliced continuation reached its delimiter: the handled block is
                    // complete; the value flows to whoever resumed it.
                    return .{ .completed = val };
                }
                _ = fiber.handlers.pop();
                fiber.setReg(frame.bp, inst.a, val);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"vec-alloc" => {
                const data_type = inst.auxDataType();
                const nullable = inst.auxNullable();
                const len: u32 = @intCast(fiber.getReg(frame.bp, inst.b));
                const vec = if (nullable)
                    try obj_mod.Vector.initFlatNullable(fiber_heap, data_type, len)
                else
                    try obj_mod.Vector.initFlat(fiber_heap, data_type, len);
                fiber.setReg(frame.bp, inst.a, @intFromPtr(vec));
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"vec-seal" => {
                const vec_bits = fiber.getReg(frame.bp, inst.b);
                if (vec_bits == 0) return error.NullPointerDereference;
                const vec = obj_mod.ptrFromInt(*obj_mod.Vector, vec_bits);
                try vm_kernels.storeColumnVector(fiber_heap, fiber, frame, inst.a, vec);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"make-record" => {
                const desc = frame.proto.descriptors[inst.getU32()].make_record;
                const fields = desc.fields.slice(frame.proto.desc_regs);
                if (fields.len > obj_mod.max_table_columns) return error.IndexOutOfBounds;
                var values: [obj_mod.max_table_columns]obj_mod.Value = undefined;
                for (fields, 0..) |field_reg, i| {
                    values[i] = .{ .bits = fiber.getReg(frame.bp, field_reg) };
                }
                const record = try obj_mod.Record.init(fiber_heap, desc.schema, values[0..fields.len]);
                fiber.setReg(frame.bp, inst.a, @intFromPtr(record));
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"make-closure" => {
                const desc = frame.proto.descriptors[inst.getU32()].make_closure;
                const cap_regs = desc.captures.slice(frame.proto.desc_regs);
                const closure = try obj_mod.ClosureObject.alloc(fiber_heap, desc.proto, cap_regs.len);
                const dst = closure.capturesPtr();
                for (cap_regs, 0..) |cap_reg, i| {
                    dst[i] = fiber.getReg(frame.bp, cap_reg);
                }
                fiber.setReg(frame.bp, inst.a, @intFromPtr(closure));
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"make-variant" => {
                const packed_tag = frame.proto.constants[inst.c];
                const payload = fiber.getReg(frame.bp, inst.b);
                const variant = try obj_mod.Variant.init(
                    fiber_heap,
                    bytecode.unpackVariantTag(packed_tag),
                    bytecode.unpackVariantKind(packed_tag),
                    payload,
                );
                fiber.setReg(frame.bp, inst.a, @intFromPtr(variant));
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"self-closure" => {
                const closure = try obj_mod.ClosureObject.init(fiber.heapAllocator(), frame.proto, &.{});
                fiber.setReg(frame.bp, inst.a, @intFromPtr(closure));
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .get => {
                const idx = std.math.cast(usize, fiber.getReg(frame.bp, inst.c)) orelse return error.IndexOutOfBounds;
                fiber.setReg(frame.bp, inst.a, try executeGet(fiber_heap, fiber.getReg(frame.bp, inst.b), idx));
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"get-imm" => {
                fiber.setReg(frame.bp, inst.a, try executeGet(fiber_heap, fiber.getReg(frame.bp, inst.b), inst.c));
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"get-row" => {
                const index = std.math.cast(usize, fiber.getReg(frame.bp, inst.c)) orelse return error.IndexOutOfBounds;
                fiber.setReg(frame.bp, inst.a, try executeGetRow(fiber_heap, fiber.getReg(frame.bp, inst.b), index));
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"get-row-imm" => {
                fiber.setReg(frame.bp, inst.a, try executeGetRow(fiber_heap, fiber.getReg(frame.bp, inst.b), inst.c));
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .set => {
                const vec_reg_val = fiber.getReg(frame.bp, inst.a);
                const idx_reg_val = fiber.getReg(frame.bp, inst.b);
                const val_reg_val = fiber.getReg(frame.bp, inst.c);

                if (vec_reg_val == 0) return error.NullPointerDereference;
                const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, vec_reg_val);
                if (header.owner == .durable) return error.UnsupportedTypeForOperation;
                const idx = std.math.cast(usize, idx_reg_val) orelse return error.IndexOutOfBounds;

                switch (header.type_tag) {
                    .vector => {
                        var vec = @as(*obj_mod.Vector, @ptrCast(@alignCast(header)));
                        if (idx >= vec.len) return error.IndexOutOfBounds;
                        // A long string may grow the vector's string buffer, moving the vector.
                        // Borrow `val_reg_val` without clobbering `inst.c`: `inst.c` is an SSA
                        // register that later ops (e.g. CSE or dependent select columns) may read.
                        try value_mod.writeVectorRegisterValue(fiber_heap, &vec, idx, val_reg_val, .borrow);
                        if (@intFromPtr(vec) != vec_reg_val) fiber.setReg(frame.bp, inst.a, @intFromPtr(vec));
                    },
                    .string => {
                        const str = @as(*obj_mod.StringObject, @ptrCast(@alignCast(header)));
                        if (idx >= str.len) return error.IndexOutOfBounds;
                        const mutable_bytes = @constCast(str.bytesPtr());
                        mutable_bytes[idx] = @as(u8, @intCast(val_reg_val));
                    },
                    .record => {
                        const rec = @as(*obj_mod.Record, @ptrCast(@alignCast(header)));
                        if (idx >= rec.schema.fields_len) return error.IndexOutOfBounds;
                        rec.valuesPtr()[idx] = .{ .bits = val_reg_val };
                    },
                    .table => {
                        const tbl = @as(*obj_mod.Table, @ptrCast(@alignCast(header)));
                        if (idx >= tbl.schema.fields_len) return error.IndexOutOfBounds;
                        if (val_reg_val == 0) return error.NullPointerDereference;
                        tbl.col(idx).data = obj_mod.ptrFromInt(*obj_mod.Column, val_reg_val);
                    },
                    .column => return error.UnsupportedTypeForOperation,
                    else => return error.UnsupportedTypeForOperation,
                }
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .len => {
                const obj_reg_val = fiber.getReg(frame.bp, inst.b);
                if (obj_reg_val == 0) return error.NullPointerDereference;
                const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, obj_reg_val);
                const length = vector_ops.objectLen(header) orelse return error.UnsupportedTypeForOperation;
                fiber.setReg(frame.bp, inst.a, @as(u64, length));
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"slice-tail" => {
                const recv = fiber.getReg(frame.bp, inst.b);
                if (recv == 0) return error.NullPointerDereference;
                const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, recv);
                const result = try obj_mod.sliceTail(fiber.heapAllocator(), header, inst.c);
                fiber.setReg(frame.bp, inst.a, @intFromPtr(result));
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .slice => {
                const desc = frame.proto.descriptors[inst.getU32()].slice;
                const recv = fiber.getReg(frame.bp, desc.receiver);
                if (recv == 0) return error.NullPointerDereference;
                const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, recv);
                const start: u32 = @intCast(std.math.clamp(@as(i64, @bitCast(fiber.getReg(frame.bp, desc.start))), 0, std.math.maxInt(u32)));
                const end: u32 = @intCast(std.math.clamp(@as(i64, @bitCast(fiber.getReg(frame.bp, desc.end))), 0, std.math.maxInt(u32)));
                const result = try obj_mod.sliceRange(fiber.heapAllocator(), header, start, end);
                fiber.setReg(frame.bp, inst.a, @intFromPtr(result));
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .reverse => {
                try vm_kernels.execReverse(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .distinct => {
                try vm_kernels.execDistinct(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"call-native" => {
                const native_id = inst.c;
                if (native_id >= native_mod.entries.len) return error.InvalidInstruction;
                const func = native_mod.entries[native_id].func;
                const args_ptr = @as([*]const obj_mod.Value, @ptrCast(@alignCast(&fiber.val_stack[frame.bp + inst.b])));

                // A native reads its own fixed arity. A core may perform an effect (e.g.
                // parse.int raising !parse-error): it calls raise and returns error.EffectRaised,
                // suspending to the nearest handler just like perform.
                self.native_ctx.pending_effect = null;
                self.native_ctx.clearPendingFailure();
                const res = func(&self.native_ctx, args_ptr) catch |err| switch (err) {
                    error.OutOfMemory => {
                        self.native_ctx.transferPendingFailure(fiber) catch {};
                        return error.OutOfMemory;
                    },
                    error.NativeFailed => {
                        try self.native_ctx.transferPendingFailure(fiber);
                        return error.NativeFailed;
                    },
                    error.EffectRaised => {
                        const eff = self.native_ctx.pending_effect.?;
                        self.native_ctx.pending_effect = null;
                        return RunResult{ .suspended_effect = .{
                            .effect_id = eff.effect_id,
                            .payload = eff.payload,
                        } };
                    },
                };

                fiber.setReg(frame.bp, inst.a, res.bits);

                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            // Column and table data-plane ops: delegated to `noinline` handlers in `vm_kernels.zig`
            // so their descriptor scratch buffers stay off `runLoop`'s stack frame.
            .@"col-constant" => {
                try vm_kernels.execColConstant(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"col-compact" => {
                try vm_kernels.execColCompact(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"col-order" => {
                try vm_kernels.execColOrder(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"col-gather" => {
                try vm_kernels.execColGather(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"col-take" => {
                try vm_kernels.execColTake(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"col-match" => {
                try vm_kernels.execColMatch(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"col-coalesce" => {
                try vm_kernels.execColCoalesce(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"make-table" => {
                try vm_kernels.execMakeTable(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"make-table-literal" => {
                try vm_kernels.execMakeTableLiteral(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"table-column-meta" => {
                try vm_kernels.execTableColumnMeta(fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"make-presentation" => {
                try vm_kernels.execMakePresentation(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"table-apply" => {
                try self.execTableApply(fiber_heap, fiber, frame, inst);
                frame = &fiber.frame_stack[fiber.frame_sp - 1];
                if (instructions_executed >= budget) return .yielded;
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"table-from-records" => {
                try vm_kernels.execTableFromRecords(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"reshape-pivot" => {
                try vm_kernels.execReshapePivot(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"reshape-unpivot" => {
                try vm_kernels.execReshapeUnpivot(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"col-reduce" => {
                try vm_kernels.execColReduce(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"col-segment" => {
                try vm_kernels.execColSegment(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"col-scan-seg" => {
                try vm_kernels.execColScanSeg(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"col-reduce-seg" => {
                try vm_kernels.execColReduceSeg(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"col-nest" => {
                try vm_kernels.execColNest(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"col-nest-join" => {
                try vm_kernels.execColNestJoin(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"col-apply" => {
                switch (try self.execColApply(fiber_heap, fiber, frame, inst, &instructions_executed, budget)) {
                    .done => {
                        frame = &fiber.frame_stack[fiber.frame_sp - 1];
                        if (instructions_executed >= budget) return .yielded;
                        continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
                    },
                    .yielded => return .yielded,
                    .effect => |effect| return RunResult{ .suspended_effect = .{
                        .effect_id = effect.effect_id,
                        .payload = effect.payload,
                    } },
                }
            },
            .select => {
                const desc = frame.proto.descriptors[inst.getU32()].select;
                const picked = if (fiber.getReg(frame.bp, desc.cond) != 0)
                    fiber.getReg(frame.bp, desc.then_reg)
                else
                    fiber.getReg(frame.bp, desc.else_reg);
                fiber.setReg(frame.bp, inst.a, picked);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"flatten-table" => {
                try vm_kernels.execFlattenTable(fiber_heap, fiber, frame, inst);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
            .@"parse-table" => {
                try vm_kernels.execParseTable(fiber_heap, fiber, frame, inst, activeOrigin(frame), self.columnar_decoder);
                continue :sw dispatch(&frame.ip, &instructions_executed, &inst);
            },
        }
    }

    noinline fn execTableApply(
        self: *VM,
        fiber_heap: std.mem.Allocator,
        fiber: *Fiber,
        frame: *const Frame,
        inst: Code,
    ) !void {
        _ = self;
        const dt = inst.auxDataType();
        const nullable = inst.auxNullable();
        const tbl_bits = fiber.getReg(frame.bp, inst.b);
        if (tbl_bits == 0) return error.NullPointerDereference;
        const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, tbl_bits);
        if (header.type_tag != .table) return error.UnsupportedTypeForOperation;
        const tbl = @as(*obj_mod.Table, @ptrCast(@alignCast(header)));
        const closure_bits = fiber.getReg(frame.bp, inst.c);
        if (closure_bits == 0) return error.NullPointerDereference;
        const closure = obj_mod.ptrFromInt(*obj_mod.ClosureObject, closure_bits);
        const len: u32 = @intCast(tbl.row_count);
        const out = if (nullable)
            try obj_mod.Vector.initFlatNullable(fiber_heap, dt, len)
        else
            try obj_mod.Vector.initFlat(fiber_heap, dt, len);
        try pushMapFrame(fiber_heap, fiber, inst.a, closure, out, len, .{ .table = tbl }, null);
    }

    const ColApplyOutcome = union(enum) {
        done,
        yielded,
        effect: struct { effect_id: u64, payload: u64 = 0 },
    };

    const ChunkSlice = struct {
        vec: *const obj_mod.Vector,
        offset: u32,
        avail: u32,
    };

    const ColumnChunkCursor = struct {
        chunks: []const obj_mod.Chunk,
        chunk_idx: usize = 0,
        in_chunk: u32 = 0,

        fn initAt(col: *const obj_mod.Column, row_pos: u32) ColumnChunkCursor {
            const chunks = col.chunks();
            var remaining = row_pos;
            for (chunks, 0..) |chunk, ci| {
                if (remaining < chunk.len) {
                    return .{ .chunks = chunks, .chunk_idx = ci, .in_chunk = remaining };
                }
                remaining -= chunk.len;
            }
            return .{ .chunks = chunks, .chunk_idx = chunks.len, .in_chunk = 0 };
        }

        inline fn current(self: *const ColumnChunkCursor) ChunkSlice {
            const chunk = self.chunks[self.chunk_idx];
            return .{
                .vec = chunk.vec,
                .offset = chunk.offset + self.in_chunk,
                .avail = chunk.len - self.in_chunk,
            };
        }

        inline fn advance(self: *ColumnChunkCursor, n: u32) void {
            self.in_chunk += n;
            while (self.chunk_idx < self.chunks.len and self.in_chunk >= self.chunks[self.chunk_idx].len) {
                self.in_chunk -= self.chunks[self.chunk_idx].len;
                self.chunk_idx += 1;
            }
        }
    };

    fn andBooleanWithMask(
        allocator: std.mem.Allocator,
        vec: *obj_mod.Vector,
        mask: vm_batch.ActiveMask,
        len: u32,
    ) !*obj_mod.Vector {
        const out = try obj_mod.Vector.initFlat(allocator, .boolean, len);
        const dest_words = out.dataPtr(u64);
        const vec_acc = obj_mod.VectorAccessor(bool){ .vector = vec };
        var i: usize = 0;
        while (i < len) {
            const chunk_limit = @min(len - i, 64);
            var word: u64 = 0;
            var bit: u8 = 0;
            while (bit < chunk_limit) : (bit += 1) {
                if (mask.isActive(i + bit) and vec_acc.get(i + bit)) {
                    word |= (@as(u64, 1) << @as(u6, @intCast(bit)));
                }
            }
            dest_words[i / 64] = word;
            i += chunk_limit;
        }
        return out;
    }

    noinline fn execColApply(
        self: *VM,
        fiber_heap: std.mem.Allocator,
        fiber: *Fiber,
        frame: *Frame,
        inst: Code,
        instructions_executed: *usize,
        budget: usize,
    ) !ColApplyOutcome {
        const desc = frame.proto.descriptors[inst.getU32()].col_apply;
        const in_regs = desc.inputs.slice(frame.proto.desc_regs);
        const count = in_regs.len;
        if (count == 0 or count > obj_mod.max_table_columns) return error.IndexOutOfBounds;
        const closure = obj_mod.ptrFromInt(*obj_mod.ClosureObject, fiber.getReg(frame.bp, desc.closure));
        var cols: [obj_mod.max_table_columns]*obj_mod.Column = undefined;
        for (in_regs, 0..) |in_reg, k| {
            cols[k] = vm_kernels.columnReg(fiber, frame, in_reg);
        }
        const mask_col: ?*obj_mod.Column = if (desc.mask) |m| vm_kernels.columnReg(fiber, frame, m) else null;
        const total_len = cols[0].len;
        if (total_len == 0) {
            const empty = if (desc.nullable)
                try obj_mod.Vector.initFlatNullable(fiber_heap, desc.dt, 0)
            else
                try obj_mod.Vector.initFlat(fiber_heap, desc.dt, 0);
            try vm_kernels.storeColumnVector(fiber_heap, fiber, frame, inst.a, empty);
            return .done;
        }

        const captures = closure.capturesPtr()[0..closure.captures_len];
        var row_pos: u32 = 0;
        var out_chunks: std.ArrayList(obj_mod.Chunk) = .empty;
        if (fiber.batch_state) |bs| {
            if (bs.frame_sp == @as(u32, @intCast(fiber.frame_sp))) {
                row_pos = bs.row_pos;
                out_chunks = bs.out_chunks;
                fiber.batch_state = null;
            }
        }
        var cleanup_chunks = true;
        defer if (cleanup_chunks) out_chunks.deinit(fiber.stack_allocator);

        var cursors: [obj_mod.max_table_columns]ColumnChunkCursor = undefined;
        for (0..count) |k| cursors[k] = ColumnChunkCursor.initAt(cols[k], row_pos);
        var mask_cursor: ?ColumnChunkCursor = if (mask_col) |m| ColumnChunkCursor.initAt(m, row_pos) else null;

        while (row_pos < total_len) {
            var chunk_len: u32 = @min(vm_batch.batch_size, total_len - row_pos);
            var slices: [obj_mod.max_table_columns]vm_batch.BatchInput = undefined;
            for (0..count) |k| {
                const s = cursors[k].current();
                if (s.avail < chunk_len) chunk_len = s.avail;
                slices[k] = .{ .vec = s.vec, .offset = s.offset };
            }
            var active_mask: ?vm_batch.ActiveMask = null;
            if (mask_cursor) |*mc| {
                const ms = mc.current();
                if (ms.avail < chunk_len) chunk_len = ms.avail;
                active_mask = .{ .vec = ms.vec, .offset = ms.offset };
            }

            var chunk_vec = vm_batch.evalBatchSlice(
                &self.native_ctx,
                fiber_heap,
                closure.proto,
                captures,
                slices[0..count],
                chunk_len,
                active_mask,
                desc.nullable,
            ) catch |err| switch (err) {
                error.DivByZeroEffect => return .{ .effect = .{ .effect_id = sym.Symbol.@"div-by-zero".value() } },
                error.NullEffect => return .{ .effect = .{ .effect_id = sym.Symbol.null.value() } },
                error.EffectRaised => {
                    const eff = self.native_ctx.pending_effect.?;
                    self.native_ctx.pending_effect = null;
                    return .{ .effect = .{ .effect_id = eff.effect_id, .payload = eff.payload } };
                },
                error.BatchUnsupported => {
                    const fallback = if (desc.nullable)
                        try obj_mod.Vector.initFlatNullable(fiber_heap, desc.dt, total_len)
                    else
                        try obj_mod.Vector.initFlat(fiber_heap, desc.dt, total_len);
                    const saved_cols = try fiber_heap.dupe(*obj_mod.Column, cols[0..count]);
                    try pushMapFrame(fiber_heap, fiber, inst.a, closure, fallback, total_len, .{ .columns = saved_cols }, mask_col);
                    return .done;
                },
                else => return err,
            };

            if (active_mask) |am| {
                if (desc.dt == .boolean and !desc.nullable) {
                    chunk_vec = try andBooleanWithMask(fiber_heap, chunk_vec, am, chunk_len);
                }
            }
            try out_chunks.append(fiber.stack_allocator, .{ .vec = chunk_vec, .offset = 0, .len = chunk_len });
            row_pos += chunk_len;
            for (0..count) |k| cursors[k].advance(chunk_len);
            if (mask_cursor) |*mc| mc.advance(chunk_len);
            instructions_executed.* += @max(@as(usize, 1), chunk_len >> 5);

            if (row_pos < total_len and instructions_executed.* >= budget) {
                fiber.batch_state = .{
                    .frame_sp = @intCast(fiber.frame_sp),
                    .row_pos = row_pos,
                    .out_chunks = out_chunks,
                };
                cleanup_chunks = false;
                frame.ip -= 1;
                return .yielded;
            }
        }

        const out_col = try obj_mod.Column.initWithNullability(fiber_heap, desc.dt, desc.nullable, out_chunks.items);
        fiber.setReg(frame.bp, inst.a, @intFromPtr(out_col));
        return .done;
    }

    // Debugging & Allocations

    /// The offset of the instruction the frame is executing (`frame.ip` points one past it).
    fn activeIp(frame: *const Frame) usize {
        const ip_offset = (@intFromPtr(frame.ip) - @intFromPtr(frame.ip_start)) / @sizeOf(Code);
        return if (ip_offset > 0) ip_offset - 1 else 0;
    }

    /// The instruction the frame is executing or suspended on.
    fn activeInst(frame: *const Frame) Code {
        return frame.proto.code[activeIp(frame)];
    }

    /// The source origin of the instruction the frame is executing. `source_map` is sorted by
    /// `ip_offset` and records origin transitions (with `origin == 0` resetting to root), so
    /// every instruction belonging to a multi-word SSA op inherits that op's origin.
    fn activeOrigin(frame: *const Frame) ?u64 {
        const active_ip = activeIp(frame);
        var found: ?u64 = null;
        for (frame.proto.source_map) |entry| {
            if (entry.ip_offset > active_ip) break;
            found = if (entry.origin == 0) null else entry.origin;
        }
        return found;
    }

    /// The innermost source origin on `fiber`'s call stack, if any frame carries one.
    pub fn fiberOrigin(fiber: *const Fiber) ?u64 {
        var idx: usize = fiber.frame_sp;
        while (idx > 0) {
            idx -= 1;
            if (activeOrigin(&fiber.frame_stack[idx])) |origin| return origin;
        }
        return null;
    }

    fn buildRuntimeError(self: *const VM, err: anyerror, fiber: *Fiber) RuntimeError {
        _ = self;
        const tag: RuntimeError.Tag = switch (err) {
            error.StackOverflow => .stack_overflow,
            error.UndefinedSlot => .undefined_slot,
            error.NullPointerDereference => .null_pointer,
            error.InvalidContinuationState => .invalid_continuation_state,
            error.InvalidInstruction => .invalid_instruction,
            error.AssertFailed => .assert_failed,
            error.CsvError => .csv_error,
            error.DecimalOverflow => .decimal_overflow,
            error.DivisionByZero => .div_by_zero,
            error.MissingValue => .missing_value,
            error.NativeFailed => .native_failed,
            error.OutOfMemory => .out_of_memory,
            else => .internal_error,
        };

        var trace: std.ArrayList(TraceFrame) = .empty;
        errdefer trace.deinit(fiber.allocator);

        var i: usize = fiber.frame_sp;
        while (i > 0) {
            i -= 1;
            const frame = &fiber.frame_stack[i];
            trace.append(fiber.allocator, TraceFrame{
                .function_name = frame.proto.name,
                .cell_id = frame.proto.cell_id,
                .origin = activeOrigin(frame),
                .ip_offset = activeIp(frame),
            }) catch {};
        }

        return RuntimeError{
            .tag = tag,
            .message = RuntimeError.describe(tag),
            .detail = fiber.err_detail,
            .trace = trace.toOwnedSlice(fiber.allocator) catch blk: {
                trace.deinit(fiber.allocator);
                break :blk &[_]TraceFrame{};
            },
            .payload = fiber.err_payload,
            .allocator = fiber.allocator,
        };
    }

    inline fn executeGet(fiber_heap: std.mem.Allocator, obj_bits: u64, idx: usize) !u64 {
        if (obj_bits == 0) return error.NullPointerDereference;
        const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, obj_bits);
        return switch (header.type_tag) {
            .vector => blk: {
                const vec = @as(*obj_mod.Vector, @ptrCast(@alignCast(header)));
                if (idx >= vec.len) return error.IndexOutOfBounds;
                break :blk try value_mod.readVectorRegisterValue(fiber_heap, vec, idx);
            },
            .string => blk: {
                const str = @as(*obj_mod.StringObject, @ptrCast(@alignCast(header)));
                if (idx >= str.len) return error.IndexOutOfBounds;
                break :blk str.asSlice()[idx];
            },
            .record => blk: {
                const rec = @as(*obj_mod.Record, @ptrCast(@alignCast(header)));
                if (idx >= rec.schema.fields_len) return error.IndexOutOfBounds;
                break :blk rec.valuesPtr()[idx].bits;
            },
            .table => blk: {
                const tbl = @as(*obj_mod.Table, @ptrCast(@alignCast(header)));
                if (idx >= tbl.schema.fields_len) return error.IndexOutOfBounds;
                break :blk @intFromPtr(tbl.col(idx).data);
            },
            .column => blk: {
                const col = @as(*obj_mod.Column, @ptrCast(@alignCast(header)));
                if (idx >= col.len) return error.IndexOutOfBounds;
                break :blk try value_mod.readColumnRegisterValue(fiber_heap, col, idx);
            },
            else => error.UnsupportedTypeForOperation,
        };
    }

    inline fn executeGetRow(fiber_heap: std.mem.Allocator, tbl_bits: u64, index: usize) !u64 {
        if (tbl_bits == 0) return error.NullPointerDereference;
        const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, tbl_bits);
        if (header.type_tag != .table) return error.UnsupportedTypeForOperation;
        const tbl = @as(*obj_mod.Table, @ptrCast(@alignCast(header)));
        const record = try value_mod.tableRowRecord(fiber_heap, tbl, index);
        return @intFromPtr(record);
    }
};
