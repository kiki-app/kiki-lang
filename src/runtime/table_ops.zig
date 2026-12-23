const std = @import("std");
const obj_mod = @import("object.zig");
const decimal_mod = @import("decimal.zig");
const value_mod = @import("value.zig");

const OrderContext = struct {
    keys: []const *obj_mod.Vector,
    descending: u64,

    fn lessThan(self: OrderContext, a: u32, b: u32) bool {
        for (self.keys, 0..) |vec, k| {
            const ord = obj_mod.compareElements(vec, a, vec, b);
            if (ord == .eq) continue;
            const desc = (self.descending >> @as(u6, @intCast(k))) & 1 != 0;
            return if (desc) ord == .gt else ord == .lt;
        }
        return a < b;
    }
};

pub fn orderVectors(allocator: std.mem.Allocator, keys: []const *obj_mod.Vector, descending: u64) !*obj_mod.Vector {
    const n = keys[0].len;
    const idx = try allocator.alloc(u32, n);
    defer allocator.free(idx);
    for (idx, 0..) |*v, i| v.* = @intCast(i);
    std.mem.sort(u32, idx, OrderContext{ .keys = keys, .descending = descending }, OrderContext.lessThan);
    const out = try obj_mod.Vector.initFlat(allocator, .int64, n);
    const data = out.dataPtr(i64);
    for (idx, 0..) |v, i| data[i] = @intCast(v);
    return out;
}

pub fn segmentStarts(allocator: std.mem.Allocator, keys: []const *obj_mod.Vector) !*obj_mod.Vector {
    const n = keys[0].len;
    const rowEqual = struct {
        fn eq(ks: []const *obj_mod.Vector, i: usize, j: usize) bool {
            for (ks) |vec| {
                if (obj_mod.compareElements(vec, i, vec, j) != .eq) return false;
            }
            return true;
        }
    }.eq;

    var ngroups: u32 = if (n == 0) 0 else 1;
    var i: usize = 1;
    while (i < n) : (i += 1) {
        if (!rowEqual(keys, i, i - 1)) ngroups += 1;
    }
    const out = try obj_mod.Vector.initFlat(allocator, .int64, ngroups);
    if (n == 0) return out;
    const data = out.dataPtr(i64);
    data[0] = 0;
    var g: usize = 1;
    i = 1;
    while (i < n) : (i += 1) {
        if (!rowEqual(keys, i, i - 1)) {
            data[g] = @intCast(i);
            g += 1;
        }
    }
    return out;
}

pub const Materialized = struct {
    vec: *obj_mod.Vector,
    owned: bool,

    pub fn deinit(self: Materialized, allocator: std.mem.Allocator) void {
        if (self.owned) obj_mod.release(self.vec, allocator);
    }
};

pub fn materializeOwned(allocator: std.mem.Allocator, col: *obj_mod.Column) !Materialized {
    const col_chunks = col.chunks();
    if (col_chunks.len == 1) {
        const chunk = col_chunks[0];
        if (chunk.offset == 0 and chunk.len == chunk.vec.len) return .{ .vec = chunk.vec, .owned = false };
    }
    return .{ .vec = try materialize(allocator, col), .owned = true };
}

pub fn columnIsNullable(col: *const obj_mod.Column) bool {
    return col.isNullable();
}

fn sequenceIsNullable(header: *obj_mod.ObjectHeader) bool {
    return obj_mod.seqIsNullable(header);
}

pub fn reducerYieldsNullable(reducer: obj_mod.Reducer) bool {
    return reducer != .count and reducer != .count_distinct and reducer != .sum and reducer != .product;
}

/// Materializes a `Column` into a contiguous `Vector` for kernel execution.
///
/// When `col` is a single full-backing chunk, returns the backing `Vector` directly without
/// incrementing its refcount (sound because `allocator` is the fiber arena and committed results
/// are deep-copied by `promote`). Otherwise densifies all chunks into a fresh `Vector`.
pub fn materialize(allocator: std.mem.Allocator, col: *obj_mod.Column) !*obj_mod.Vector {
    const col_chunks = col.chunks();
    if (col_chunks.len == 0) {
        return if (col.data_type == .string)
            obj_mod.Vector.initFlatString(allocator, &.{})
        else
            obj_mod.Vector.initFlat(allocator, col.data_type, 0);
    }
    if (col_chunks.len == 1) {
        const chunk = col_chunks[0];
        if (chunk.offset == 0 and chunk.len == chunk.vec.len) return chunk.vec;
    }
    return obj_mod.densifyChunks(allocator, col.data_type, col.isNullable(), col_chunks);
}

/// Replace null cells in a nullable vector with a scalar fallback, yielding a non-null vector.
pub fn coalesceVector(allocator: std.mem.Allocator, vec: *obj_mod.Vector, fallback: obj_mod.Value, dt: obj_mod.DataType) !*obj_mod.Vector {
    if (vec.data_type != dt) return error.UnsupportedTypeForOperation;
    var out = try obj_mod.Vector.initFlat(allocator, dt, vec.len);
    errdefer obj_mod.release(out, allocator);
    if (dt == .string) {
        const fallback_str = obj_mod.ptrFromInt(*obj_mod.StringObject, fallback.bits);
        if (@intFromPtr(fallback_str) == 0) return error.NullPointerDereference;
        for (0..vec.len) |i| {
            const text = if (vec.nullable != 0 and vec.isNull(i))
                fallback_str.asSlice()
            else
                obj_mod.vectorStringSlice(vec, i);
            try value_mod.writeVectorString(allocator, &out, i, text);
        }
        return out;
    }

    for (0..vec.len) |i| {
        if (vec.nullable != 0 and vec.isNull(i)) {
            if (dt == .record or dt == .variant) {
                if (fallback.bits == 0) return error.NullPointerDereference;
                obj_mod.retainFor(allocator, fallback.asObject());
            }
            try value_mod.writeVectorValue(allocator, &out, i, fallback);
            continue;
        }
        try value_mod.copyVectorElement(allocator, &out, i, vec, i);
    }
    return out;
}

/// Replace null cells in a nullable column with a scalar fallback, streaming chunks directly
/// without eagerly densifying multi-chunk columns first.
pub fn coalesceColumn(allocator: std.mem.Allocator, col: *obj_mod.Column, fallback: obj_mod.Value, dt: obj_mod.DataType) !*obj_mod.Vector {
    const col_chunks = col.chunks();
    if (col_chunks.len == 1) {
        const c = col_chunks[0];
        if (c.offset == 0 and c.len == c.vec.len) return coalesceVector(allocator, c.vec, fallback, dt);
    }
    if (col.data_type != dt) return error.UnsupportedTypeForOperation;
    var out = try obj_mod.Vector.initFlat(allocator, dt, col.len);
    errdefer obj_mod.release(out, allocator);
    var pos: usize = 0;
    if (dt == .string) {
        const fallback_str = obj_mod.ptrFromInt(*obj_mod.StringObject, fallback.bits);
        if (@intFromPtr(fallback_str) == 0) return error.NullPointerDereference;
        const fb_slice = fallback_str.asSlice();
        for (col_chunks) |c| {
            const c_nullable = c.vec.nullable != 0;
            for (0..c.len) |i| {
                const idx = @as(usize, c.offset) + i;
                const text = if (c_nullable and c.vec.isNull(idx)) fb_slice else obj_mod.vectorStringSlice(c.vec, idx);
                try value_mod.writeVectorString(allocator, &out, pos, text);
                pos += 1;
            }
        }
        return out;
    }
    for (col_chunks) |c| {
        const c_nullable = c.vec.nullable != 0;
        for (0..c.len) |i| {
            const idx = @as(usize, c.offset) + i;
            if (c_nullable and c.vec.isNull(idx)) {
                if (dt == .record or dt == .variant) {
                    if (fallback.bits == 0) return error.NullPointerDereference;
                    obj_mod.retainFor(allocator, fallback.asObject());
                }
                try value_mod.writeVectorValue(allocator, &out, pos, fallback);
            } else {
                try value_mod.copyVectorElement(allocator, &out, pos, c.vec, idx);
            }
            pos += 1;
        }
    }
    return out;
}

