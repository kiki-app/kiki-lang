//! String, list, and polymorphic sequence natives (`std/string.*`, `std/list.*`, `std/prelude.*`, `std/io.*`).

const std = @import("std");
const obj = @import("object.zig");
const decimal = @import("decimal.zig");
const value_mod = @import("value.zig");
const native_ctx = @import("native_ctx.zig");
const native_math = @import("native_math.zig");
const native_table = @import("native_table.zig");

const AllocError = std.mem.Allocator.Error;
const NativeError = error{ OutOfMemory, NativeFailed, EffectRaised };

fn fail(vm: *native_ctx.NativeContext, comptime fmt: []const u8, args: anytype) error{NativeFailed} {
    vm.fail(fmt, args);
    return error.NativeFailed;
}

pub fn length(vm: *native_ctx.NativeContext, value: u64) NativeError!i64 {
    const header: *obj.ObjectHeader = obj.ptrFromInt(*obj.ObjectHeader, value);
    return switch (header.type_tag) {
        .string => @intCast(utf8CodepointCount(@as(*obj.StringObject, @ptrCast(@alignCast(header))).asSlice())),
        .column => @intCast(@as(*obj.Column, @ptrCast(@alignCast(header))).len),
        .vector => @intCast(@as(*obj.Vector, @ptrCast(@alignCast(header))).len),
        .table => @intCast(@as(*obj.Table, @ptrCast(@alignCast(header))).row_count),
        else => fail(vm, "length: value is not a sequence", .{}),
    };
}

pub fn byteSize(vm: *native_ctx.NativeContext, value: u64) NativeError!i64 {
    const header: *obj.ObjectHeader = obj.ptrFromInt(*obj.ObjectHeader, value);
    if (header.type_tag != .string) return fail(vm, "size: value is not bytes", .{});
    return @intCast(@as(*obj.StringObject, @ptrCast(@alignCast(header))).len);
}

pub fn copyString(allocator: std.mem.Allocator, s: []const u8) AllocError!*obj.StringObject {
    return obj.StringObject.init(allocator, s);
}

pub fn split(allocator: std.mem.Allocator, src: u64, sep: []const u8) AllocError!*obj.Column {
    const src_obj: *obj.StringObject = obj.ptrFromInt(*obj.StringObject, src);
    const vec = try obj.splitString(allocator, src_obj, sep);
    return obj.Column.fromVector(allocator, vec);
}

fn boundaryColumn(
    allocator: std.mem.Allocator,
    src: u64,
    comptime scan: fn (std.mem.Allocator, *obj.StringObject) AllocError!*obj.Vector,
) AllocError!*obj.Column {
    const src_obj: *obj.StringObject = obj.ptrFromInt(*obj.StringObject, src);
    const vec = try scan(allocator, src_obj);
    return obj.Column.fromVector(allocator, vec);
}

pub fn lines(allocator: std.mem.Allocator, src: u64) AllocError!*obj.Column {
    return boundaryColumn(allocator, src, obj.lineString);
}

pub fn words(allocator: std.mem.Allocator, src: u64) AllocError!*obj.Column {
    return boundaryColumn(allocator, src, obj.wordString);
}

pub fn chars(allocator: std.mem.Allocator, src: u64) AllocError!*obj.Column {
    return boundaryColumn(allocator, src, obj.charString);
}

pub fn trim(allocator: std.mem.Allocator, s: []const u8) AllocError!*obj.StringObject {
    return obj.StringObject.init(allocator, std.mem.trim(u8, s, " \t\r\n"));
}

pub fn toUpper(allocator: std.mem.Allocator, s: []const u8) AllocError!*obj.StringObject {
    const out = try obj.StringObject.allocUninitialized(allocator, s.len);
    _ = std.ascii.upperString(out.bytesSliceMut(), s);
    return out;
}

pub fn toLower(allocator: std.mem.Allocator, s: []const u8) AllocError!*obj.StringObject {
    const out = try obj.StringObject.allocUninitialized(allocator, s.len);
    _ = std.ascii.lowerString(out.bytesSliceMut(), s);
    return out;
}

