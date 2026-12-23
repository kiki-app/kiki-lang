//! Runtime object lifecycle, slicing, hashing, equality, ordering, and durable promotion.

const std = @import("std");
const builtin = @import("builtin");
const decimal_mod = @import("decimal.zig");
const obj = @import("object.zig");
const page_memory = @import("page_memory.zig");

/// Bounds recursive object graph traversals (`promote`, `hashObject`, `equalObject`, `compareObject`)
/// so deep user-built structures cannot overflow wasm32's 1 MiB stack.
pub const max_recursion_depth: u16 = 512;

const ObjectHeader = obj.ObjectHeader;
const immortal_refcount = obj.immortal_refcount;
const isFiberAllocator = obj.isFiberAllocator;
const DataType = obj.DataType;
const Value = obj.Value;
const StringView = obj.StringView;
const StringObject = obj.StringObject;
const ViewObject = obj.ViewObject;
const ViewItem = obj.ViewItem;
const ViewItemKind = obj.ViewItemKind;
const Variant = obj.Variant;
const ClosureObject = obj.ClosureObject;
const Vector = obj.Vector;
const Chunk = obj.Chunk;
const Column = obj.Column;
const Table = obj.Table;
const TableColumn = obj.TableColumn;
const Schema = obj.Schema;
const Record = obj.Record;
const DictObject = obj.DictObject;
const SeqRef = obj.SeqRef;
const SeqCursor = obj.SeqCursor;
const VectorAccessor = obj.VectorAccessor;
const ptrFromInt = obj.ptrFromInt;
const intFromPtr = obj.intFromPtr;
const vectorStringSlice = obj.vectorStringSlice;
const viewParamIsObject = obj.viewParamIsObject;
const seqElement = obj.seqElement;
const seqString = obj.seqString;

pub fn sliceTail(allocator: std.mem.Allocator, header: *ObjectHeader, drop_count: u32) !*ObjectHeader {
    return sliceRange(allocator, header, drop_count, std.math.maxInt(u32));
}

/// A zero-copy [start, end) slice of a list (vector/column) or a table (its rows). Bounds are
/// clamped to the length, so an end past the end (or the open-range sentinel) means "to the end" and
/// start > end yields an empty result. Lists share their backing buffer via Column chunks; a table
/// slices each column and reuses the schema by reference.
pub const SliceError = std.mem.Allocator.Error || error{UnsupportedTypeForOperation};

pub fn sliceRange(allocator: std.mem.Allocator, header: *ObjectHeader, start: u32, end: u32) SliceError!*ObjectHeader {
    switch (header.type_tag) {
        .vector => {
            const vec = @as(*Vector, @ptrCast(@alignCast(header)));
            const lo = @min(start, vec.len);
            const hi = @min(@max(end, lo), vec.len);
            const one = [_]Chunk{.{ .vec = vec, .offset = lo, .len = hi - lo }};
            const chunks: []const Chunk = if (hi > lo) &one else &.{};
            const result = try Column.initWithNullability(allocator, vec.data_type, vec.nullable != 0, chunks);
            return &result.header;
        },
        .column => {
            const col = @as(*Column, @ptrCast(@alignCast(header)));
            const lo = @min(start, col.len);
            const hi = @min(@max(end, lo), col.len);
            var chunks: std.ArrayList(Chunk) = .empty;
            defer chunks.deinit(allocator);
            var pos: u32 = 0;
            for (col.chunks()) |chunk| {
                const cstart = pos;
                const cend = pos + chunk.len;
                pos = cend;
                const ov_lo = @max(lo, cstart);
                const ov_hi = @min(hi, cend);
                if (ov_lo >= ov_hi) continue;
                try chunks.append(allocator, .{
                    .vec = chunk.vec,
                    .offset = chunk.offset + (ov_lo - cstart),
                    .len = ov_hi - ov_lo,
                });
            }
            const result = try Column.initWithNullability(allocator, col.data_type, col.isNullable(), chunks.items);
            return &result.header;
        },
        .table => {
            const tbl = @as(*Table, @ptrCast(@alignCast(header)));
            const total: u32 = @intCast(tbl.row_count);
            const lo = @min(start, total);
            const hi = @min(@max(end, lo), total);
            const Rows = struct {
                lo: u32,
                hi: u32,
                pub fn column(rows: @This(), a: std.mem.Allocator, col: *Column) !*Column {
                    return @ptrCast(@alignCast(try sliceRange(a, &col.header, rows.lo, rows.hi)));
                }
            };
            const result = try tbl.withRows(allocator, hi - lo, Rows{ .lo = lo, .hi = hi });
            return &result.header;
        },
        else => return error.UnsupportedTypeForOperation,
    }
}

// Reference Counting (Durable Objects Only)
// Fiber-owned objects live in a FiberHeap bump arena and are reclaimed in bulk on Fiber.deinit().
// Only durable objects (committed slot values, prototype constants, host/test allocations) participate
// in reference counting; inside a fiber, retainFor/release are immediate no-ops.

pub inline fn isHeapBits(bits: u64) bool {
    return bits != 0 and (bits & 1) == 0;
}

pub fn retain(obj_ptr: *anyopaque) void {
    if (@intFromPtr(obj_ptr) == 0) return;
    // Tagged immediates (`(symbol << 1) | 1` for nullary variants) use object-classed slots
    // without heap ownership; skip them by odd-bit check.
    if (@intFromPtr(obj_ptr) & 1 == 1) return;
    const header = @as(*ObjectHeader, @ptrCast(@alignCast(obj_ptr)));
    if (header.owner == .fiber or header.refcount == immortal_refcount) return;
    header.refcount += 1;
}

/// Retains `obj_ptr` when `allocator` builds durable (refcounted) objects. Inside a fiber
/// bump arena this is a no-op so fiber objects never touch durable refcounts.
pub inline fn retainFor(allocator: std.mem.Allocator, obj_ptr: *anyopaque) void {
    if (isFiberAllocator(allocator)) return;
    retain(obj_ptr);
}

const ReleaseQueue = struct {
    inline_buf: [64]*anyopaque = undefined,
    inline_len: usize = 0,
    overflow: std.ArrayList(*anyopaque) = .empty,
    base_allocator: std.mem.Allocator,
    ledger: ?*page_memory.MemoryLedger = null,

    fn push(self: *ReleaseQueue, ptr: *anyopaque) bool {
        if (self.inline_len < self.inline_buf.len) {
            self.inline_buf[self.inline_len] = ptr;
            self.inline_len += 1;
            return true;
        }
        self.overflow.append(self.base_allocator, ptr) catch return false;
        return true;
    }

    fn pop(self: *ReleaseQueue) ?*anyopaque {
        if (self.overflow.items.len > 0) return self.overflow.pop();
        if (self.inline_len > 0) {
            self.inline_len -= 1;
            return self.inline_buf[self.inline_len];
        }
        return null;
    }

    fn deinit(self: *ReleaseQueue) void {
        self.overflow.deinit(self.base_allocator);
    }
};

const ReleaseQueueSlot = if (builtin.single_threaded) struct {
    var active: ?*ReleaseQueue = null;
} else struct {
    threadlocal var active: ?*ReleaseQueue = null;
};

pub fn release(obj_ptr: *anyopaque, allocator: std.mem.Allocator) void {
    releaseTracked(obj_ptr, allocator, null);
}

pub fn releaseTracked(
    obj_ptr: *anyopaque,
    allocator: std.mem.Allocator,
    ledger: ?*page_memory.MemoryLedger,
) void {
    if (@intFromPtr(obj_ptr) == 0) return;
    if (@intFromPtr(obj_ptr) & 1 == 1) return;
    if (isFiberAllocator(allocator)) return;
    const header = @as(*ObjectHeader, @ptrCast(@alignCast(obj_ptr)));
    if (header.owner == .fiber or header.refcount == immortal_refcount) return;
    std.debug.assert(header.refcount > 0);
    header.refcount -= 1;
    if (header.refcount != 0) return;

    if (ReleaseQueueSlot.active) |queue| {
        if (queue.push(obj_ptr)) return;
        // Fall back to direct destruction only if overflow allocation OOMs so nothing leaks.
        destroyTracked(obj_ptr, queue.base_allocator, queue.ledger);
        return;
    }

    var queue: ReleaseQueue = .{ .base_allocator = allocator, .ledger = ledger };
    ReleaseQueueSlot.active = &queue;
    defer {
        ReleaseQueueSlot.active = null;
        queue.deinit();
    }
    destroyTracked(obj_ptr, allocator, ledger);
    while (queue.pop()) |ptr| {
        destroyTracked(ptr, allocator, ledger);
    }
}

