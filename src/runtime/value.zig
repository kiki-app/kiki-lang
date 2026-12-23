//! 64-bit untagged VM value representation and scalar marshaling between vectors, columns,
//! records, and registers.

const std = @import("std");
const obj = @import("object.zig");

pub const Value = obj.Value;
pub const ptrFromInt = obj.ptrFromInt;
pub const intFromPtr = obj.intFromPtr;
pub const writeVectorString = obj.writeVectorString;
pub const copyVectorElement = obj.copyVectorElement;

pub fn readVectorValue(allocator: std.mem.Allocator, vec: *const obj.Vector, index: usize) !obj.Value {
    const mutable_vec = @constCast(vec);
    switch (vec.data_type) {
        .int64, .decimal => {
            const accessor = obj.VectorAccessor(i64){ .vector = mutable_vec };
            return obj.Value.fromInt(accessor.get(index));
        },
        .float64 => {
            const accessor = obj.VectorAccessor(f64){ .vector = mutable_vec };
            return obj.Value.fromFloat(accessor.get(index));
        },
        .boolean => {
            const accessor = obj.VectorAccessor(bool){ .vector = mutable_vec };
            return obj.Value.fromBool(accessor.get(index));
        },
        .string => {
            return obj.Value.fromObject(try obj.StringObject.init(allocator, obj.vectorStringSlice(mutable_vec, index)));
        },
        .record => {
            const accessor = obj.VectorAccessor(*obj.Record){ .vector = mutable_vec };
            const rec = accessor.get(index);
            obj.retainFor(allocator, rec);
            return obj.Value.fromObject(rec);
        },
        .variant => {
            const bits = (obj.VectorAccessor(u64){ .vector = mutable_vec }).get(index);
            const value = obj.ptrFromInt(*anyopaque, bits);
            obj.retainFor(allocator, value);
            return obj.Value.fromObject(value);
        },
    }
}

pub fn releaseValue(allocator: std.mem.Allocator, dt: obj.DataType, value: obj.Value) void {
    switch (dt) {
        .string, .record, .variant => obj.release(value.asObject(), allocator),
        .int64, .decimal, .float64, .boolean => {},
    }
}

/// Writes a `Value` into a freshly allocated flat `Vector` at `index`.
/// For out-of-line strings, appends to the vector's trailing string buffer and updates `vec_ref`
/// if growing reallocates the vector; the vector must be exclusively owned.
pub fn writeVectorValue(
    allocator: std.mem.Allocator,
    vec_ref: **obj.Vector,
    index: usize,
    value: obj.Value,
) !void {
    var vec = vec_ref.*;
    vec.setValid(index);
    switch (vec.data_type) {
        .int64, .decimal => vec.dataPtr(i64)[index] = value.asInt(),
        .float64 => vec.dataPtr(f64)[index] = value.asFloat(),
        .boolean => {
            const word_idx = index / 64;
            const bit_idx = @as(u6, @intCast(index % 64));
            const words = vec.dataPtr(u64);
            if (value.asBool()) {
                words[word_idx] |= (@as(u64, 1) << bit_idx);
            } else {
                words[word_idx] &= ~(@as(u64, 1) << bit_idx);
            }
        },
        .string => {
            const str = @as(*obj.StringObject, @ptrCast(@alignCast(value.asObject())));
            defer obj.release(str, allocator);
            try writeVectorString(allocator, vec_ref, index, str.asSlice());
        },
        .record => {
            const dest = vec.dataPtr(*obj.Record);
            dest[index] = @as(*obj.Record, @ptrCast(@alignCast(value.asObject())));
        },
        .variant => vec.dataPtr(u64)[index] = value.bits,
    }
}

pub const Ownership = enum {
    /// Caller transfers ownership of `raw_bits` (and any optional `Variant` wrapper) to the vector.
    take,
    /// Caller retains ownership of `raw_bits`; the vector copies strings and retains stored objects.
    borrow,
};

