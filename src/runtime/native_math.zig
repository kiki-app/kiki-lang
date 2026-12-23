//! Scalar math, temporal helper wrappers, and random natives (`std/math.*`, `std/date.*`, `std/time.*`, `std/random.*`).

const std = @import("std");
const obj = @import("object.zig");
const decimal = @import("decimal.zig");
const temporal = @import("temporal.zig");
const sym = @import("../base/symbol.zig");
const native_ctx = @import("native_ctx.zig");
const native_parse = @import("native_parse.zig");

const AllocError = std.mem.Allocator.Error;
const NativeError = error{ OutOfMemory, NativeFailed, EffectRaised };

/// Maximum items or bytes one native call may generate from a numeric parameter.
pub const max_generated: i64 = 10_000_000;

fn fail(vm: *native_ctx.NativeContext, comptime fmt: []const u8, args: anytype) error{NativeFailed} {
    vm.fail(fmt, args);
    return error.NativeFailed;
}

pub fn dateOf(vm: *native_ctx.NativeContext, year: i64, month: i64, day: i64) NativeError!i64 {
    return temporal.dateOf(year, month, day) catch native_parse.raiseParse(vm);
}

pub fn addDays(days: i64, n: i64) i64 {
    return temporal.addDays(days, n);
}

pub fn addYears(days: i64, n: i64) i64 {
    return temporal.addMonths(days, n *| 12);
}

// Value conversions are deterministic, so they split instants on UTC rather than the presentation zone.
pub fn timestampDateUtc(ts_us: i64) i64 {
    return temporal.timestampDate(ts_us, .utc);
}

pub fn timestampTimeUtc(ts_us: i64) i64 {
    return temporal.timestampTime(ts_us, .utc);
}

pub fn unspecializedNumeric(vm: *native_ctx.NativeContext) NativeError!i64 {
    return fail(vm, "numeric native was not specialized during lowering", .{});
}

pub fn absInt(x: i64) i64 {
    return if (x < 0) -%x else x;
}

pub fn absFloat(x: f64) f64 {
    return @abs(x);
}

pub fn absDecimal(x: u64) u64 {
    return decimal.abs(x);
}

pub fn signInt(x: i64) i64 {
    return if (x < 0) -1 else if (x > 0) 1 else 0;
}

pub fn signFloat(x: f64) f64 {
    return if (x < 0) -1 else if (x > 0) 1 else 0;
}

pub fn signDecimal(x: u64) u64 {
    const coeff = decimal.unpack(x).coeff;
    return decimal.fromInt(if (coeff < 0) -1 else if (coeff > 0) 1 else 0).?;
}

pub fn minInt(a: i64, b: i64) i64 {
    return if (a < b) a else b;
}

pub fn minFloat(a: f64, b: f64) f64 {
    return if (a < b) a else b;
}

pub fn minDecimal(a: u64, b: u64) u64 {
    return if (decimal.compare(a, b) == .lt) a else b;
}

pub fn maxInt(a: i64, b: i64) i64 {
    return if (a < b) b else a;
}

pub fn maxFloat(a: f64, b: f64) f64 {
    return if (a < b) b else a;
}

pub fn maxDecimal(a: u64, b: u64) u64 {
    return if (decimal.compare(a, b) == .lt) b else a;
}

pub fn sqrtFloat(x: f64) f64 {
    return std.math.sqrt(x);
}

pub fn sqrtDecimal(vm: *native_ctx.NativeContext, x: u64) NativeError!u64 {
    return decimal.fromFloat(std.math.sqrt(decimal.toFloat(x))) orelse
        fail(vm, "sqrt: result is not a finite decimal", .{});
}

pub fn lnFloat(x: f64) f64 {
    return @log(x);
}

pub fn lnDecimal(vm: *native_ctx.NativeContext, x: u64) NativeError!u64 {
    return decimal.fromFloat(@log(decimal.toFloat(x))) orelse
        fail(vm, "ln: result is not a finite decimal", .{});
}

pub fn expFloat(x: f64) f64 {
    return @exp(x);
}

pub fn expDecimal(vm: *native_ctx.NativeContext, x: u64) NativeError!u64 {
    return decimal.fromFloat(@exp(decimal.toFloat(x))) orelse
        fail(vm, "exp: result is not a finite decimal", .{});
}

pub fn log10Float(x: f64) f64 {
    return @log10(x);
}

pub fn log10Decimal(vm: *native_ctx.NativeContext, x: u64) NativeError!u64 {
    return decimal.fromFloat(@log10(decimal.toFloat(x))) orelse
        fail(vm, "log10: result is not a finite decimal", .{});
}

pub fn sin(x: f64) f64 {
    return @sin(x);
}

pub fn cos(x: f64) f64 {
    return @cos(x);
}

pub fn tan(x: f64) f64 {
    return @tan(x);
}

pub fn atan2(y: f64, x: f64) f64 {
    return std.math.atan2(y, x);
}

pub fn powInt(vm: *native_ctx.NativeContext, base_in: i64, exp_in: i64) NativeError!i64 {
    if (exp_in < 0) {
        return fail(vm, "pow: negative integer exponent; use a decimal base for fractional powers", .{});
    }
    var acc: i64 = 1;
    var base: i64 = base_in;
    var e: u64 = @intCast(exp_in);
    while (e > 0) : (e >>= 1) {
        if ((e & 1) == 1) {
            acc = std.math.mul(i64, acc, base) catch return fail(vm, "pow: integer overflow", .{});
        }
        if (e > 1) {
            base = std.math.mul(i64, base, base) catch return fail(vm, "pow: integer overflow", .{});
        }
    }
    return acc;
}