fn destroyTracked(
    obj_ptr: *anyopaque,
    base_allocator: std.mem.Allocator,
    ledger: ?*page_memory.MemoryLedger,
) void {
    const header = @as(*ObjectHeader, @ptrCast(@alignCast(obj_ptr)));
    if (ledger) |l| {
        if (l.slotPtr(header.memory_slot)) |pm| {
            var counter: page_memory.ReleaseCounter = .{ .child = base_allocator, .page_memory = pm };
            destroyObject(obj_ptr, counter.allocator(), base_allocator);
            return;
        }
    }
    destroyObject(obj_ptr, base_allocator, base_allocator);
}

fn destroyObject(obj_ptr: *anyopaque, allocator: std.mem.Allocator, base_allocator: std.mem.Allocator) void {
    const header = @as(*ObjectHeader, @ptrCast(@alignCast(obj_ptr)));
    std.debug.assert(header.owner == .durable);
    switch (header.type_tag) {
        .vector => {
            const vec = @as(*Vector, @ptrCast(@alignCast(header)));
            vec.deinit(allocator);
        },
        .column => {
            const col = @as(*Column, @ptrCast(@alignCast(header)));
            col.deinit(allocator);
        },
        .table => {
            const tbl = @as(*Table, @ptrCast(@alignCast(header)));
            tbl.deinit(allocator);
        },
        .dict => {
            const dict = @as(*DictObject, @ptrCast(@alignCast(header)));
            dict.deinit(allocator);
        },
        .string => {
            const str = @as(*StringObject, @ptrCast(@alignCast(header)));
            const total_size = @sizeOf(StringObject) + str.len;
            const ptr = @as([*]align(8) u8, @ptrCast(@alignCast(str)));
            allocator.free(ptr[0..total_size]);
        },
        .closure => {
            const cls = @as(*ClosureObject, @ptrCast(@alignCast(header)));
            const captures = cls.capturesPtr();
            var i: usize = 0;
            while (i < cls.captures_len) : (i += 1) {
                if (cls.captureIsObject(i) and captures[i] != 0 and (captures[i] & 1) == 0) {
                    release(ptrFromInt(*anyopaque, captures[i]), allocator);
                }
            }
            @constCast(cls.proto).release(base_allocator);
            const total_size = @sizeOf(ClosureObject) + cls.captures_len * @sizeOf(u64);
            const ptr = @as([*]align(8) u8, @ptrCast(@alignCast(cls)));
            allocator.free(ptr[0..total_size]);
        },
        .schema => {
            const sch = @as(*Schema, @ptrCast(@alignCast(header)));
            sch.deinit(allocator);
        },
        .record => {
            const rec = @as(*Record, @ptrCast(@alignCast(header)));
            rec.deinit(allocator);
        },
        .variant => {
            const v = @as(*Variant, @ptrCast(@alignCast(header)));
            if (v.payloadIsHeap()) release(ptrFromInt(*anyopaque, v.payload), allocator);
            allocator.destroy(v);
        },
        .view => {
            const p = @as(*ViewObject, @ptrCast(@alignCast(header)));
            for (p.items()) |item| {
                switch (@as(ViewItemKind, @fromBackingInt(item.kind))) {
                    .string, .view, .object => if (item.a != 0) release(ptrFromInt(*anyopaque, item.a), allocator),
                    .span => if (item.origin != 0) release(ptrFromInt(*anyopaque, item.origin), allocator),
                    .value => if (item.heldValue()) |held| release(held, allocator),
                    .cell, .control => {},
                }
            }
            if (viewParamIsObject(p) and p.param != 0) release(ptrFromInt(*anyopaque, p.param), allocator);
            if (p.tags != 0) release(ptrFromInt(*anyopaque, p.tags), allocator);
            const total = @sizeOf(ViewObject) + p.count * @sizeOf(ViewItem);
            const ptr = @as([*]align(8) u8, @ptrCast(@alignCast(p)));
            allocator.free(ptr[0..total]);
        },
    }
}

/// Whether a view object's param is an owned object pointer (a link/image url string, a
/// button's task closure) rather than a plain scalar (a heading level, a grid track count),
/// so refcounting and hashing treat it correctly.
pub fn hashValue(obj_ptr: *anyopaque) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hashObjectDepth(&hasher, obj_ptr, 0);
    return hasher.final();
}

pub fn hashObject(hasher: *std.hash.Wyhash, obj_ptr: *anyopaque) void {
    hashObjectDepth(hasher, obj_ptr, 0);
}

