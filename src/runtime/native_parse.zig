//! Parsing natives (`std/parse.*`): string -> scalar, raising `!parse-error` on malformed input.

const std = @import("std");
const obj = @import("object.zig");
const decimal = @import("decimal.zig");
const temporal = @import("temporal.zig");
const refined = @import("../base/refined.zig");
const sym = @import("../base/symbol.zig");
const native_ctx = @import("native_ctx.zig");

pub const AllocError = std.mem.Allocator.Error;
pub const NativeError = error{ OutOfMemory, NativeFailed, EffectRaised };

pub fn raiseParse(vm: *native_ctx.NativeContext) NativeError {
    vm.raise(sym.Symbol.@"parse-error".value(), 0);
    return error.EffectRaised;
}

fn trimmed(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

pub fn parseInt(vm: *native_ctx.NativeContext, s: []const u8) NativeError!i64 {
    return std.fmt.parseInt(i64, trimmed(s), 10) catch raiseParse(vm);
}

pub fn parseFloat(vm: *native_ctx.NativeContext, s: []const u8) NativeError!f64 {
    return std.fmt.parseFloat(f64, trimmed(s)) catch raiseParse(vm);
}

pub fn parseDecimal(vm: *native_ctx.NativeContext, s: []const u8) NativeError!u64 {
    return decimal.parse(trimmed(s)) catch raiseParse(vm);
}

pub fn parseBool(vm: *native_ctx.NativeContext, s: []const u8) NativeError!bool {
    const t = trimmed(s);
    if (std.mem.eql(u8, t, "true")) return true;
    if (std.mem.eql(u8, t, "false")) return false;
    return raiseParse(vm);
}

pub fn parseDate(vm: *native_ctx.NativeContext, s: []const u8) NativeError!i64 {
    return temporal.parseDate(trimmed(s)) catch raiseParse(vm);
}

pub fn parseDateWith(vm: *native_ctx.NativeContext, s: []const u8, pattern: []const u8) NativeError!i64 {
    return temporal.parseDateWith(pattern, trimmed(s)) catch raiseParse(vm);
}

pub fn parseTime(vm: *native_ctx.NativeContext, s: []const u8) NativeError!i64 {
    return temporal.parseTime(trimmed(s)) catch raiseParse(vm);
}

pub fn parseTimestamp(vm: *native_ctx.NativeContext, s: []const u8) NativeError!i64 {
    return temporal.parseTimestamp(trimmed(s)) catch raiseParse(vm);
}

pub fn parseDuration(vm: *native_ctx.NativeContext, s: []const u8) NativeError!i64 {
    return temporal.parseDuration(trimmed(s)) catch raiseParse(vm);
}

pub fn parseEmail(allocator: std.mem.Allocator, vm: *native_ctx.NativeContext, s: []const u8) NativeError!*obj.StringObject {
    const t = trimmed(s);
    if (!refined.isValidEmail(t)) return raiseParse(vm);
    return obj.StringObject.init(allocator, t);
}

pub fn parseUrl(allocator: std.mem.Allocator, vm: *native_ctx.NativeContext, s: []const u8) NativeError!*obj.StringObject {
    const t = trimmed(s);
    if (!refined.isValidUrl(t)) return raiseParse(vm);
    return obj.StringObject.init(allocator, t);
}
