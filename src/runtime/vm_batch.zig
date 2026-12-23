//! Vectorized batch closure evaluation for `VM`.
//!
//! Pure scalar/vector ops, null-aware optional comparisons, and abort-only traps (`div`, `unbox`)
//! delegate to `vector_ops.zig` (shared directly with `vm.zig`) so scalar and batch execution
//! cannot drift.

const std = @import("std");
const bytecode = @import("bytecode.zig");
const obj_mod = @import("object.zig");
const decimal_mod = @import("decimal.zig");
const value_mod = @import("value.zig");
const vector_ops = @import("vector_ops.zig");
const native_ctx = @import("native_ctx.zig");
const native_mod = @import("native.zig");

const NativeContext = native_ctx.NativeContext;

/// Standard morsel/batch size (rows per chunk): keeps intermediate vectors L1/L2-cache-resident
/// and bounds per-slice work for cooperative VM yielding.
pub const batch_size: u32 = 1024;

pub const ActiveMask = vector_ops.ActiveMask;

pub const BatchInput = struct {
    vec: *const obj_mod.Vector,
    offset: u32 = 0,
};

/// Whole-vector convenience wrapper used by unit tests and single-chunk callers.
pub fn evalBatch(
    self: *NativeContext,
    allocator: std.mem.Allocator,
    proto: *const bytecode.Prototype,
    captures: []const u64,
    inputs: []const *const obj_mod.Vector,
) !*obj_mod.Vector {
    if (inputs.len == 0 or inputs.len > obj_mod.max_table_columns) return error.BatchUnsupported;
    var slices: [obj_mod.max_table_columns]BatchInput = undefined;
    for (inputs, 0..) |vec, i| slices[i] = .{ .vec = vec, .offset = 0 };
    return evalBatchSlice(self, allocator, proto, captures, slices[0..inputs.len], inputs[0].len, null, null);
}

