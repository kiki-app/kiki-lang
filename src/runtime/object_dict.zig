//! Immutable hash-indexed key-value dictionary object (`(dict k v)`).
//!
//! Entries are stored in insertion order in one contiguous allocation:
//! `[DictObject header][keys: len * u64][vals: len * u64][buckets: bucket_cap * u32]`.
//! Open addressing with power-of-2 buckets (load factor <= 50%) gives O(1) `get` and `has`,
//! while storing register-representation bits for both keys and values supports any value type
//! (scalars, strings, lists, tables, records, variants, optionals, and nested dicts).

const std = @import("std");
const obj = @import("object.zig");
const ops = @import("object_ops.zig");
const decimal = @import("decimal.zig");

const ObjectHeader = obj.ObjectHeader;
const DataType = obj.DataType;

/// Compact 4-byte storage descriptor for a `DictObject`, baked at construction time by
/// lowering so dictionary operations never consult `TypeTable` at runtime.
pub const DictMeta = struct {
    key_dt: DataType = .int64,
    key_nullable: bool = false,
    val_dt: DataType = .int64,
    val_nullable: bool = false,

    pub inline fn pack(self: DictMeta) u64 {
        return @as(u64, @backingInt(self.key_dt)) |
            (@as(u64, @intFromBool(self.key_nullable)) << 8) |
            (@as(u64, @backingInt(self.val_dt)) << 16) |
            (@as(u64, @intFromBool(self.val_nullable)) << 24);
    }

    pub inline fn unpack(bits: i64) DictMeta {
        const u: u64 = @bitCast(bits);
        return .{
            .key_dt = @fromBackingInt(@intCast(@as(u8, @truncate(u)))),
            .key_nullable = ((u >> 8) & 1) != 0,
            .val_dt = @fromBackingInt(@intCast(@as(u8, @truncate(u >> 16)))),
            .val_nullable = ((u >> 24) & 1) != 0,
        };
    }
};