pub fn replace(allocator: std.mem.Allocator, vm: *native_ctx.NativeContext, s: []const u8, old: []const u8, new: []const u8) NativeError!*obj.StringObject {
    if (old.len == 0) return obj.StringObject.init(allocator, s);
    var count: u64 = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, s, pos, old)) |idx| {
        count += 1;
        pos = idx + old.len;
    }
    const removed = count * @as(u64, old.len);
    const added = std.math.mul(u64, count, new.len) catch std.math.maxInt(u64);
    const total = std.math.add(u64, @as(u64, s.len) - removed, added) catch std.math.maxInt(u64);
    if (total > @as(u64, @intCast(native_math.max_generated)) or total > std.math.maxInt(usize)) {
        return fail(vm, "replace: the result would be {d} bytes, more than the {d} one call may make", .{ total, native_math.max_generated });
    }
    const out = try obj.StringObject.allocUninitialized(allocator, @intCast(total));
    _ = std.mem.replace(u8, s, old, new, out.bytesSliceMut());
    return out;
}

pub fn join(allocator: std.mem.Allocator, list: u64, sep: []const u8) AllocError!*obj.StringObject {
    const col: *obj.Column = obj.ptrFromInt(*obj.Column, list);
    return obj.joinStrings(allocator, col, sep);
}

pub fn trimStart(allocator: std.mem.Allocator, s: []const u8) AllocError!*obj.StringObject {
    return obj.StringObject.init(allocator, std.mem.trimStart(u8, s, " \t\r\n"));
}

pub fn trimEnd(allocator: std.mem.Allocator, s: []const u8) AllocError!*obj.StringObject {
    return obj.StringObject.init(allocator, std.mem.trimEnd(u8, s, " \t\r\n"));
}

fn utf8CodepointCount(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

fn utf8ByteOffsetAt(s: []const u8, cp_index: usize) usize {
    var byte_pos: usize = 0;
    var cp: usize = 0;
    while (cp < cp_index and byte_pos < s.len) : (cp += 1) {
        const step = std.unicode.utf8ByteSequenceLength(s[byte_pos]) catch 1;
        byte_pos = @min(s.len, byte_pos + step);
    }
    return byte_pos;
}

pub fn sliceString(allocator: std.mem.Allocator, s: []const u8, from: i64, to: i64) AllocError!*obj.StringObject {
    const cp_len: i64 = @intCast(utf8CodepointCount(s));
    const lo_cp: usize = @intCast(std.math.clamp(from, 0, cp_len));
    const hi_cp: usize = @intCast(std.math.clamp(to, @as(i64, @intCast(lo_cp)), cp_len));
    const byte_lo = utf8ByteOffsetAt(s, lo_cp);
    const byte_hi = byte_lo + utf8ByteOffsetAt(s[byte_lo..], hi_cp - lo_cp);
    return obj.StringObject.init(allocator, s[byte_lo..byte_hi]);
}

pub fn repeat(allocator: std.mem.Allocator, vm: *native_ctx.NativeContext, s: []const u8, count: i64) NativeError!*obj.StringObject {
    if (count <= 0 or s.len == 0) return obj.StringObject.init(allocator, "");
    const total = std.math.mul(i64, count, @intCast(s.len)) catch std.math.maxInt(i64);
    if (total > native_math.max_generated) {
        return fail(vm, "repeat: the result would be {d} characters, more than the {d} one call may make", .{ total, native_math.max_generated });
    }
    const n: usize = @intCast(count);
    const str = try obj.StringObject.allocUninitialized(allocator, s.len * n);
    const buf = str.bytesSliceMut();
    for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
    return str;
}

fn padString(
    allocator: std.mem.Allocator,
    vm: *native_ctx.NativeContext,
    s: []const u8,
    width: i64,
    pad: []const u8,
    comptime at_start: bool,
) NativeError!*obj.StringObject {
    if (width > native_math.max_generated) {
        return fail(vm, "pad: a width of {d} is more than the {d} one call may make", .{ width, native_math.max_generated });
    }
    const target: usize = if (width > 0) @intCast(width) else 0;
    const s_cps = utf8CodepointCount(s);
    if (s_cps >= target or pad.len == 0)
        return obj.StringObject.init(allocator, s);
    const needed = target - s_cps;
    const pad_cps = utf8CodepointCount(pad);
    const full_reps = needed / pad_cps;
    const rem_cps = needed % pad_cps;
    const rem_bytes = utf8ByteOffsetAt(pad, rem_cps);
    const fill_bytes = std.math.add(
        usize,
        std.math.mul(usize, full_reps, pad.len) catch return error.OutOfMemory,
        rem_bytes,
    ) catch return error.OutOfMemory;
    const total_bytes = std.math.add(usize, fill_bytes, s.len) catch return error.OutOfMemory;
    if (total_bytes > @as(usize, @intCast(native_math.max_generated))) {
        return fail(vm, "pad: a width of {d} is more than the {d} one call may make", .{ width, native_math.max_generated });
    }
    const str = try obj.StringObject.allocUninitialized(allocator, total_bytes);
    const buf = str.bytesSliceMut();
    const fill = if (at_start) buf[0..fill_bytes] else buf[s.len..];
    @memcpy(if (at_start) buf[fill_bytes..] else buf[0..s.len], s);
    var off: usize = 0;
    for (0..full_reps) |_| {
        @memcpy(fill[off..][0..pad.len], pad);
        off += pad.len;
    }
    if (rem_bytes > 0) @memcpy(fill[off..][0..rem_bytes], pad[0..rem_bytes]);
    return str;
}

pub fn padStart(allocator: std.mem.Allocator, vm: *native_ctx.NativeContext, s: []const u8, width: i64, pad: []const u8) NativeError!*obj.StringObject {
    return padString(allocator, vm, s, width, pad, true);
}

pub fn padEnd(allocator: std.mem.Allocator, vm: *native_ctx.NativeContext, s: []const u8, width: i64, pad: []const u8) NativeError!*obj.StringObject {
    return padString(allocator, vm, s, width, pad, false);
}

pub fn urlEncode(allocator: std.mem.Allocator, s: []const u8) AllocError!*obj.StringObject {
    var size: usize = 0;
    for (s) |byte| size = std.math.add(usize, size, if (isUrlUnreserved(byte)) 1 else 3) catch return error.OutOfMemory;
    const str = try obj.StringObject.allocUninitialized(allocator, size);
    const buf = str.bytesSliceMut();
    var at: usize = 0;
    for (s) |byte| {
        if (isUrlUnreserved(byte)) {
            buf[at] = byte;
            at += 1;
        } else {
            buf[at] = '%';
            buf[at + 1] = "0123456789ABCDEF"[byte >> 4];
            buf[at + 2] = "0123456789ABCDEF"[byte & 0xf];
            at += 3;
        }
    }
    return str;
}

fn isUrlUnreserved(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.' or byte == '_' or byte == '~';
}

pub fn stringLength(s: []const u8) i64 {
    return @intCast(utf8CodepointCount(s));
}

pub fn stringByteLength(s: []const u8) i64 {
    return @intCast(s.len);
}

pub fn contains(s: []const u8, sub: []const u8) bool {
    return std.mem.find(u8, s, sub) != null;
}

pub fn startsWith(s: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, s, prefix);
}