/// Batch interpreter: runs a straight-line closure body once over a `len`-row slice of input
/// columns: each opcode applied to the whole batch instead of per row. Supports nullable columns
/// natively via validity bitmaps, abort-only traps (`unbox` -> `!null`, `div`/`mod` ->
/// `!div-by-zero`), optional `active_mask` filtering, and O(1) ready slot broadcasts. Any op
/// outside the straight-line subset returns `error.BatchUnsupported` so `VM` falls back to a
/// resumable fiber `MapFrame`.
pub fn evalBatchSlice(
    self: *NativeContext,
    allocator: std.mem.Allocator,
    proto: *const bytecode.Prototype,
    captures: []const u64,
    inputs: []const BatchInput,
    len: u32,
    active_mask: ?ActiveMask,
    expected_nullable: ?bool,
) !*obj_mod.Vector {
    if (inputs.len == 0 or inputs.len + captures.len != proto.num_params) return error.BatchUnsupported;

    const slots = try allocator.alloc(BatchSlot, proto.max_registers);
    defer allocator.free(slots);
    @memset(slots, .empty);
    // Track freshly allocated intermediates only when running on a durable allocator (direct unit
    // calls); inside a fiber bump arena, intermediates are reclaimed in bulk on Fiber.deinit().
    const track_owned = !obj_mod.isFiberAllocator(allocator);
    var owned: std.ArrayList(*anyopaque) = .empty;
    defer {
        for (owned.items) |p| obj_mod.release(p, allocator);
        owned.deinit(allocator);
    }
    // Input columns occupy the leading params; captures the trailing ones, as broadcast scalars
    // (matching copyCaptures' register layout in the per-row path).
    for (inputs, 0..) |inp, i| {
        slots[i] = .{ .vector = .{
            .vec = @constCast(inp.vec),
            .offset = inp.offset,
            .nullable = inp.vec.nullable != 0,
        } };
    }
    for (captures, 0..) |cap, i| slots[inputs.len + i] = .{ .scalar = cap };

    var ip: usize = 0;
    while (ip < proto.code.len) {
        const inst = proto.code[ip];
        ip += 1;
        switch (inst.tag) {
            .@"const" => slots[inst.a] = .{ .scalar = proto.constants[inst.getU32()] },
            .@"const-string" => {
                const str = try obj_mod.StringObject.init(allocator, proto.string_constants[inst.getU32()]);
                errdefer obj_mod.release(str, allocator);
                if (track_owned) try owned.append(allocator, str);
                slots[inst.a] = .{ .scalar = @intFromPtr(str) };
            },
            .@"load-slot" => {
                const slot: u16 = @intCast(inst.getU32());
                const fiber = self.active_fiber orelse return error.BatchUnsupported;
                const root = fiber.writeRoot();
                if (root.slot_writes.get(slot)) |buffered| {
                    slots[inst.a] = .{ .scalar = buffered };
                } else {
                    if (slot >= self.slots.len) return error.UndefinedSlot;
                    const entry = self.slots[slot];
                    if (!entry.ready) return error.BatchUnsupported;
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
                    slots[inst.a] = .{ .scalar = entry.value };
                }
            },
            .len => {
                const vec = try batchLen(allocator, slots[inst.b], len);
                errdefer obj_mod.release(vec, allocator);
                if (track_owned) try owned.append(allocator, vec);
                slots[inst.a] = .{ .vector = .{ .vec = vec, .offset = 0, .nullable = false } };
            },
            .move => slots[inst.a] = slots[inst.b],
            .unbox => {
                switch (slots[inst.b]) {
                    .scalar => |bits| {
                        if (bits == 0) {
                            if (hasAnyActiveRow(len, active_mask)) return error.NullEffect;
                            slots[inst.a] = .{ .scalar = 0 };
                        } else {
                            const variant = obj_mod.ptrFromInt(*obj_mod.Variant, bits);
                            slots[inst.a] = .{ .scalar = variant.payload };
                        }
                    },
                    .vector => |v| {
                        if (v.nullable and v.vec.nullable != 0 and v.vec.null_count != 0) {
                            if (hasActiveNull(v.vec, v.offset, len, active_mask)) return error.NullEffect;
                        }
                        slots[inst.a] = .{ .vector = .{
                            .vec = v.vec,
                            .offset = v.offset,
                            .nullable = false,
                        } };
                    },
                    .empty => return error.BatchUnsupported,
                }
            },
            .@"make-variant" => {
                const packed_tag = proto.constants[inst.c];
                const tag = bytecode.unpackVariantTag(packed_tag);
                switch (slots[inst.b]) {
                    .scalar => |payload| {
                        const variant = try obj_mod.Variant.init(
                            allocator,
                            tag,
                            bytecode.unpackVariantKind(packed_tag),
                            payload,
                        );
                        errdefer obj_mod.release(variant, allocator);
                        if (track_owned) try owned.append(allocator, variant);
                        slots[inst.a] = .{ .scalar = @intFromPtr(variant) };
                    },
                    .vector => |v| {
                        // Optional wrapping (tag == 0 on a non-optional vector) keeps values
                        // unboxed in columnar form instead of allocating a Variant per row.
                        if (tag != 0 or v.nullable) return error.BatchUnsupported;
                        slots[inst.a] = .{ .vector = .{
                            .vec = v.vec,
                            .offset = v.offset,
                            .nullable = true,
                        } };
                    },
                    .empty => return error.BatchUnsupported,
                }
            },
            .@"div-int", .@"mod-int", .@"div-float", .@"div-decimal" => {
                const op1 = slots[inst.b].asOperand() orelse return error.BatchUnsupported;
                const op2 = slots[inst.c].asOperand() orelse return error.BatchUnsupported;
                if (op1 == .scalar and op2 == .scalar) {
                    if (hasAnyActiveRow(len, active_mask)) {
                        slots[inst.a] = .{ .scalar = try vector_ops.evalScalarDiv(inst.tag, op1.scalar, op2.scalar) };
                    } else {
                        slots[inst.a] = .{ .scalar = 0 };
                    }
                } else {
                    const vec = try vector_ops.execBatchDiv(allocator, inst.tag, op1, op2, len, active_mask);
                    errdefer obj_mod.release(vec, allocator);
                    if (track_owned) try owned.append(allocator, vec);
                    slots[inst.a] = .{ .vector = .{ .vec = vec, .offset = 0, .nullable = false } };
                }
            },
            .@"call-native" => {
                const id = inst.c;
                if (id >= native_mod.entries.len) return error.BatchUnsupported;
                const arity = native_mod.entries[id].arity;
                const vec = try batchNative(self, allocator, id, slots, inst.b, arity, len, active_mask);
                errdefer obj_mod.release(vec, allocator);
                if (track_owned) try owned.append(allocator, vec);
                slots[inst.a] = .{ .vector = .{ .vec = vec, .offset = 0, .nullable = vec.nullable != 0 } };
            },
            // Per-row blend (if-conversion's select).
            .select => {
                const desc = proto.descriptors[inst.getU32()].select;
                const vec = try batchSelect(allocator, slots[desc.cond], slots[desc.then_reg], slots[desc.else_reg], desc.dt, len);
                errdefer obj_mod.release(vec, allocator);
                if (track_owned) try owned.append(allocator, vec);
                slots[inst.a] = .{ .vector = .{ .vec = vec, .offset = 0, .nullable = vec.nullable != 0 } };
            },
            // ret returns register a (the VM moves it into r0); a == 0 means it is already r0.
            .ret => {
                const v = switch (slots[inst.a]) {
                    .vector => |vec_slot| vec_slot,
                    else => return error.BatchUnsupported,
                };
                const want_nullable = expected_nullable orelse v.nullable;
                if (v.offset == 0 and v.vec.len == len and (v.vec.nullable != 0) == want_nullable) {
                    // Retain the result before `defer` releases `owned` (durable allocator only):
                    // intermediates drop from 2 to 1, and an identity return of an input gets its own ref.
                    obj_mod.retainFor(allocator, v.vec);
                    return v.vec;
                }
                return copyVectorSlice(allocator, v.vec, v.offset, len, want_nullable);
            },
            else => switch (vector_ops.pureOpKind(inst.tag)) {
                .binary => {
                    const op1 = slots[inst.b].asOperand() orelse return error.BatchUnsupported;
                    const op2 = slots[inst.c].asOperand() orelse return error.BatchUnsupported;
                    if (op1 == .scalar and op2 == .scalar) {
                        slots[inst.a] = .{ .scalar = try vector_ops.evalScalarBinaryRuntime(inst.tag, op1.scalar, op2.scalar) };
                    } else {
                        const vec = try vector_ops.execBatchBinary(allocator, inst.tag, op1, op2, len);
                        errdefer obj_mod.release(vec, allocator);
                        if (track_owned) try owned.append(allocator, vec);
                        slots[inst.a] = .{ .vector = .{ .vec = vec, .offset = 0, .nullable = false } };
                    }
                },
                .unary => {
                    const op1 = slots[inst.b].asOperand() orelse return error.BatchUnsupported;
                    if (op1 == .scalar) {
                        slots[inst.a] = .{ .scalar = try vector_ops.evalScalarUnaryRuntime(inst.tag, op1.scalar) };
                    } else {
                        const vec = try vector_ops.execBatchUnary(allocator, inst.tag, op1, len);
                        errdefer obj_mod.release(vec, allocator);
                        if (track_owned) try owned.append(allocator, vec);
                        slots[inst.a] = .{ .vector = .{ .vec = vec, .offset = 0, .nullable = false } };
                    }
                },
                .none => return error.BatchUnsupported,
            },
        }
    }
    return error.BatchUnsupported;
}