pub const DictObject = struct {
    header: ObjectHeader,
    key_dt: DataType,
    key_nullable: u8,
    val_dt: DataType,
    val_nullable: u8,
    len: u32,
    bucket_mask: u32,

    const header_bytes: usize = std.mem.alignForward(usize, @sizeOf(DictObject), 8);

    pub inline fn meta(self: *const DictObject) DictMeta {
        return .{
            .key_dt = self.key_dt,
            .key_nullable = self.key_nullable != 0,
            .val_dt = self.val_dt,
            .val_nullable = self.val_nullable != 0,
        };
    }

    pub fn bucketCap(self: *const DictObject) usize {
        return if (self.len == 0) 0 else @as(usize, self.bucket_mask) + 1;
    }

    pub fn totalBytes(len: u32, bucket_cap: usize) usize {
        return header_bytes + @as(usize, len) * @sizeOf(u64) * 2 + bucket_cap * @sizeOf(u32);
    }

    pub fn keysPtr(self: *const DictObject) [*]u64 {
        const base: [*]u8 = @ptrCast(@constCast(self));
        return @ptrCast(@alignCast(base + header_bytes));
    }

    pub fn valsPtr(self: *const DictObject) [*]u64 {
        const base: [*]u8 = @ptrCast(@constCast(self));
        return @ptrCast(@alignCast(base + header_bytes + @as(usize, self.len) * @sizeOf(u64)));
    }

    pub fn bucketsPtr(self: *const DictObject) [*]u32 {
        const base: [*]u8 = @ptrCast(@constCast(self));
        return @ptrCast(@alignCast(base + header_bytes + @as(usize, self.len) * @sizeOf(u64) * 2));
    }

    pub fn keys(self: *const DictObject) []const u64 {
        return self.keysPtr()[0..self.len];
    }

    pub fn vals(self: *const DictObject) []const u64 {
        return self.valsPtr()[0..self.len];
    }

    fn allocRaw(
        allocator: std.mem.Allocator,
        m: DictMeta,
        len: u32,
    ) !*DictObject {
        const bucket_cap: usize = if (len == 0) 0 else nextPow2(@max(@as(usize, 4), @as(usize, len) * 2));
        const bytes = totalBytes(len, bucket_cap);
        const mem = try allocator.alignedAlloc(u8, .@"8", bytes);
        const self: *DictObject = @ptrCast(@alignCast(mem.ptr));
        self.* = .{
            .header = .{
                .type_tag = .dict,
                .owner = obj.ownerFor(allocator),
                .refcount = 1,
            },
            .key_dt = m.key_dt,
            .key_nullable = @intFromBool(m.key_nullable),
            .val_dt = m.val_dt,
            .val_nullable = @intFromBool(m.val_nullable),
            .len = len,
            .bucket_mask = if (bucket_cap == 0) 0 else @intCast(bucket_cap - 1),
        };
        if (bucket_cap > 0) @memset(self.bucketsPtr()[0..bucket_cap], 0);
        return self;
    }

    pub fn initEmpty(allocator: std.mem.Allocator, m: DictMeta) !*DictObject {
        return allocRaw(allocator, m, 0);
    }

    /// Builds a dict from parallel key/value register slices. Duplicate keys keep the last value
    /// in first-seen key order. Borrows all inputs and retains heap objects for the new dict.
    pub fn fromPairs(
        allocator: std.mem.Allocator,
        m: DictMeta,
        in_keys: []const u64,
        in_vals: []const u64,
    ) !*DictObject {
        const n = @min(in_keys.len, in_vals.len);
        if (n == 0) return initEmpty(allocator, m);

        // Deduplicate keys in a single O(n) pass using a temporary open-addressing index.
        const cap = nextPow2(@max(@as(usize, 4), n * 2));
        const mask = cap - 1;
        const tmp_buckets = try allocator.alloc(u32, cap);
        defer allocator.free(tmp_buckets);
        @memset(tmp_buckets, 0);

        var out_keys: std.ArrayList(u64) = .empty;
        defer out_keys.deinit(allocator);
        var out_vals: std.ArrayList(u64) = .empty;
        defer out_vals.deinit(allocator);
        try out_keys.ensureTotalCapacity(allocator, n);
        try out_vals.ensureTotalCapacity(allocator, n);

        for (0..n) |i| {
            const k = in_keys[i];
            const v = in_vals[i];
            const h = hashKey(m.key_dt, m.key_nullable, k);
            var slot: usize = @intCast(h & mask);
            var existing: ?usize = null;
            while (tmp_buckets[slot] != 0) : (slot = (slot + 1) & mask) {
                const idx = tmp_buckets[slot] - 1;
                if (keysEqual(m.key_dt, m.key_nullable, out_keys.items[idx], k)) {
                    existing = idx;
                    break;
                }
            }
            if (existing) |idx| {
                out_vals.items[idx] = v;
            } else {
                const idx: u32 = @intCast(out_keys.items.len);
                out_keys.appendAssumeCapacity(k);
                out_vals.appendAssumeCapacity(v);
                tmp_buckets[slot] = idx + 1;
            }
        }

        const dict = try allocRaw(allocator, m, @intCast(out_keys.items.len));
        const dk = dict.keysPtr();
        const dv = dict.valsPtr();
        for (out_keys.items, out_vals.items, 0..) |k, v, i| {
            retainRegister(allocator, m.key_dt, m.key_nullable, k);
            retainRegister(allocator, m.val_dt, m.val_nullable, v);
            dk[i] = k;
            dv[i] = v;
        }
        dict.rebuildIndex();
        return dict;
    }

    pub fn rebuildIndex(self: *DictObject) void {
        const cap = self.bucketCap();
        if (cap == 0) return;
        const buckets = self.bucketsPtr()[0..cap];
        @memset(buckets, 0);
        const mask = self.bucket_mask;
        const ks = self.keys();
        const key_nullable = self.key_nullable != 0;
        for (ks, 0..) |k, i| {
            var slot: usize = @intCast(hashKey(self.key_dt, key_nullable, k) & mask);
            while (buckets[slot] != 0) : (slot = (slot + 1) & mask) {}
            buckets[slot] = @intCast(i + 1);
        }
    }

    pub fn lookup(self: *const DictObject, key_bits: u64) ?usize {
        if (self.len == 0) return null;
        const mask = self.bucket_mask;
        const buckets = self.bucketsPtr();
        const ks = self.keys();
        const key_nullable = self.key_nullable != 0;
        var slot: usize = @intCast(hashKey(self.key_dt, key_nullable, key_bits) & mask);
        while (buckets[slot] != 0) : (slot = (slot + 1) & mask) {
            const idx = buckets[slot] - 1;
            if (keysEqual(self.key_dt, key_nullable, ks[idx], key_bits)) return idx;
        }
        return null;
    }

    pub fn get(self: *const DictObject, key_bits: u64) ?u64 {
        const idx = self.lookup(key_bits) orelse return null;
        return self.vals()[idx];
    }

    pub fn set(
        self: *const DictObject,
        allocator: std.mem.Allocator,
        key_bits: u64,
        val_bits: u64,
    ) !*DictObject {
        const m = self.meta();
        const existing = if (self.len > 0) self.lookup(key_bits) else null;
        const new_len: u32 = if (existing != null) self.len else self.len + 1;
        const out = try allocRaw(allocator, m, new_len);
        const ok = out.keysPtr();
        const ov = out.valsPtr();
        const sk = self.keys();
        const sv = self.vals();
        for (0..self.len) |i| {
            if (existing != null and existing.? == i) {
                retainRegister(allocator, m.key_dt, m.key_nullable, sk[i]);
                retainRegister(allocator, m.val_dt, m.val_nullable, val_bits);
                ok[i] = sk[i];
                ov[i] = val_bits;
            } else {
                retainRegister(allocator, m.key_dt, m.key_nullable, sk[i]);
                retainRegister(allocator, m.val_dt, m.val_nullable, sv[i]);
                ok[i] = sk[i];
                ov[i] = sv[i];
            }
        }
        if (existing == null) {
            retainRegister(allocator, m.key_dt, m.key_nullable, key_bits);
            retainRegister(allocator, m.val_dt, m.val_nullable, val_bits);
            ok[self.len] = key_bits;
            ov[self.len] = val_bits;
        }
        out.rebuildIndex();
        return out;
    }

    pub fn remove(
        self: *DictObject,
        allocator: std.mem.Allocator,
        key_bits: u64,
    ) !*DictObject {
        const target = self.lookup(key_bits) orelse {
            obj.retainFor(allocator, self);
            return self;
        };
        const m = self.meta();
        const out = try allocRaw(allocator, m, self.len - 1);
        const ok = out.keysPtr();
        const ov = out.valsPtr();
        const sk = self.keys();
        const sv = self.vals();
        var dst: usize = 0;
        for (0..self.len) |i| {
            if (i == target) continue;
            retainRegister(allocator, m.key_dt, m.key_nullable, sk[i]);
            retainRegister(allocator, m.val_dt, m.val_nullable, sv[i]);
            ok[dst] = sk[i];
            ov[dst] = sv[i];
            dst += 1;
        }
        out.rebuildIndex();
        return out;
    }

    pub fn merge(
        self: *const DictObject,
        other: *const DictObject,
        allocator: std.mem.Allocator,
    ) !*DictObject {
        const m = self.meta();
        if (self.len == 0 and other.len == 0) return initEmpty(allocator, m);
        const total = @as(usize, self.len) + @as(usize, other.len);
        const combined_k = try allocator.alloc(u64, total);
        defer allocator.free(combined_k);
        const combined_v = try allocator.alloc(u64, total);
        defer allocator.free(combined_v);
        @memcpy(combined_k[0..self.len], self.keys());
        @memcpy(combined_v[0..self.len], self.vals());
        @memcpy(combined_k[self.len..total], other.keys());
        @memcpy(combined_v[self.len..total], other.vals());
        return fromPairs(allocator, m, combined_k, combined_v);
    }

    pub fn deinit(self: *DictObject, allocator: std.mem.Allocator) void {
        const m = self.meta();
        const ks = self.keys();
        const vs = self.vals();
        for (0..self.len) |i| {
            releaseRegister(allocator, m.key_dt, m.key_nullable, ks[i]);
            releaseRegister(allocator, m.val_dt, m.val_nullable, vs[i]);
        }
        const bytes = totalBytes(self.len, self.bucketCap());
        const ptr: [*]align(8) u8 = @ptrCast(@alignCast(self));
        allocator.free(ptr[0..bytes]);
    }

    pub fn promoteDictDepth(
        self: *DictObject,
        allocator: std.mem.Allocator,
        memo: *ops.PromoteMemo,
        depth: u16,
    ) ops.PromoteError!*DictObject {
        const m = self.meta();
        const out = try allocRaw(allocator, m, self.len);
        var built: usize = 0;
        errdefer {
            const ok = out.keysPtr();
            const ov = out.valsPtr();
            for (0..built) |i| {
                releaseRegister(allocator, m.key_dt, m.key_nullable, ok[i]);
                releaseRegister(allocator, m.val_dt, m.val_nullable, ov[i]);
            }
            const bytes = totalBytes(out.len, out.bucketCap());
            const ptr: [*]align(8) u8 = @ptrCast(@alignCast(out));
            allocator.free(ptr[0..bytes]);
        }
        const ok = out.keysPtr();
        const ov = out.valsPtr();
        const sk = self.keys();
        const sv = self.vals();
        for (0..self.len) |i| {
            ok[i] = try promoteRegister(allocator, m.key_dt, m.key_nullable, sk[i], memo, depth);
            ov[i] = try promoteRegister(allocator, m.val_dt, m.val_nullable, sv[i], memo, depth);
            built = i + 1;
        }
        out.rebuildIndex();
        return out;
    }

    pub fn equalDepth(a: *const DictObject, b: *const DictObject, mode: ops.EqualityMode, depth: u16) bool {
        if (a.len != b.len) return false;
        if (a.len == 0) return true;
        if (a.key_dt != b.key_dt or a.key_nullable != b.key_nullable or a.val_dt != b.val_dt or a.val_nullable != b.val_nullable) return false;
        const val_nullable = a.val_nullable != 0;
        const ak = a.keys();
        const av = a.vals();
        for (0..a.len) |i| {
            const bv = b.get(ak[i]) orelse return false;
            if (!registerValuesEqual(a.val_dt, val_nullable, av[i], bv, mode, depth)) return false;
        }
        return true;
    }

    pub fn hashIntoDepth(self: *const DictObject, hasher: *std.hash.Wyhash, depth: u16) void {
        hasher.update(&.{'D'});
        hasher.update(std.mem.asBytes(&self.len));
        // Order-independent combine so equal dicts with different insertion orders hash identically.
        var combined: u64 = 0;
        const m = self.meta();
        const ks = self.keys();
        const vs = self.vals();
        for (0..self.len) |i| {
            var entry_h = std.hash.Wyhash.init(0);
            const kh = hashKey(m.key_dt, m.key_nullable, ks[i]);
            entry_h.update(std.mem.asBytes(&kh));
            hashRegisterValue(&entry_h, m.val_dt, m.val_nullable, vs[i], depth);
            combined ^= entry_h.final();
        }
        hasher.update(std.mem.asBytes(&combined));
    }
};