pub fn endsWith(s: []const u8, suffix: []const u8) bool {
    return std.mem.endsWith(u8, s, suffix);
}

pub fn indexOf(allocator: std.mem.Allocator, s: []const u8, sub: []const u8) AllocError!u64 {
    const idx = std.mem.find(u8, s, sub) orelse return 0;
    return value_mod.boxOptionalValue(allocator, .int64, obj.Value.fromInt(@intCast(utf8CodepointCount(s[0..idx]))));
}

pub fn lastIndexOf(allocator: std.mem.Allocator, s: []const u8, sub: []const u8) AllocError!u64 {
    const idx = std.mem.findLast(u8, s, sub) orelse return 0;
    return value_mod.boxOptionalValue(allocator, .int64, obj.Value.fromInt(@intCast(utf8CodepointCount(s[0..idx]))));
}

pub fn listContains(list: u64, value: u64) bool {
    const seq = obj.ptrFromInt(*anyopaque, list);
    const info = obj.seqInfo(seq);
    const needle = if (info.nullable and value != 0)
        obj.ptrFromInt(*obj.Variant, value).payload
    else
        value;
    for (0..info.len) |index| {
        const ref = obj.seqResolve(seq, index);
        if (info.nullable) {
            const elem_null = ref.vec.nullable != 0 and ref.vec.isNull(ref.idx);
            if (value == 0) {
                if (elem_null) return true;
                continue;
            }
            if (elem_null) continue;
        }
        const equal = switch (info.data_type) {
            .int64 => (obj.VectorAccessor(i64){ .vector = ref.vec }).get(ref.idx) == @as(i64, @bitCast(needle)),
            .decimal => decimal.compare(@bitCast((obj.VectorAccessor(i64){ .vector = ref.vec }).get(ref.idx)), needle) == .eq,
            .float64 => (obj.VectorAccessor(f64){ .vector = ref.vec }).get(ref.idx) == @as(f64, @bitCast(needle)),
            .boolean => (obj.VectorAccessor(bool){ .vector = ref.vec }).get(ref.idx) == (needle != 0),
            .string => std.mem.eql(u8, obj.seqString(ref), obj.ptrFromInt(*obj.StringObject, needle).asSlice()),
            .record => obj.valuesEqual(obj.intFromPtr(obj.seqElement(*obj.Record, ref)), needle),
            .variant => obj.valuesEqual((obj.VectorAccessor(u64){ .vector = ref.vec }).get(ref.idx), needle),
        };
        if (equal) return true;
    }
    return false;
}