/// Folds a chunked column to a scalar without densifying multi-chunk columns for streaming
/// reducers (`count`, `sum`, `product`, `min`, `max`, `all`, `any`).
pub fn reduceColumn(allocator: std.mem.Allocator, col: *obj_mod.Column, reducer: obj_mod.Reducer, dt: obj_mod.DataType, count_mode: obj_mod.CountMode) !u64 {
    const col_chunks = col.chunks();
    if (col_chunks.len == 1) {
        const c = col_chunks[0];
        if (c.offset == 0 and c.len == c.vec.len) return reduceVector(allocator, c.vec, reducer, dt, count_mode);
    }
    if (reducer == .count) {
        var total: usize = 0;
        for (col_chunks) |c| {
            total += countRange(c.vec, c.offset, @as(usize, c.offset) + c.len, count_mode);
        }
        return @bitCast(@as(i64, @intCast(total)));
    }
    const nullable = col.isNullable();
    switch (reducer) {
        .sum => switch (dt) {
            .int64 => {
                var total: i64 = 0;
                for (col_chunks) |c| {
                    const acc = obj_mod.VectorAccessor(i64){ .vector = c.vec };
                    const c_null = c.vec.nullable != 0;
                    for (c.offset..@as(usize, c.offset) + c.len) |i| {
                        if (c_null and c.vec.isNull(i)) continue;
                        total +%= acc.get(i);
                    }
                }
                return @bitCast(total);
            },
            .float64 => {
                var total: f64 = 0.0;
                for (col_chunks) |c| {
                    const acc = obj_mod.VectorAccessor(f64){ .vector = c.vec };
                    const c_null = c.vec.nullable != 0;
                    for (c.offset..@as(usize, c.offset) + c.len) |i| {
                        if (c_null and c.vec.isNull(i)) continue;
                        total += acc.get(i);
                    }
                }
                return @bitCast(total);
            },
            .decimal => {
                var bits: u64 = decimal_mod.fromInt(0).?;
                for (col_chunks) |c| {
                    const acc = obj_mod.VectorAccessor(i64){ .vector = c.vec };
                    const c_null = c.vec.nullable != 0;
                    for (c.offset..@as(usize, c.offset) + c.len) |i| {
                        if (c_null and c.vec.isNull(i)) continue;
                        bits = decimal_mod.add(bits, @bitCast(acc.get(i))) orelse return error.DecimalOverflow;
                    }
                }
                return bits;
            },
            else => {},
        },
        .product => switch (dt) {
            .int64 => {
                var prod: i64 = 1;
                for (col_chunks) |c| {
                    const acc = obj_mod.VectorAccessor(i64){ .vector = c.vec };
                    const c_null = c.vec.nullable != 0;
                    for (c.offset..@as(usize, c.offset) + c.len) |i| {
                        if (c_null and c.vec.isNull(i)) continue;
                        prod *%= acc.get(i);
                    }
                }
                return @bitCast(prod);
            },
            .float64 => {
                var prod: f64 = 1.0;
                for (col_chunks) |c| {
                    const acc = obj_mod.VectorAccessor(f64){ .vector = c.vec };
                    const c_null = c.vec.nullable != 0;
                    for (c.offset..@as(usize, c.offset) + c.len) |i| {
                        if (c_null and c.vec.isNull(i)) continue;
                        prod *= acc.get(i);
                    }
                }
                return @bitCast(prod);
            },
            .decimal => {
                var bits: u64 = decimal_mod.fromInt(1).?;
                for (col_chunks) |c| {
                    const acc = obj_mod.VectorAccessor(i64){ .vector = c.vec };
                    const c_null = c.vec.nullable != 0;
                    for (c.offset..@as(usize, c.offset) + c.len) |i| {
                        if (c_null and c.vec.isNull(i)) continue;
                        bits = decimal_mod.mul(bits, @bitCast(acc.get(i))) orelse return error.DecimalOverflow;
                    }
                }
                return bits;
            },
            else => {},
        },
        .all, .any => if (dt == .boolean and !nullable) {
            const is_and = reducer == .all;
            var acc_val = is_and;
            for (col_chunks) |c| {
                const v = boolFold(false, c.vec, c.offset, @as(usize, c.offset) + c.len, reducer);
                acc_val = if (is_and) acc_val and v else acc_val or v;
            }
            return @intFromBool(acc_val);
        },
        .min, .max => if (!nullable and (dt == .int64 or dt == .float64 or dt == .decimal)) {
            if (col.len == 0) return numericIdentityBits(reducer, dt);
            var have = false;
            var best: u64 = 0;
            for (col_chunks) |c| {
                if (c.len == 0) continue;
                const cand = try reduceNumericRange(false, c.vec, c.offset, @as(usize, c.offset) + c.len, reducer, dt);
                if (!have) {
                    best = cand;
                    have = true;
                } else {
                    const better = switch (dt) {
                        .int64 => if (reducer == .min) @as(i64, @bitCast(cand)) < @as(i64, @bitCast(best)) else @as(i64, @bitCast(cand)) > @as(i64, @bitCast(best)),
                        .float64 => if (reducer == .min) @as(f64, @bitCast(cand)) < @as(f64, @bitCast(best)) else @as(f64, @bitCast(cand)) > @as(f64, @bitCast(best)),
                        .decimal => blk: {
                            const ord = decimal_mod.compare(cand, best);
                            break :blk if (reducer == .min) ord == .lt else ord == .gt;
                        },
                        else => unreachable,
                    };
                    if (better) best = cand;
                }
            }
            return best;
        },
        else => {},
    }
    const vec = try materialize(allocator, col);
    return reduceVector(allocator, vec, reducer, dt, count_mode);
}

/// Folds a whole vector to a scalar, returned as raw register bits. count yields the length;
/// sum/min/max fold the elements (numeric for sum, any orderable for min/max). string
/// min/max materializes a fresh StringObject; an empty fold is the zero value / null string.
pub fn reduceVector(allocator: std.mem.Allocator, vec: *obj_mod.Vector, reducer: obj_mod.Reducer, dt: obj_mod.DataType, count_mode: obj_mod.CountMode) !u64 {
    if (reducer == .count) return @bitCast(@as(i64, @intCast(countRange(vec, 0, vec.len, count_mode))));
    if (reducer == .count_distinct) return @bitCast(@as(i64, @intCast(try countDistinctRange(allocator, vec, 0, vec.len))));
    if (reducer == .sum or reducer == .product) {
        if (vec.nullable != 0) {
            const first = firstValid(vec, 0, vec.len) orelse return numericIdentityBits(reducer, dt);
            return reduceNumericRange(true, vec, first, vec.len, reducer, dt);
        }
        if (vec.len == 0) return numericIdentityBits(reducer, dt);
        return reduceNumericRange(false, vec, 0, vec.len, reducer, dt);
    }
    if (vec.nullable != 0) return reduceNullableVector(allocator, vec, reducer, dt);
    if (dt == .string) {
        if (vec.len == 0) return @intFromPtr(try obj_mod.StringObject.init(allocator, ""));
        const win = stringWinner(false, vec, 0, vec.len, reducer);
        return @intFromPtr(try obj_mod.StringObject.init(allocator, obj_mod.vectorStringSlice(vec, win)));
    }
    if (dt == .boolean) return @intFromBool(boolFold(false, vec, 0, vec.len, reducer));
    if (vec.len == 0) return switch (reducer) {
        .avg, .median => if (dt == .float64) @bitCast(@as(f64, 0.0)) else decimal_mod.fromInt(0).?,
        .stddev, .variance => decimal_mod.fromInt(0).?,
        else => numericIdentityBits(reducer, dt),
    };
    if (reducer == .avg) return avgRange(vec, 0, vec.len, dt);
    if (reducer == .median) return medianRange(allocator, vec, 0, vec.len, dt, false);
    if (reducer == .stddev or reducer == .variance) return statRange(vec, 0, vec.len, dt, reducer == .stddev);
    return reduceNumericRange(false, vec, 0, vec.len, reducer, dt);
}

pub fn reduceResultType(reducer: obj_mod.Reducer, dt: obj_mod.DataType) obj_mod.DataType {
    return switch (reducer) {
        .count, .count_distinct => .int64,
        .avg, .median => if (dt == .float64) .float64 else .decimal, // a float column stays float
        .stddev, .variance => .decimal,
        else => dt,
    };
}

fn numericIdentityBits(reducer: obj_mod.Reducer, dt: obj_mod.DataType) u64 {
    const one = reducer == .product;
    return switch (dt) {
        .int64 => @bitCast(@as(i64, if (one) 1 else 0)),
        .float64 => @bitCast(@as(f64, if (one) 1.0 else 0.0)),
        .decimal => decimal_mod.fromInt(if (one) 1 else 0).?,
        else => 0,
    };
}

fn countDistinctRange(allocator: std.mem.Allocator, vec: *obj_mod.Vector, lo: usize, hi: usize) !usize {
    var indices: std.ArrayList(usize) = .empty;
    defer indices.deinit(allocator);
    var i = lo;
    while (i < hi) : (i += 1) {
        if (vec.nullable != 0 and vec.isNull(i)) continue;
        try indices.append(allocator, i);
    }
    if (indices.items.len <= 1) return indices.items.len;
    if (vec.data_type == .record) {
        var unique: std.ArrayList(usize) = .empty;
        defer unique.deinit(allocator);
        for (indices.items) |idx| {
            const seen = for (unique.items) |u| {
                if (obj_mod.equalElements(vec, u, vec, idx)) break true;
            } else false;
            if (!seen) try unique.append(allocator, idx);
        }
        return unique.items.len;
    }
    const VecOrderCtx = struct {
        vec: *obj_mod.Vector,
        fn less(ctx: @This(), a: usize, b: usize) bool {
            return obj_mod.compareElements(ctx.vec, a, ctx.vec, b) == .lt;
        }
    };
    std.mem.sort(usize, indices.items, VecOrderCtx{ .vec = vec }, VecOrderCtx.less);
    var count: usize = 1;
    for (indices.items[1..], 0..) |idx, prev_i| {
        if (obj_mod.compareElements(vec, indices.items[prev_i], vec, idx) != .eq) count += 1;
    }
    return count;
}

fn firstValid(vec: *obj_mod.Vector, lo: usize, hi: usize) ?usize {
    var i = lo;
    while (i < hi) : (i += 1) {
        if (vec.nullable == 0 or !vec.isNull(i)) return i;
    }
    return null;
}

/// The count of a range under one count mode: rows, non-null values, or true booleans (null
/// counts as false).
fn countRange(vec: *obj_mod.Vector, lo: usize, hi: usize, mode: obj_mod.CountMode) usize {
    switch (mode) {
        .rows => return hi - lo,
        .non_null => {
            if (vec.nullable == 0) return hi - lo;
            var count: usize = 0;
            var i = lo;
            while (i < hi) : (i += 1) {
                if (!vec.isNull(i)) count += 1;
            }
            return count;
        },
        .true_only => {
            const acc = obj_mod.VectorAccessor(bool){ .vector = vec };
            var count: usize = 0;
            var i = lo;
            while (i < hi) : (i += 1) {
                if ((vec.nullable == 0 or !vec.isNull(i)) and acc.get(i)) count += 1;
            }
            return count;
        },
    }
}

fn reduceNullableVector(allocator: std.mem.Allocator, vec: *obj_mod.Vector, reducer: obj_mod.Reducer, dt: obj_mod.DataType) !u64 {
    const first = firstValid(vec, 0, vec.len) orelse return 0;
    if (dt == .string) {
        const win = stringWinner(true, vec, first, vec.len, reducer);
        const str = try obj_mod.StringObject.init(allocator, obj_mod.vectorStringSlice(vec, win));
        return value_mod.boxOptionalValue(allocator, .string, obj_mod.Value.fromObject(str));
    }
    if (dt == .boolean) {
        const value = boolFold(true, vec, 0, vec.len, reducer);
        return value_mod.boxOptionalValue(allocator, .boolean, obj_mod.Value.fromBool(value));
    }
    if (reducer == .avg) {
        const bits = try avgRangeNullable(vec, 0, vec.len, dt);
        if (dt == .float64) return value_mod.boxOptionalValue(allocator, .float64, obj_mod.Value.fromFloat(@bitCast(bits)));
        return value_mod.boxOptionalValue(allocator, .decimal, obj_mod.Value.fromInt(@bitCast(bits)));
    }
    if (reducer == .median) {
        const bits = try medianRange(allocator, vec, 0, vec.len, dt, true);
        if (dt == .float64) return value_mod.boxOptionalValue(allocator, .float64, obj_mod.Value.fromFloat(@bitCast(bits)));
        return value_mod.boxOptionalValue(allocator, .decimal, obj_mod.Value.fromInt(@bitCast(bits)));
    }
    if (reducer == .stddev or reducer == .variance) {
        return value_mod.boxOptionalValue(allocator, .decimal, obj_mod.Value.fromInt(@bitCast(try statRangeNullable(vec, 0, vec.len, dt, reducer == .stddev))));
    }
    const bits = try reduceNumericRange(true, vec, first, vec.len, reducer, dt);
    const value: obj_mod.Value = switch (dt) {
        .float64 => obj_mod.Value.fromFloat(@bitCast(bits)),
        else => obj_mod.Value.fromInt(@bitCast(bits)),
    };
    return value_mod.boxOptionalValue(allocator, dt, value);
}