fn nextPow2(n: usize) usize {
    return std.math.ceilPowerOfTwo(usize, n) catch unreachable;
}

pub fn isObjectRegister(dt: DataType, nullable: bool, bits: u64) bool {
    if (bits == 0 or (bits & 1) != 0) return false;
    return nullable or dt == .string or dt == .record or dt == .variant;
}

pub fn retainRegister(allocator: std.mem.Allocator, dt: DataType, nullable: bool, bits: u64) void {
    if (isObjectRegister(dt, nullable, bits)) {
        obj.retainFor(allocator, obj.ptrFromInt(*anyopaque, bits));
    }
}

pub fn releaseRegister(allocator: std.mem.Allocator, dt: DataType, nullable: bool, bits: u64) void {
    if (isObjectRegister(dt, nullable, bits)) {
        obj.release(obj.ptrFromInt(*anyopaque, bits), allocator);
    }
}

fn promoteRegister(
    allocator: std.mem.Allocator,
    dt: DataType,
    nullable: bool,
    bits: u64,
    memo: *ops.PromoteMemo,
    depth: u16,
) ops.PromoteError!u64 {
    if (!isObjectRegister(dt, nullable, bits)) return bits;
    const promoted = try ops.promoteDepth(allocator, obj.ptrFromInt(*anyopaque, bits), memo, depth);
    return obj.intFromPtr(promoted);
}

