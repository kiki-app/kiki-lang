//! Module system.

const std = @import("std");
const typed = @import("../ir/typed.zig");
const symbol_table = @import("../base/symbol_table.zig");
const format_flow = @import("format_flow.zig");

const source = @import("../base/source.zig");

pub const ModuleId = source.ModuleId;
pub const none = source.no_module;
pub const system_bit = source.system_bit;
pub const isSystem = source.isSystem;

/// A checked compile-time template made available to importers. Both checking and lowering use
/// the same immutable typed tree: checking clones decorator effects into the importing tree,
/// while lowering monomorphizes the logical function body.
pub const Template = struct {
    module: ModuleId,
    symbol: symbol_table.SymbolId,
    value: typed.NodeId,
    tree: *const typed.Tree,
};

/// Exported symbol metadata visible to importers. Linked exports bind by slot and type so
/// runtime value updates do not force recompilation; inlined exports embed their value into
/// the interface hash. Effectful or interface-only value exports lower as nullary thunk
/// templates (`thunk = true`) whose `body_hash` invalidates importers on edit.
pub const InterfaceEntry = struct {
    symbol: symbol_table.SymbolId,
    ty: typed.TypeId,
    slot: ?u16,
    value_bits: u64 = 0,
    /// The interned TypeId denoted by a `:type` export (e.g. an exported nominal type or alias),
    /// enabling importers to reference it in type annotations (`:mod.T`) and local type aliases.
    type_value: typed.TypeId = .none,
    native_id: ?u16 = null,
    /// Interned `presentation` program bytes (`SymbolId`, 0 if none/dynamic) for a constant `:(face a)` export.
    face_symbol: symbol_table.SymbolId = 0,
    /// Packed `presentation.Spec` bits (0 if none) for a `:(face a)` export, including dynamic `choice`.
    face_spec: u64 = 0,
    /// Index into `Interface.format_table` (0 = none) for static value/table format propagation.
    format_shape: format_flow.ShapeId = format_flow.no_shape,
    template: bool = false,
    thunk: bool = false,
    body_hash: u64 = 0,
    /// Table quality counters from the export's table literal (set-aside rows and duplicate keys),
    /// surfaced as info diagnostics at import sites.
    set_aside_rows: u32 = 0,
    duplicate_keys: u32 = 0,
};

pub const Interface = struct {
    entries: std.ArrayList(InterfaceEntry) = .empty,
    format_table: format_flow.FormatTable = .{},
    hash: u64 = 0,

    pub fn deinit(self: *Interface, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
        self.format_table.deinit(allocator);
    }

    pub fn find(self: *const Interface, symbol: symbol_table.SymbolId) ?InterfaceEntry {
        for (self.entries.items) |entry| {
            if (entry.symbol == symbol) return entry;
        }
        return null;
    }
};