/// Per-group fold over a sorted value vector, segmented by a group-starts vector: yields a
/// vector with one value per group. count yields int64 counts; sum/min/max yield the
/// element type (string building a fresh string column). Segments are non-empty.
pub fn reduceSegments(
    allocator: std.mem.Allocator,
    value: *obj_mod.Vector,
    starts: *obj_mod.Vector,
    reducer: obj_mod.Reducer,
    dt: obj_mod.DataType,
    count_mode: obj_mod.CountMode,
) !*obj_mod.Vector {
    const nullable_out = value.nullable != 0 and reducerYieldsNullable(reducer);
    return if (nullable_out)
        reduceSegmentsImpl(true, allocator, value, starts, reducer, dt, count_mode)
    else
        reduceSegmentsImpl(false, allocator, value, starts, reducer, dt, count_mode);
}

fn reduceSegmentsImpl(
    comptime nullable_out: bool,
    allocator: std.mem.Allocator,
    value: *obj_mod.Vector,
    starts: *obj_mod.Vector,
    reducer: obj_mod.Reducer,
    dt: obj_mod.DataType,
    count_mode: obj_mod.CountMode,
) !*obj_mod.Vector {
    const ng = starts.len;
    const sacc = obj_mod.VectorAccessor(i64){ .vector = starts };
    const result_dt = reduceResultType(reducer, dt);
    var out = if (nullable_out)
        try obj_mod.Vector.initFlatNullable(allocator, result_dt, ng)
    else
        try obj_mod.Vector.initFlat(allocator, result_dt, ng);
    errdefer obj_mod.release(out, allocator);

    for (0..ng) |g| {
        const lo: usize = @intCast(sacc.get(g));
        const hi: usize = if (g + 1 < ng) @intCast(sacc.get(g + 1)) else value.len;
        const first: usize = if (nullable_out)
            firstValid(value, lo, hi) orelse {
                out.setNull(g);
                continue;
            }
        else
            lo;

        if (reducer != .count and reducer != .count_distinct and dt == .string) {
            const win = stringWinner(nullable_out, value, first, hi, reducer);
            try value_mod.writeVectorString(allocator, &out, g, obj_mod.vectorStringSlice(value, win));
            continue;
        }
        if (reducer != .count and reducer != .count_distinct and dt == .boolean) {
            try value_mod.writeVectorValue(allocator, &out, g, obj_mod.Value.fromBool(boolFold(nullable_out, value, lo, hi, reducer)));
            continue;
        }

        const bits: u64 = switch (reducer) {
            .count => @bitCast(@as(i64, @intCast(countRange(value, lo, hi, count_mode)))),
            .count_distinct => @bitCast(@as(i64, @intCast(try countDistinctRange(allocator, value, lo, hi)))),
            .avg => if (nullable_out) try avgRangeNullable(value, lo, hi, dt) else try avgRange(value, lo, hi, dt),
            .median => try medianRange(allocator, value, lo, hi, dt, nullable_out),
            .stddev, .variance => if (nullable_out)
                try statRangeNullable(value, lo, hi, dt, reducer == .stddev)
            else
                try statRange(value, lo, hi, dt, reducer == .stddev),
            .sum, .product => if (value.nullable != 0) blk: {
                const start = firstValid(value, lo, hi) orelse break :blk numericIdentityBits(reducer, dt);
                break :blk try reduceNumericRange(true, value, start, hi, reducer, dt);
            } else try reduceNumericRange(false, value, lo, hi, reducer, dt),
            else => try reduceNumericRange(nullable_out, value, first, hi, reducer, dt),
        };
        out.dataPtr(i64)[g] = @bitCast(bits);
    }
    return out;
}

/// The running reduce of a column within each segment: one value per row, over the rows of its
/// segment up to and including it (`running Balance = (sum Net)`). Nulls are skipped, so a sum
/// or a count runs on and a bound or a mean is null until the segment's first value.
pub fn scanSegments(
    allocator: std.mem.Allocator,
    value: *obj_mod.Vector,
    starts: *obj_mod.Vector,
    reducer: obj_mod.Reducer,
    dt: obj_mod.DataType,
    count_mode: obj_mod.CountMode,
    offset: u8,
) !*obj_mod.Vector {
    const n = value.len;
    const ng = starts.len;
    const sacc = obj_mod.VectorAccessor(i64){ .vector = starts };
    if (reducer == .lag or reducer == .lead) {
        const shift: usize = if (offset == 0) 1 else offset;
        var out = try obj_mod.Vector.initFlatNullable(allocator, value.data_type, @intCast(n));
        errdefer obj_mod.release(out, allocator);
        var g: usize = 0;
        while (g < ng) : (g += 1) {
            const lo: usize = @intCast(sacc.get(g));
            const hi: usize = if (g + 1 < ng) @intCast(sacc.get(g + 1)) else n;
            var i = lo;
            while (i < hi) : (i += 1) {
                const src: ?usize = if (reducer == .lag)
                    (if (i >= lo + shift) i - shift else null)
                else
                    (if (i + shift < hi) i + shift else null);
                if (src) |s| {
                    try value_mod.copyVectorElement(allocator, &out, i, value, s);
                } else {
                    out.setNull(i);
                }
            }
        }
        return out;
    }
    const out_dt = reduceResultType(reducer, dt);
    const nullable_out = value.nullable != 0 and (reducer == .min or reducer == .max or reducer == .avg);
    var out = if (nullable_out)
        try obj_mod.Vector.initFlatNullable(allocator, out_dt, @intCast(n))
    else
        try obj_mod.Vector.initFlat(allocator, out_dt, @intCast(n));
    errdefer obj_mod.release(out, allocator);
    if (reducer != .count and dt != .int64 and dt != .float64 and dt != .decimal) return error.UnsupportedTypeForOperation;
    var g: usize = 0;
    while (g < ng) : (g += 1) {
        const lo: usize = @intCast(sacc.get(g));
        const hi: usize = if (g + 1 < ng) @intCast(sacc.get(g + 1)) else n;
        var count: i64 = 0;
        var seen: usize = 0;
        var int_acc: i64 = 0;
        var int_avg_sum: i128 = 0;
        var float_acc: f64 = 0;
        var decimal_acc: u64 = decimal_mod.fromInt(0).?;
        var i = lo;
        while (i < hi) : (i += 1) {
            if (reducer == .count) {
                count += @intCast(countRange(value, i, i + 1, count_mode));
                try value_mod.writeVectorValue(allocator, &out, i, .{ .bits = @bitCast(count) });
                continue;
            }
            const present = value.nullable == 0 or !value.isNull(i);
            if (present) {
                seen += 1;
                switch (dt) {
                    .int64 => {
                        const ints = obj_mod.VectorAccessor(i64){ .vector = value };
                        const v = ints.get(i);
                        int_acc = switch (reducer) {
                            .sum => int_acc +% v,
                            .avg => blk: {
                                int_avg_sum += v;
                                break :blk int_acc;
                            },
                            .min => if (seen == 1 or v < int_acc) v else int_acc,
                            .max => if (seen == 1 or v > int_acc) v else int_acc,
                            else => unreachable,
                        };
                    },
                    .float64 => {
                        const floats = obj_mod.VectorAccessor(f64){ .vector = value };
                        const v = floats.get(i);
                        float_acc = switch (reducer) {
                            .sum, .avg => float_acc + v,
                            .min => if (seen == 1 or v < float_acc) v else float_acc,
                            .max => if (seen == 1 or v > float_acc) v else float_acc,
                            else => unreachable,
                        };
                    },
                    .decimal => {
                        const raw = obj_mod.VectorAccessor(i64){ .vector = value };
                        const v: u64 = @bitCast(raw.get(i));
                        decimal_acc = switch (reducer) {
                            .sum, .avg => decimal_mod.add(decimal_acc, v) orelse return error.DecimalOverflow,
                            .min => if (seen == 1 or decimal_mod.compare(v, decimal_acc) == .lt) v else decimal_acc,
                            .max => if (seen == 1 or decimal_mod.compare(v, decimal_acc) == .gt) v else decimal_acc,
                            else => unreachable,
                        };
                    },
                    else => unreachable,
                }
            }
            if (seen == 0 and reducer != .sum) {
                out.setNull(i);
                continue;
            }
            const bits: u64 = switch (reducer) {
                .sum, .min, .max => switch (dt) {
                    .int64 => @bitCast(int_acc),
                    .float64 => @bitCast(float_acc),
                    .decimal => decimal_acc,
                    else => unreachable,
                },
                .avg => switch (dt) {
                    .float64 => @bitCast(float_acc / @as(f64, @floatFromInt(seen))),
                    .int64 => try intSumAvgDecimal(int_avg_sum, seen),
                    .decimal => blk: {
                        const divisor = decimal_mod.fromInt(@intCast(seen)) orelse return error.DecimalOverflow;
                        break :blk decimal_mod.div(decimal_acc, divisor) catch return error.DecimalOverflow;
                    },
                    else => unreachable,
                },
                else => unreachable,
            };
            try value_mod.writeVectorValue(allocator, &out, i, .{ .bits = bits });
        }
    }
    return out;
}

/// Folds the numeric range [first,hi) of vec to raw bits, dispatching on dtype. min/max assume
/// `first` is a valid element (the caller guards or segments are non-empty).
fn reduceNumericRange(comptime nullable: bool, vec: *obj_mod.Vector, first: usize, hi: usize, reducer: obj_mod.Reducer, dt: obj_mod.DataType) !u64 {
    return switch (dt) {
        .int64 => numericFold(i64, nullable, vec, first, hi, reducer),
        .float64 => numericFold(f64, nullable, vec, first, hi, reducer),
        .decimal => try decimalFold(nullable, vec, first, hi, reducer),
        else => unreachable,
    };
}

fn numericFold(comptime T: type, comptime nullable: bool, vec: *obj_mod.Vector, first: usize, hi: usize, reducer: obj_mod.Reducer) u64 {
    const acc = obj_mod.VectorAccessor(T){ .vector = vec };
    switch (reducer) {
        .sum => {
            var total: T = 0;
            for (first..hi) |i| {
                if (nullable and vec.isNull(i)) continue;
                const v = acc.get(i);
                total = if (T == i64) total +% v else total + v;
            }
            return @bitCast(total);
        },
        .product => {
            var prod: T = 1;
            for (first..hi) |i| {
                if (nullable and vec.isNull(i)) continue;
                const v = acc.get(i);
                prod = if (T == i64) prod *% v else prod * v;
            }
            return @bitCast(prod);
        },
        else => {
            var result: T = acc.get(first);
            for (first + 1..hi) |i| {
                if (nullable and vec.isNull(i)) continue;
                const v = acc.get(i);
                if ((reducer == .min and v < result) or (reducer == .max and v > result)) result = v;
            }
            return @bitCast(result);
        },
    }
}

