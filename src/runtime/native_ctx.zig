//! Narrow execution context passed to native functions and batch evaluation.
//!
//! Keeps `native.zig`, `native_*.zig`, and `vm_batch.zig` strictly below `vm.zig`.

const std = @import("std");
const type_table = @import("type_table.zig");
const vm_fiber = @import("vm_fiber.zig");

pub const NativeContext = struct {
    allocator: std.mem.Allocator,
    active_fiber: ?*vm_fiber.Fiber = null,
    /// Set by a native core that performs an effect (via `raise`); the call-native handler
    /// reads it after the core returns and suspends to the nearest handler. Cleared around
    /// every native call, so it only ever names the effect of the call in flight.
    pending_effect: ?struct { effect_id: u64, payload: u64 } = null,
    /// Optional detail recorded by a failing native core before returning `error.NativeFailed`.
    pending_failure: ?[]u8 = null,
    /// Type table used by show/chart/dict/presentation natives; set by the scheduler.
    types: ?*const type_table.Table = null,
    /// Borrowed view of the VM's committed slot table, used by batch `.load-slot`.
    slots: []const vm_fiber.Slot = &.{},

    pub fn deinit(self: *NativeContext) void {
        if (self.pending_failure) |old| self.allocator.free(old);
        self.pending_failure = null;
    }

    /// Performs an effect from inside a native core: the in-flight call-native suspends to the
    /// nearest handler, and the value the handler resumes with becomes this native's result.
    pub fn raise(self: *NativeContext, effect_id: u64, payload: u64) void {
        self.pending_effect = .{ .effect_id = effect_id, .payload = payload };
    }

    /// Records a user-facing failure detail for a native core returning `error.NativeFailed`.
    pub fn fail(self: *NativeContext, comptime fmt: []const u8, args: anytype) void {
        self.clearPendingFailure();
        self.pending_failure = std.fmt.allocPrint(self.allocator, fmt, args) catch null;
    }

    pub fn clearPendingFailure(self: *NativeContext) void {
        if (self.pending_failure) |old| {
            self.allocator.free(old);
            self.pending_failure = null;
        }
    }

    pub fn transferPendingFailure(self: *NativeContext, fiber: ?*vm_fiber.Fiber) error{OutOfMemory}!void {
        const message = self.pending_failure orelse return;
        self.pending_failure = null;
        defer self.allocator.free(message);
        if (fiber) |active| {
            if (active.err_detail.len != 0) {
                active.allocator.free(active.err_detail);
                active.err_detail = "";
            }
            active.err_detail = try active.allocator.dupe(u8, message);
        }
    }

    pub fn heap(self: *NativeContext) std.mem.Allocator {
        if (self.active_fiber) |fiber| return fiber.heapAllocator();
        return self.allocator;
    }
};