pub fn hashKey(dt: DataType, nullable: bool, bits: u64) u64 {
    if (nullable) {
        if (bits == 0 or (bits & 1) != 0) return std.hash.Wyhash.hash(0, std.mem.asBytes(&bits));
        var h = std.hash.Wyhash.init(0);
        ops.hashObject(&h, obj.ptrFromInt(*anyopaque, bits));
        return h.final();
    }
    return switch (dt) {
        .int64, .boolean => std.hash.Wyhash.hash(0, std.mem.asBytes(&bits)),
        .decimal => blk: {
            const norm = decimal.normalize(bits);
            break :blk std.hash.Wyhash.hash(0, std.mem.asBytes(&norm));
        },
        .float64 => blk: {
            const f: f64 = @bitCast(bits);
            const key: u64 = if (f == 0) 0 else bits;
            break :blk std.hash.Wyhash.hash(0, std.mem.asBytes(&key));
        },
        .string => blk: {
            if (bits == 0) break :blk 0;
            const s = obj.ptrFromInt(*const obj.StringObject, bits);
            break :blk std.hash.Wyhash.hash(0, s.asSlice());
        },
        .record, .variant => blk: {
            if (bits == 0 or (bits & 1) != 0) break :blk std.hash.Wyhash.hash(0, std.mem.asBytes(&bits));
            var h = std.hash.Wyhash.init(0);
            ops.hashObject(&h, obj.ptrFromInt(*anyopaque, bits));
            break :blk h.final();
        },
    };
}