fn decimalFold(comptime nullable: bool, vec: *obj_mod.Vector, first: usize, hi: usize, reducer: obj_mod.Reducer) !u64 {
    const acc = obj_mod.VectorAccessor(i64){ .vector = vec };
    if (reducer == .sum) {
        var bits: u64 = decimal_mod.fromInt(0).?;
        for (first..hi) |i| {
            if (nullable and vec.isNull(i)) continue;
            bits = decimal_mod.add(bits, @bitCast(acc.get(i))) orelse return error.DecimalOverflow;
        }
        return bits;
    }
    if (reducer == .product) {
        var bits: u64 = decimal_mod.fromInt(1).?;
        for (first..hi) |i| {
            if (nullable and vec.isNull(i)) continue;
            bits = decimal_mod.mul(bits, @bitCast(acc.get(i))) orelse return error.DecimalOverflow;
        }
        return bits;
    }
    var result: u64 = @bitCast(acc.get(first));
    for (first + 1..hi) |i| {
        if (nullable and vec.isNull(i)) continue;
        const v: u64 = @bitCast(acc.get(i));
        const ord = decimal_mod.compare(v, result);
        if ((reducer == .min and ord == .lt) or (reducer == .max and ord == .gt)) result = v;
    }
    return result;
}

/// Boolean monoid fold over vec[lo,hi): all is conjunction (identity true), any disjunction
/// (identity false). An empty range yields the identity. (min/max never reach here: bool is
/// not comparable, so they type-error first.)
fn boolFold(comptime nullable: bool, vec: *obj_mod.Vector, lo: usize, hi: usize, reducer: obj_mod.Reducer) bool {
    const acc = obj_mod.VectorAccessor(bool){ .vector = vec };
    const is_and = reducer == .all;
    var result = is_and;
    for (lo..hi) |i| {
        if (nullable and vec.isNull(i)) continue;
        const v = acc.get(i);
        result = if (is_and) result and v else result or v;
    }
    return result;
}

/// Divides an exact `i128` sum by `count` into decimal bits without prematurely overflowing `i64`
/// or the 56-bit decimal coefficient when the average itself fits.
fn intSumAvgDecimal(sum: i128, count: usize) !u64 {
    if (count == 0) return decimal_mod.fromInt(0).?;
    const count_i64 = std.math.cast(i64, count) orelse return error.DecimalOverflow;
    const count_dec = decimal_mod.fromInt(count_i64) orelse return error.DecimalOverflow;
    if (std.math.cast(i64, sum)) |sum_i64| {
        if (decimal_mod.fromInt(sum_i64)) |total_dec| {
            return decimal_mod.div(total_dec, count_dec) catch |err| switch (err) {
                error.DivisionByZero => decimal_mod.fromInt(0).?,
                error.Overflow => return error.DecimalOverflow,
            };
        }
    }
    const n: i128 = @intCast(count);
    const q = @divTrunc(sum, n);
    const r = @rem(sum, n);
    const q_i64 = std.math.cast(i64, q) orelse return error.DecimalOverflow;
    const q_dec = decimal_mod.fromInt(q_i64) orelse return error.DecimalOverflow;
    if (r == 0) return q_dec;
    const r_i64 = std.math.cast(i64, r) orelse return error.DecimalOverflow;
    const r_dec = decimal_mod.fromInt(r_i64) orelse return error.DecimalOverflow;
    const frac = decimal_mod.div(r_dec, count_dec) catch return error.DecimalOverflow;
    return decimal_mod.add(q_dec, frac) orelse return error.DecimalOverflow;
}

/// The pair-monoid avg over vec[lo,hi): folds the sum then divides by the count. Float columns
/// stay float64; int and decimal columns yield exact decimal bits.
fn avgRange(vec: *obj_mod.Vector, lo: usize, hi: usize, dt: obj_mod.DataType) !u64 {
    return avgRangeImpl(vec, lo, hi, dt, false);
}

fn avgRangeNullable(vec: *obj_mod.Vector, lo: usize, hi: usize, dt: obj_mod.DataType) !u64 {
    return avgRangeImpl(vec, lo, hi, dt, true);
}

fn avgRangeImpl(vec: *obj_mod.Vector, lo: usize, hi: usize, dt: obj_mod.DataType, nullable: bool) !u64 {
    if (dt == .float64) {
        const acc = obj_mod.VectorAccessor(f64){ .vector = vec };
        var s: f64 = 0;
        var count: usize = 0;
        var i = lo;
        while (i < hi) : (i += 1) {
            if (nullable and vec.isNull(i)) continue;
            s += acc.get(i);
            count += 1;
        }
        return @bitCast(if (count == 0) @as(f64, 0.0) else s / @as(f64, @floatFromInt(count)));
    }
    const zero = decimal_mod.fromInt(0).?;
    switch (dt) {
        .int64 => {
            const acc = obj_mod.VectorAccessor(i64){ .vector = vec };
            var s: i128 = 0;
            var count: usize = 0;
            var i = lo;
            while (i < hi) : (i += 1) {
                if (nullable and vec.isNull(i)) continue;
                s += acc.get(i);
                count += 1;
            }
            return intSumAvgDecimal(s, count);
        },
        .decimal => {
            const acc = obj_mod.VectorAccessor(i64){ .vector = vec };
            var bits = zero;
            var count: usize = 0;
            var i = lo;
            while (i < hi) : (i += 1) {
                if (nullable and vec.isNull(i)) continue;
                bits = decimal_mod.add(bits, @bitCast(acc.get(i))) orelse return error.DecimalOverflow;
                count += 1;
            }
            if (count == 0) return zero;
            const count_dec = decimal_mod.fromInt(std.math.cast(i64, count) orelse return error.DecimalOverflow) orelse return error.DecimalOverflow;
            return decimal_mod.div(bits, count_dec) catch |err| switch (err) {
                error.DivisionByZero => zero,
                error.Overflow => return error.DecimalOverflow,
            };
        },
        else => unreachable,
    }
}

/// Reads element i of a numeric vec as f64 (int widened, decimal converted).
fn elementFloat(vec: *obj_mod.Vector, i: usize, dt: obj_mod.DataType) f64 {
    return switch (dt) {
        .int64 => @floatFromInt((obj_mod.VectorAccessor(i64){ .vector = vec }).get(i)),
        .float64 => (obj_mod.VectorAccessor(f64){ .vector = vec }).get(i),
        .decimal => decimal_mod.toFloat(@bitCast((obj_mod.VectorAccessor(i64){ .vector = vec }).get(i))),
        else => unreachable,
    };
}

/// Population variance/stddev over vec[lo,hi) using Welford's online algorithm in f64 (avoiding
/// catastrophic cancellation and guaranteeing non-negative variance), returned as decimal bits.
fn statRange(vec: *obj_mod.Vector, lo: usize, hi: usize, dt: obj_mod.DataType, want_stddev: bool) !u64 {
    return statRangeImpl(vec, lo, hi, dt, false, want_stddev);
}

fn statRangeNullable(vec: *obj_mod.Vector, lo: usize, hi: usize, dt: obj_mod.DataType, want_stddev: bool) !u64 {
    return statRangeImpl(vec, lo, hi, dt, true, want_stddev);
}

fn statRangeImpl(vec: *obj_mod.Vector, lo: usize, hi: usize, dt: obj_mod.DataType, nullable: bool, want_stddev: bool) !u64 {
    var count: usize = 0;
    var mean: f64 = 0;
    var m2: f64 = 0;
    var i = lo;
    while (i < hi) : (i += 1) {
        if (nullable and vec.isNull(i)) continue;
        count += 1;
        const x = elementFloat(vec, i, dt);
        const delta = x - mean;
        mean += delta / @as(f64, @floatFromInt(count));
        const delta2 = x - mean;
        m2 += delta * delta2;
    }
    if (count == 0) return decimal_mod.fromInt(0).?;
    const variance = @max(@as(f64, 0.0), m2 / @as(f64, @floatFromInt(count)));
    const result = if (want_stddev) @sqrt(variance) else variance;
    return decimal_mod.fromFloat(result) orelse error.DecimalOverflow;
}

fn decimalLessThan(_: void, a: u64, b: u64) bool {
    return decimal_mod.compare(a, b) == .lt;
}

/// Exact median over vec[lo,hi), skipping nulls when `nullable` is true. Float columns stay
/// float64; int and decimal columns return exact decimal bits (averaging the middle pair when
/// the count is even).
fn medianRange(allocator: std.mem.Allocator, vec: *obj_mod.Vector, lo: usize, hi: usize, dt: obj_mod.DataType, nullable: bool) !u64 {
    switch (dt) {
        .float64 => {
            var vals: std.ArrayList(f64) = .empty;
            defer vals.deinit(allocator);
            const acc = obj_mod.VectorAccessor(f64){ .vector = vec };
            var i = lo;
            while (i < hi) : (i += 1) {
                if (nullable and vec.isNull(i)) continue;
                try vals.append(allocator, acc.get(i));
            }
            if (vals.items.len == 0) return @bitCast(@as(f64, 0.0));
            std.mem.sort(f64, vals.items, {}, std.sort.asc(f64));
            const mid = vals.items.len / 2;
            const res = if (vals.items.len % 2 == 1) vals.items[mid] else (vals.items[mid - 1] + vals.items[mid]) / 2.0;
            return @bitCast(res);
        },
        .int64 => {
            var vals: std.ArrayList(i64) = .empty;
            defer vals.deinit(allocator);
            const acc = obj_mod.VectorAccessor(i64){ .vector = vec };
            var i = lo;
            while (i < hi) : (i += 1) {
                if (nullable and vec.isNull(i)) continue;
                try vals.append(allocator, acc.get(i));
            }
            if (vals.items.len == 0) return decimal_mod.fromInt(0).?;
            std.mem.sort(i64, vals.items, {}, std.sort.asc(i64));
            const mid = vals.items.len / 2;
            if (vals.items.len % 2 == 1) {
                return decimal_mod.fromInt(vals.items[mid]) orelse error.DecimalOverflow;
            }
            const a = decimal_mod.fromInt(vals.items[mid - 1]) orelse return error.DecimalOverflow;
            const b = decimal_mod.fromInt(vals.items[mid]) orelse return error.DecimalOverflow;
            const sum = decimal_mod.add(a, b) orelse return error.DecimalOverflow;
            return decimal_mod.div(sum, decimal_mod.fromInt(2).?) catch return error.DecimalOverflow;
        },
        .decimal => {
            var vals: std.ArrayList(u64) = .empty;
            defer vals.deinit(allocator);
            const acc = obj_mod.VectorAccessor(i64){ .vector = vec };
            var i = lo;
            while (i < hi) : (i += 1) {
                if (nullable and vec.isNull(i)) continue;
                try vals.append(allocator, @bitCast(acc.get(i)));
            }
            if (vals.items.len == 0) return decimal_mod.fromInt(0).?;
            std.mem.sort(u64, vals.items, {}, decimalLessThan);
            const mid = vals.items.len / 2;
            if (vals.items.len % 2 == 1) return vals.items[mid];
            const sum = decimal_mod.add(vals.items[mid - 1], vals.items[mid]) orelse return error.DecimalOverflow;
            return decimal_mod.div(sum, decimal_mod.fromInt(2).?) catch return error.DecimalOverflow;
        },
        else => unreachable,
    }
}