pub fn range(allocator: std.mem.Allocator, vm: *native_ctx.NativeContext, lo: i64, hi: i64) NativeError!*obj.Column {
    const span = if (hi > lo) std.math.sub(i64, hi, lo) catch std.math.maxInt(i64) else 0;
    if (span > native_math.max_generated) {
        return fail(vm, "range: {d} numbers is more than the {d} one call may make", .{ span, native_math.max_generated });
    }
    const len: u32 = @intCast(span);
    const vec = try obj.Vector.initFlat(allocator, .int64, len);
    const data = vec.dataPtr(i64);
    var i: u32 = 0;
    while (i < len) : (i += 1) data[i] = lo + @as(i64, @intCast(i));
    return obj.Column.fromVector(allocator, vec);
}

fn clampListBound(bound: i64, len: u32) u32 {
    if (bound <= 0) return 0;
    if (bound >= len) return len;
    return @intCast(bound);
}

fn sliceListColumn(allocator: std.mem.Allocator, list: u64, from: i64, to: i64) AllocError!*obj.Column {
    const header = obj.ptrFromInt(*obj.ObjectHeader, list);
    const len: u32 = @intCast(obj.seqInfo(header).len);
    const lo = clampListBound(from, len);
    const hi = @max(lo, clampListBound(to, len));
    const sliced = obj.sliceRange(allocator, header, lo, hi) catch unreachable;
    std.debug.assert(sliced.type_tag == .column);
    return @ptrCast(@alignCast(sliced));
}

pub fn listTake(allocator: std.mem.Allocator, list: u64, n: i64) AllocError!*obj.Column {
    return sliceListColumn(allocator, list, 0, n);
}

pub fn listDrop(allocator: std.mem.Allocator, list: u64, n: i64) AllocError!*obj.Column {
    return sliceListColumn(allocator, list, n, std.math.maxInt(i64));
}

pub fn listSlice(allocator: std.mem.Allocator, list: u64, from: i64, to: i64) AllocError!*obj.Column {
    return sliceListColumn(allocator, list, from, to);
}

fn sliceSeq(allocator: std.mem.Allocator, seq: u64, from: i64, to: i64) AllocError!u64 {
    if (seq == 0) return 0;
    const header = obj.ptrFromInt(*obj.ObjectHeader, seq);
    return switch (header.type_tag) {
        .string => blk: {
            const s: *const obj.StringObject = @ptrCast(@alignCast(header));
            break :blk obj.intFromPtr(try sliceString(allocator, s.asSlice(), from, to));
        },
        .table => blk: {
            const tbl: *const obj.Table = @ptrCast(@alignCast(header));
            const total: u32 = @intCast(tbl.row_count);
            const lo: u32 = if (from <= 0) 0 else @intCast(@min(from, @as(i64, total)));
            const hi: u32 = if (to <= lo) lo else @intCast(@min(to, @as(i64, total)));
            const sliced = obj.sliceRange(allocator, header, lo, hi) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.UnsupportedTypeForOperation => unreachable,
            };
            break :blk obj.intFromPtr(sliced);
        },
        .column, .vector => obj.intFromPtr(try sliceListColumn(allocator, seq, from, to)),
        else => unreachable,
    };
}

pub fn seqTake(allocator: std.mem.Allocator, seq: u64, n: i64) AllocError!u64 {
    return sliceSeq(allocator, seq, 0, n);
}

pub fn seqDrop(allocator: std.mem.Allocator, seq: u64, n: i64) AllocError!u64 {
    return sliceSeq(allocator, seq, n, std.math.maxInt(i64));
}

pub fn seqSlice(allocator: std.mem.Allocator, seq: u64, from: i64, to: i64) AllocError!u64 {
    return sliceSeq(allocator, seq, from, to);
}