pub fn hashObjectDepth(hasher: *std.hash.Wyhash, start_ptr: *anyopaque, depth: u16) void {
    var obj_ptr = start_ptr;
    while (true) {
        if (@intFromPtr(obj_ptr) & 1 == 1) {
            const bits: u64 = @intCast(@intFromPtr(obj_ptr));
            hasher.update(std.mem.asBytes(&bits));
            return;
        }
        const header = @as(*ObjectHeader, @ptrCast(@alignCast(obj_ptr)));
        if (header.type_tag == .variant) {
            const v = @as(*Variant, @ptrCast(@alignCast(header)));
            hasher.update(&.{'V'});
            hasher.update(std.mem.asBytes(&v.tag));
            if (v.payloadIsHeap()) {
                obj_ptr = ptrFromInt(*anyopaque, v.payload);
                continue;
            }
            const payload = switch (v.payload_kind) {
                .decimal => decimal_mod.normalize(v.payload),
                .float => normalizeFloatBits(v.payload),
                .bits, .object => v.payload,
            };
            hasher.update(std.mem.asBytes(&payload));
            return;
        }
        if (depth >= max_recursion_depth) {
            hasher.update(&.{0xFF});
            return;
        }
        const next_depth = depth + 1;
        switch (header.type_tag) {
            .string => {
                const str = @as(*StringObject, @ptrCast(@alignCast(header)));
                hashBytes(hasher, 'S', str.asSlice());
            },
            // Structural: prototype identity plus capture contents, so a re-run that rebuilds an
            // identical closure hashes equal and commit cutoff stops the downstream cone. A fn
            // edit produces a new prototype and so a new hash. Captures cannot cycle (closures
            // are built once from already-existing values), so the recursion terminates.
            .closure => {
                const c = @as(*ClosureObject, @ptrCast(@alignCast(header)));
                hasher.update(&.{'F'});
                hasher.update(std.mem.asBytes(&c.proto));
                hasher.update(std.mem.asBytes(&c.captures_len));
                const captures = c.capturesPtr()[0..c.captures_len];
                for (captures, 0..) |capture, index| {
                    switch (c.captureKind(index)) {
                        .object => {
                            if (capture == 0) {
                                hasher.update(&.{0});
                            } else {
                                hashObjectDepth(hasher, ptrFromInt(*anyopaque, capture), next_depth);
                            }
                        },
                        .float => {
                            const norm = normalizeFloatBits(capture);
                            hasher.update(std.mem.asBytes(&norm));
                        },
                        .decimal => {
                            const norm = decimal_mod.normalize(capture);
                            hasher.update(std.mem.asBytes(&norm));
                        },
                        .bits => hasher.update(std.mem.asBytes(&capture)),
                    }
                }
            },
            .vector => {
                const vec = @as(*Vector, @ptrCast(@alignCast(header)));
                hashElements(hasher, vec, 0, vec.len, next_depth);
            },
            .column => {
                const col = @as(*Column, @ptrCast(@alignCast(header)));
                hasher.update(&.{ 'V', @backingInt(col.data_type) });
                hasher.update(std.mem.asBytes(&col.len));
                for (col.chunks()) |chunk| {
                    hashElementRange(hasher, chunk.vec, chunk.offset, chunk.len, next_depth);
                }
            },
            .table => {
                const tbl = @as(*Table, @ptrCast(@alignCast(header)));
                hasher.update(&.{'T'});
                hasher.update(std.mem.asBytes(&tbl.row_count));
                hashObjectDepth(hasher, tbl.schema, next_depth);
                for (tbl.cols()) |c| hashObjectDepth(hasher, c.data, next_depth);
            },
            .dict => {
                const dict = @as(*DictObject, @ptrCast(@alignCast(header)));
                dict.hashIntoDepth(hasher, next_depth);
            },
            .schema => {
                const sch = @as(*Schema, @ptrCast(@alignCast(header)));
                hasher.update(&.{'H'});
                hasher.update(std.mem.asBytes(&sch.fields_len));
                const metas = sch.metaPtr();
                for (0..sch.fields_len) |i| {
                    hashBytes(hasher, @bitCast(metas[i]), sch.fieldName(i));
                }
            },
            .variant => unreachable,
            .view => {
                const p = @as(*ViewObject, @ptrCast(@alignCast(header)));
                hasher.update(&.{'P'});
                hasher.update(std.mem.asBytes(&p.mark));
                if (viewParamIsObject(p)) {
                    if (p.param != 0) hashObjectDepth(hasher, ptrFromInt(*anyopaque, p.param), next_depth);
                } else {
                    hasher.update(std.mem.asBytes(&p.param));
                }
                if (p.tags != 0) hashObjectDepth(hasher, ptrFromInt(*anyopaque, p.tags), next_depth);
                for (p.items()) |item| {
                    hasher.update(&.{item.kind});
                    switch (@as(ViewItemKind, @fromBackingInt(item.kind))) {
                        .span => {
                            hasher.update(std.mem.asBytes(&item.a));
                            hasher.update(std.mem.asBytes(&item.b));
                            hasher.update(std.mem.asBytes(&item.len));
                            hasher.update(item.spanText());
                        },
                        .cell => {
                            hasher.update(std.mem.asBytes(&item.a));
                            hasher.update(std.mem.asBytes(&item.b));
                        },
                        .value => {
                            hasher.update(std.mem.asBytes(&item.b));
                            if (item.heldValue()) |held| hashObjectDepth(hasher, held, next_depth) else hasher.update(std.mem.asBytes(&item.a));
                        },
                        .control => {
                            hasher.update(std.mem.asBytes(&item.origin));
                            hasher.update(std.mem.asBytes(&item.len));
                        },
                        .string, .view => if (item.a != 0) hashObjectDepth(hasher, ptrFromInt(*anyopaque, item.a), next_depth),
                        .object => {
                            hasher.update(std.mem.asBytes(&item.b));
                            hasher.update(std.mem.asBytes(&item.origin));
                            hasher.update(std.mem.asBytes(&item.len));
                            if (item.a != 0) hashObjectDepth(hasher, ptrFromInt(*anyopaque, item.a), next_depth);
                        },
                    }
                }
            },
            .record => {
                const rec = @as(*Record, @ptrCast(@alignCast(header)));
                hasher.update(&.{'R'});
                hashObjectDepth(hasher, rec.schema, next_depth);
                const values = rec.valuesPtr();
                for (0..rec.schema.fields_len) |i| {
                    const meta = rec.schema.fieldMeta(i);
                    if (meta.is_object) {
                        if (values[i].bits == 0) {
                            hasher.update(&.{0});
                        } else {
                            hashObjectDepth(hasher, values[i].asObject(), next_depth);
                        }
                    } else if (meta.dataType() == .decimal) {
                        const norm = decimal_mod.normalize(values[i].bits);
                        hasher.update(std.mem.asBytes(&norm));
                    } else if (meta.dataType() == .float64) {
                        const norm = normalizeFloatBits(values[i].bits);
                        hasher.update(std.mem.asBytes(&norm));
                    } else {
                        hasher.update(std.mem.asBytes(&values[i].bits));
                    }
                }
            },
        }
        return;
    }
}

fn normalizeFloatBits(bits: u64) u64 {
    const f: f64 = @bitCast(bits);
    if (std.math.isNan(f)) return 0x7ff8_0000_0000_0000;
    return if (f == 0.0) 0 else bits;
}

pub fn hashElement(hasher: *std.hash.Wyhash, vec: *Vector, idx: usize) void {
    hashElementRange(hasher, vec, @intCast(idx), 1, 0);
}

fn orderFloat(a: f64, b: f64) std.math.Order {
    const a_nan = std.math.isNan(a);
    const b_nan = std.math.isNan(b);
    if (a_nan and b_nan) return .eq;
    if (a_nan) return .gt;
    if (b_nan) return .lt;
    return std.math.order(a, b);
}

fn hashBytes(hasher: *std.hash.Wyhash, tag: u8, bytes: []const u8) void {
    hasher.update(&.{tag});
    const len: u32 = @intCast(bytes.len);
    hasher.update(std.mem.asBytes(&len));
    hasher.update(bytes);
}

fn hashElements(hasher: *std.hash.Wyhash, vec: *Vector, offset: u32, len: u32, depth: u16) void {
    hasher.update(&.{ 'V', @backingInt(vec.data_type) });
    hasher.update(std.mem.asBytes(&len));
    hashElementRange(hasher, vec, offset, len, depth);
}

fn hashElementRange(hasher: *std.hash.Wyhash, vec: *Vector, offset: u32, len: u32, depth: u16) void {
    switch (vec.data_type) {
        .int64 => {
            const accessor = VectorAccessor(i64){ .vector = vec };
            for (0..len) |i| {
                if (vec.nullable != 0 and vec.isNull(offset + i)) {
                    hasher.update(&.{0});
                    continue;
                }
                const val = accessor.get(offset + i);
                hasher.update(std.mem.asBytes(&val));
            }
        },
        .float64 => {
            const accessor = VectorAccessor(f64){ .vector = vec };
            for (0..len) |i| {
                if (vec.nullable != 0 and vec.isNull(offset + i)) {
                    hasher.update(&.{0});
                    continue;
                }
                const val = normalizeFloatBits(@bitCast(accessor.get(offset + i)));
                hasher.update(std.mem.asBytes(&val));
            }
        },
        .decimal => {
            const accessor = VectorAccessor(i64){ .vector = vec };
            for (0..len) |i| {
                if (vec.nullable != 0 and vec.isNull(offset + i)) {
                    hasher.update(&.{0});
                    continue;
                }
                const val = decimal_mod.normalize(@bitCast(accessor.get(offset + i)));
                hasher.update(std.mem.asBytes(&val));
            }
        },
        .boolean => {
            const accessor = VectorAccessor(bool){ .vector = vec };
            for (0..len) |i| {
                if (vec.nullable != 0 and vec.isNull(offset + i)) {
                    hasher.update(&.{0});
                    continue;
                }
                hasher.update(&.{@intFromBool(accessor.get(offset + i))});
            }
        },
        .string => {
            for (0..len) |i| {
                if (vec.nullable != 0 and vec.isNull(offset + i)) {
                    hasher.update(&.{0});
                    continue;
                }
                hashBytes(hasher, 's', vectorStringSlice(vec, offset + i));
            }
        },
        .record => {
            const accessor = VectorAccessor(*Record){ .vector = vec };
            for (0..len) |i| {
                if (vec.nullable != 0 and vec.isNull(offset + i)) {
                    hasher.update(&.{0});
                    continue;
                }
                const rec = accessor.get(offset + i);
                if (@intFromPtr(rec) == 0) {
                    hasher.update(&.{0});
                } else {
                    hashObjectDepth(hasher, rec, depth);
                }
            }
        },
        .variant => {
            const accessor = VectorAccessor(u64){ .vector = vec };
            for (0..len) |i| {
                if (vec.nullable != 0 and vec.isNull(offset + i)) {
                    hasher.update(&.{0});
                    continue;
                }
                const bits = accessor.get(offset + i);
                if (bits == 0) {
                    hasher.update(&.{0});
                } else {
                    hashObjectDepth(hasher, ptrFromInt(*anyopaque, bits), depth);
                }
            }
        },
    }
}