/// The index of the winning (min/max) string in vec[first,hi). Compares by index (via
/// compareElements) rather than holding slices: an inline StringView's asSlice points into a
/// by-value temporary, so a stored slice would dangle.
fn stringWinner(comptime nullable: bool, vec: *obj_mod.Vector, first: usize, hi: usize, reducer: obj_mod.Reducer) usize {
    var win = first;
    for (first + 1..hi) |i| {
        if (nullable and vec.isNull(i)) continue;
        const ord = obj_mod.compareElements(vec, i, vec, win);
        if ((reducer == .min and ord == .lt) or (reducer == .max and ord == .gt)) win = i;
    }
    return win;
}

/// One nest cell: a zero-copy `*Table` slicing each child vector over `[lo, hi)` and carrying
/// the source columns' presentation programs (null for plain). Shared by group and join nests.
fn sliceSubTable(
    allocator: std.mem.Allocator,
    schema: *obj_mod.Schema,
    vecs: []const *obj_mod.Vector,
    programs: []const ?*obj_mod.StringObject,
    lo: u32,
    hi: u32,
) !*obj_mod.Table {
    var cols: [64]*obj_mod.Column = undefined;
    var built: usize = 0;
    errdefer for (cols[0..built]) |col| obj_mod.release(col, allocator);
    for (vecs, 0..) |vec, k| {
        const chunk_slice: []const obj_mod.Chunk = if (hi > lo) &.{.{ .vec = vec, .offset = lo, .len = hi - lo }} else &.{};
        cols[k] = try obj_mod.Column.initWithNullability(allocator, vec.data_type, vec.nullable != 0, chunk_slice);
        built = k + 1;
    }
    const tbl = try obj_mod.Table.build(allocator, schema, hi - lo, cols[0..vecs.len], .{ .programs = programs });
    for (cols[0..vecs.len]) |col| obj_mod.release(col, allocator); // the table now owns them
    return tbl;
}

/// Materializes a group's nest: a .record Vector whose cells are *Table sub-tables, one per
/// group [lo,hi), each slicing the non-key vectors over that row range (sharing their backing).
pub fn nestTables(
    allocator: std.mem.Allocator,
    schema: *obj_mod.Schema,
    starts: *obj_mod.Vector,
    vecs: []const *obj_mod.Vector,
    programs: []const ?*obj_mod.StringObject,
) !*obj_mod.Vector {
    const ng = starts.len;
    const total: u32 = if (vecs.len > 0) vecs[0].len else 0;
    const out = try obj_mod.Vector.initFlat(allocator, .record, ng);
    errdefer obj_mod.release(out, allocator);
    const cells = out.dataPtr(*obj_mod.Table);
    const sacc = obj_mod.VectorAccessor(i64){ .vector = starts };
    var g: usize = 0;
    while (g < ng) : (g += 1) {
        const lo: u32 = @intCast(sacc.get(g));
        const hi: u32 = if (g + 1 < ng) @intCast(sacc.get(g + 1)) else total;
        cells[g] = try sliceSubTable(allocator, schema, vecs, programs, lo, hi);
    }
    return out;
}

/// The equi-join nest: a .record Vector with one *Table cell per probe row; the child rows
/// whose key-tuple equals it, found as the equal run [lo,hi) in the (ascending, lexicographically
/// sorted) sorted_keys by binary search, then sliced zero-copy. A probe miss is an empty run -> an
/// empty sub-table (the left join). Co-keyed probe rows share one backing range.
pub fn nestJoin(
    allocator: std.mem.Allocator,
    schema: *obj_mod.Schema,
    sorted_keys: []const *obj_mod.Vector,
    probe_keys: []const *obj_mod.Vector,
    vecs: []const *obj_mod.Vector,
    programs: []const ?*obj_mod.StringObject,
) !*obj_mod.Vector {
    const n = probe_keys[0].len;
    const m = sorted_keys[0].len;
    const out = try obj_mod.Vector.initFlat(allocator, .record, n);
    errdefer obj_mod.release(out, allocator);
    const cells = out.dataPtr(*obj_mod.Table);
    var r: usize = 0;
    while (r < n) : (r += 1) {
        var lo: usize = 0;
        var hi: usize = m;
        while (lo < hi) { // lower bound: first sorted key-tuple not less than probe row r
            const mid = lo + (hi - lo) / 2;
            if (compareKeyTuple(sorted_keys, mid, probe_keys, r) == .lt) lo = mid + 1 else hi = mid;
        }
        var end = lo;
        while (end < m and compareKeyTuple(sorted_keys, end, probe_keys, r) == .eq) end += 1;
        cells[r] = try sliceSubTable(allocator, schema, vecs, programs, @intCast(lo), @intCast(end));
    }
    return out;
}

/// The lookup probe: an int Vector with, per probe row, the index of the first sorted row whose
/// key-tuple equals it (the lower bound, so the earliest of t2's rows in sort order), or -1 when
/// none does. `takeVector` gathers t2's columns through it.
pub fn matchFirst(
    allocator: std.mem.Allocator,
    sorted_keys: []const *obj_mod.Vector,
    probe_keys: []const *obj_mod.Vector,
) !*obj_mod.Vector {
    const n = probe_keys[0].len;
    const m = sorted_keys[0].len;
    const out = try obj_mod.Vector.initFlat(allocator, .int64, n);
    const cells = out.dataPtr(i64);
    var r: usize = 0;
    while (r < n) : (r += 1) {
        var lo: usize = 0;
        var hi: usize = m;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (compareKeyTuple(sorted_keys, mid, probe_keys, r) == .lt) lo = mid + 1 else hi = mid;
        }
        cells[r] = if (lo < m and compareKeyTuple(sorted_keys, lo, probe_keys, r) == .eq) @intCast(lo) else -1;
    }
    return out;
}

/// Lexicographic compare of the sorted key-tuple at si against the probe key-tuple at pi,
/// column by column (paired by position; both sides share each key's data_type).
fn compareKeyTuple(sorted: []const *obj_mod.Vector, si: usize, probe: []const *obj_mod.Vector, pi: usize) std.math.Order {
    for (sorted, probe) |s, p| {
        const ord = obj_mod.compareElements(s, si, p, pi);
        if (ord != .eq) return ord;
    }
    return .eq;
}

fn schemaFieldIndex(schema: *obj_mod.Schema, name: []const u8, skip: usize) ?usize {
    var i: usize = 0;
    while (i < schema.fields_len) : (i += 1) {
        if (i != skip and std.mem.eql(u8, schema.fieldName(i), name)) return i;
    }
    return null;
}

/// Un-nests one level: each output field is either an outer column (every value repeated by its
/// row's nested sub-table length) or an inner column (the sub-tables' columns concatenated). The
/// nested cells are *Tables; outputs are fresh columns, so the result owns no slices of the input.
pub fn flattenTable(
    allocator: std.mem.Allocator,
    result_schema: *obj_mod.Schema,
    input: *obj_mod.Table,
    nested_index: usize,
) !*obj_mod.Table {
    const in_cols = input.cols();
    const nested_col = in_cols[nested_index].data;
    const n_rows = input.row_count;

    const counts = try allocator.alloc(u32, n_rows);
    defer allocator.free(counts);
    var total: u32 = 0;
    var sub_schema: ?*obj_mod.Schema = null;
    // All sub-tables in a nested column share the same programs, so inspect the first.
    var sub_programs: ?*obj_mod.Table = null;
    defer if (sub_programs) |sub| obj_mod.release(sub, allocator);
    for (0..n_rows) |r| {
        const cell = try value_mod.readColumnValue(allocator, nested_col, r);
        const sub: *obj_mod.Table = @ptrCast(@alignCast(cell.asObject()));
        counts[r] = @intCast(sub.row_count);
        total += counts[r];
        sub_schema = sub.schema;
        if (sub_programs == null) sub_programs = sub else obj_mod.release(sub, allocator);
    }

    const n_out = result_schema.fields_len;
    const out_cols = try allocator.alloc(*obj_mod.Column, n_out);
    defer allocator.free(out_cols);
    var built: usize = 0;
    errdefer for (out_cols[0..built]) |col| obj_mod.release(col, allocator);
    // An outer column keeps its program and an inner one its sub-tables'.
    const out_programs = try allocator.alloc(?*obj_mod.StringObject, n_out);
    defer allocator.free(out_programs);
    for (0..n_out) |s| {
        const name = result_schema.fieldName(s);
        const dt = result_schema.fieldType(s);
        if (schemaFieldIndex(input.schema, name, nested_index)) |in_j| {
            out_cols[s] = try flatColumn(allocator, dt, result_schema.fieldNullable(s), total, .{ .repeat = .{ .col = in_cols[in_j].data, .counts = counts } });
            out_programs[s] = in_cols[in_j].program;
        } else {
            const sub_m = if (sub_schema) |ss| (schemaFieldIndex(ss, name, std.math.maxInt(usize)) orelse return error.IndexOutOfBounds) else 0;
            out_cols[s] = try flatColumn(allocator, dt, result_schema.fieldNullable(s), total, .{ .concat = .{ .nested = nested_col, .n_rows = n_rows, .sub_m = sub_m } });
            out_programs[s] = if (sub_programs) |sub| sub.col(sub_m).program else null;
        }
        built = s + 1;
    }

    const out = try obj_mod.Table.build(allocator, result_schema, total, out_cols, .{ .programs = out_programs });
    for (out_cols) |col| obj_mod.release(col, allocator);
    return out;
}

