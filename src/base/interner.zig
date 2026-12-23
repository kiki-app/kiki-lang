//! Contiguous string interner assigning dense sequential `u32` IDs.
//! ID 0 is always the empty string `""`.

const std = @import("std");

pub const Interner = struct {
    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    /// End byte offset in `bytes` for each ID; `id`'s slice is `bytes[start..ends[id]]`.
    ends: std.ArrayList(u32) = .empty,
    string_to_id: MapType = .empty,

    pub const Id = u32;

    const Context = struct {
        interner: *const Interner,

        pub fn hash(self: Context, key: anytype) u64 {
            const slice: []const u8 = if (@TypeOf(key) == Id) self.interner.get(key) else key;
            return std.hash_map.hashString(slice);
        }

        pub fn eql(self: Context, key: anytype, id: Id) bool {
            if (@TypeOf(key) == Id) return key == id;
            return std.mem.eql(u8, key, self.interner.get(id));
        }
    };

    const MapType = std.HashMapUnmanaged(Id, void, Context, std.hash_map.default_max_load_percentage);

    pub fn init(allocator: std.mem.Allocator) std.mem.Allocator.Error!Interner {
        var interner: Interner = .{ .allocator = allocator };
        errdefer interner.deinit();
        _ = try interner.put("");
        return interner;
    }

    pub fn deinit(self: *Interner) void {
        self.bytes.deinit(self.allocator);
        self.ends.deinit(self.allocator);
        self.string_to_id.deinit(self.allocator);
        self.* = undefined;
    }

    /// Returns the existing ID for `str`, or interns it and returns the new ID.
    pub fn put(self: *Interner, str: []const u8) std.mem.Allocator.Error!Id {
        if (self.find(str)) |id| return id;

        const start = std.math.cast(u32, self.bytes.items.len) orelse return error.OutOfMemory;
        const add_len = std.math.cast(u32, str.len) orelse return error.OutOfMemory;
        const end = std.math.add(u32, start, add_len) catch return error.OutOfMemory;
        const id = std.math.cast(Id, self.ends.items.len) orelse return error.OutOfMemory;

        const ctx: Context = .{ .interner = self };
        try self.bytes.ensureUnusedCapacity(self.allocator, str.len);
        try self.ends.ensureUnusedCapacity(self.allocator, 1);
        try self.string_to_id.ensureUnusedCapacityContext(self.allocator, 1, ctx);

        self.bytes.appendSliceAssumeCapacity(str);
        self.ends.appendAssumeCapacity(end);
        self.string_to_id.putAssumeCapacityContext(id, {}, ctx);
        return id;
    }

    pub fn len(self: *const Interner) u32 {
        return @intCast(self.ends.items.len);
    }

    /// Looks up `str` without interning it.
    pub fn find(self: *const Interner, str: []const u8) ?Id {
        const ctx: Context = .{ .interner = self };
        return self.string_to_id.getKeyAdapted(str, ctx);
    }

    pub fn get(self: *const Interner, id: Id) []const u8 {
        std.debug.assert(id < self.ends.items.len);
        const start = if (id == 0) 0 else self.ends.items[id - 1];
        const end = self.ends.items[id];
        return self.bytes.items[start..end];
    }
};

test "interner deduplicates strings and preserves ID 0 as empty" {
    var interner = try Interner.init(std.testing.allocator);
    defer interner.deinit();

    try std.testing.expectEqual(@as(Interner.Id, 0), try interner.put(""));
    try std.testing.expectEqualStrings("", interner.get(0));

    try std.testing.expectEqual(@as(Interner.Id, 1), try interner.put("alice"));
    try std.testing.expectEqual(@as(Interner.Id, 2), try interner.put("bob"));
    try std.testing.expectEqual(@as(Interner.Id, 3), try interner.put("charlie"));

    try std.testing.expectEqual(@as(Interner.Id, 3), try interner.put("charlie"));
    try std.testing.expectEqual(@as(Interner.Id, 2), try interner.put("bob"));
    try std.testing.expectEqual(@as(Interner.Id, 1), try interner.put("alice"));
    try std.testing.expectEqual(@as(?Interner.Id, null), interner.find("dave"));
    try std.testing.expectEqual(@as(u32, 4), interner.len());

    // Force multiple rehashes to exercise `Context.eql(Id, Id)`.
    var buf: [32]u8 = undefined;
    for (0..128) |i| {
        const s = std.fmt.bufPrint(&buf, "sym-{d}", .{i}) catch unreachable;
        const id = try interner.put(s);
        try std.testing.expectEqualStrings(s, interner.get(id));
        try std.testing.expectEqual(id, interner.find(s).?);
    }
}