pub fn valuesEqual(a: u64, b: u64) bool {
    return valuesEqualMode(a, b, .logical);
}

/// Equality used by scheduler cut-off. Logical operators intentionally ignore table presentation,
/// while reactive propagation must observe it so a style or display-order edit reaches readers.
pub fn reactiveValuesEqual(a: u64, b: u64) bool {
    return valuesEqualMode(a, b, .reactive);
}

pub const EqualityMode = enum { logical, reactive };

fn valuesEqualMode(a: u64, b: u64, mode: EqualityMode) bool {
    if (a == b) return true;
    if (a == 0 or b == 0) return false;
    if ((a & 1) != 0 or (b & 1) != 0) return false;
    return equalObject(ptrFromInt(*anyopaque, a), ptrFromInt(*anyopaque, b), mode);
}

pub fn compareValues(a: u64, b: u64) std.math.Order {
    if (a == 0 and b == 0) return .eq;
    if (a == 0) return .lt;
    if (b == 0) return .gt;
    if ((a & 1) == 1 or (b & 1) == 1) return compareVariantBits(a, b, 0);
    return compareObject(ptrFromInt(*anyopaque, a), ptrFromInt(*anyopaque, b), 0);
}

fn floatsEqual(a: f64, b: f64, mode: EqualityMode) bool {
    if (mode == .reactive and std.math.isNan(a) and std.math.isNan(b)) return true;
    return a == b;
}

fn elementsEqual(a: SeqRef, b: SeqRef, dt: DataType, mode: EqualityMode, depth: u16) bool {
    const a_null = a.vec.nullable != 0 and a.vec.isNull(a.idx);
    const b_null = b.vec.nullable != 0 and b.vec.isNull(b.idx);
    if (a_null or b_null) return a_null and b_null;
    return switch (dt) {
        .int64 => seqElement(i64, a) == seqElement(i64, b),
        .float64 => floatsEqual(seqElement(f64, a), seqElement(f64, b), mode),
        .decimal => decimal_mod.compare(@bitCast(seqElement(i64, a)), @bitCast(seqElement(i64, b))) == .eq,
        .boolean => seqElement(bool, a) == seqElement(bool, b),
        .string => std.mem.eql(u8, seqString(a), seqString(b)),
        .record => blk: {
            const ra = seqElement(*Record, a);
            const rb = seqElement(*Record, b);
            if (@intFromPtr(ra) == 0 or @intFromPtr(rb) == 0) break :blk @intFromPtr(ra) == @intFromPtr(rb);
            break :blk equalObjectDepth(ra, rb, mode, depth);
        },
        .variant => blk: {
            const va = seqElement(u64, a);
            const vb = seqElement(u64, b);
            if (va == 0 or vb == 0) break :blk va == vb;
            break :blk equalObjectDepth(ptrFromInt(*anyopaque, va), ptrFromInt(*anyopaque, vb), mode, depth);
        },
    };
}

fn elementsCompare(a: SeqRef, b: SeqRef, dt: DataType, depth: u16) std.math.Order {
    const a_null = a.vec.nullable != 0 and a.vec.isNull(a.idx);
    const b_null = b.vec.nullable != 0 and b.vec.isNull(b.idx);
    if (a_null and b_null) return .eq;
    if (a_null) return .lt;
    if (b_null) return .gt;
    return switch (dt) {
        .int64 => std.math.order(seqElement(i64, a), seqElement(i64, b)),
        .float64 => orderFloat(seqElement(f64, a), seqElement(f64, b)),
        .decimal => decimal_mod.compare(@bitCast(seqElement(i64, a)), @bitCast(seqElement(i64, b))),
        .boolean => std.math.order(@intFromBool(seqElement(bool, a)), @intFromBool(seqElement(bool, b))),
        .string => std.mem.order(u8, seqString(a), seqString(b)),
        .record => unreachable,
        .variant => compareVariantBits(seqElement(u64, a), seqElement(u64, b), depth),
    };
}

/// A stable total order for variant-backed kernels. The language need not expose ordering for
/// every payload type, but grouping, distinct, and joins still need equal variants to sort into
/// the same run. Tags order by their interned identity; same-tag scalar payloads use their native
/// order, while heap payloads use structural equality followed by structural hash as the ordering
/// key. The final address tie-break is only for unequal hash collisions within one evaluation.
fn compareVariantBits(start_a: u64, start_b: u64, depth: u16) std.math.Order {
    var a_bits = start_a;
    var b_bits = start_b;
    while (true) {
        if (a_bits == b_bits) return .eq;
        if (a_bits == 0 or b_bits == 0) return std.math.order(a_bits, b_bits);

        const a_tag: u32 = if ((a_bits & 1) == 1)
            @truncate(a_bits >> 1)
        else
            ptrFromInt(*Variant, a_bits).tag;
        const b_tag: u32 = if ((b_bits & 1) == 1)
            @truncate(b_bits >> 1)
        else
            ptrFromInt(*Variant, b_bits).tag;
        const tag_order = std.math.order(a_tag, b_tag);
        if (tag_order != .eq) return tag_order;

        const a_nullary = (a_bits & 1) == 1;
        const b_nullary = (b_bits & 1) == 1;
        if (a_nullary or b_nullary) return std.math.order(@intFromBool(a_nullary), @intFromBool(b_nullary));

        const a = ptrFromInt(*Variant, a_bits);
        const b = ptrFromInt(*Variant, b_bits);
        const a_payload_is_heap = a.payloadIsHeap();
        const b_payload_is_heap = b.payloadIsHeap();
        if (a_payload_is_heap != b_payload_is_heap) return std.math.order(@intFromBool(a_payload_is_heap), @intFromBool(b_payload_is_heap));
        if (a_payload_is_heap) {
            const a_payload = ptrFromInt(*anyopaque, a.payload);
            const b_payload = ptrFromInt(*anyopaque, b.payload);
            const a_type = @as(*ObjectHeader, @ptrCast(@alignCast(a_payload))).type_tag;
            const b_type = @as(*ObjectHeader, @ptrCast(@alignCast(b_payload))).type_tag;
            if (a_type != b_type) return std.math.order(@backingInt(a_type), @backingInt(b_type));
            if (a_type == .variant) {
                a_bits = a.payload;
                b_bits = b.payload;
                continue;
            }
            if (depth >= max_recursion_depth) return std.math.order(a.payload, b.payload);
            switch (a_type) {
                .string, .vector, .column => return compareObject(a_payload, b_payload, depth + 1),
                else => {},
            }
            if (equalObjectDepth(a_payload, b_payload, .logical, depth + 1)) return .eq;
            const hash_order = std.math.order(hashValue(a_payload), hashValue(b_payload));
            return if (hash_order != .eq) hash_order else std.math.order(a.payload, b.payload);
        }
        const a_scalar = if (a.payload_kind == .object) obj.SlotKind.bits else a.payload_kind;
        const b_scalar = if (b.payload_kind == .object) obj.SlotKind.bits else b.payload_kind;
        if (a_scalar != b_scalar) return std.math.order(@backingInt(a_scalar), @backingInt(b_scalar));
        return switch (a_scalar) {
            .float => orderFloat(@as(f64, @bitCast(a.payload)), @as(f64, @bitCast(b.payload))),
            .decimal => decimal_mod.compare(a.payload, b.payload),
            .bits, .object => std.math.order(@as(i64, @bitCast(a.payload)), @as(i64, @bitCast(b.payload))),
        };
    }
}

/// Orders element ia of va against element ib of vb (same data_type), exposed as the
/// primitive ordering relation used by table/query sort and grouping kernels.
pub fn compareElements(va: *const Vector, ia: usize, vb: *const Vector, ib: usize) std.math.Order {
    return elementsCompare(.{ .vec = @constCast(va), .idx = ia }, .{ .vec = @constCast(vb), .idx = ib }, va.data_type, 0);
}

pub fn equalElements(va: *const Vector, ia: usize, vb: *const Vector, ib: usize) bool {
    return elementsEqual(.{ .vec = @constCast(va), .idx = ia }, .{ .vec = @constCast(vb), .idx = ib }, va.data_type, .logical, 0);
}