pub fn unpivotTable(
    allocator: std.mem.Allocator,
    result_schema: *obj_mod.Schema,
    input: *obj_mod.Table,
    key_indexes: []const u32,
    source_indexes: []const u32,
) !*obj_mod.Table {
    const source_count = source_indexes.len;
    const out_rows: u32 = @intCast(input.row_count * source_count);
    const out_ncols = result_schema.fields_len;
    const out_cols = try allocator.alloc(*obj_mod.Column, out_ncols);
    defer allocator.free(out_cols);
    var built: [obj_mod.max_table_columns]bool = @splat(false);
    errdefer for (out_cols, 0..) |col, slot| {
        if (built[slot]) obj_mod.release(col, allocator);
    };

    const in_cols = input.cols();
    const counts = try allocator.alloc(u32, input.row_count);
    defer allocator.free(counts);
    @memset(counts, @as(u32, @intCast(source_count)));

    for (key_indexes, 0..) |key, i| {
        const slot = result_schema.displaySlot(i);
        out_cols[slot] = try flatColumn(allocator, result_schema.fieldType(slot), result_schema.fieldNullable(slot), out_rows, .{ .repeat = .{ .col = in_cols[key].data, .counts = counts } });
        built[slot] = true;
    }

    var axis_vec = try obj_mod.Vector.initFlat(allocator, .string, out_rows);
    var axis_vec_owned = true;
    errdefer if (axis_vec_owned) obj_mod.release(axis_vec, allocator);
    var axis_pos: usize = 0;
    for (0..input.row_count) |_| {
        for (source_indexes) |source| {
            try value_mod.writeVectorString(allocator, &axis_vec, axis_pos, input.schema.fieldName(source));
            axis_pos += 1;
        }
    }
    axis_vec_owned = false;
    const axis_slot = result_schema.displaySlot(key_indexes.len);
    out_cols[axis_slot] = try obj_mod.Column.fromVector(allocator, axis_vec);
    built[axis_slot] = true;

    const value_slot = result_schema.displaySlot(key_indexes.len + 1);
    const value_dt = result_schema.fieldType(value_slot);
    var value_vec = if (result_schema.fieldNullable(value_slot))
        try obj_mod.Vector.initFlatNullable(allocator, value_dt, out_rows)
    else
        try obj_mod.Vector.initFlat(allocator, value_dt, out_rows);
    var value_vec_owned = true;
    errdefer if (value_vec_owned) obj_mod.release(value_vec, allocator);
    var w: usize = 0;
    for (0..input.row_count) |row| {
        for (source_indexes) |source| {
            try copyCell(allocator, &value_vec, w, in_cols[source].data, row);
            w += 1;
        }
    }
    value_vec_owned = false;
    out_cols[value_slot] = try obj_mod.Column.fromVector(allocator, value_vec);
    built[value_slot] = true;

    const out = try obj_mod.Table.init(allocator, result_schema, out_rows, out_cols);
    for (out_cols) |col| obj_mod.release(col, allocator);
    return out;
}

pub fn pivotTable(
    allocator: std.mem.Allocator,
    input: *obj_mod.Table,
    key_indexes: []const u32,
    axis_index: u32,
    value_index: u32,
    reducer: obj_mod.Reducer,
    value_dt: obj_mod.DataType,
) !*obj_mod.Table {
    const in_cols = input.cols();
    const result_dt = reduceResultType(reducer, value_dt);

    const key_mats = try allocator.alloc(Materialized, key_indexes.len);
    defer allocator.free(key_mats);
    const key_vecs = try allocator.alloc(*obj_mod.Vector, key_indexes.len);
    defer allocator.free(key_vecs);
    var built_keys: usize = 0;
    defer for (key_mats[0..built_keys]) |m| m.deinit(allocator);
    for (key_indexes, 0..) |key, i| {
        key_mats[i] = try materializeOwned(allocator, in_cols[key].data);
        key_vecs[i] = key_mats[i].vec;
        built_keys = i + 1;
    }
    const axis_mat = try materializeOwned(allocator, in_cols[axis_index].data);
    defer axis_mat.deinit(allocator);
    const axis_vec = axis_mat.vec;
    if (axis_vec.data_type == .record or axis_vec.data_type == .variant) return error.UnsupportedTypeForOperation;
    const value_mat = try materializeOwned(allocator, in_cols[value_index].data);
    defer value_mat.deinit(allocator);
    const value_vec = value_mat.vec;

    var group_rows: std.ArrayList(u32) = .empty;
    defer group_rows.deinit(allocator);
    var header_rows: std.ArrayList(u32) = .empty;
    defer header_rows.deinit(allocator);

    const GroupCtx = struct {
        keys: []const *obj_mod.Vector,
        pub fn hash(ctx: @This(), row: u32) u64 {
            var hasher = std.hash.Wyhash.init(0);
            for (ctx.keys) |key| obj_mod.hashElement(&hasher, key, row);
            return hasher.final();
        }
        pub fn eql(ctx: @This(), a: u32, b: u32) bool {
            for (ctx.keys) |key| {
                if (obj_mod.compareElements(key, a, key, b) != .eq) return false;
            }
            return true;
        }
    };
    const AxisCtx = struct {
        axis: *obj_mod.Vector,
        pub fn hash(ctx: @This(), row: u32) u64 {
            var hasher = std.hash.Wyhash.init(0);
            obj_mod.hashElement(&hasher, ctx.axis, row);
            return hasher.final();
        }
        pub fn eql(ctx: @This(), a: u32, b: u32) bool {
            return obj_mod.compareElements(ctx.axis, a, ctx.axis, b) == .eq;
        }
    };

    var group_map: std.HashMapUnmanaged(u32, u32, GroupCtx, 80) = .empty;
    defer group_map.deinit(allocator);
    var header_map: std.HashMapUnmanaged(u32, u32, AxisCtx, 80) = .empty;
    defer header_map.deinit(allocator);

    const row_group = try allocator.alloc(u32, input.row_count);
    defer allocator.free(row_group);
    const row_header = try allocator.alloc(u32, input.row_count);
    defer allocator.free(row_header);

    const group_ctx: GroupCtx = .{ .keys = key_vecs };
    const axis_ctx: AxisCtx = .{ .axis = axis_vec };
    for (0..input.row_count) |row_usize| {
        const row: u32 = @intCast(row_usize);
        const g_gop = try group_map.getOrPutContext(allocator, row, group_ctx);
        if (!g_gop.found_existing) {
            const gid: u32 = @intCast(group_rows.items.len);
            g_gop.value_ptr.* = gid;
            try group_rows.append(allocator, row);
        }
        row_group[row_usize] = g_gop.value_ptr.*;

        const h_gop = try header_map.getOrPutContext(allocator, row, axis_ctx);
        if (!h_gop.found_existing) {
            const hid: u32 = @intCast(header_rows.items.len);
            h_gop.value_ptr.* = hid;
            try header_rows.append(allocator, row);
        }
        row_header[row_usize] = h_gop.value_ptr.*;
    }

    const out_ncols = key_indexes.len + header_rows.items.len;
    if (out_ncols > obj_mod.max_table_columns) return error.UnsupportedTypeForOperation;
    var field_specs: [obj_mod.max_table_columns]obj_mod.Schema.FieldSpec = undefined;
    var built_names: usize = 0;
    defer for (0..built_names) |h| allocator.free(field_specs[key_indexes.len + h].name);
    for (key_indexes, 0..) |key, i| {
        field_specs[i] = .{
            .name = input.schema.fieldName(key),
            .data_type = input.schema.fieldType(key),
            .nullable = input.schema.fieldNullable(key),
        };
    }
    for (header_rows.items, 0..) |row, h| {
        field_specs[key_indexes.len + h] = .{
            .name = try axisValueName(allocator, axis_vec, row),
            .data_type = result_dt,
            .nullable = true,
        };
        built_names = h + 1;
    }

    const schema = try obj_mod.Schema.initCanonical(allocator, field_specs[0..out_ncols]);
    errdefer obj_mod.release(schema, allocator);
    const display = schema.displayPtr()[0..out_ncols];

    const out_cols = try allocator.alloc(*obj_mod.Column, out_ncols);
    defer allocator.free(out_cols);
    var built: [obj_mod.max_table_columns]bool = @splat(false);
    errdefer for (out_cols, 0..) |col, slot| {
        if (built[slot]) obj_mod.release(col, allocator);
    };

    const perm = try obj_mod.Vector.initFlat(allocator, .int64, @intCast(group_rows.items.len));
    var perm_owned = true;
    errdefer if (perm_owned) obj_mod.release(perm, allocator);
    for (group_rows.items, 0..) |row, i| perm.dataPtr(i64)[i] = row;
    for (key_indexes, 0..) |_, i| {
        const gathered = try gatherVector(allocator, key_vecs[i], perm);
        const slot = display[i];
        out_cols[slot] = try obj_mod.Column.fromVector(allocator, gathered);
        built[slot] = true;
    }
    perm_owned = false;
    obj_mod.release(perm, allocator);

    // Bucket input rows into flat (header * group_count + group) slices in O(N + G*H).
    const g_count = group_rows.items.len;
    const h_count = header_rows.items.len;
    const bucket_count = g_count * h_count;
    const cell_offsets = try allocator.alloc(u32, bucket_count + 1);
    defer allocator.free(cell_offsets);
    @memset(cell_offsets, 0);
    for (0..input.row_count) |row_usize| {
        const bucket = @as(usize, row_header[row_usize]) * g_count + @as(usize, row_group[row_usize]);
        cell_offsets[bucket + 1] += 1;
    }
    var running_offset: u32 = 0;
    for (0..bucket_count) |b| {
        const count = cell_offsets[b + 1];
        cell_offsets[b] = running_offset;
        running_offset += count;
    }
    cell_offsets[bucket_count] = running_offset;

    const bucket_cursor = try allocator.dupe(u32, cell_offsets[0..bucket_count]);
    defer allocator.free(bucket_cursor);
    const cell_rows = try allocator.alloc(u32, input.row_count);
    defer allocator.free(cell_rows);
    for (0..input.row_count) |row_usize| {
        const bucket = @as(usize, row_header[row_usize]) * g_count + @as(usize, row_group[row_usize]);
        cell_rows[bucket_cursor[bucket]] = @intCast(row_usize);
        bucket_cursor[bucket] += 1;
    }

    for (0..h_count) |h| {
        var out_vec = try obj_mod.Vector.initFlatNullable(allocator, result_dt, @intCast(g_count));
        var out_vec_owned = true;
        errdefer if (out_vec_owned) obj_mod.release(out_vec, allocator);
        for (0..g_count) |i| out_vec.setNull(i);
        for (0..g_count) |g| {
            const bucket = h * g_count + g;
            const rows = cell_rows[cell_offsets[bucket]..cell_offsets[bucket + 1]];
            if (rows.len == 0) continue;
            const selected = try gatherRowsVector(allocator, value_vec, rows, value_dt);
            defer obj_mod.release(selected, allocator);
            const bits = try reduceVector(allocator, selected, reducer, value_dt, obj_mod.CountMode.forOperand(reducer, true, value_dt));
            if (selected.nullable != 0 and reducerYieldsNullable(reducer)) {
                try value_mod.writeVectorRegisterValue(allocator, &out_vec, g, bits, .take);
            } else {
                try value_mod.writeVectorValue(allocator, &out_vec, g, .{ .bits = bits });
            }
        }
        out_vec_owned = false;
        const slot = display[key_indexes.len + h];
        out_cols[slot] = try obj_mod.Column.fromVector(allocator, out_vec);
        built[slot] = true;
    }

    const out = try obj_mod.Table.init(allocator, schema, g_count, out_cols);
    obj_mod.release(schema, allocator);
    for (out_cols) |col| obj_mod.release(col, allocator);
    return out;
}

