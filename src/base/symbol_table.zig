//! Semantic symbols used after parsing.

const std = @import("std");

const interner = @import("interner.zig");
const sym = @import("symbol.zig");

pub const SymbolId = u32;

pub const Table = struct {
    interner: interner.Interner,

    pub fn init(allocator: std.mem.Allocator) !Table {
        var symbols = try interner.Interner.init(allocator);
        errdefer symbols.deinit();
        inline for (@typeInfo(sym.Symbol).@"enum".field_names[1..]) |well_known| {
            _ = try symbols.put(well_known);
        }
        return .{ .interner = symbols };
    }

    pub fn deinit(self: *Table) void {
        self.interner.deinit();
        self.* = undefined;
    }

    pub fn intern(self: *Table, text: []const u8) !SymbolId {
        return try self.interner.put(text);
    }

    pub fn get(self: *const Table, text: []const u8) ?SymbolId {
        return self.interner.find(text);
    }

    pub fn name(self: *const Table, id: SymbolId) []const u8 {
        return self.interner.get(id);
    }
};

test "semantic symbols include well-known prefix" {
    var table = try Table.init(std.testing.allocator);
    defer table.deinit();

    try std.testing.expectEqual(sym.Symbol.true.value(), table.get("true").?);
    const alice = try table.intern("alice");
    try std.testing.expectEqualStrings("alice", table.name(alice));

    try std.testing.expectEqual(sym.Symbol.where.value(), table.get("where").?);
    try std.testing.expectEqual(sym.Symbol.void.value(), table.get("void").?);
    try std.testing.expectEqual(sym.Symbol.table.value(), table.get("table").?);
    try std.testing.expectEqual(sym.Symbol.unknown.value(), table.get("unknown").?);
    try std.testing.expectEqual(sym.Symbol.filter.value(), table.get("filter").?);
    try std.testing.expectEqual(sym.Symbol.@"and".value(), table.get("and").?);
}