pub fn equalObject(a_ptr: *anyopaque, b_ptr: *anyopaque, mode: EqualityMode) bool {
    return equalObjectDepth(a_ptr, b_ptr, mode, 0);
}

pub fn equalObjectDepth(start_a: *anyopaque, start_b: *anyopaque, mode: EqualityMode, depth: u16) bool {
    var a_ptr = start_a;
    var b_ptr = start_b;
    while (true) {
        if (@intFromPtr(a_ptr) & 1 == 1 or @intFromPtr(b_ptr) & 1 == 1) {
            return @intFromPtr(a_ptr) == @intFromPtr(b_ptr);
        }
        const a_header = @as(*ObjectHeader, @ptrCast(@alignCast(a_ptr)));
        const b_header = @as(*ObjectHeader, @ptrCast(@alignCast(b_ptr)));
        if (a_header.type_tag != b_header.type_tag) return false;
        if (a_header.type_tag == .variant) {
            const a_var = @as(*Variant, @ptrCast(@alignCast(a_header)));
            const b_var = @as(*Variant, @ptrCast(@alignCast(b_header)));
            if (a_var.tag != b_var.tag) return false;
            if (a_var.payloadIsHeap() != b_var.payloadIsHeap()) return false;
            if (a_var.payloadIsHeap()) {
                a_ptr = ptrFromInt(*anyopaque, a_var.payload);
                b_ptr = ptrFromInt(*anyopaque, b_var.payload);
                continue;
            }
            // A non-heap `.object` payload is an odd tagged nullary variant immediate, which
            // compares identically to a `.bits` payload from a nullary-only variant type.
            const a_scalar = if (a_var.payload_kind == .object) obj.SlotKind.bits else a_var.payload_kind;
            const b_scalar = if (b_var.payload_kind == .object) obj.SlotKind.bits else b_var.payload_kind;
            if (a_scalar != b_scalar) return false;
            return switch (a_scalar) {
                .float => floatsEqual(@bitCast(a_var.payload), @bitCast(b_var.payload), mode),
                .decimal => decimal_mod.compare(a_var.payload, b_var.payload) == .eq,
                .bits, .object => a_var.payload == b_var.payload,
            };
        }
        if (depth >= max_recursion_depth) return a_ptr == b_ptr;
        const next_depth = depth + 1;
        return switch (a_header.type_tag) {
            .string => {
                const a_str = @as(*StringObject, @ptrCast(@alignCast(a_header)));
                const b_str = @as(*StringObject, @ptrCast(@alignCast(b_header)));
                return std.mem.eql(u8, a_str.asSlice(), b_str.asSlice());
            },
            .closure => {
                const a_c = @as(*ClosureObject, @ptrCast(@alignCast(a_header)));
                const b_c = @as(*ClosureObject, @ptrCast(@alignCast(b_header)));
                if (a_c.proto != b_c.proto) return false;
                if (a_c.captures_len != b_c.captures_len) return false;
                const a_caps = a_c.capturesPtr()[0..a_c.captures_len];
                const b_caps = b_c.capturesPtr()[0..b_c.captures_len];
                for (a_caps, b_caps, 0..) |a_cap, b_cap, index| {
                    switch (a_c.captureKind(index)) {
                        .object => {
                            if ((a_cap == 0) != (b_cap == 0)) return false;
                            if (a_cap != 0 and !equalObjectDepth(
                                ptrFromInt(*anyopaque, a_cap),
                                ptrFromInt(*anyopaque, b_cap),
                                mode,
                                next_depth,
                            )) return false;
                        },
                        .float => if (!floatsEqual(@bitCast(a_cap), @bitCast(b_cap), mode)) return false,
                        .decimal => if (decimal_mod.compare(a_cap, b_cap) != .eq) return false,
                        .bits => if (a_cap != b_cap) return false,
                    }
                }
                return true;
            },
            .view => {
                const a = @as(*ViewObject, @ptrCast(@alignCast(a_header)));
                const b = @as(*ViewObject, @ptrCast(@alignCast(b_header)));
                if (a.mark != b.mark or a.count != b.count) return false;
                if (viewParamIsObject(a)) {
                    if ((a.param == 0) != (b.param == 0)) return false;
                    if (a.param != 0 and !equalObjectDepth(ptrFromInt(*anyopaque, a.param), ptrFromInt(*anyopaque, b.param), mode, next_depth)) return false;
                } else if (a.param != b.param) return false;
                if ((a.tags == 0) != (b.tags == 0)) return false;
                if (a.tags != 0 and !equalObjectDepth(ptrFromInt(*anyopaque, a.tags), ptrFromInt(*anyopaque, b.tags), mode, next_depth)) return false;
                for (a.items(), b.items()) |ia, ib| {
                    if (ia.kind != ib.kind) return false;
                    switch (@as(ViewItemKind, @fromBackingInt(ia.kind))) {
                        .span => if (ia.a != ib.a or ia.b != ib.b or ia.len != ib.len or !std.mem.eql(u8, ia.spanText(), ib.spanText())) return false,
                        .cell => if (ia.a != ib.a or ia.b != ib.b) return false,
                        .value => {
                            if (ia.b != ib.b or ia.holds != ib.holds) return false;
                            const held_a = ia.heldValue();
                            const held_b = ib.heldValue();
                            if (held_a != null and held_b != null) {
                                if (!equalObjectDepth(held_a.?, held_b.?, mode, next_depth)) return false;
                            } else if (ia.a != ib.a) return false;
                        },
                        .control => if (ia.origin != ib.origin or ia.len != ib.len) return false,
                        .string, .view => {
                            if ((ia.a == 0) != (ib.a == 0)) return false;
                            if (ia.a != 0 and !equalObjectDepth(ptrFromInt(*anyopaque, ia.a), ptrFromInt(*anyopaque, ib.a), mode, next_depth)) return false;
                        },
                        .object => {
                            if (ia.b != ib.b or ia.origin != ib.origin or ia.len != ib.len) return false;
                            if ((ia.a == 0) != (ib.a == 0)) return false;
                            if (ia.a != 0 and !equalObjectDepth(ptrFromInt(*anyopaque, ia.a), ptrFromInt(*anyopaque, ib.a), mode, next_depth)) return false;
                        },
                    }
                }
                return true;
            },
            .vector, .column => {
                var a_cur = SeqCursor.init(a_ptr);
                var b_cur = SeqCursor.init(b_ptr);
                if (a_cur.len() != b_cur.len()) return false;
                while (a_cur.next()) |a_ref| {
                    const b_ref = b_cur.next().?;
                    if (!elementsEqual(a_ref, b_ref, a_cur.data_type, mode, next_depth)) return false;
                }
                return true;
            },
            .variant => unreachable,
            .record => {
                const a_rec = @as(*Record, @ptrCast(@alignCast(a_header)));
                const b_rec = @as(*Record, @ptrCast(@alignCast(b_header)));
                const fields_len = a_rec.schema.fields_len;
                if (fields_len != b_rec.schema.fields_len) return false;
                const a_values = a_rec.valuesPtr();
                const b_values = b_rec.valuesPtr();
                for (0..fields_len) |i| {
                    const meta = a_rec.schema.fieldMeta(i);
                    if (meta.is_object) {
                        if (a_values[i].bits == 0 or b_values[i].bits == 0) {
                            if (a_values[i].bits != b_values[i].bits) return false;
                            continue;
                        }
                        if (!equalObjectDepth(a_values[i].asObject(), b_values[i].asObject(), mode, next_depth)) return false;
                    } else if (meta.dataType() == .decimal) {
                        if (decimal_mod.compare(a_values[i].bits, b_values[i].bits) != .eq) return false;
                    } else if (meta.dataType() == .float64) {
                        if (!floatsEqual(a_values[i].asFloat(), b_values[i].asFloat(), mode)) return false;
                    } else {
                        if (a_values[i].asInt() != b_values[i].asInt()) return false;
                    }
                }
                return true;
            },
            .table => {
                const a_tbl = @as(*Table, @ptrCast(@alignCast(a_header)));
                const b_tbl = @as(*Table, @ptrCast(@alignCast(b_header)));
                if (a_tbl.row_count != b_tbl.row_count) return false;
                if (mode == .reactive and (a_tbl.source.key_lineage != b_tbl.source.key_lineage or a_tbl.source.owner_lineage != b_tbl.source.owner_lineage)) return false;
                if (!equalObjectDepth(a_tbl.schema, b_tbl.schema, mode, next_depth)) return false;
                for (a_tbl.cols(), b_tbl.cols()) |ac, bc| {
                    if (mode == .reactive) {
                        const a_prog = if (ac.program) |p| p.asSlice() else "";
                        const b_prog = if (bc.program) |p| p.asSlice() else "";
                        if (!std.mem.eql(u8, a_prog, b_prog)) return false;
                    }
                    if (!equalObjectDepth(ac.data, bc.data, mode, next_depth)) return false;
                }
                return true;
            },
            .dict => {
                const a = @as(*const DictObject, @ptrCast(@alignCast(a_header)));
                const b = @as(*const DictObject, @ptrCast(@alignCast(b_header)));
                return DictObject.equalDepth(a, b, mode, next_depth);
            },
            .schema => {
                const a_sch = @as(*Schema, @ptrCast(@alignCast(a_header)));
                const b_sch = @as(*Schema, @ptrCast(@alignCast(b_header)));
                if (a_sch.fields_len != b_sch.fields_len) return false;
                if (mode == .reactive and !std.mem.eql(
                    u16,
                    a_sch.displayPtr()[0..a_sch.fields_len],
                    b_sch.displayPtr()[0..b_sch.fields_len],
                )) return false;
                const a_metas = a_sch.metaPtr();
                const b_metas = b_sch.metaPtr();
                for (0..a_sch.fields_len) |i| {
                    if (a_metas[i] != b_metas[i]) return false;
                    if (!std.mem.eql(u8, a_sch.fieldName(i), b_sch.fieldName(i))) return false;
                }
                return true;
            },
        };
    }
}