pub fn keysEqual(dt: DataType, nullable: bool, a: u64, b: u64) bool {
    return registerValuesEqual(dt, nullable, a, b, .logical, 0);
}

fn registerValuesEqual(dt: DataType, nullable: bool, a: u64, b: u64, mode: ops.EqualityMode, depth: u16) bool {
    if (nullable) {
        if (a == 0 or b == 0) return a == b;
        return ops.equalObjectDepth(obj.ptrFromInt(*anyopaque, a), obj.ptrFromInt(*anyopaque, b), mode, depth);
    }
    return switch (dt) {
        .int64, .boolean => a == b,
        .decimal => decimal.compare(a, b) == .eq,
        .float64 => @as(f64, @bitCast(a)) == @as(f64, @bitCast(b)),
        .string => blk: {
            if (a == b) break :blk true;
            if (a == 0 or b == 0) break :blk false;
            const sa = obj.ptrFromInt(*const obj.StringObject, a);
            const sb = obj.ptrFromInt(*const obj.StringObject, b);
            break :blk std.mem.eql(u8, sa.asSlice(), sb.asSlice());
        },
        .record, .variant => blk: {
            if (a == b) break :blk true;
            if (a == 0 or b == 0) break :blk false;
            if ((a & 1) != 0 or (b & 1) != 0) break :blk a == b;
            break :blk ops.equalObjectDepth(obj.ptrFromInt(*anyopaque, a), obj.ptrFromInt(*anyopaque, b), mode, depth);
        },
    };
}

fn hashRegisterValue(hasher: *std.hash.Wyhash, dt: DataType, nullable: bool, bits: u64, depth: u16) void {
    if (isObjectRegister(dt, nullable, bits)) {
        ops.hashObjectDepth(hasher, obj.ptrFromInt(*anyopaque, bits), depth);
        return;
    }
    const h = hashKey(dt, nullable, bits);
    hasher.update(std.mem.asBytes(&h));
}