/// Writes a register-encoded value (a boxed optional, an object pointer, or raw scalar bits) into
/// a flat vector cell. Strings may reallocate the vector, hence `vec_ref`.
pub fn writeVectorRegisterValue(
    allocator: std.mem.Allocator,
    vec_ref: **obj.Vector,
    index: usize,
    raw_bits: u64,
    comptime ownership: Ownership,
) !void {
    const vec = vec_ref.*;
    var bits = raw_bits;
    var boxed_variant: ?*obj.Variant = null;
    if (vec.nullable != 0) {
        if (bits == 0) {
            if (vec.data_type == .record) {
                const old_rec = vec.dataPtr(*obj.Record)[index];
                if (@intFromPtr(old_rec) != 0) obj.release(old_rec, allocator);
                vec.dataPtr(*obj.Record)[index] = obj.ptrFromInt(*obj.Record, 0);
            } else if (vec.data_type == .variant) {
                const old_bits = vec.dataPtr(u64)[index];
                if (old_bits != 0) obj.release(obj.ptrFromInt(*anyopaque, old_bits), allocator);
                vec.dataPtr(u64)[index] = 0;
            }
            vec.setNull(index);
            return;
        }
        const variant = obj.ptrFromInt(*obj.Variant, bits);
        boxed_variant = variant;
        bits = variant.payload;
        vec.setValid(index);
    }
    defer if (ownership == .take) {
        if (boxed_variant) |variant| obj.release(variant, allocator);
    };

    switch (vec.data_type) {
        .int64, .decimal => vec.dataPtr(i64)[index] = @bitCast(bits),
        .float64 => vec.dataPtr(f64)[index] = @bitCast(bits),
        .boolean => {
            const word_idx = index / 64;
            const bit_idx = @as(u6, @intCast(index % 64));
            const words = vec.dataPtr(u64);
            if (bits != 0) {
                words[word_idx] |= (@as(u64, 1) << bit_idx);
            } else {
                words[word_idx] &= ~(@as(u64, 1) << bit_idx);
            }
        },
        .string => {
            if (bits == 0) return error.NullPointerDereference;
            const str = obj.ptrFromInt(*obj.StringObject, bits);
            // When taking an unboxed string, release it after copying; when boxed, the Variant's
            // defer above releases the box and its payload together.
            defer if (ownership == .take and boxed_variant == null) obj.release(str, allocator);
            try writeVectorString(allocator, vec_ref, index, str.asSlice());
        },
        .record => {
            const dest = vec.dataPtr(*obj.Record);
            const old_rec = dest[index];
            const needs_retain = ownership == .borrow or boxed_variant != null;
            if (@intFromPtr(old_rec) != bits) {
                if (needs_retain and bits != 0) obj.retainFor(allocator, obj.ptrFromInt(*anyopaque, bits));
                if (@intFromPtr(old_rec) != 0) obj.release(old_rec, allocator);
                dest[index] = obj.ptrFromInt(*obj.Record, bits);
            } else if (!needs_retain and bits != 0) {
                // Overwriting with an extra transferred ref to the same object drops one ref.
                obj.release(old_rec, allocator);
            }
        },
        .variant => {
            const dest = vec.dataPtr(u64);
            const old_bits = dest[index];
            const needs_retain = ownership == .borrow or boxed_variant != null;
            if (old_bits != bits) {
                if (needs_retain and bits != 0) obj.retainFor(allocator, obj.ptrFromInt(*anyopaque, bits));
                if (old_bits != 0) obj.release(obj.ptrFromInt(*anyopaque, old_bits), allocator);
                dest[index] = bits;
            } else if (!needs_retain and bits != 0) {
                obj.release(obj.ptrFromInt(*anyopaque, old_bits), allocator);
            }
        },
    }
}

pub fn readVectorRegisterValue(allocator: std.mem.Allocator, vec: *obj.Vector, index: usize) !u64 {
    if (vec.nullable != 0) {
        if (vec.isNull(index)) return 0;
        const value = try readVectorValue(allocator, vec, index);
        return boxOptionalValue(allocator, vec.data_type, value);
    }
    const value = try readVectorValue(allocator, vec, index);
    return value.bits;
}

pub fn readColumnValue(allocator: std.mem.Allocator, column: *obj.Column, row: usize) !obj.Value {
    if (row >= column.len) return error.IndexOutOfBounds;
    const ref = obj.seqResolve(column, row);
    return readVectorValue(allocator, ref.vec, ref.idx);
}

/// Whether a column's cell is empty: its backing vector is nullable and the row's bit is clear.
pub fn columnIsNull(column: *obj.Column, row: usize) bool {
    if (!column.isNullable() or row >= column.len) return false;
    return obj.seqResolve(column, row).isNull();
}

pub fn readColumnRegisterValue(allocator: std.mem.Allocator, column: *obj.Column, row: usize) !u64 {
    if (row >= column.len) return error.IndexOutOfBounds;
    const ref = obj.seqResolve(column, row);
    return readVectorRegisterValue(allocator, ref.vec, ref.idx);
}

/// Releases the object slots (per `schema`) of row values read for a record. An empty cell
/// of an optional object column reads as null bits and holds no reference.
pub fn releaseRowObjects(allocator: std.mem.Allocator, values: []const obj.Value, schema: *const obj.Schema) void {
    for (values, 0..) |value, index| {
        if (schema.fieldIsObject(index) and value.bits != 0) {
            obj.release(value.asObject(), allocator);
        }
    }
}

pub fn tableRowRecord(allocator: std.mem.Allocator, table: *obj.Table, row: usize) !*obj.Record {
    if (row >= table.row_count) return error.IndexOutOfBounds;
    const fields_len = table.schema.fields_len;
    const values = try allocator.alloc(obj.Value, fields_len);
    defer allocator.free(values);
    var read_count: usize = 0;
    errdefer releaseRowObjects(allocator, values[0..read_count], table.schema);

    for (table.cols(), 0..) |col, index| {
        values[index] = .{ .bits = try readColumnRegisterValue(allocator, col.data, row) };
        read_count += 1;
    }
    const record = try obj.Record.init(allocator, table.schema, values);
    releaseRowObjects(allocator, values, table.schema);
    return record;
}