fn hasAnyActiveRow(len: u32, active_mask: ?ActiveMask) bool {
    if (len == 0) return false;
    const mask = active_mask orelse return true;
    for (0..len) |i| {
        if (mask.isActive(i)) return true;
    }
    return false;
}

fn hasActiveNull(vec: *obj_mod.Vector, offset: u32, len: u32, active_mask: ?ActiveMask) bool {
    if (vec.nullable == 0 or vec.null_count == 0 or len == 0) return false;
    if (active_mask) |mask| {
        for (0..len) |i| {
            if (mask.isActive(i) and vec.isNull(@as(usize, offset) + i)) return true;
        }
        return false;
    }
    if (offset == 0 and len == vec.len) return vec.null_count != 0;
    for (0..len) |i| {
        if (vec.isNull(@as(usize, offset) + i)) return true;
    }
    return false;
}

fn copyVectorSlice(
    allocator: std.mem.Allocator,
    src: *obj_mod.Vector,
    offset: u32,
    len: u32,
    nullable: bool,
) !*obj_mod.Vector {
    var out = if (nullable)
        try obj_mod.Vector.initFlatNullable(allocator, src.data_type, len)
    else
        try obj_mod.Vector.initFlat(allocator, src.data_type, len);
    errdefer obj_mod.release(out, allocator);
    for (0..len) |i| {
        const src_idx = @as(usize, offset) + i;
        if (nullable and src.nullable != 0 and src.isNull(src_idx)) {
            out.setNull(i);
            continue;
        }
        try obj_mod.copyVectorElement(allocator, &out, i, src, src_idx);
    }
    return out;
}

