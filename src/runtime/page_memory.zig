//! Per-page runtime memory accounting and limit enforcement.
//!
//! Tracks `arena_used` (live fiber arenas and stacks) plus `committed_used` (live promoted
//! durable objects and task output) against `page_memory_limit` (default 512 MiB). Durable
//! allocations use the host allocator directly via `CountingAllocator` so external retainers
//! can free them without vtable mismatch; `MemoryLedger` keeps per-page counters alive until
//! every external retainer (`RuntimeTableView`) has released its objects.

const std = @import("std");

/// Default per-page memory cap (512 MiB).
pub const default_limit: usize = 512 * 1024 * 1024;

pub const PageMemory = struct {
    child: std.mem.Allocator,
    limit: *const ?usize,
    slot: u16 = 0,
    arena_used: usize = 0,
    committed_used: usize = 0,

    pub fn arenaAllocator(self: *PageMemory) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = arenaAlloc,
                .resize = arenaResize,
                .remap = arenaRemap,
                .free = arenaFree,
            },
        };
    }

    /// Allocator for durable page-owned byte buffers (e.g. accumulated `!stdout` task output),
    /// counted in `committed_used` and bounded against `totalUsed() <= limit`.
    pub fn durableBufferAllocator(self: *PageMemory) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = bufferAlloc,
                .resize = bufferResize,
                .remap = bufferRemap,
                .free = bufferFree,
            },
        };
    }

    pub fn totalUsed(self: *const PageMemory) usize {
        return self.arena_used +| self.committed_used;
    }

    fn fits(self: *const PageMemory, extra: usize) bool {
        const cap = self.limit.* orelse return true;
        const used = self.totalUsed();
        return used <= cap and extra <= cap - used;
    }

    /// Whether committing `extra` additional durable bytes while replacing `replacing` previously
    /// committed bytes stays within the page memory limit. Checked against `committed_used` (not
    /// `totalUsed`) because the committing fiber's arena is freed immediately at the end of commit.
    pub fn fitsCommitted(self: *const PageMemory, extra: usize, replacing: usize) bool {
        const cap = self.limit.* orelse return true;
        const base = self.committed_used -| replacing;
        return base <= cap and extra <= cap - base;
    }

    fn arenaAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *PageMemory = @ptrCast(@alignCast(ctx));
        if (!self.fits(len)) return null;
        const out = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.arena_used += len;
        return out;
    }

    fn arenaResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *PageMemory = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.fits(new_len - memory.len)) return false;
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.arena_used = self.arena_used - memory.len + new_len;
        return true;
    }

    fn arenaRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *PageMemory = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.fits(new_len - memory.len)) return null;
        const out = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.arena_used = self.arena_used - memory.len + new_len;
        return out;
    }

    fn arenaFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *PageMemory = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        self.arena_used -= memory.len;
    }

    fn bufferAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *PageMemory = @ptrCast(@alignCast(ctx));
        if (!self.fits(len)) return null;
        const out = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.committed_used += len;
        return out;
    }

    fn bufferResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *PageMemory = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.fits(new_len - memory.len)) return false;
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.committed_used = self.committed_used - memory.len + new_len;
        return true;
    }

    fn bufferRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *PageMemory = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.fits(new_len - memory.len)) return null;
        const out = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.committed_used = self.committed_used - memory.len + new_len;
        return out;
    }

    fn bufferFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *PageMemory = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        self.committed_used -= memory.len;
    }
};

/// Refcounted table of `PageMemory` slots indexed by 1-based `ObjectHeader.memory_slot`.
/// Retained by external holders (`RuntimeTableView`) so durable object destruction decrements
/// the originating page's `committed_used` accurately even across cell edits or shutdown order.
pub const MemoryLedger = struct {
    child: std.mem.Allocator,
    refcount: usize = 1,
    limit: ?usize = default_limit,
    slots: std.ArrayList(*PageMemory) = .empty,

    pub fn create(child: std.mem.Allocator, limit: ?usize) !*MemoryLedger {
        const self = try child.create(MemoryLedger);
        self.* = .{ .child = child, .limit = limit };
        return self;
    }

    pub fn retain(self: *MemoryLedger) void {
        self.refcount += 1;
    }

    pub fn release(self: *MemoryLedger) void {
        std.debug.assert(self.refcount > 0);
        self.refcount -= 1;
        if (self.refcount != 0) return;
        for (self.slots.items) |pm| {
            std.debug.assert(pm.arena_used == 0);
            std.debug.assert(pm.committed_used == 0);
            self.child.destroy(pm);
        }
        self.slots.deinit(self.child);
        self.child.destroy(self);
    }

    pub fn addPage(self: *MemoryLedger) !*PageMemory {
        const next_index = self.slots.items.len + 1;
        const slot_id: u16 = std.math.cast(u16, next_index) orelse return error.OutOfMemory;
        const pm = try self.child.create(PageMemory);
        errdefer self.child.destroy(pm);
        pm.* = .{
            .child = self.child,
            .limit = &self.limit,
            .slot = slot_id,
        };
        try self.slots.append(self.child, pm);
        return pm;
    }

    pub fn slotPtr(self: *const MemoryLedger, memory_slot: u16) ?*PageMemory {
        if (memory_slot == 0) return null;
        const index: usize = memory_slot - 1;
        if (index >= self.slots.items.len) return null;
        return self.slots.items[index];
    }
};