pub fn boxOptionalValue(allocator: std.mem.Allocator, dt: obj.DataType, value: obj.Value) !u64 {
    errdefer releaseValue(allocator, dt, value);
    const variant = try obj.Variant.init(
        allocator,
        0,
        optionalPayloadKind(dt),
        value.bits,
    );
    return obj.intFromPtr(variant);
}

fn optionalPayloadKind(dt: obj.DataType) obj.SlotKind {
    return switch (dt) {
        .string, .record, .variant => .object,
        .float64 => .float,
        .decimal => .decimal,
        .int64, .boolean => .bits,
    };
}

test "readVectorValue resolves string vector encodings" {
    const allocator = std.testing.allocator;

    const strings = [_][]const u8{ "short", "a longer flat string" };
    const flat = try obj.Vector.initFlatString(allocator, &strings);
    defer obj.release(flat, allocator);

    const constant_str = try obj.StringObject.init(allocator, "constant string");
    const constant = try obj.Vector.initConstant(allocator, .string, 2, obj.Value.fromObject(constant_str));
    obj.release(constant_str, allocator);
    defer obj.release(constant, allocator);

    const Case = struct {
        vec: *obj.Vector,
        index: usize,
        expected: []const u8,
    };
    for ([_]Case{
        .{ .vec = flat, .index = 1, .expected = "a longer flat string" },
        .{ .vec = constant, .index = 0, .expected = "constant string" },
    }) |case| {
        const value = try readVectorValue(allocator, case.vec, case.index);
        const str: *obj.StringObject = @ptrCast(@alignCast(value.asObject()));
        defer obj.release(str, allocator);
        try std.testing.expectEqualStrings(case.expected, str.asSlice());
    }
}

test "Value preserves scalar bits and fully initializes booleans" {
    try std.testing.expectEqual(@as(usize, 64), @bitSizeOf(Value));
    try std.testing.expectEqual(@sizeOf(u64), @sizeOf(Value));
    try std.testing.expectEqual(@alignOf(u64), @alignOf(Value));
    for ([_]i64{ 0, -1, std.math.minInt(i64), std.math.maxInt(i64) }) |n| {
        try std.testing.expectEqual(n, Value.fromInt(n).asInt());
    }
    // Preserve negative zero and NaN payloads without arithmetic conversion.
    for ([_]u64{ 0, 0x8000000000000000, 0x7ff8000000000123 }) |bits| {
        const value = Value.fromFloat(@bitCast(bits));
        try std.testing.expectEqual(bits, value.bits);
        try std.testing.expectEqual(bits, @as(u64, @bitCast(value.asFloat())));
    }
    try std.testing.expectEqual(@as(u64, 0), Value.fromBool(false).bits);
    try std.testing.expectEqual(@as(u64, 1), Value.fromBool(true).bits);
    try std.testing.expect(!Value.fromBool(false).asBool());
    try std.testing.expect(Value.fromBool(true).asBool());
}

test "Value zero-extends pointer addresses and preserves raw slots" {
    var byte: u8 = 0;
    const pointer: *anyopaque = &byte;
    const value = Value.fromObject(pointer);
    try std.testing.expectEqual(@as(u64, @intFromPtr(pointer)), value.bits);
    try std.testing.expectEqual(pointer, value.asObject());
    const slots = [_]Value{ value, Value.fromBool(true), .{ .bits = 0xfedcba9876543210 } };
    const words: *const [3]u64 = @ptrCast(&slots);
    try std.testing.expectEqual(value.bits, words[0]);
    try std.testing.expectEqual(@as(u64, 1), words[1]);
    try std.testing.expectEqual(@as(u64, 0xfedcba9876543210), words[2]);
}

test "Value crosses the native callback boundary" {
    const Native = struct {
        fn echo(value: Value) callconv(.c) Value {
            return value;
        }
    };
    const callback: *const fn (Value) callconv(.c) Value = &Native.echo;
    const value: Value = .{ .bits = 0xfedcba9876543210 };
    try std.testing.expectEqual(value.bits, callback(value).bits);
}

test "writeVectorRegisterValue borrows strings across repeated writes" {
    const allocator = std.testing.allocator;
    const str = try obj.StringObject.init(allocator, "repeated borrowed string");
    defer obj.release(str, allocator);

    var vec = try obj.Vector.initFlat(allocator, .string, 3);
    defer obj.release(vec, allocator);

    for (0..3) |i| {
        try writeVectorRegisterValue(allocator, &vec, i, intFromPtr(str), .borrow);
    }
    for (0..3) |i| {
        try std.testing.expectEqualStrings("repeated borrowed string", obj.vectorStringSlice(vec, i));
    }
}