/// One call-native step in batch mode: loop the boxed native over the argument columns,
/// producing a result column. This is the single generic handler that covers every native.
fn batchNative(
    self: *NativeContext,
    allocator: std.mem.Allocator,
    id: u16,
    slots: []const BatchSlot,
    args_start: bytecode.Register,
    args_len: u8,
    len: u32,
    active_mask: ?ActiveMask,
) !*obj_mod.Vector {
    const entry = native_mod.entries[id];
    if (!entry.vectorizable) return error.BatchUnsupported;
    // Semi-join / anti-join fast path: when `x in list` probes a column against a loop-invariant
    // list, build a hash set once per batch so `filter Key in other.Key` runs in O(N + M).
    if (std.mem.eql(u8, entry.short_name, "__in") and args_len == 2 and
        slots[args_start] == .scalar and slots[args_start + 1] == .vector)
    {
        const col = slots[args_start + 1].vector;
        if (try batchIn(allocator, slots[args_start].scalar, col.vec, col.offset, len)) |vec| {
            return vec;
        }
    }
    for (0..args_len) |j| {
        if (slots[args_start + j] == .vector and slots[args_start + j].vector.nullable) {
            return error.BatchUnsupported;
        }
    }
    const result_dt = entry.ret_dt;
    var out = try obj_mod.Vector.initFlat(allocator, result_dt, len);
    errdefer obj_mod.release(out, allocator);
    var i: usize = 0;
    while (i < len) : (i += 1) {
        if (active_mask) |mask| {
            if (!mask.isActive(i)) continue;
        }
        var argbuf: [16]obj_mod.Value = undefined;
        var owned_arg_indices: [16]usize = undefined;
        var owned_arg_dts: [16]obj_mod.DataType = undefined;
        var owned_arg_count: usize = 0;
        errdefer {
            for (owned_arg_indices[0..owned_arg_count], owned_arg_dts[0..owned_arg_count]) |arg_index, dt| {
                value_mod.releaseValue(allocator, dt, argbuf[arg_index]);
            }
        }
        var j: usize = 0;
        while (j < args_len) : (j += 1) {
            argbuf[j] = switch (slots[args_start + j]) {
                .vector => |v| blk: {
                    const value = try value_mod.readVectorValue(allocator, v.vec, @as(usize, v.offset) + i);
                    owned_arg_indices[owned_arg_count] = j;
                    owned_arg_dts[owned_arg_count] = v.vec.data_type;
                    owned_arg_count += 1;
                    break :blk value;
                },
                .scalar => |bits| .{ .bits = bits },
                else => return error.BatchUnsupported,
            };
        }
        self.pending_effect = null;
        self.clearPendingFailure();
        const res = entry.func(self, &argbuf) catch |err| switch (err) {
            error.OutOfMemory => {
                self.transferPendingFailure(self.active_fiber) catch {};
                return error.OutOfMemory;
            },
            error.NativeFailed => {
                try self.transferPendingFailure(self.active_fiber);
                return error.NativeFailed;
            },
            error.EffectRaised => return error.EffectRaised,
        };
        const res_alloc = self.heap();
        for (owned_arg_indices[0..owned_arg_count], owned_arg_dts[0..owned_arg_count]) |arg_index, dt| {
            value_mod.releaseValue(allocator, dt, argbuf[arg_index]);
        }
        owned_arg_count = 0;
        // Native string results come from `self.heap()`, which may differ from `allocator` in
        // direct unit calls: copy via `.borrow` and release with the allocator that created it.
        if (result_dt == .string) {
            defer obj_mod.release(res.asObject(), res_alloc);
            try value_mod.writeVectorRegisterValue(allocator, &out, i, res.bits, .borrow);
        } else {
            try value_mod.writeVectorValue(allocator, &out, i, res);
        }
    }
    return out;
}

