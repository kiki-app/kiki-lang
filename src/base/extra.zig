//! Flat `u32` side-buffer for variable-length IR node payloads (child ID ranges, etc.)
//! with a LIFO scratch stack for nested construction.

const std = @import("std");

pub const Extra = struct {
    buffer: std.ArrayList(u32) = .empty,
    scratch: std.ArrayList(u32) = .empty,

    pub const Range = packed struct { start: u32 = 0, len: u32 = 0 };

    pub const Handle = struct {
        extra: *Extra,
        index: usize,

        /// Borrows values pushed since this handle. Invalidated by any subsequent push/commit/drop.
        pub fn peek(self: Handle) []const u32 {
            return self.extra.scratch.items[self.index..];
        }

        /// Mutable view into scratch values since this handle. Invalidated by push/commit/drop.
        pub fn peekMut(self: Handle) []u32 {
            return self.extra.scratch.items[self.index..];
        }

        /// Commits `scratch[index..]` to a permanent `Range` and pops the scratch frame on success.
        pub fn commit(self: Handle, allocator: std.mem.Allocator) std.mem.Allocator.Error!Range {
            const range = try self.extra.allocSlice(allocator, self.extra.scratch.items[self.index..]);
            self.extra.scratch.items.len = self.index;
            return range;
        }

        /// Discards `scratch[index..]` without committing.
        pub fn drop(self: Handle) void {
            std.debug.assert(self.index <= self.extra.scratch.items.len);
            self.extra.scratch.items.len = self.index;
        }

        pub fn push(self: Handle, allocator: std.mem.Allocator, value: u32) std.mem.Allocator.Error!void {
            try self.extra.scratch.append(allocator, value);
        }

        pub fn pushSlice(self: Handle, allocator: std.mem.Allocator, values: []const u32) std.mem.Allocator.Error!void {
            try self.extra.scratch.appendSlice(allocator, values);
        }

        /// Pops and returns the last value pushed since this handle, or null if empty.
        pub fn pop(self: Handle) ?u32 {
            if (self.extra.scratch.items.len > self.index) {
                return self.extra.scratch.pop();
            }
            return null;
        }
    };

    pub const empty: Extra = .{};

    pub fn deinit(self: *Extra, allocator: std.mem.Allocator) void {
        self.buffer.deinit(allocator);
        self.scratch.deinit(allocator);
        self.* = undefined;
    }

    pub fn clone(self: *const Extra, allocator: std.mem.Allocator) std.mem.Allocator.Error!Extra {
        const dup = try allocator.dupe(u32, self.buffer.items);
        var buf: std.ArrayList(u32) = .empty;
        buf.items = dup;
        buf.capacity = dup.len;
        return .{ .buffer = buf };
    }

    pub fn begin(self: *Extra) Handle {
        return .{
            .extra = self,
            .index = self.scratch.items.len,
        };
    }

    /// Appends a caller-owned slice directly without staging through `scratch`.
    pub fn allocSlice(self: *Extra, allocator: std.mem.Allocator, values: []const u32) std.mem.Allocator.Error!Range {
        const len = std.math.cast(u32, values.len) orelse return error.OutOfMemory;
        if (len == 0) return .{};
        const start = std.math.cast(u32, self.buffer.items.len) orelse return error.OutOfMemory;
        _ = std.math.add(u32, start, len) catch return error.OutOfMemory;
        try self.buffer.appendSlice(allocator, values);
        return .{ .start = start, .len = len };
    }

    pub fn slice(self: *const Extra, range: Range) []const u32 {
        std.debug.assert(@as(usize, range.start) + @as(usize, range.len) <= self.buffer.items.len);
        return self.buffer.items[range.start..][0..range.len];
    }

    pub fn sliceMut(self: *Extra, range: Range) []u32 {
        std.debug.assert(@as(usize, range.start) + @as(usize, range.len) <= self.buffer.items.len);
        return self.buffer.items[range.start..][0..range.len];
    }

    pub fn items(self: *const Extra) []const u32 {
        return self.buffer.items;
    }
};

test "build a range" {
    const allocator = std.testing.allocator;
    var extra: Extra = .empty;
    defer extra.deinit(allocator);

    const handle = extra.begin();
    try handle.push(allocator, 1);
    try handle.push(allocator, 2);
    try handle.push(allocator, 3);
    const range = try handle.commit(allocator);

    try std.testing.expectEqual(@as(u32, 0), range.start);
    try std.testing.expectEqual(@as(u32, 3), range.len);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, extra.slice(range));
    try std.testing.expectEqual(@as(usize, 0), extra.scratch.items.len);
}

test "nested begin and commit" {
    const allocator = std.testing.allocator;
    var extra: Extra = .empty;
    defer extra.deinit(allocator);

    const outer = extra.begin();
    try outer.push(allocator, 10);
    const inner = extra.begin();
    try inner.push(allocator, 20);
    try inner.push(allocator, 30);
    const inner_range = try inner.commit(allocator);
    try outer.push(allocator, inner_range.start);
    const outer_range = try outer.commit(allocator);

    try std.testing.expectEqualSlices(u32, &.{ 20, 30 }, extra.slice(inner_range));
    try std.testing.expectEqualSlices(u32, &.{ 10, inner_range.start }, extra.slice(outer_range));
}

test "drop scratch" {
    const allocator = std.testing.allocator;
    var extra: Extra = .empty;
    defer extra.deinit(allocator);

    const handle = extra.begin();
    try handle.push(allocator, 1);
    try handle.push(allocator, 2);
    handle.drop();

    try std.testing.expectEqual(@as(usize, 0), extra.scratch.items.len);
    try std.testing.expectEqual(@as(usize, 0), extra.buffer.items.len);
}

test "mutable slice and clone" {
    const allocator = std.testing.allocator;
    var extra: Extra = .empty;
    defer extra.deinit(allocator);

    const handle = extra.begin();
    try handle.pushSlice(allocator, &.{ 1, 2 });
    const range = try handle.commit(allocator);
    extra.sliceMut(range)[0] = 99;
    try std.testing.expectEqualSlices(u32, &.{ 99, 2 }, extra.slice(range));

    var copy = try extra.clone(allocator);
    defer copy.deinit(allocator);
    try std.testing.expectEqualSlices(u32, &.{ 99, 2 }, copy.slice(range));
}