fn compareObject(a_ptr: *anyopaque, b_ptr: *anyopaque, depth: u16) std.math.Order {
    if (depth >= max_recursion_depth) return std.math.order(@intFromPtr(a_ptr), @intFromPtr(b_ptr));
    const a_header = @as(*ObjectHeader, @ptrCast(@alignCast(a_ptr)));
    switch (a_header.type_tag) {
        .string => {
            const a_str = @as(*StringObject, @ptrCast(@alignCast(a_header)));
            const b_str = @as(*StringObject, @ptrCast(@alignCast(b_ptr)));
            return std.mem.order(u8, a_str.asSlice(), b_str.asSlice());
        },
        .vector, .column => {
            var a_cur = SeqCursor.init(a_ptr);
            var b_cur = SeqCursor.init(b_ptr);
            while (a_cur.next()) |a_ref| {
                const b_ref = b_cur.next() orelse return .gt;
                const ord = elementsCompare(a_ref, b_ref, a_cur.data_type, depth + 1);
                if (ord != .eq) return ord;
            }
            return if (b_cur.next() != null) .lt else .eq;
        },
        .variant => return compareVariantBits(intFromPtr(a_ptr), intFromPtr(b_ptr), depth),
        else => unreachable,
    }
}

pub const PromoteMemo = std.AutoHashMap(usize, *anyopaque);
pub const PromoteError = std.mem.Allocator.Error || error{StackOverflow};

/// Deep-copies a fiber-owned value graph into durable objects. Already-durable sub-objects
/// are shared by reference instead of copied; the returned reference is owned by the caller.
pub fn promote(
    allocator: std.mem.Allocator,
    obj_ptr: *anyopaque,
    memo: *PromoteMemo,
) PromoteError!*anyopaque {
    return promoteDepth(allocator, obj_ptr, memo, 0);
}