/// Hash-set accelerated batch membership for `col in list` when `list` is loop-invariant and
/// large enough to beat linear scan. Returns null to fall back to `listContains` for tiny lists
/// or compound element types (`record`/`variant`).
fn batchIn(
    allocator: std.mem.Allocator,
    list_bits: u64,
    col: *obj_mod.Vector,
    offset: u32,
    len: u32,
) !?*obj_mod.Vector {
    if (list_bits == 0) return null;
    const seq = obj_mod.ptrFromInt(*anyopaque, list_bits);
    const info = obj_mod.seqInfo(seq);
    if (info.len < 8 or info.data_type != col.data_type) return null;
    switch (info.data_type) {
        .int64, .decimal, .float64, .boolean, .string => {},
        .record, .variant => return null,
    }

    var out = try obj_mod.Vector.initFlat(allocator, .boolean, len);
    errdefer obj_mod.release(out, allocator);
    const words = out.dataPtr(u64);
    const col_nullable = col.nullable != 0;

    var has_null = false;
    switch (info.data_type) {
        .int64 => {
            var set: std.AutoHashMapUnmanaged(i64, void) = .empty;
            defer set.deinit(allocator);
            try set.ensureTotalCapacity(allocator, @intCast(info.len));
            for (0..info.len) |i| {
                const ref = obj_mod.seqResolve(seq, i);
                if (ref.vec.nullable != 0 and ref.vec.isNull(ref.idx)) {
                    has_null = true;
                    continue;
                }
                const v = (obj_mod.VectorAccessor(i64){ .vector = ref.vec }).get(ref.idx);
                set.putAssumeCapacity(v, {});
            }
            const acc = obj_mod.VectorAccessor(i64){ .vector = col };
            for (0..len) |i| {
                const src_idx = @as(usize, offset) + i;
                const hit = if (col_nullable and col.isNull(src_idx)) has_null else set.contains(acc.get(src_idx));
                if (hit) words[i / 64] |= (@as(u64, 1) << @as(u6, @intCast(i % 64)));
            }
        },
        .decimal => {
            var set: std.AutoHashMapUnmanaged(u64, void) = .empty;
            defer set.deinit(allocator);
            try set.ensureTotalCapacity(allocator, @intCast(info.len));
            for (0..info.len) |i| {
                const ref = obj_mod.seqResolve(seq, i);
                if (ref.vec.nullable != 0 and ref.vec.isNull(ref.idx)) {
                    has_null = true;
                    continue;
                }
                const raw: u64 = @bitCast((obj_mod.VectorAccessor(i64){ .vector = ref.vec }).get(ref.idx));
                set.putAssumeCapacity(decimal_mod.normalize(raw), {});
            }
            const acc = obj_mod.VectorAccessor(i64){ .vector = col };
            for (0..len) |i| {
                const src_idx = @as(usize, offset) + i;
                const hit = if (col_nullable and col.isNull(src_idx)) has_null else blk: {
                    const raw: u64 = @bitCast(acc.get(src_idx));
                    break :blk set.contains(decimal_mod.normalize(raw));
                };
                if (hit) words[i / 64] |= (@as(u64, 1) << @as(u6, @intCast(i % 64)));
            }
        },
        .float64 => {
            var set: std.AutoHashMapUnmanaged(u64, void) = .empty;
            defer set.deinit(allocator);
            try set.ensureTotalCapacity(allocator, @intCast(info.len));
            for (0..info.len) |i| {
                const ref = obj_mod.seqResolve(seq, i);
                if (ref.vec.nullable != 0 and ref.vec.isNull(ref.idx)) {
                    has_null = true;
                    continue;
                }
                const f = (obj_mod.VectorAccessor(f64){ .vector = ref.vec }).get(ref.idx);
                if (std.math.isNan(f)) continue;
                const key: u64 = if (f == 0) 0 else @bitCast(f);
                set.putAssumeCapacity(key, {});
            }
            const acc = obj_mod.VectorAccessor(f64){ .vector = col };
            for (0..len) |i| {
                const src_idx = @as(usize, offset) + i;
                const hit = if (col_nullable and col.isNull(src_idx)) has_null else blk: {
                    const f = acc.get(src_idx);
                    break :blk !std.math.isNan(f) and set.contains(if (f == 0) 0 else @bitCast(f));
                };
                if (hit) words[i / 64] |= (@as(u64, 1) << @as(u6, @intCast(i % 64)));
            }
        },
        .boolean => {
            var has_false = false;
            var has_true = false;
            for (0..info.len) |i| {
                const ref = obj_mod.seqResolve(seq, i);
                if (ref.vec.nullable != 0 and ref.vec.isNull(ref.idx)) {
                    has_null = true;
                    continue;
                }
                if ((obj_mod.VectorAccessor(bool){ .vector = ref.vec }).get(ref.idx)) has_true = true else has_false = true;
            }
            const acc = obj_mod.VectorAccessor(bool){ .vector = col };
            for (0..len) |i| {
                const src_idx = @as(usize, offset) + i;
                const hit = if (col_nullable and col.isNull(src_idx)) has_null else (if (acc.get(src_idx)) has_true else has_false);
                if (hit) words[i / 64] |= (@as(u64, 1) << @as(u6, @intCast(i % 64)));
            }
        },
        .string => {
            var set: std.StringHashMapUnmanaged(void) = .empty;
            defer set.deinit(allocator);
            try set.ensureTotalCapacity(allocator, @intCast(info.len));
            for (0..info.len) |i| {
                const ref = obj_mod.seqResolve(seq, i);
                if (ref.vec.nullable != 0 and ref.vec.isNull(ref.idx)) {
                    has_null = true;
                    continue;
                }
                set.putAssumeCapacity(obj_mod.seqString(ref), {});
            }
            for (0..len) |i| {
                const src_idx = @as(usize, offset) + i;
                const hit = if (col_nullable and col.isNull(src_idx)) has_null else set.contains(obj_mod.vectorStringSlice(col, src_idx));
                if (hit) words[i / 64] |= (@as(u64, 1) << @as(u6, @intCast(i % 64)));
            }
        },
        .record, .variant => unreachable,
    }
    return out;
}