pub fn powFloat(base: f64, exponent: f64) f64 {
    return std.math.pow(f64, base, exponent);
}

pub fn powDecimal(vm: *native_ctx.NativeContext, base: u64, exponent: u64) NativeError!u64 {
    return decimal.pow(base, exponent) orelse
        fail(vm, "pow: result is not a finite decimal", .{});
}

pub fn gcd(a: i64, b: i64) i64 {
    if (a == 0 and b == 0) return 0;
    return @bitCast(std.math.gcd(@abs(a), @abs(b)));
}

pub fn div(vm: *native_ctx.NativeContext, a: i64, b: i64) NativeError!i64 {
    if (b == 0) {
        vm.raise(sym.Symbol.@"div-by-zero".value(), 0);
        return error.EffectRaised;
    }
    if (a == std.math.minInt(i64) and b == -1) return std.math.minInt(i64);
    return @divTrunc(a, b);
}

fn emptyColumn(allocator: std.mem.Allocator, dt: obj.DataType) AllocError!*obj.Column {
    const vec = try obj.Vector.initFlat(allocator, dt, 0);
    return obj.Column.fromVector(allocator, vec);
}

pub fn randomUniforms(allocator: std.mem.Allocator, vm: *native_ctx.NativeContext, seed: i64, count: i64) NativeError!*obj.Column {
    if (count <= 0) return emptyColumn(allocator, .decimal);
    if (count > max_generated) {
        return fail(vm, "random.uniforms: {d} draws is more than the {d} one call may make", .{ count, max_generated });
    }
    const len: u32 = @intCast(count);
    const vec = try obj.Vector.initFlat(allocator, .decimal, len);
    const data = vec.dataPtr(i64);
    var prng = std.Random.DefaultPrng.init(@bitCast(seed));
    const rand = prng.random();
    var i: u32 = 0;
    while (i < len) : (i += 1) {
        const u = rand.float(f64);
        const bits = decimal.roundTo(decimal.fromFloat(u) orelse decimal.fromInt(0).?, 6);
        data[i] = @bitCast(bits);
    }
    return obj.Column.fromVector(allocator, vec);
}

pub fn randomNormals(allocator: std.mem.Allocator, vm: *native_ctx.NativeContext, seed: i64, count: i64, mean_bits: u64, stddev_bits: u64) NativeError!*obj.Column {
    if (count <= 0) return emptyColumn(allocator, .decimal);
    if (count > max_generated) {
        return fail(vm, "random.normals: {d} draws is more than the {d} one call may make", .{ count, max_generated });
    }
    const len: u32 = @intCast(count);
    const mean = decimal.toFloat(mean_bits);
    const stddev = decimal.toFloat(stddev_bits);
    if (stddev < 0) return fail(vm, "random.normals: standard deviation must be non-negative", .{});
    const vec = try obj.Vector.initFlat(allocator, .decimal, len);
    var vec_owned = true;
    errdefer if (vec_owned) obj.release(vec, allocator);
    const data = vec.dataPtr(i64);
    var prng = std.Random.DefaultPrng.init(@bitCast(seed));
    const rand = prng.random();
    var i: u32 = 0;
    while (i < len) : (i += 2) {
        var r1 = rand.float(f64);
        if (r1 < 1e-12) r1 = 1e-12;
        const r2 = rand.float(f64);
        const mag = @sqrt(-2.0 * @log(r1));
        const angle = 2.0 * std.math.pi * r2;
        const z0 = mean + stddev * (mag * @cos(angle));
        const d0 = decimal.fromFloat(z0) orelse return fail(vm, "random.normals: sample out of decimal range", .{});
        data[i] = @bitCast(decimal.roundTo(d0, 6));
        if (i + 1 < len) {
            const z1 = mean + stddev * (mag * @sin(angle));
            const d1 = decimal.fromFloat(z1) orelse return fail(vm, "random.normals: sample out of decimal range", .{});
            data[i + 1] = @bitCast(decimal.roundTo(d1, 6));
        }
    }
    vec_owned = false;
    return obj.Column.fromVector(allocator, vec);
}

pub fn randomInts(allocator: std.mem.Allocator, vm: *native_ctx.NativeContext, seed: i64, count: i64, lo: i64, hi: i64) NativeError!*obj.Column {
    if (count <= 0) return emptyColumn(allocator, .int64);
    if (hi <= lo) {
        return fail(vm, "random.ints: upper bound {d} must be greater than lower bound {d}", .{ hi, lo });
    }
    if (count > max_generated) {
        return fail(vm, "random.ints: {d} draws is more than the {d} one call may make", .{ count, max_generated });
    }
    const len: u32 = @intCast(count);
    const vec = try obj.Vector.initFlat(allocator, .int64, len);
    const data = vec.dataPtr(i64);
    var prng = std.Random.DefaultPrng.init(@bitCast(seed));
    const rand = prng.random();
    var i: u32 = 0;
    while (i < len) : (i += 1) {
        data[i] = rand.intRangeLessThan(i64, lo, hi);
    }
    return obj.Column.fromVector(allocator, vec);
}