/// Transparent pass-through allocator that tracks durable allocations and enforces
/// `page_memory_limit`. When attached to a `PageMemory`, updates `pm.committed_used` live on
/// every alloc/free so partial promotion rollbacks and multi-slot commits stay exact.
/// Returned pointers belong directly to `child` and must be freed with `child`.
pub const CountingAllocator = struct {
    child: std.mem.Allocator,
    used: usize = 0,
    page_memory: ?*PageMemory = null,
    replacing: usize = 0,

    pub fn init(child: std.mem.Allocator) CountingAllocator {
        return .{ .child = child };
    }

    pub fn initBounded(
        child: std.mem.Allocator,
        page_memory: *PageMemory,
        replacing: usize,
    ) CountingAllocator {
        return .{
            .child = child,
            .page_memory = page_memory,
            .replacing = replacing,
        };
    }

    pub fn memorySlot(self: *const CountingAllocator) u16 {
        return if (self.page_memory) |pm| pm.slot else 0;
    }

    fn fitsExtra(self: *const CountingAllocator, extra: usize) bool {
        const pm = self.page_memory orelse return true;
        return pm.fitsCommitted(extra, self.replacing);
    }

    pub fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &counting_vtable,
        };
    }

    const counting_vtable: std.mem.Allocator.VTable = .{
        .alloc = countAlloc,
        .resize = countResize,
        .remap = countRemap,
        .free = countFree,
    };

    fn countAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.fitsExtra(len)) return null;
        const out = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.used += len;
        if (self.page_memory) |pm| pm.committed_used += len;
        return out;
    }

    fn countResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.fitsExtra(new_len - memory.len)) return false;
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.used = self.used - memory.len + new_len;
        if (self.page_memory) |pm| pm.committed_used = pm.committed_used - memory.len + new_len;
        return true;
    }

    fn countRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.fitsExtra(new_len - memory.len)) return null;
        const out = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.used = self.used - memory.len + new_len;
        if (self.page_memory) |pm| pm.committed_used = pm.committed_used - memory.len + new_len;
        return out;
    }

    fn countFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        self.used -= memory.len;
        if (self.page_memory) |pm| pm.committed_used -= memory.len;
    }
};

/// Returns the `PageMemory.slot` stamped by `CountingAllocator`, or 0 for untracked allocators.
pub inline fn memorySlotFor(a: std.mem.Allocator) u16 {
    if (a.vtable != &CountingAllocator.counting_vtable) return 0;
    const counter: *const CountingAllocator = @ptrCast(@alignCast(a.ptr));
    return counter.memorySlot();
}

/// Pass-through release allocator used by `destroyObject` to subtract freed durable bytes from
/// the owning `PageMemory.committed_used`.
pub const ReleaseCounter = struct {
    child: std.mem.Allocator,
    page_memory: *PageMemory,

    pub fn allocator(self: *ReleaseCounter) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = relAlloc,
                .resize = relResize,
                .remap = relRemap,
                .free = relFree,
            },
        };
    }

    fn relAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *ReleaseCounter = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn relResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *ReleaseCounter = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn relRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *ReleaseCounter = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn relFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *ReleaseCounter = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        self.page_memory.committed_used -= memory.len;
    }
};

test "PageMemory bounds arena allocations against live arena plus committed bytes" {
    var limit: ?usize = 100;
    var pm: PageMemory = .{ .child = std.testing.allocator, .limit = &limit, .committed_used = 30 };
    const a = pm.arenaAllocator();

    const first = try a.alloc(u8, 60);
    try std.testing.expectEqual(@as(usize, 60), pm.arena_used);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 11));

    a.free(first);
    try std.testing.expectEqual(@as(usize, 0), pm.arena_used);

    const second = try a.alloc(u8, 70);
    defer a.free(second);
    try std.testing.expectEqual(@as(usize, 100), pm.totalUsed());
}

test "CountingAllocator tracks net surviving bytes while delegating ownership to child" {
    var counter = CountingAllocator.init(std.testing.allocator);
    const a = counter.allocator();

    const temp = try a.alloc(u8, 48);
    const kept = try a.alloc(u8, 32);
    a.free(temp);

    try std.testing.expectEqual(@as(usize, 32), counter.used);
    // Surviving allocations free directly on the child allocator.
    std.testing.allocator.free(kept);
}

test "CountingAllocator.initBounded enforces page limit and updates committed_used live" {
    const ledger = try MemoryLedger.create(std.testing.allocator, 100);
    defer ledger.release();
    const pm = try ledger.addPage();
    pm.committed_used = 80;

    // Without replacement, only 20 bytes remain.
    var c1 = CountingAllocator.initBounded(std.testing.allocator, pm, 0);
    try std.testing.expectEqual(pm.slot, memorySlotFor(c1.allocator()));
    try std.testing.expectError(error.OutOfMemory, c1.allocator().alloc(u8, 21));
    const ok = try c1.allocator().alloc(u8, 20);
    try std.testing.expectEqual(@as(usize, 100), pm.committed_used);

    var rc: ReleaseCounter = .{ .child = std.testing.allocator, .page_memory = pm };
    rc.allocator().free(ok);
    try std.testing.expectEqual(@as(usize, 80), pm.committed_used);

    // Replacing 50 of the 80 committed bytes frees room for 70 bytes.
    var c2 = CountingAllocator.initBounded(std.testing.allocator, pm, 50);
    const rep = try c2.allocator().alloc(u8, 70);
    try std.testing.expectEqual(@as(usize, 150), pm.committed_used);
    try std.testing.expectError(error.OutOfMemory, c2.allocator().alloc(u8, 1));
    rc.allocator().free(rep);
    pm.committed_used = 0;
}