/// Per-row blend over a batch: cond is a boolean mask column; then/else are columns or
/// broadcast scalars. Null-aware: copies payloads and validity bits directly without boxing.
fn batchSelect(
    allocator: std.mem.Allocator,
    cond_slot: BatchSlot,
    then_slot: BatchSlot,
    else_slot: BatchSlot,
    meta_dt: ?obj_mod.DataType,
    len: u32,
) !*obj_mod.Vector {
    const cond = cond_slot.asVector() orelse return error.BatchUnsupported;
    if (cond.nullable or cond.vec.data_type != .boolean) return error.BatchUnsupported;
    const then_vec = then_slot.asVector();
    const else_vec = else_slot.asVector();
    const dt = if (then_vec) |v|
        v.vec.data_type
    else if (else_vec) |v|
        v.vec.data_type
    else
        (meta_dt orelse return error.BatchUnsupported);
    const nullable = (then_vec != null and then_vec.?.nullable) or (else_vec != null and else_vec.?.nullable);
    var out = if (nullable)
        try obj_mod.Vector.initFlatNullable(allocator, dt, len)
    else
        try obj_mod.Vector.initFlat(allocator, dt, len);
    errdefer obj_mod.release(out, allocator);
    const cond_acc = obj_mod.VectorAccessor(bool){ .vector = cond.vec };
    for (0..len) |i| {
        const take = cond_acc.get(@as(usize, cond.offset) + i);
        const src = if (take) then_slot else else_slot;
        switch (src) {
            .vector => |v| {
                const src_idx = @as(usize, v.offset) + i;
                if (nullable and v.nullable and v.vec.nullable != 0 and v.vec.isNull(src_idx)) {
                    out.setNull(i);
                } else {
                    try obj_mod.copyVectorElement(allocator, &out, i, v.vec, src_idx);
                }
            },
            .scalar => |bits| try value_mod.writeVectorRegisterValue(allocator, &out, i, bits, .borrow),
            .empty => return error.BatchUnsupported,
        }
    }
    return out;
}