pub fn promoteDepth(
    allocator: std.mem.Allocator,
    obj_ptr: *anyopaque,
    memo: *PromoteMemo,
    depth: u16,
) PromoteError!*anyopaque {
    std.debug.assert(!isFiberAllocator(allocator));
    if (@intFromPtr(obj_ptr) & 1 == 1) return obj_ptr;
    const header = @as(*ObjectHeader, @ptrCast(@alignCast(obj_ptr)));
    if (header.owner == .durable) {
        retain(obj_ptr);
        return obj_ptr;
    }
    if (memo.get(@intFromPtr(obj_ptr))) |existing| {
        retain(existing);
        return existing;
    }
    if (depth >= max_recursion_depth) return error.StackOverflow;
    const next_depth = depth + 1;

    const copy: *anyopaque = switch (header.type_tag) {
        .string => blk: {
            const str = @as(*StringObject, @ptrCast(@alignCast(header)));
            break :blk try StringObject.init(allocator, str.asSlice());
        },
        .variant => blk: {
            const v = @as(*Variant, @ptrCast(@alignCast(header)));
            var payload = v.payload;
            if (v.payloadIsHeap()) {
                payload = intFromPtr(try promoteDepth(allocator, ptrFromInt(*anyopaque, payload), memo, next_depth));
            }
            errdefer if (v.payloadIsHeap()) release(ptrFromInt(*anyopaque, payload), allocator);
            break :blk try Variant.init(allocator, v.tag, v.payload_kind, payload);
        },
        .closure => blk: {
            const cls = @as(*ClosureObject, @ptrCast(@alignCast(header)));
            const captures = try allocator.alloc(u64, cls.captures_len);
            defer allocator.free(captures);
            @memcpy(captures, cls.capturesPtr()[0..cls.captures_len]);
            var promoted: usize = 0;
            errdefer for (captures[0..promoted], 0..) |capture, i| {
                if (cls.captureIsObject(i) and isHeapBits(capture)) {
                    release(ptrFromInt(*anyopaque, capture), allocator);
                }
            };
            for (captures, 0..) |*capture, i| {
                if (cls.captureIsObject(i) and isHeapBits(capture.*)) {
                    capture.* = intFromPtr(try promoteDepth(allocator, ptrFromInt(*anyopaque, capture.*), memo, next_depth));
                }
                promoted = i + 1;
            }
            break :blk try ClosureObject.init(allocator, cls.proto, captures);
        },
        .schema => blk: {
            const sch = @as(*Schema, @ptrCast(@alignCast(header)));
            const size = sch.totalAllocationSize();
            const bytes = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(8), size);
            @memcpy(bytes[0..size], @as([*]const u8, @ptrCast(sch))[0..size]);
            const copy_sch = @as(*Schema, @ptrCast(@alignCast(bytes.ptr)));
            copy_sch.header.owner = .durable;
            copy_sch.header.refcount = 1;
            break :blk @as(*anyopaque, @ptrCast(copy_sch));
        },
        .vector => try promoteVector(allocator, @as(*Vector, @ptrCast(@alignCast(header))), memo, next_depth),
        .column => blk: {
            const col = @as(*Column, @ptrCast(@alignCast(header)));
            const chunks = try allocator.alloc(Chunk, col.chunks_len);
            defer allocator.free(chunks);
            var promoted: usize = 0;
            defer for (chunks[0..promoted]) |c| release(c.vec, allocator);
            for (col.chunks(), 0..) |chunk, i| {
                chunks[i] = .{
                    .vec = @as(*Vector, @ptrCast(@alignCast(try promoteDepth(allocator, chunk.vec, memo, next_depth)))),
                    .offset = chunk.offset,
                    .len = chunk.len,
                };
                promoted = i + 1;
            }
            break :blk try Column.initWithNullability(allocator, col.data_type, col.isNullable(), chunks);
        },
        .table => blk: {
            const tbl = @as(*Table, @ptrCast(@alignCast(header)));
            const schema = @as(*Schema, @ptrCast(@alignCast(try promoteDepth(allocator, tbl.schema, memo, next_depth))));
            defer release(schema, allocator);
            const row_keys = if (tbl.row_keys) |rk|
                @as(*Column, @ptrCast(@alignCast(try promoteDepth(allocator, rk, memo, next_depth))))
            else
                null;
            defer if (row_keys) |rk| release(rk, allocator);
            const src_cols = tbl.cols();
            const out_cols = try allocator.alloc(TableColumn, src_cols.len);
            defer allocator.free(out_cols);
            var n_cols: usize = 0;
            defer for (out_cols[0..n_cols]) |c| {
                release(c.data, allocator);
                if (c.program) |p| release(p, allocator);
            };
            for (src_cols, 0..) |src, i| {
                const data = @as(*Column, @ptrCast(@alignCast(try promoteDepth(allocator, src.data, memo, next_depth))));
                errdefer release(data, allocator);
                const program = if (src.program) |p|
                    @as(*StringObject, @ptrCast(@alignCast(try promoteDepth(allocator, p, memo, next_depth))))
                else
                    null;
                out_cols[i] = .{
                    .lineage = src.lineage,
                    .data = data,
                    .program = program,
                };
                n_cols = i + 1;
            }
            // A promoted table is the same value on another heap: its identity is unchanged.
            break :blk try Table.fromColumns(allocator, schema, tbl.row_count, out_cols, row_keys, tbl.source);
        },
        .dict => blk: {
            const dict = @as(*DictObject, @ptrCast(@alignCast(header)));
            break :blk try dict.promoteDictDepth(allocator, memo, next_depth);
        },
        .record => blk: {
            const rec = @as(*Record, @ptrCast(@alignCast(header)));
            const schema = @as(*Schema, @ptrCast(@alignCast(try promoteDepth(allocator, rec.schema, memo, next_depth))));
            defer release(schema, allocator);
            const values = try allocator.alloc(Value, rec.schema.fields_len);
            defer allocator.free(values);
            @memcpy(values, rec.valuesPtr()[0..rec.schema.fields_len]);
            var promoted: usize = 0;
            defer for (values[0..promoted], 0..) |value, i| {
                if (rec.schema.fieldIsObject(i) and isHeapBits(value.bits)) {
                    release(value.asObject(), allocator);
                }
            };
            for (values, 0..) |*value, i| {
                if (rec.schema.fieldIsObject(i) and isHeapBits(value.bits)) {
                    value.* = Value.fromObject(try promoteDepth(allocator, value.asObject(), memo, next_depth));
                }
                promoted = i + 1;
            }
            break :blk try Record.init(allocator, schema, values);
        },
        .view => blk: {
            const p = @as(*ViewObject, @ptrCast(@alignCast(header)));
            const new_items = try allocator.alloc(ViewItem, p.count);
            defer allocator.free(new_items);
            @memcpy(new_items, p.items());
            var promoted: usize = 0;
            errdefer for (new_items[0..promoted]) |item| {
                switch (@as(ViewItemKind, @fromBackingInt(item.kind))) {
                    .string, .view, .object => if (item.a != 0) release(ptrFromInt(*anyopaque, item.a), allocator),
                    .span => if (item.origin != 0) release(ptrFromInt(*anyopaque, item.origin), allocator),
                    .value => if (item.heldValue()) |held| release(held, allocator),
                    .cell, .control => {},
                }
            };
            for (new_items, 0..) |*item, i| {
                switch (@as(ViewItemKind, @fromBackingInt(item.kind))) {
                    .string, .view, .object => if (item.a != 0) {
                        item.a = intFromPtr(try promoteDepth(allocator, ptrFromInt(*anyopaque, item.a), memo, next_depth));
                    },
                    .span => if (item.origin != 0) {
                        item.origin = intFromPtr(try promoteDepth(allocator, ptrFromInt(*anyopaque, item.origin), memo, next_depth));
                    },
                    .value => if (item.heldValue()) |held| {
                        item.a = intFromPtr(try promoteDepth(allocator, held, memo, next_depth));
                    },
                    .cell, .control => {},
                }
                promoted = i + 1;
            }
            var param = p.param;
            const param_is_obj = viewParamIsObject(p) and param != 0;
            if (param_is_obj) {
                param = intFromPtr(try promoteDepth(allocator, ptrFromInt(*anyopaque, param), memo, next_depth));
            }
            errdefer if (param_is_obj) release(ptrFromInt(*anyopaque, param), allocator);
            const tags: u64 = if (p.tags != 0)
                intFromPtr(try promoteDepth(allocator, ptrFromInt(*anyopaque, p.tags), memo, next_depth))
            else
                0;
            errdefer if (tags != 0) release(ptrFromInt(*anyopaque, tags), allocator);
            const copy_view = try ViewObject.init(allocator, @fromBackingInt(p.mark), param, new_items);
            copy_view.tags = tags;
            break :blk copy_view;
        },
    };

    @as(*ObjectHeader, @ptrCast(@alignCast(copy))).memory_slot = page_memory.memorySlotFor(allocator);
    errdefer release(copy, allocator);
    try memo.put(@intFromPtr(obj_ptr), copy);
    return copy;
}

/// Computes the exact durable bytes in `target_slot` that would be freed if every reference in
/// `roots` were released. Tracks internal reference hits across the DAG so objects held only by
/// `roots` (e.g. both a cell's result and its write slot) count, while objects still retained by
/// external cells or views do not.
pub fn exclusiveBytes(allocator: std.mem.Allocator, roots: []const *anyopaque, target_slot: u16) usize {
    if (roots.len == 0 or target_slot == 0) return 0;
    var hits = std.AutoHashMap(usize, u32).init(allocator);
    defer hits.deinit();
    var ready: std.ArrayList(*anyopaque) = .empty;
    defer ready.deinit(allocator);

    const recordHit = struct {
        fn add(h: *std.AutoHashMap(usize, u32), q: *std.ArrayList(*anyopaque), a: std.mem.Allocator, ptr: *anyopaque) void {
            if (@intFromPtr(ptr) == 0 or (@intFromPtr(ptr) & 1) == 1) return;
            const hdr = @as(*const ObjectHeader, @ptrCast(@alignCast(ptr)));
            if (hdr.owner != .durable or hdr.refcount == immortal_refcount) return;
            const entry = h.getOrPut(@intFromPtr(ptr)) catch return;
            const count = if (entry.found_existing) entry.value_ptr.* + 1 else 1;
            entry.value_ptr.* = count;
            if (count == hdr.refcount) {
                q.append(a, ptr) catch return;
            }
        }
    }.add;

    for (roots) |root| recordHit(&hits, &ready, allocator, root);

    var bytes: usize = 0;
    while (ready.pop()) |ptr| {
        const hdr = @as(*ObjectHeader, @ptrCast(@alignCast(ptr)));
        if (hdr.memory_slot == target_slot) {
            bytes += objectOwnBytes(ptr);
        }
        switch (hdr.type_tag) {
            .string, .schema => {},
            .variant => {
                const v = @as(*const Variant, @ptrCast(@alignCast(hdr)));
                if (v.payloadIsHeap()) recordHit(&hits, &ready, allocator, ptrFromInt(*anyopaque, v.payload));
            },
            .closure => {
                const cls = @as(*ClosureObject, @ptrCast(@alignCast(hdr)));
                const captures = cls.capturesPtr();
                for (0..cls.captures_len) |i| {
                    if (cls.captureIsObject(i) and isHeapBits(captures[i])) {
                        recordHit(&hits, &ready, allocator, ptrFromInt(*anyopaque, captures[i]));
                    }
                }
            },
            .record => {
                const rec = @as(*Record, @ptrCast(@alignCast(hdr)));
                recordHit(&hits, &ready, allocator, rec.schema);
                const values = rec.valuesPtr();
                for (0..rec.schema.fields_len) |i| {
                    if (rec.schema.fieldIsObject(i) and isHeapBits(values[i].bits)) {
                        recordHit(&hits, &ready, allocator, values[i].asObject());
                    }
                }
            },
            .view => {
                const p = @as(*ViewObject, @ptrCast(@alignCast(hdr)));
                for (p.items()) |item| {
                    switch (@as(ViewItemKind, @fromBackingInt(item.kind))) {
                        .string, .view, .object => if (isHeapBits(item.a)) recordHit(&hits, &ready, allocator, ptrFromInt(*anyopaque, item.a)),
                        .span => if (isHeapBits(item.origin)) recordHit(&hits, &ready, allocator, ptrFromInt(*anyopaque, item.origin)),
                        .value => if (item.heldValue()) |held| recordHit(&hits, &ready, allocator, held),
                        .cell, .control => {},
                    }
                }
                if (viewParamIsObject(p) and isHeapBits(p.param)) recordHit(&hits, &ready, allocator, ptrFromInt(*anyopaque, p.param));
                if (isHeapBits(p.tags)) recordHit(&hits, &ready, allocator, ptrFromInt(*anyopaque, p.tags));
            },
            .dict => {
                const d = @as(*const DictObject, @ptrCast(@alignCast(hdr)));
                const key_nullable = d.key_nullable != 0;
                const val_nullable = d.val_nullable != 0;
                const ks = d.keys();
                const vs = d.vals();
                for (0..d.len) |i| {
                    if ((d.key_dt.isObject() or key_nullable) and isHeapBits(ks[i])) recordHit(&hits, &ready, allocator, ptrFromInt(*anyopaque, ks[i]));
                    if ((d.val_dt.isObject() or val_nullable) and isHeapBits(vs[i])) recordHit(&hits, &ready, allocator, ptrFromInt(*anyopaque, vs[i]));
                }
            },
            .vector => {
                const vec = @as(*Vector, @ptrCast(@alignCast(hdr)));
                switch (vec.encoding) {
                    .flat => {
                        if (vec.data_type == .record) {
                            const elems = vec.dataPtr(*Record);
                            for (elems[0..vec.len]) |elem| {
                                if (@intFromPtr(elem) != 0) recordHit(&hits, &ready, allocator, elem);
                            }
                        } else if (vec.data_type == .variant) {
                            const elems = vec.dataPtr(u64);
                            for (elems[0..vec.len]) |bits| {
                                if (isHeapBits(bits)) recordHit(&hits, &ready, allocator, ptrFromInt(*anyopaque, bits));
                            }
                        }
                    },
                    .constant => {
                        if ((vec.data_type == .string or vec.data_type == .record or vec.data_type == .variant) and
                            isHeapBits(vec.extra.constant.bits))
                        {
                            recordHit(&hits, &ready, allocator, vec.extra.constant.asObject());
                        }
                    },
                    .borrowed => recordHit(&hits, &ready, allocator, vec.extra.borrowed),
                }
            },
            .column => {
                const col = @as(*const Column, @ptrCast(@alignCast(hdr)));
                for (col.chunks()) |chunk| recordHit(&hits, &ready, allocator, chunk.vec);
            },
            .table => {
                const tbl = @as(*Table, @ptrCast(@alignCast(hdr)));
                recordHit(&hits, &ready, allocator, tbl.schema);
                if (tbl.row_keys) |rk| recordHit(&hits, &ready, allocator, rk);
                for (tbl.cols()) |c| {
                    recordHit(&hits, &ready, allocator, c.data);
                    if (c.program) |p| recordHit(&hits, &ready, allocator, p);
                }
            },
        }
    }
    return bytes;
}