fn axisValueName(allocator: std.mem.Allocator, axis: *obj_mod.Vector, row: usize) ![]const u8 {
    if (axis.nullable != 0 and axis.isNull(row)) return allocator.dupe(u8, "null");
    if (axis.data_type == .string) return allocator.dupe(u8, obj_mod.vectorStringSlice(axis, row));
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    switch (axis.data_type) {
        .int64 => try out.writer.print("{d}", .{(obj_mod.VectorAccessor(i64){ .vector = axis }).get(row)}),
        .float64 => try out.writer.print("{d}", .{(obj_mod.VectorAccessor(f64){ .vector = axis }).get(row)}),
        .boolean => try out.writer.writeAll(if ((obj_mod.VectorAccessor(bool){ .vector = axis }).get(row)) "true" else "false"),
        .decimal => try decimal_mod.format(@bitCast((obj_mod.VectorAccessor(i64){ .vector = axis }).get(row)), &out.writer),
        .string, .record, .variant => unreachable,
    }
    return allocator.dupe(u8, out.written());
}

fn gatherRowsVector(
    allocator: std.mem.Allocator,
    value_vec: *obj_mod.Vector,
    rows: []const u32,
    value_dt: obj_mod.DataType,
) !*obj_mod.Vector {
    var out = if (value_vec.nullable != 0)
        try obj_mod.Vector.initFlatNullable(allocator, value_dt, @intCast(rows.len))
    else
        try obj_mod.Vector.initFlat(allocator, value_dt, @intCast(rows.len));
    errdefer obj_mod.release(out, allocator);
    for (rows, 0..) |row, i| {
        if (value_vec.isNull(row)) {
            out.setNull(i);
            continue;
        }
        const val = try value_mod.readVectorValue(allocator, value_vec, row);
        value_mod.writeVectorValue(allocator, &out, i, val) catch |err| {
            value_mod.releaseValue(allocator, value_dt, val);
            return err;
        };
    }
    return out;
}

const FlatSource = union(enum) {
    repeat: struct { col: *obj_mod.Column, counts: []const u32 },
    concat: struct { nested: *obj_mod.Column, n_rows: usize, sub_m: usize },
};

/// Builds one flattened output column (length total) from a repeat-outer or concat-inner source.
/// An empty cell stays empty: the output is nullable when its schema field is.
fn flatColumn(allocator: std.mem.Allocator, dt: obj_mod.DataType, nullable: bool, total: u32, src: FlatSource) !*obj_mod.Column {
    var vec = if (nullable)
        try obj_mod.Vector.initFlatNullable(allocator, dt, total)
    else
        try obj_mod.Vector.initFlat(allocator, dt, total);
    errdefer obj_mod.release(vec, allocator);
    var w: usize = 0;
    switch (src) {
        .repeat => |rep| for (rep.counts, 0..) |count, r| {
            for (0..count) |_| {
                try copyCell(allocator, &vec, w, rep.col, r);
                w += 1;
            }
        },
        .concat => |con| for (0..con.n_rows) |r| {
            const cell = try value_mod.readColumnValue(allocator, con.nested, r);
            const sub: *obj_mod.Table = @ptrCast(@alignCast(cell.asObject()));
            defer obj_mod.release(sub, allocator);
            const sub_col = sub.col(con.sub_m).data;
            for (0..sub.row_count) |i| {
                try copyCell(allocator, &vec, w, sub_col, i);
                w += 1;
            }
        },
    }
    return obj_mod.Column.fromVector(allocator, vec);
}

/// Copies one cell into a fresh flat vector being filled in order. `vec` may relocate when a
/// long string grows its buffer.
fn copyCell(allocator: std.mem.Allocator, vec: **obj_mod.Vector, index: usize, col: *obj_mod.Column, row: usize) !void {
    if (value_mod.columnIsNull(col, row)) {
        if (vec.*.nullable == 0) return error.NullPointerDereference;
        vec.*.setNull(index);
        return;
    }
    const value = try value_mod.readColumnValue(allocator, col, row);
    value_mod.writeVectorValue(allocator, vec, index, value) catch |err| {
        value_mod.releaseValue(allocator, vec.*.data_type, value);
        return err;
    };
}

/// Compacts a chunked column against a chunked boolean mask without eagerly densifying either
/// input column first.
pub fn compactColumn(allocator: std.mem.Allocator, col: *obj_mod.Column, mask: *obj_mod.Column) !*obj_mod.Vector {
    const col_chunks = col.chunks();
    const mask_chunks = mask.chunks();
    if (col_chunks.len == 1 and mask_chunks.len == 1) {
        const cc = col_chunks[0];
        const mc = mask_chunks[0];
        if (cc.offset == 0 and cc.len == cc.vec.len and mc.offset == 0 and mc.len == mc.vec.len) {
            return compactVector(allocator, cc.vec, mc.vec);
        }
    }
    var n: u32 = 0;
    for (mask_chunks) |mc| {
        n += @intCast(countRange(mc.vec, mc.offset, @as(usize, mc.offset) + mc.len, .true_only));
    }
    if (col_chunks.len == 1 and col_chunks[0].vec.encoding == .constant) {
        return obj_mod.Vector.initConstant(allocator, col.data_type, n, col_chunks[0].vec.extra.constant);
    }
    var out = if (col.isNullable())
        try obj_mod.Vector.initFlatNullable(allocator, col.data_type, n)
    else
        try obj_mod.Vector.initFlat(allocator, col.data_type, n);
    errdefer obj_mod.release(out, allocator);
    var col_cur = obj_mod.SeqCursor.init(col);
    var mask_cur = obj_mod.SeqCursor.init(mask);
    var w: usize = 0;
    while (col_cur.next()) |cref| {
        const mref = mask_cur.next() orelse break;
        if (mref.vec.nullable != 0 and mref.isNull()) continue;
        if (!mref.get(bool)) continue;
        try value_mod.copyVectorElement(allocator, &out, w, cref.vec, cref.idx);
        w += 1;
    }
    return out;
}

pub fn compactVector(allocator: std.mem.Allocator, vec: *obj_mod.Vector, mask: *obj_mod.Vector) !*obj_mod.Vector {
    const mask_acc = obj_mod.VectorAccessor(bool){ .vector = mask };
    var n: u32 = 0;
    for (0..vec.len) |i| {
        if (mask_acc.get(i)) n += 1;
    }
    // Row selection cannot change a constant value. Preserve its physical encoding so every
    // constant column (presentation metadata included) remains cheap and identifiable after a
    // filter rather than expanding into a flat vector.
    if (vec.encoding == .constant) {
        return obj_mod.Vector.initConstant(allocator, vec.data_type, n, vec.extra.constant);
    }
    var out = if (vec.nullable != 0)
        try obj_mod.Vector.initFlatNullable(allocator, vec.data_type, n)
    else
        try obj_mod.Vector.initFlat(allocator, vec.data_type, n);
    errdefer obj_mod.release(out, allocator);
    var w: usize = 0;
    for (0..vec.len) |i| {
        if (!mask_acc.get(i)) continue;
        try value_mod.copyVectorElement(allocator, &out, w, vec, i);
        w += 1;
    }
    return out;
}

/// Gathers like `gatherVector`, except that an index of -1 gathers null, so the result is always
/// nullable: a looked-up column whose row had no match.
pub fn takeVector(allocator: std.mem.Allocator, vec: *obj_mod.Vector, indexes: *obj_mod.Vector) !*obj_mod.Vector {
    const idx_acc = obj_mod.VectorAccessor(i64){ .vector = indexes };
    const n = indexes.len;
    var out = try obj_mod.Vector.initFlatNullable(allocator, vec.data_type, n);
    errdefer obj_mod.release(out, allocator);
    for (0..n) |i| {
        const src = idx_acc.get(i);
        if (src < 0) {
            out.setNull(i);
            continue;
        }
        try value_mod.copyVectorElement(allocator, &out, i, vec, @intCast(src));
    }
    return out;
}

pub fn gatherVector(allocator: std.mem.Allocator, vec: *obj_mod.Vector, perm: *obj_mod.Vector) !*obj_mod.Vector {
    const idx_acc = obj_mod.VectorAccessor(i64){ .vector = perm };
    const n = perm.len;
    // Reordering a constant column only changes its length. Retain constant encoding instead of
    // allocating one value per output row.
    if (vec.encoding == .constant) {
        return obj_mod.Vector.initConstant(allocator, vec.data_type, n, vec.extra.constant);
    }
    var out = if (vec.nullable != 0)
        try obj_mod.Vector.initFlatNullable(allocator, vec.data_type, n)
    else
        try obj_mod.Vector.initFlat(allocator, vec.data_type, n);
    errdefer obj_mod.release(out, allocator);
    for (0..n) |i| {
        const src: usize = @intCast(idx_acc.get(i));
        try value_mod.copyVectorElement(allocator, &out, i, vec, src);
    }
    return out;
}

fn countMaskTrue(mask: *obj_mod.Vector) usize {
    const acc = obj_mod.VectorAccessor(bool){ .vector = mask };
    var n: usize = 0;
    for (0..mask.len) |i| {
        if (acc.get(i)) n += 1;
    }
    return n;
}

const CompactRows = struct {
    mask: *obj_mod.Vector,
    pub fn column(rows: @This(), a: std.mem.Allocator, col: *obj_mod.Column) !*obj_mod.Column {
        return obj_mod.Column.fromVector(a, try compactVector(a, try materialize(a, col), rows.mask));
    }
};

const GatherRows = struct {
    perm: *obj_mod.Vector,
    pub fn column(rows: @This(), a: std.mem.Allocator, col: *obj_mod.Column) !*obj_mod.Column {
        return obj_mod.Column.fromVector(a, try gatherVector(a, try materialize(a, col), rows.perm));
    }
};

pub fn compactTable(allocator: std.mem.Allocator, tbl: *obj_mod.Table, mask_col: *obj_mod.Column) !*obj_mod.Table {
    const mask = try materialize(allocator, mask_col);
    return tbl.withRows(allocator, countMaskTrue(mask), CompactRows{ .mask = mask });
}

fn gatherTableVector(allocator: std.mem.Allocator, tbl: *obj_mod.Table, perm: *obj_mod.Vector) !*obj_mod.Table {
    return tbl.withRows(allocator, perm.len, GatherRows{ .perm = perm });
}