/// A register's value during batch evaluation: a column slice, a broadcast scalar, or unwritten.
const BatchSlot = union(enum) {
    empty,
    scalar: u64,
    vector: VecSlot,

    const VecSlot = struct {
        vec: *obj_mod.Vector,
        offset: u32 = 0,
        nullable: bool,
    };

    fn asVector(self: BatchSlot) ?VecSlot {
        return switch (self) {
            .vector => |v| v,
            else => null,
        };
    }

    fn asOperand(self: BatchSlot) ?vector_ops.BatchOperand {
        return switch (self) {
            .vector => |v| .{ .vector = .{ .vec = v.vec, .offset = v.offset, .nullable = v.nullable } },
            .scalar => |bits| .{ .scalar = bits },
            .empty => null,
        };
    }
};

fn batchLen(allocator: std.mem.Allocator, slot: BatchSlot, len: u32) !*obj_mod.Vector {
    var out = try obj_mod.Vector.initFlat(allocator, .int64, len);
    errdefer obj_mod.release(out, allocator);
    const dest = out.dataPtr(i64);
    switch (slot) {
        .vector => |v| {
            if (v.nullable) return error.BatchUnsupported;
            switch (v.vec.data_type) {
                .string => {
                    for (0..len) |i| dest[i] = @intCast(vector_ops.utf8CodepointCount(obj_mod.vectorStringSlice(v.vec, @as(usize, v.offset) + i)));
                },
                .record => {
                    const values = obj_mod.VectorAccessor(*obj_mod.Record){ .vector = v.vec };
                    for (0..len) |i| {
                        const raw = values.get(@as(usize, v.offset) + i);
                        if (@intFromPtr(raw) == 0) return error.NullPointerDereference;
                        const header = @as(*const obj_mod.ObjectHeader, @ptrCast(@alignCast(raw)));
                        dest[i] = @intCast(vector_ops.objectLen(header) orelse return error.BatchUnsupported);
                    }
                },
                else => return error.BatchUnsupported,
            }
        },
        .scalar => |bits| {
            if (bits == 0) return error.NullPointerDereference;
            const header = obj_mod.ptrFromInt(*const obj_mod.ObjectHeader, bits);
            const n = vector_ops.objectLen(header) orelse return error.BatchUnsupported;
            for (0..len) |i| dest[i] = @intCast(n);
        },
        .empty => return error.BatchUnsupported,
    }
    return out;
}