fn objectOwnBytes(obj_ptr: *anyopaque) usize {
    const hdr = @as(*const ObjectHeader, @ptrCast(@alignCast(obj_ptr)));
    return switch (hdr.type_tag) {
        .string => @sizeOf(StringObject) + @as(*const StringObject, @ptrCast(@alignCast(hdr))).len,
        .variant => @sizeOf(Variant),
        .closure => @sizeOf(ClosureObject) + @as(*const ClosureObject, @ptrCast(@alignCast(hdr))).captures_len * @sizeOf(u64),
        .schema => @as(*const Schema, @ptrCast(@alignCast(hdr))).totalAllocationSize(),
        .record => @sizeOf(Record) + @as(usize, @as(*const Record, @ptrCast(@alignCast(hdr))).schema.fields_len) * @sizeOf(Value),
        .view => @sizeOf(ViewObject) + @as(usize, @as(*const ViewObject, @ptrCast(@alignCast(hdr))).count) * @sizeOf(ViewItem),
        .dict => blk: {
            const d = @as(*const DictObject, @ptrCast(@alignCast(hdr)));
            break :blk DictObject.totalBytes(d.len, d.bucketCap());
        },
        .vector => @as(*const Vector, @ptrCast(@alignCast(hdr))).totalAllocationSize(),
        .column => @sizeOf(Column) + @as(usize, @as(*const Column, @ptrCast(@alignCast(hdr))).chunks_len) * @sizeOf(Chunk),
        .table => @sizeOf(Table) + @as(usize, @as(*const Table, @ptrCast(@alignCast(hdr))).schema.fields_len) * @sizeOf(TableColumn),
    };
}

fn promoteVector(allocator: std.mem.Allocator, vec: *Vector, memo: *PromoteMemo, depth: u16) PromoteError!*Vector {
    const src = @as([*]const u8, @ptrCast(vec));
    const shrink_string_buf = vec.encoding == .flat and vec.data_type == .string and
        vec.extra.flat.string_buffer_used < vec.extra.flat.string_buffer_len;
    const alloc_bytes: []align(8) u8 = if (shrink_string_buf) blk: {
        // Trim unused geometric-growth headroom out of flat string vectors before committing
        // them to durable storage; StringView offsets stay valid since the prefix is unchanged.
        const used_len = vec.extra.flat.string_buffer_used;
        const payload_len = @as(usize, vec.len) * @sizeOf(StringView) + used_len;
        const prefix_end = @sizeOf(Vector) + payload_len;
        const dst_val_off = std.mem.alignForward(usize, prefix_end, 8);
        const val_bytes = if (vec.nullable != 0) Vector.validityByteLen(vec.len) else 0;
        const new_size = if (vec.nullable != 0) dst_val_off + val_bytes else prefix_end;
        const bytes = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(8), new_size);
        @memcpy(bytes[0..prefix_end], src[0..prefix_end]);
        if (val_bytes != 0) {
            const src_val_off = vec.validityOffset();
            @memcpy(bytes[dst_val_off..][0..val_bytes], src[src_val_off..][0..val_bytes]);
        }
        const shrunk = @as(*Vector, @ptrCast(@alignCast(bytes.ptr)));
        shrunk.extra.flat.string_buffer_len = used_len;
        break :blk bytes;
    } else blk: {
        const size = vec.totalAllocationSize();
        const bytes = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(8), size);
        @memcpy(bytes[0..size], src[0..size]);
        break :blk bytes;
    };
    errdefer allocator.free(alloc_bytes);
    const copy = @as(*Vector, @ptrCast(@alignCast(alloc_bytes.ptr)));
    copy.header.owner = .durable;
    copy.header.refcount = 1;

    switch (copy.encoding) {
        .flat => {
            if (copy.data_type == .record) {
                const elems = copy.dataPtr(*Record);
                var promoted: usize = 0;
                errdefer for (elems[0..promoted]) |elem| {
                    if (@intFromPtr(elem) != 0) release(elem, allocator);
                };
                for (elems[0..copy.len], 0..) |*elem, i| {
                    if (@intFromPtr(elem.*) != 0) {
                        elem.* = @as(*Record, @ptrCast(@alignCast(try promoteDepth(allocator, elem.*, memo, depth))));
                    }
                    promoted = i + 1;
                }
            } else if (copy.data_type == .variant) {
                const elems = copy.dataPtr(u64);
                var promoted: usize = 0;
                errdefer for (elems[0..promoted]) |bits| {
                    if (isHeapBits(bits)) release(ptrFromInt(*anyopaque, bits), allocator);
                };
                for (elems[0..copy.len], 0..) |*bits, i| {
                    if (isHeapBits(bits.*)) {
                        bits.* = intFromPtr(try promoteDepth(allocator, ptrFromInt(*anyopaque, bits.*), memo, depth));
                    }
                    promoted = i + 1;
                }
            }
        },
        .constant => {
            if ((copy.data_type == .string or copy.data_type == .record or copy.data_type == .variant) and
                isHeapBits(copy.extra.constant.bits))
            {
                copy.extra.constant = Value.fromObject(try promoteDepth(allocator, copy.extra.constant.asObject(), memo, depth));
            }
        },
        .borrowed => {
            const owner = try promoteDepth(allocator, copy.extra.borrowed, memo, depth);
            copy.extra.borrowed = @as(*ObjectHeader, @ptrCast(@alignCast(owner)));
        },
    }
    return copy;
}