pub fn concat(allocator: std.mem.Allocator, vm: *native_ctx.NativeContext, a: u64, b: u64) NativeError!u64 {
    if (!obj.isHeapBits(a) or !obj.isHeapBits(b)) return fail(vm, "concat: value is not a sequence", .{});
    const a_header: *obj.ObjectHeader = obj.ptrFromInt(*obj.ObjectHeader, a);
    const b_header: *obj.ObjectHeader = obj.ptrFromInt(*obj.ObjectHeader, b);
    if (a_header.type_tag != b_header.type_tag) return fail(vm, "concat: mismatched sequence kinds", .{});
    return switch (a_header.type_tag) {
        .column => obj.intFromPtr(try obj.concatColumns(allocator, obj.ptrFromInt(*obj.Column, a), obj.ptrFromInt(*obj.Column, b))),
        .table => obj.intFromPtr(try native_table.concatTables(allocator, vm, a, b)),
        .string => blk: {
            const lhs = obj.ptrFromInt(*obj.StringObject, a).asSlice();
            const rhs = obj.ptrFromInt(*obj.StringObject, b).asSlice();
            const total = std.math.add(usize, lhs.len, rhs.len) catch return error.OutOfMemory;
            const result = try obj.StringObject.allocUninitialized(allocator, total);
            const buf = result.bytesSliceMut();
            @memcpy(buf[0..lhs.len], lhs);
            @memcpy(buf[lhs.len..], rhs);
            break :blk obj.intFromPtr(result);
        },
        else => fail(vm, "concat: value is not a sequence", .{}),
    };
}

pub fn concatAll(allocator: std.mem.Allocator, vm: *native_ctx.NativeContext, list: u64, seed: u64) NativeError!u64 {
    const col = obj.ptrFromInt(*obj.Column, list);
    if (col.len == 0) {
        if (seed == 0) return fail(vm, "concat: an empty list of tables read without a type has no columns to join", .{});
        obj.retainFor(allocator, obj.ptrFromInt(*anyopaque, seed));
        return seed;
    }
    if (col.data_type == .string) {
        return obj.intFromPtr(try obj.joinStrings(allocator, col, ""));
    }
    if (col.data_type == .record) {
        const first_ptr = obj.seqElement(*obj.Record, obj.seqResolve(col, 0));
        if (@intFromPtr(first_ptr) != 0 and @as(*obj.ObjectHeader, @ptrCast(@alignCast(first_ptr))).type_tag == .column) {
            const first_col: *obj.Column = @ptrCast(@alignCast(first_ptr));
            var all_chunks: std.ArrayList(obj.Chunk) = .empty;
            defer all_chunks.deinit(allocator);
            var total_len: usize = 0;
            var nullable = false;
            var data_type = first_col.data_type;
            var saw_non_empty = false;
            for (0..col.len) |i| {
                const elem_ptr = obj.seqElement(*obj.Record, obj.seqResolve(col, i));
                if (@intFromPtr(elem_ptr) == 0 or @as(*obj.ObjectHeader, @ptrCast(@alignCast(elem_ptr))).type_tag != .column) {
                    return fail(vm, "concat: mismatched sequence kinds", .{});
                }
                const elem_col: *obj.Column = @ptrCast(@alignCast(elem_ptr));
                if (elem_col.isNullable()) nullable = true;
                if (!saw_non_empty and elem_col.chunks_len > 0) {
                    data_type = elem_col.data_type;
                    saw_non_empty = true;
                }
                for (elem_col.chunks()) |chunk| {
                    if (chunk.len == 0) continue;
                    total_len += chunk.len;
                    try all_chunks.append(allocator, chunk);
                }
            }
            if (all_chunks.items.len > 8 and total_len / all_chunks.items.len < 64) {
                const compacted = try obj.densifyChunks(allocator, data_type, nullable, all_chunks.items);
                defer obj.release(compacted, allocator);
                return obj.intFromPtr(try obj.Column.fromVector(allocator, compacted));
            }
            return obj.intFromPtr(try obj.Column.initWithNullability(allocator, data_type, nullable, all_chunks.items));
        }
    }

    var acc = seed;
    var acc_owned = false;
    errdefer if (acc_owned and acc != 0) obj.release(obj.ptrFromInt(*anyopaque, acc), allocator);
    for (0..col.len) |i| {
        const item = value_mod.readColumnRegisterValue(allocator, col, i) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        if (acc == 0) {
            acc = item;
            acc_owned = true;
            continue;
        }
        defer obj.release(obj.ptrFromInt(*anyopaque, item), allocator);
        const next = try concat(allocator, vm, acc, item);
        if (acc_owned) obj.release(obj.ptrFromInt(*anyopaque, acc), allocator);
        acc = next;
        acc_owned = true;
    }
    if (acc == 0) return fail(vm, "concat: an empty list of tables read without a type has no columns to join", .{});
    if (!acc_owned) obj.retainFor(allocator, obj.ptrFromInt(*anyopaque, acc));
    return acc;
}
