//! Dictionary natives (`std/dict.*`).
//!
//! `DictObject` stores its own `(key_dt, key_nullable, val_dt, val_nullable)` metadata baked at
//! construction time (`dictEmpty` / `dictFromLists`), so no dict native touches `TypeTable`.

const std = @import("std");
const obj = @import("object.zig");
const dict_mod = @import("object_dict.zig");
const value_mod = @import("value.zig");
const native_ctx = @import("native_ctx.zig");

const AllocError = std.mem.Allocator.Error;
const NativeError = error{ OutOfMemory, NativeFailed, EffectRaised };

fn fail(vm: *native_ctx.NativeContext, comptime fmt: []const u8, args: anytype) error{NativeFailed} {
    vm.fail(fmt, args);
    return error.NativeFailed;
}

pub fn dictEmpty(allocator: std.mem.Allocator, _: u64, meta_bits: i64) AllocError!*obj.DictObject {
    return obj.DictObject.initEmpty(allocator, obj.DictMeta.unpack(meta_bits));
}

pub fn dictSize(dict_bits: u64) i64 {
    if (dict_bits == 0) return 0;
    const dict = obj.ptrFromInt(*const obj.DictObject, dict_bits);
    return @intCast(dict.len);
}

pub fn dictHas(dict_bits: u64, key_bits: u64) bool {
    if (dict_bits == 0) return false;
    const dict = obj.ptrFromInt(*const obj.DictObject, dict_bits);
    return dict.lookup(key_bits) != null;
}

pub fn dictGet(allocator: std.mem.Allocator, dict_bits: u64, key_bits: u64) AllocError!u64 {
    if (dict_bits == 0) return 0;
    const dict = obj.ptrFromInt(*const obj.DictObject, dict_bits);
    const val = dict.get(key_bits) orelse return 0;
    const val_nullable = dict.val_nullable != 0;
    dict_mod.retainRegister(allocator, dict.val_dt, val_nullable, val);
    const box_dt: obj.DataType = if (val_nullable) .variant else dict.val_dt;
    return value_mod.boxOptionalValue(allocator, box_dt, .{ .bits = val });
}

pub fn dictSet(allocator: std.mem.Allocator, dict_bits: u64, key_bits: u64, val_bits: u64) AllocError!*obj.DictObject {
    const dict = obj.ptrFromInt(*const obj.DictObject, dict_bits);
    return dict.set(allocator, key_bits, val_bits);
}

pub fn dictRemove(allocator: std.mem.Allocator, dict_bits: u64, key_bits: u64) AllocError!*obj.DictObject {
    const dict = obj.ptrFromInt(*obj.DictObject, dict_bits);
    return dict.remove(allocator, key_bits);
}

pub fn dictMerge(allocator: std.mem.Allocator, a_bits: u64, b_bits: u64) AllocError!*obj.DictObject {
    const a = obj.ptrFromInt(*const obj.DictObject, a_bits);
    const b = obj.ptrFromInt(*const obj.DictObject, b_bits);
    return a.merge(b, allocator);
}

pub fn dictKeys(allocator: std.mem.Allocator, vm: *native_ctx.NativeContext, dict_bits: u64) NativeError!*obj.Column {
    const dict = obj.ptrFromInt(*const obj.DictObject, dict_bits);
    var vec = if (dict.key_nullable != 0)
        try obj.Vector.initFlatNullable(allocator, dict.key_dt, dict.len)
    else
        try obj.Vector.initFlat(allocator, dict.key_dt, dict.len);
    errdefer obj.release(vec, allocator);
    for (dict.keys(), 0..) |k, i| {
        value_mod.writeVectorRegisterValue(allocator, &vec, i, k, .borrow) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NullPointerDereference => return fail(vm, "dict.keys: unexpected null key", .{}),
        };
    }
    return obj.Column.fromVector(allocator, vec);
}

pub fn dictValues(allocator: std.mem.Allocator, vm: *native_ctx.NativeContext, dict_bits: u64) NativeError!*obj.Column {
    const dict = obj.ptrFromInt(*const obj.DictObject, dict_bits);
    var vec = if (dict.val_nullable != 0)
        try obj.Vector.initFlatNullable(allocator, dict.val_dt, dict.len)
    else
        try obj.Vector.initFlat(allocator, dict.val_dt, dict.len);
    errdefer obj.release(vec, allocator);
    for (dict.vals(), 0..) |v, i| {
        value_mod.writeVectorRegisterValue(allocator, &vec, i, v, .borrow) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NullPointerDereference => return fail(vm, "dict.values: unexpected null value", .{}),
        };
    }
    return obj.Column.fromVector(allocator, vec);
}

pub fn dictFromLists(allocator: std.mem.Allocator, ks_bits: u64, vs_bits: u64, meta_bits: i64) AllocError!*obj.DictObject {
    const m = obj.DictMeta.unpack(meta_bits);
    if (ks_bits == 0 or vs_bits == 0) {
        return obj.DictObject.initEmpty(allocator, m);
    }
    const ks_seq = obj.ptrFromInt(*anyopaque, ks_bits);
    const vs_seq = obj.ptrFromInt(*anyopaque, vs_bits);
    const n = @min(obj.seqInfo(ks_seq).len, obj.seqInfo(vs_seq).len);
    if (n == 0) {
        return obj.DictObject.initEmpty(allocator, m);
    }
    const k_buf = try allocator.alloc(u64, n);
    defer allocator.free(k_buf);
    const v_buf = try allocator.alloc(u64, n);
    defer allocator.free(v_buf);
    var read_count: usize = 0;
    defer {
        for (0..read_count) |i| {
            dict_mod.releaseRegister(allocator, m.key_dt, m.key_nullable, k_buf[i]);
            dict_mod.releaseRegister(allocator, m.val_dt, m.val_nullable, v_buf[i]);
        }
    }
    for (0..n) |i| {
        const kref = obj.seqResolve(ks_seq, i);
        const vref = obj.seqResolve(vs_seq, i);
        k_buf[i] = try value_mod.readVectorRegisterValue(allocator, kref.vec, kref.idx);
        v_buf[i] = try value_mod.readVectorRegisterValue(allocator, vref.vec, vref.idx);
        read_count = i + 1;
    }
    return obj.DictObject.fromPairs(allocator, m, k_buf, v_buf);
}