pub fn gatherTable(allocator: std.mem.Allocator, tbl: *obj_mod.Table, perm_col: *obj_mod.Column) !*obj_mod.Table {
    return gatherTableVector(allocator, tbl, try materialize(allocator, perm_col));
}

pub fn distinctTable(allocator: std.mem.Allocator, tbl: *obj_mod.Table) !*obj_mod.Table {
    const ncols = tbl.schema.fields_len;
    if (ncols == 0) {
        const row_count: usize = if (tbl.row_count == 0) 0 else 1;
        if (row_count == 0) return obj_mod.Table.init(allocator, tbl.schema, 0, &.{});
        const winner = try obj_mod.Vector.initFlat(allocator, .int64, 1);
        winner.dataPtr(i64)[0] = 0;
        defer obj_mod.release(winner, allocator);
        return gatherTableVector(allocator, tbl, winner);
    }

    const key_mats = try allocator.alloc(Materialized, ncols);
    defer allocator.free(key_mats);
    const keys = try allocator.alloc(*obj_mod.Vector, ncols);
    defer allocator.free(keys);
    var built_keys: usize = 0;
    defer for (key_mats[0..built_keys]) |m| m.deinit(allocator);
    for (0..ncols) |i| {
        key_mats[i] = try materializeOwned(allocator, tbl.col(i).data);
        keys[i] = key_mats[i].vec;
        built_keys = i + 1;
        if (keys[i].data_type == .record) return error.UnsupportedTypeForOperation;
    }

    const order = try orderVectors(allocator, keys, 0);
    defer obj_mod.release(order, allocator);
    const sorted = try allocator.alloc(*obj_mod.Vector, ncols);
    defer allocator.free(sorted);
    var built_sorted: usize = 0;
    defer for (sorted[0..built_sorted]) |v| obj_mod.release(v, allocator);
    for (0..ncols) |i| {
        sorted[i] = try gatherVector(allocator, keys[i], order);
        built_sorted = i + 1;
    }
    const starts = try segmentStarts(allocator, sorted);
    defer obj_mod.release(starts, allocator);
    // order[start] is each run's first appearance (orderVectors tie-breaks on row index);
    // re-sorting the winners keeps the output in first-appearance order.
    const winners = try obj_mod.Vector.initFlat(allocator, .int64, starts.len);
    defer obj_mod.release(winners, allocator);
    const winners_data = winners.dataPtr(i64);
    const order_data = order.dataPtr(i64);
    const starts_data = starts.dataPtr(i64);
    for (0..starts.len) |i| winners_data[i] = order_data[@intCast(starts_data[i])];
    std.mem.sort(i64, winners_data[0..starts.len], {}, std.sort.asc(i64));
    return gatherTableVector(allocator, tbl, winners);
}
pub fn reverseSequence(allocator: std.mem.Allocator, header: *obj_mod.ObjectHeader) !*obj_mod.Column {
    const info = obj_mod.seqInfo(header);
    const n = info.len;
    const nullable = sequenceIsNullable(header);
    var out = if (nullable)
        try obj_mod.Vector.initFlatNullable(allocator, info.data_type, @intCast(n))
    else
        try obj_mod.Vector.initFlat(allocator, info.data_type, @intCast(n));
    {
        errdefer obj_mod.release(out, allocator);
        var dst: usize = 0;
        switch (header.type_tag) {
            .vector => {
                const vec: *obj_mod.Vector = @ptrCast(@alignCast(header));
                var src: usize = vec.len;
                while (src > 0) : (dst += 1) {
                    src -= 1;
                    try value_mod.copyVectorElement(allocator, &out, dst, vec, src);
                }
            },
            .column => {
                const col: *obj_mod.Column = @ptrCast(@alignCast(header));
                const col_chunks = col.chunks();
                var s_idx: usize = col_chunks.len;
                while (s_idx > 0) {
                    s_idx -= 1;
                    const chunk = col_chunks[s_idx];
                    var src: usize = chunk.len;
                    while (src > 0) : (dst += 1) {
                        src -= 1;
                        try value_mod.copyVectorElement(allocator, &out, dst, chunk.vec, chunk.offset + src);
                    }
                }
            },
            else => return error.UnsupportedTypeForOperation,
        }
    }
    return obj_mod.Column.fromVector(allocator, out); // consumes out's ref
}

/// A table with its rows in reverse order: every column reversed, the schema reused.
pub fn reverseTable(allocator: std.mem.Allocator, tbl: *obj_mod.Table) !*obj_mod.Table {
    const Rows = struct {
        pub fn column(_: @This(), a: std.mem.Allocator, col: *obj_mod.Column) !*obj_mod.Column {
            return reverseSequence(a, &col.header);
        }
    };
    return tbl.withRows(allocator, tbl.row_count, Rows{});
}

const SeqOrderCtx = struct {
    header: *obj_mod.ObjectHeader,
    fn less(ctx: SeqOrderCtx, a: usize, b: usize) bool {
        const ra = obj_mod.seqResolve(ctx.header, a);
        const rb = obj_mod.seqResolve(ctx.header, b);
        return obj_mod.compareElements(ra.vec, ra.idx, rb.vec, rb.idx) == .lt;
    }
};

/// A list value's distinct elements in first-appearance order, as a fresh Column: sort row
/// indices (stably, so each equal run starts at its first appearance), keep the first of each
/// run, then restore input order. Requires an orderable element type (the lowering rejects
/// non-orderable lists, matching the table-distinct order kernel).
pub fn distinctSequence(allocator: std.mem.Allocator, header: *obj_mod.ObjectHeader) !*obj_mod.Column {
    const info = obj_mod.seqInfo(header);
    const n = info.len;
    const order = try allocator.alloc(usize, n);
    defer allocator.free(order);
    for (0..n) |i| order[i] = i;
    std.sort.block(usize, order, SeqOrderCtx{ .header = header }, SeqOrderCtx.less);

    var kept: std.ArrayList(usize) = .empty;
    defer kept.deinit(allocator);
    for (order, 0..) |idx, k| {
        if (k > 0) {
            const pa = obj_mod.seqResolve(header, order[k - 1]);
            const pb = obj_mod.seqResolve(header, idx);
            if (obj_mod.compareElements(pa.vec, pa.idx, pb.vec, pb.idx) == .eq) continue;
        }
        try kept.append(allocator, idx);
    }
    std.mem.sort(usize, kept.items, {}, std.sort.asc(usize));

    const nullable = sequenceIsNullable(header);
    var out = if (nullable)
        try obj_mod.Vector.initFlatNullable(allocator, info.data_type, @intCast(kept.items.len))
    else
        try obj_mod.Vector.initFlat(allocator, info.data_type, @intCast(kept.items.len));
    {
        errdefer obj_mod.release(out, allocator);
        for (kept.items, 0..) |src, dst| {
            const ref = obj_mod.seqResolve(header, src);
            try value_mod.copyVectorElement(allocator, &out, dst, ref.vec, ref.idx);
        }
    }
    return obj_mod.Column.fromVector(allocator, out); // consumes out's ref
}

test "distinctSequence preserves nulls in nullable Columns" {
    const allocator = std.testing.allocator;
    const vec = try obj_mod.Vector.initFlatNullable(allocator, .int64, 4);
    vec.dataPtr(i64)[0] = 10;
    vec.setNull(1);
    vec.dataPtr(i64)[2] = 10;
    vec.setNull(3);
    const col = try obj_mod.Column.fromVector(allocator, vec);
    defer obj_mod.release(col, allocator);

    const out = try distinctSequence(allocator, &col.header);
    defer obj_mod.release(out, allocator);
    try std.testing.expectEqual(@as(u32, 2), out.len);
    const ref0 = obj_mod.seqResolve(out, 0);
    const ref1 = obj_mod.seqResolve(out, 1);
    try std.testing.expect(!ref0.vec.isNull(ref0.idx));
    try std.testing.expectEqual(@as(i64, 10), obj_mod.seqElement(i64, ref0));
    try std.testing.expect(ref1.vec.isNull(ref1.idx));
}

test "pivotTable unboxes nullable reducer outputs without corruption" {
    const allocator = std.testing.allocator;
    const schema = try obj_mod.Schema.initFromFields(allocator, &.{
        .{ .name = "axis", .data_type = .string },
        .{ .name = "k", .data_type = .string },
        .{ .name = "v", .data_type = .int64, .nullable = true },
    }, null);
    defer obj_mod.release(schema, allocator);

    const axis_col = try obj_mod.Column.fromVector(allocator, try obj_mod.Vector.initFlatString(allocator, &.{ "x", "x", "y" }));
    defer obj_mod.release(axis_col, allocator);
    const k_col = try obj_mod.Column.fromVector(allocator, try obj_mod.Vector.initFlatString(allocator, &.{ "a", "a", "a" }));
    defer obj_mod.release(k_col, allocator);
    const v_vec = try obj_mod.Vector.initFlatNullable(allocator, .int64, 3);
    v_vec.dataPtr(i64)[0] = 42;
    v_vec.setNull(1);
    v_vec.setNull(2);
    const v_col = try obj_mod.Column.fromVector(allocator, v_vec);
    defer obj_mod.release(v_col, allocator);

    const input = try obj_mod.Table.init(allocator, schema, 3, &.{ axis_col, k_col, v_col });
    defer obj_mod.release(input, allocator);

    const pivoted = try pivotTable(allocator, input, &.{1}, 0, 2, .min, .int64);
    defer obj_mod.release(pivoted, allocator);
    try std.testing.expectEqual(@as(usize, 1), pivoted.row_count);
    // Canonical order: "k", "x", "y"
    const x_ref = obj_mod.seqResolve(pivoted.col(1).data, 0);
    const y_ref = obj_mod.seqResolve(pivoted.col(2).data, 0);
    try std.testing.expect(!x_ref.vec.isNull(x_ref.idx));
    try std.testing.expectEqual(@as(i64, 42), obj_mod.seqElement(i64, x_ref));
    try std.testing.expect(y_ref.vec.isNull(y_ref.idx));
}

test "avgRange avoids i64 summation overflow" {
    const allocator = std.testing.allocator;
    const vec = try obj_mod.Vector.initFlat(allocator, .int64, 3);
    defer obj_mod.release(vec, allocator);
    vec.dataPtr(i64)[0] = std.math.maxInt(i64);
    vec.dataPtr(i64)[1] = 3;
    vec.dataPtr(i64)[2] = -std.math.maxInt(i64);

    const bits = try reduceVector(allocator, vec, .avg, .int64, .non_null);
    try std.testing.expectEqual(std.math.Order.eq, decimal_mod.compare(bits, decimal_mod.fromInt(1).?));
}
