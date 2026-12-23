//! Interned type table: structural types behind stable u32 handles.

const std = @import("std");
const symbol_table = @import("../base/symbol_table.zig");
const sym = @import("../base/symbol.zig");
const identifier = @import("../base/identifier.zig");

pub const TypeId = enum(u32) {
    none = 0,
    void,
    type,
    int,
    float,
    bool,
    string,
    decimal,
    date,
    time,
    timestamp,
    duration,
    email,
    url,
    action,
    view,
    bytes,
    chart,
    /// An open record tail whose fields nothing names yet (a widget spec's other fields).
    dynamic,
    /// A table row tail whose columns a file decides (an untyped read): no column can be used
    /// until the read's type is written.
    data,
    err,
    _,

    pub fn isTemporal(self: TypeId) bool {
        return self == .date or self == .time or self == .timestamp or self == .duration;
    }
};

// Primitives are pre-interned, to match the number in TypeId.
pub const Prim = enum(u8) {
    none,
    void,
    type,
    int,
    float,
    bool,
    string,
    decimal,
    date,
    time,
    timestamp,
    duration,
    email,
    url,
    action,
    view,
    bytes,
    chart,
    dynamic,
    data,
    err,
};

/// Built-in type class constraints carried by type variables.
pub const Constraint = packed struct(u8) {
    num: bool = false,
    eq: bool = false,
    ord: bool = false,
    // A sequence: string or a list [a]. Unlike num/ord/eq it does not constrain elements.
    seq: bool = false,
    // Fractional: decimal or float, the types division produces. Always set together with
    // num, so every num-based rejection applies without checking frac separately.
    frac: bool = false,
    _padding: u3 = 0,

    pub const none: Constraint = .{};
    pub const numeric: Constraint = .{ .num = true };
    pub const fractional: Constraint = .{ .num = true, .frac = true };
    pub const equatable: Constraint = .{ .eq = true };
    pub const comparable: Constraint = .{ .ord = true };
    pub const sequenceable: Constraint = .{ .seq = true };

    pub fn merge(a: Constraint, b: Constraint) Constraint {
        return .{
            .num = a.num or b.num,
            .eq = a.eq or b.eq,
            .ord = a.ord or b.ord,
            .seq = a.seq or b.seq,
            .frac = a.frac or b.frac,
        };
    }

    pub fn isEmpty(self: Constraint) bool {
        return !self.num and !self.eq and !self.ord and !self.seq and !self.frac;
    }

    fn withoutSeq(self: Constraint) Constraint {
        var copy = self;
        copy.seq = false;
        return copy;
    }

    pub fn admits(self: Constraint, id: TypeId) bool {
        const is_num = id == .int or id == .float or id == .decimal;
        const is_ord = is_num or id.isTemporal();
        const is_eq = is_ord or id == .bool or id == .type;
        if (self.num and !is_num) return false;
        if (self.frac and id == .int) return false;
        if (self.ord and !is_ord) return false;
        if (self.eq and !is_eq) return false;
        return true;
    }
};

pub const Var = packed struct(u32) {
    index: u24,
    constraint: Constraint = .none,
};

pub const Func = struct {
    params: []const TypeId,
    ret: TypeId,
    // Effect row: .none means no recorded effects (instantiates unconstrained), otherwise a
    // record whose entries are effect tags typed by their operation signature.
    effects: TypeId = .none,
};

pub const Field = extern struct {
    name: u32, // intern id in table, 0 means unnamed
    ty: TypeId,
};

comptime {
    std.debug.assert(@sizeOf(Field) == 2 * @sizeOf(u32));
    std.debug.assert(@alignOf(Field) == @alignOf(u32));
}

/// A row: fields plus an optional tail. Unordered rows (records, variants, effect rows)
/// canonicalize fields on `intern()` (unnamed positional fields first in written order, then
/// named fields sorted alphabetically by name), so `written_to_slot` / `slot_to_written` are
/// always null and order-permuted rows share one `TypeId`. Table schemas pass `ordered = true`
/// to preserve written display column order while still precomputing O(1) canonical slot maps.
pub const RecordType = struct {
    fields: []const Field,
    tail: TypeId = .none,
    /// True only for table schemas whose written column order differs from canonical order.
    ordered: bool = false,
    /// Maps written field index -> canonical runtime slot. Null means identity (`wi == slot`).
    written_to_slot: ?[]const u32 = null,
    /// Maps canonical runtime slot -> written field index. Null means identity (`slot == wi`).
    slot_to_written: ?[]const u32 = null,

    pub inline fn canonicalSlot(self: RecordType, written: usize) usize {
        return if (self.written_to_slot) |map| map[written] else written;
    }

    pub inline fn writtenIndex(self: RecordType, slot: usize) usize {
        return if (self.slot_to_written) |map| map[slot] else slot;
    }

    pub inline fn slotField(self: RecordType, slot: usize) Field {
        return self.fields[self.writtenIndex(slot)];
    }
};

/// Stable identity of a nominal type definition: scoped by its defining module and
/// binding (module 0 is reserved for synthetic/internal envelope types).
pub const NominalKey = struct {
    module: u32 = 0,
    binding: u32 = 0,
};

pub const NominalId = enum(u32) { _ };

pub const NominalInfo = struct {
    key: NominalKey,
    name: u32, // interned display name in `Table.names`
    body: TypeId = .none,
    param_count: u8 = 0,
};

pub const NamedApp = struct {
    nominal: NominalId,
    args: []const TypeId,
    /// Substituted structural body with `args` applied to `nominalInfo(nominal).body`.
    body: TypeId = .none,
};

pub const DictType = struct {
    key: TypeId,
    value: TypeId,
};

pub const Type = union(enum) {
    prim: Prim,
    list: TypeId,
    dict: DictType, // (dict k v): key-value map
    record: RecordType,
    variant: RecordType, // sum: a row of tags, payload-less tags type .void
    table: TypeId, // row record type
    func: Func,
    optional: TypeId, // T?: the inner value type, or null
    task: TypeId, // task a: the result type produced when the task is run
    widget: TypeId, // a parameter face: brands its spec record's row; reads see the default field's type
    face: TypeId, // face a: a first-class presentation/control/label descriptor for values of type a
    named: NominalId, // a module-scoped nominal type; its display name and body live in `nominals`
    named_app: NamedApp, // an instantiated parameterized nominal type, e.g. `(pair int string)`
    @"var": Var,
};

const Item = struct {
    tag: Tag,
    data: u32 = 0,

    const Tag = enum(u8) {
        prim,
        list,
        dict, // data indexes `dicts`
        record, // data indexes `records`
        variant, // data indexes `records`
        table, // data is the row record TypeId
        func, // data indexes `funcs`
        optional, // data is the inner TypeId
        task, // data is the result TypeId
        widget, // data is the spec record's row TypeId
        face, // data is the target value TypeId
        named, // data is NominalId; its display name and body live in `nominals`
        named_app, // data indexes `named_apps`
        @"var", // data packs the quantified variable index and its constraint
    };
};

/// Write facts for a provider-backed table row: the derived operation input types and delete
/// authority. Facts are declared once per provider schema; insert and update input types are
/// derived from per-field facts, never authored as independent record types. Keyed by row
/// TypeId until public capability notation exists: a structurally identical user row would
/// share the static facts and be rejected at runtime by its valueless source, which is the
/// conservative failure direction for reads and a checked failure for writes.
pub const TableFacts = struct {
    /// Closed record type accepted by insert (required fields present, defaulted optional).
    /// Null: the provider does not support insert.
    insert_row: ?TypeId,
    /// Closed record type of updatable fields; a patch must be a subset. Null: no updates.
    update_row: ?TypeId,
    can_delete: bool,
};

pub const Table = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Item) = .empty,
    /// Pointer-stable chunked arena backing `Func.params` and `RecordType.fields` slices so
    /// slices returned by `get()` remain valid across subsequent `intern()` calls.
    extra_arena: std.heap.ArenaAllocator,
    funcs: std.ArrayList(Func) = .empty,
    records: std.ArrayList(RecordType) = .empty,
    dicts: std.ArrayList(DictType) = .empty,
    named_apps: std.ArrayList(NamedApp) = .empty,
    map: MapType = .empty,
    /// Shared symbol-table interner so well-known `sym.Symbol` IDs match between syntax trees and types.
    names: symbol_table.Table,
    nominals: std.ArrayList(NominalInfo) = .empty,
    nominal_map: std.AutoHashMapUnmanaged(NominalKey, NominalId) = .empty,
    /// Write facts registered once per provider schema (`files`, host collections). Literal tables
    /// carry value-scoped key facts in `check.Builder` instead of mutating this table.
    table_facts: std.AutoHashMapUnmanaged(TypeId, TableFacts) = .empty,

    const LookupKey = union(enum) {
        item: Item,
        func: Func,
        record: RecordType,
        variant: RecordType,
        dict: DictType,
        named_app: NamedApp,
    };

    const MapContext = struct {
        table: *const Table,

        pub fn hash(self: MapContext, key: anytype) u64 {
            var h = std.hash.Wyhash.init(0);
            if (@TypeOf(key) == TypeId) {
                const item = self.table.items.items[@backingInt(key)];
                switch (item.tag) {
                    .func => hashFuncKey(&h, self.table.funcAt(item.data)),
                    .record => hashRowKey(&h, .record, self.table.recordAt(item.data)),
                    .variant => hashRowKey(&h, .variant, self.table.recordAt(item.data)),
                    .dict => hashDictKey(&h, self.table.dictAt(item.data)),
                    .named_app => hashNamedAppKey(&h, self.table.namedAppAt(item.data)),
                    else => hashInlineKey(&h, item),
                }
            } else switch (key) {
                .item => |item| hashInlineKey(&h, item),
                .func => |func| hashFuncKey(&h, func),
                .record => |rec| hashRowKey(&h, .record, rec),
                .variant => |rec| hashRowKey(&h, .variant, rec),
                .dict => |dict| hashDictKey(&h, dict),
                .named_app => |app| hashNamedAppKey(&h, app),
            }
            return h.final();
        }

        pub fn eql(self: MapContext, key: anytype, id: TypeId) bool {
            if (@TypeOf(key) == TypeId) return key == id;
            const item = self.table.items.items[@backingInt(id)];
            return switch (key) {
                .item => |want| item.tag == want.tag and item.data == want.data,
                .func => |want| blk: {
                    if (item.tag != .func) break :blk false;
                    const existing = self.table.funcAt(item.data);
                    break :blk existing.ret == want.ret and existing.effects == want.effects and
                        std.mem.eql(TypeId, existing.params, want.params);
                },
                .record => |want| rowKeyEql(self.table, item, .record, want),
                .variant => |want| rowKeyEql(self.table, item, .variant, want),
                .dict => |want| blk: {
                    if (item.tag != .dict) break :blk false;
                    const existing = self.table.dictAt(item.data);
                    break :blk existing.key == want.key and existing.value == want.value;
                },
                .named_app => |want| blk: {
                    if (item.tag != .named_app) break :blk false;
                    const existing = self.table.namedAppAt(item.data);
                    break :blk existing.nominal == want.nominal and std.mem.eql(TypeId, existing.args, want.args);
                },
            };
        }

        fn hashInlineKey(h: *std.hash.Wyhash, item: Item) void {
            h.update(&.{@backingInt(item.tag)});
            h.update(std.mem.asBytes(&item.data));
        }

        fn hashDictKey(h: *std.hash.Wyhash, dict: DictType) void {
            h.update(&.{@backingInt(Item.Tag.dict)});
            h.update(std.mem.asBytes(&dict.key));
            h.update(std.mem.asBytes(&dict.value));
        }

        fn hashFuncKey(h: *std.hash.Wyhash, func: Func) void {
            h.update(&.{@backingInt(Item.Tag.func)});
            h.update(std.mem.sliceAsBytes(func.params));
            h.update(std.mem.asBytes(&func.ret));
            h.update(std.mem.asBytes(&func.effects));
        }

        fn hashRowKey(h: *std.hash.Wyhash, tag: Item.Tag, rec: RecordType) void {
            h.update(&.{ @backingInt(tag), @intFromBool(rec.ordered) });
            h.update(std.mem.asBytes(&rec.tail));
            h.update(std.mem.sliceAsBytes(rec.fields));
        }

        fn hashNamedAppKey(h: *std.hash.Wyhash, app: NamedApp) void {
            h.update(&.{@backingInt(Item.Tag.named_app)});
            h.update(std.mem.asBytes(&app.nominal));
            h.update(std.mem.sliceAsBytes(app.args));
        }

        fn rowKeyEql(table: *const Table, item: Item, tag: Item.Tag, want: RecordType) bool {
            if (item.tag != tag) return false;
            const existing = table.recordAt(item.data);
            if (existing.ordered != want.ordered or existing.tail != want.tail or existing.fields.len != want.fields.len) return false;
            for (existing.fields, want.fields) |a, b| {
                if (a.name != b.name or a.ty != b.ty) return false;
            }
            return true;
        }
    };

    const MapType = std.HashMapUnmanaged(TypeId, void, MapContext, std.hash_map.default_max_load_percentage);

    pub fn init(allocator: std.mem.Allocator) !Table {
        var table: Table = .{
            .allocator = allocator,
            .extra_arena = std.heap.ArenaAllocator.init(allocator),
            .names = try symbol_table.Table.init(allocator),
        };
        errdefer table.deinit();
        for (std.enums.values(Prim)) |prim| {
            const id = try table.intern(.{ .prim = prim });
            std.debug.assert(@backingInt(id) == @backingInt(prim));
        }
        return table;
    }

    pub fn deinit(self: *Table) void {
        self.table_facts.deinit(self.allocator);
        self.nominal_map.deinit(self.allocator);
        self.nominals.deinit(self.allocator);
        self.names.deinit();
        self.map.deinit(self.allocator);
        self.named_apps.deinit(self.allocator);
        self.dicts.deinit(self.allocator);
        self.records.deinit(self.allocator);
        self.funcs.deinit(self.allocator);
        self.extra_arena.deinit();
        self.items.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn setTableFacts(self: *Table, row_ty: TypeId, facts: TableFacts) !void {
        try self.table_facts.put(self.allocator, row_ty, facts);
    }

    pub fn tableFacts(self: *const Table, row_ty: TypeId) ?TableFacts {
        return self.table_facts.get(row_ty);
    }

    pub fn name(self: *const Table, id: u32) []const u8 {
        return self.names.name(id);
    }

    /// Allocates a fresh, unpublished nominal handle for checking a type binding without
    /// mutating any live `NominalId` already referenced by open artifacts or running cells.
    pub fn createNominalDraft(self: *Table, key: NominalKey, display_name: []const u8, param_count: u8) !NominalId {
        const name_id = try self.internName(display_name);
        const id: NominalId = @fromBackingInt(std.math.cast(u32, self.nominals.items.len) orelse return error.OutOfMemory);
        try self.nominals.append(self.allocator, .{
            .key = key,
            .name = name_id,
            .body = .none,
            .param_count = param_count,
        });
        return id;
    }

    /// Finalizes a draft nominal type. Reuses the existing published `NominalId` when name,
    /// parameter count, and body (modulo self-reference) are unchanged so incremental recompiles
    /// preserve type identity and reactive cut-off; otherwise publishes the fresh `draft_id`
    /// without mutating any previously published nominal or its `named_apps`.
    pub fn commitNominalDraft(self: *Table, draft_id: NominalId, body: TypeId, param_count: u8) std.mem.Allocator.Error!NominalId {
        const draft = self.nominals.items[@backingInt(draft_id)];
        if (self.nominal_map.get(draft.key)) |existing_id| {
            const existing = self.nominals.items[@backingInt(existing_id)];
            if (existing.body != .none and existing.name == draft.name and existing.param_count == param_count) {
                const remapped = try self.replaceNominal(body, draft_id, existing_id);
                if (remapped == existing.body) return existing_id;
            }
        }
        try self.setNominalBodyAndParams(draft_id, body, param_count);
        try self.nominal_map.put(self.allocator, draft.key, draft_id);
        return draft_id;
    }

    /// Interns a module-scoped nominal type identity, reusing the existing handle when the
    /// same `(module, binding)` is registered once (e.g. builtin void or unit tests).
    pub fn internNominal(self: *Table, key: NominalKey, display_name: []const u8) !NominalId {
        const name_id = try self.internName(display_name);
        if (self.nominal_map.get(key)) |existing| {
            return existing;
        }
        const id: NominalId = @fromBackingInt(std.math.cast(u32, self.nominals.items.len) orelse return error.OutOfMemory);
        try self.nominals.ensureUnusedCapacity(self.allocator, 1);
        try self.nominal_map.ensureUnusedCapacity(self.allocator, 1);
        self.nominals.appendAssumeCapacity(.{ .key = key, .name = name_id, .body = .none });
        self.nominal_map.putAssumeCapacity(key, id);
        return id;
    }

    /// Interns a module-scoped nominal identity and returns its `TypeId`.
    pub fn internNamed(self: *Table, key: NominalKey, display_name: []const u8) !TypeId {
        const nid = try self.internNominal(key, display_name);
        return self.intern(.{ .named = nid });
    }

    pub fn nominalInfo(self: *const Table, id: NominalId) NominalInfo {
        return self.nominals.items[@backingInt(id)];
    }

    pub fn nominalName(self: *const Table, id: NominalId) []const u8 {
        return self.name(self.nominals.items[@backingInt(id)].name);
    }

    pub fn nominalBody(self: *const Table, id: NominalId) TypeId {
        return self.nominals.items[@backingInt(id)].body;
    }

    pub fn nominalParamCount(self: *const Table, id: NominalId) u8 {
        return self.nominals.items[@backingInt(id)].param_count;
    }

    pub fn isNamed(self: *const Table, id: TypeId) bool {
        return switch (self.get(id)) {
            .named, .named_app => true,
            else => false,
        };
    }

    pub fn setNominalBody(self: *Table, id: NominalId, body: TypeId) void {
        self.nominals.items[@backingInt(id)].body = body;
    }

    pub fn setNominalBodyAndParams(self: *Table, id: NominalId, body: TypeId, param_count: u8) std.mem.Allocator.Error!void {
        self.nominals.items[@backingInt(id)].body = body;
        self.nominals.items[@backingInt(id)].param_count = param_count;
        if (body == .none) return;
        // Refresh any applications of `id` interned while its own recursive body was being built
        // (snapshot count so nested interning during substitution does not iterate new entries).
        const existing_count = self.named_apps.items.len;
        for (0..existing_count) |index| {
            if (self.named_apps.items[index].nominal != id) continue;
            const args = self.named_apps.items[index].args;
            const sub = try self.substituteTypeVars(body, args, 0);
            self.named_apps.items[index].body = sub;
        }
    }

    /// A type with any top-level named layers unfolded to the structural type beneath; a named
    /// type whose body is not yet known stays as it is.
    pub fn unfolded(self: *const Table, id: TypeId) TypeId {
        var current = id;
        var depth: usize = 0;
        while (depth < 64) : (depth += 1) {
            const body = self.namedBody(current);
            if (body == .none) return current;
            current = body;
        }
        return current;
    }

    /// Structural view of `id`: unfolds top-level nominal wrappers before inspecting the type.
    /// Contrast with `get(id)`, which preserves nominal wrappers for checking and formatting.
    pub fn structural(self: *const Table, id: TypeId) Type {
        return self.get(self.unfolded(id));
    }

    /// Unfolded row `TypeId` when `id` structurally unfolds to a table, otherwise null.
    pub fn tableRow(self: *const Table, id: TypeId) ?TypeId {
        return switch (self.structural(id)) {
            .table => |row| self.unfolded(row),
            else => null,
        };
    }

    /// Structural `RecordType` when `id` structurally unfolds to a record, otherwise null.
    pub fn recordType(self: *const Table, id: TypeId) ?RecordType {
        return switch (self.structural(id)) {
            .record => |rec| rec,
            else => null,
        };
    }

    /// Recursively unfolds non-cyclic nominal wrappers to their structural representation,
    /// leaving genuine recursive nominal back-edges intact so finite type handles stay finite.
    pub fn unfoldStructural(self: *Table, id: TypeId) std.mem.Allocator.Error!TypeId {
        var active: [64]TypeId = undefined;
        var active_len: usize = 0;
        return self.unfoldStructuralInner(id, &active, &active_len);
    }

    fn unfoldStructuralInner(
        self: *Table,
        id: TypeId,
        active: *[64]TypeId,
        active_len: *usize,
    ) std.mem.Allocator.Error!TypeId {
        return switch (self.get(id)) {
            .prim, .@"var" => id,
            .named, .named_app => {
                for (active[0..active_len.*]) |seen| {
                    if (seen == id) return id;
                }
                const body = self.namedBody(id);
                if (body == .none or active_len.* == active.len) return id;
                active[active_len.*] = id;
                active_len.* += 1;
                defer active_len.* -= 1;
                return self.unfoldStructuralInner(body, active, active_len);
            },
            .list => |elem| {
                const next = try self.unfoldStructuralInner(elem, active, active_len);
                return if (next == elem) id else self.intern(.{ .list = next });
            },
            .dict => |d| {
                const next_k = try self.unfoldStructuralInner(d.key, active, active_len);
                const next_v = try self.unfoldStructuralInner(d.value, active, active_len);
                return if (next_k == d.key and next_v == d.value) id else self.intern(.{ .dict = .{ .key = next_k, .value = next_v } });
            },
            .table => |row| {
                const next = try self.unfoldStructuralInner(row, active, active_len);
                return if (next == row) id else self.intern(.{ .table = next });
            },
            .optional => |inner| {
                const next = try self.unfoldStructuralInner(inner, active, active_len);
                return if (next == inner) id else self.intern(.{ .optional = next });
            },
            .task => |res| {
                const next = try self.unfoldStructuralInner(res, active, active_len);
                return if (next == res) id else self.intern(.{ .task = next });
            },
            .widget => |row| {
                const next = try self.unfoldStructuralInner(row, active, active_len);
                return if (next == row) id else self.intern(.{ .widget = next });
            },
            .face => |elem| {
                const next = try self.unfoldStructuralInner(elem, active, active_len);
                return if (next == elem) id else self.intern(.{ .face = next });
            },
            .record => |rec| self.unfoldStructuralRow(id, rec, .record, active, active_len),
            .variant => |rec| self.unfoldStructuralRow(id, rec, .variant, active, active_len),
            .func => |func| {
                var changed = false;
                const params = try self.allocator.alloc(TypeId, func.params.len);
                defer self.allocator.free(params);
                for (func.params, params) |param, *dst| {
                    dst.* = try self.unfoldStructuralInner(param, active, active_len);
                    if (dst.* != param) changed = true;
                }
                const ret = try self.unfoldStructuralInner(func.ret, active, active_len);
                if (ret != func.ret) changed = true;
                const effects = if (func.effects == .none)
                    TypeId.none
                else
                    try self.unfoldStructuralInner(func.effects, active, active_len);
                if (effects != func.effects) changed = true;
                if (!changed) return id;
                return self.intern(.{ .func = .{ .params = params, .ret = ret, .effects = effects } });
            },
        };
    }

    fn unfoldStructuralRow(
        self: *Table,
        id: TypeId,
        rec: RecordType,
        kind: enum { record, variant },
        active: *[64]TypeId,
        active_len: *usize,
    ) std.mem.Allocator.Error!TypeId {
        var changed = false;
        const fields = try self.allocator.alloc(Field, rec.fields.len);
        defer self.allocator.free(fields);
        for (rec.fields, fields) |field, *dst| {
            const next_ty = try self.unfoldStructuralInner(field.ty, active, active_len);
            if (next_ty != field.ty) changed = true;
            dst.* = .{ .name = field.name, .ty = next_ty };
        }
        const tail = if (rec.tail == .none)
            TypeId.none
        else
            try self.unfoldStructuralInner(rec.tail, active, active_len);
        if (tail != rec.tail) changed = true;
        if (!changed) return id;
        const row: RecordType = .{ .fields = fields, .tail = tail, .ordered = rec.ordered };
        return switch (kind) {
            .record => self.intern(.{ .record = row }),
            .variant => self.intern(.{ .variant = row }),
        };
    }

    /// The structural body a named type unfolds to, or .none when not yet known.
    pub fn namedBody(self: *const Table, id: TypeId) TypeId {
        return switch (self.get(id)) {
            .named => |nid| self.nominalBody(nid),
            .named_app => |app| app.body,
            else => .none,
        };
    }

    /// Whether a constraint is structurally satisfied by a concrete type: equality and
    /// ordering recurse through the type's components, named types unfold to their bodies
    /// (cycle-guarded for recursive types), and functions never qualify.
    pub fn entails(self: *const Table, c: Constraint, id: TypeId) bool {
        var visited: [64]u32 = undefined;
        var count: usize = 0;
        return self.entailsInner(c, id, &visited, &count);
    }

    fn entailsInner(self: *const Table, c: Constraint, id: TypeId, visited: *[64]u32, count: *usize) bool {
        if (c.isEmpty()) return true;
        // seq is satisfied by a string, list, or table and (unlike num/ord/eq) does not constrain
        // the element or row. Validate it here, then continue with the remaining obligations.
        if (c.seq) {
            if (!self.isSeqShaped(id, visited, count)) return false;
            return self.entailsInner(c.withoutSeq(), id, visited, count);
        }
        return switch (self.get(id)) {
            .prim => |p| switch (p) {
                .int => !c.frac,
                .float, .decimal => true,
                .date, .time, .timestamp, .duration => !c.num,
                .string, .email, .url, .bytes => !c.num,
                // Prose is not copied into the runtime as bytes, so it is not equatable/orderable;
                // compare rendered strings instead.
                .action, .view, .chart, .dynamic, .data => false,
                .void => !c.num,
                .bool, .type => !c.num and !c.ord,
                .none => false,
                .err => true,
            },
            .list => |elem| !c.num and self.entailsInner(c, elem, visited, count),
            .dict => |d| !c.num and !c.ord and self.entailsInner(.equatable, d.key, visited, count) and self.entailsInner(.equatable, d.value, visited, count),
            .optional => |inner| !c.num and self.entailsInner(c, inner, visited, count),
            .table => |row| !c.num and !c.ord and self.entailsInner(.equatable, row, visited, count),
            .record, .variant => |rec| blk: {
                if (c.num or c.ord) break :blk false;
                for (rec.fields) |field| {
                    if (!self.entailsInner(.equatable, field.ty, visited, count)) break :blk false;
                }
                break :blk true;
            },
            .named, .named_app => blk: {
                const raw = @backingInt(id);
                for (visited[0..count.*]) |seen| {
                    if (seen == raw) break :blk true;
                }
                const body = self.namedBody(id);
                if (body == .none) break :blk false;
                if (count.* == visited.len) break :blk true;
                visited[count.*] = raw;
                count.* += 1;
                break :blk self.entailsInner(c, body, visited, count);
            },
            .func, .task, .widget, .face => false,
            .@"var" => true,
        };
    }

    /// Whether `id` is any parametric `:(task a)` type.
    pub fn isTask(self: *const Table, id: TypeId) bool {
        return switch (self.get(id)) {
            .task => true,
            else => false,
        };
    }

    pub fn faceElem(self: *const Table, id: TypeId) ?TypeId {
        return switch (self.get(id)) {
            .face => |elem| elem,
            else => null,
        };
    }

    /// The element type a widget's reads see: the `default` field of the branded spec row.
    /// Null when the type is not a widget (or the spec row has no default, which construction
    /// makes unrepresentable).
    pub fn widgetElem(self: *const Table, id: TypeId) ?TypeId {
        const row = switch (self.get(id)) {
            .widget => |row| row,
            else => return null,
        };
        const rec = switch (self.get(row)) {
            .record => |rec| rec,
            else => return null,
        };
        const default_id = self.names.get("default") orelse return null;
        for (rec.fields) |field| {
            if (field.name == default_id) return field.ty;
        }
        return null;
    }

    /// Whether id is a sequence: string, list, or table. Named types unfold (cycle-guarded) and
    /// an unbound variable is treated as satisfying (the obligation is recorded on it).
    fn isSeqShaped(self: *const Table, id: TypeId, visited: *[64]u32, count: *usize) bool {
        return switch (self.get(id)) {
            .prim => |p| p == .string,
            .list, .table => true,
            .@"var" => true,
            .named, .named_app => blk: {
                const raw = @backingInt(id);
                for (visited[0..count.*]) |seen| {
                    if (seen == raw) break :blk true;
                }
                const body = self.namedBody(id);
                if (body == .none) break :blk false;
                if (count.* == visited.len) break :blk true;
                visited[count.*] = raw;
                count.* += 1;
                break :blk self.isSeqShaped(body, visited, count);
            },
            else => false,
        };
    }

    pub fn internName(self: *Table, bytes: []const u8) !u32 {
        return self.names.intern(bytes);
    }

    /// Interns a symbol from a syntax/module `symbol_table.Table` into `self.names`.
    /// Well-known `sym.Symbol` IDs share the same dense prefix, so they pass through in O(1).
    pub fn internSymbol(self: *Table, symbols: *const symbol_table.Table, id: symbol_table.SymbolId) !u32 {
        const well_known_count = @typeInfo(sym.Symbol).@"enum".fields.len;
        if (id < well_known_count) return id;
        return self.names.intern(symbols.name(id));
    }

    pub fn intern(self: *Table, ty: Type) !TypeId {
        const item: Item = switch (ty) {
            .prim => |prim| .{ .tag = .prim, .data = @backingInt(prim) },
            .list => |elem| .{ .tag = .list, .data = @backingInt(elem) },
            .dict => |dict| return self.internDict(dict),
            .table => |row| .{ .tag = .table, .data = @backingInt(row) },
            .optional => |inner| .{ .tag = .optional, .data = @backingInt(inner) },
            .task => |result| .{ .tag = .task, .data = @backingInt(result) },
            .widget => |elem| .{ .tag = .widget, .data = @backingInt(elem) },
            .face => |elem| .{ .tag = .face, .data = @backingInt(elem) },
            .named => |nid| .{ .tag = .named, .data = @backingInt(nid) },
            .named_app => |app| return self.internNamedApp(app),
            .@"var" => |v| .{ .tag = .@"var", .data = @bitCast(v) },
            .func => |func| return self.internFunc(func),
            .record => |fields| return self.internRow(fields, .record),
            .variant => |fields| return self.internRow(fields, .variant),
        };
        const ctx: MapContext = .{ .table = self };
        if (self.map.getKeyAdapted(LookupKey{ .item = item }, ctx)) |id| return id;
        return self.addItem(item);
    }

    fn internDict(self: *Table, dict: DictType) std.mem.Allocator.Error!TypeId {
        const ctx: MapContext = .{ .table = self };
        if (self.map.getKeyAdapted(LookupKey{ .dict = dict }, ctx)) |id| return id;
        const data = std.math.cast(u32, self.dicts.items.len) orelse return error.OutOfMemory;
        try self.dicts.ensureUnusedCapacity(self.allocator, 1);
        try self.items.ensureUnusedCapacity(self.allocator, 1);
        try self.map.ensureUnusedCapacityContext(self.allocator, 1, ctx);
        self.dicts.appendAssumeCapacity(dict);
        const id: TypeId = @fromBackingInt(std.math.cast(u32, self.items.items.len) orelse return error.OutOfMemory);
        self.items.appendAssumeCapacity(.{ .tag = .dict, .data = data });
        self.map.putAssumeCapacityContext(id, {}, ctx);
        return id;
    }

    fn dictAt(self: *const Table, data: u32) DictType {
        return self.dicts.items[data];
    }

    fn internNamedApp(self: *Table, app: NamedApp) std.mem.Allocator.Error!TypeId {
        if (app.args.len == 0) return self.intern(.{ .named = app.nominal });
        const ctx: MapContext = .{ .table = self };
        if (self.map.getKeyAdapted(LookupKey{ .named_app = app }, ctx)) |id| return id;

        const data = std.math.cast(u32, self.named_apps.items.len) orelse return error.OutOfMemory;
        try self.named_apps.ensureUnusedCapacity(self.allocator, 1);
        try self.items.ensureUnusedCapacity(self.allocator, 1);
        try self.map.ensureUnusedCapacityContext(self.allocator, 1, ctx);

        const args = try self.extra_arena.allocator().dupe(TypeId, app.args);
        self.named_apps.appendAssumeCapacity(.{
            .nominal = app.nominal,
            .args = args,
            .body = .none,
        });
        const id: TypeId = @fromBackingInt(std.math.cast(u32, self.items.items.len) orelse return error.OutOfMemory);
        self.items.appendAssumeCapacity(.{ .tag = .named_app, .data = data });
        self.map.putAssumeCapacityContext(id, {}, ctx);

        const template_body = self.nominalBody(app.nominal);
        if (template_body != .none) {
            const sub = try self.substituteTypeVars(template_body, args, 0);
            self.named_apps.items[data].body = sub;
        }
        return id;
    }

    fn namedAppAt(self: *const Table, data: u32) NamedApp {
        return self.named_apps.items[data];
    }

    pub const VarSubst = struct {
        index: u32,
        ty: TypeId,
    };

    const max_subst_depth: u32 = 256;

    /// Substitutes quantified `var` indices `0..args.len` inside `id` with `args`.
    pub fn substituteTypeVars(self: *Table, id: TypeId, args: []const TypeId, depth: u32) std.mem.Allocator.Error!TypeId {
        return self.substituteVarsImpl(id, .{ .dense = args }, depth);
    }

    /// Substitutes sparse `(var index, type)` pairs inside `id`, flattening any record/variant
    /// tail segments produced by substituting a row-tail variable.
    pub fn substituteTypePairs(self: *Table, id: TypeId, pairs: []const VarSubst) std.mem.Allocator.Error!TypeId {
        return self.substituteVarsImpl(id, .{ .sparse = pairs }, 0);
    }

    /// Rewrites occurrences of nominal handle `from` inside `id` to `to`.
    pub fn replaceNominal(self: *Table, id: TypeId, from: NominalId, to: NominalId) std.mem.Allocator.Error!TypeId {
        if (from == to) return id;
        return self.substituteVarsImpl(id, .{ .replace_nominal = .{ .from = from, .to = to } }, 0);
    }

    const SubstSource = union(enum) {
        dense: []const TypeId,
        sparse: []const VarSubst,
        replace_nominal: struct { from: NominalId, to: NominalId },

        fn lookup(self: SubstSource, index: u32) ?TypeId {
            return switch (self) {
                .dense => |args| if (index < args.len) args[index] else null,
                .sparse => |pairs| {
                    for (pairs) |pair| {
                        if (pair.index == index) return pair.ty;
                    }
                    return null;
                },
                .replace_nominal => null,
            };
        }
    };

    fn substituteVarsImpl(self: *Table, id: TypeId, src: SubstSource, depth: u32) std.mem.Allocator.Error!TypeId {
        if (depth >= max_subst_depth) return id;
        return switch (self.get(id)) {
            .prim => id,
            .named => |nid| if (src == .replace_nominal and nid == src.replace_nominal.from)
                self.intern(.{ .named = src.replace_nominal.to })
            else
                id,
            .@"var" => |v| src.lookup(v.index) orelse id,
            .list => |elem| {
                const next = try self.substituteVarsImpl(elem, src, depth + 1);
                return if (next == elem) id else self.intern(.{ .list = next });
            },
            .dict => |d| {
                const next_k = try self.substituteVarsImpl(d.key, src, depth + 1);
                const next_v = try self.substituteVarsImpl(d.value, src, depth + 1);
                return if (next_k == d.key and next_v == d.value) id else self.intern(.{ .dict = .{ .key = next_k, .value = next_v } });
            },
            .table => |row| {
                const next = try self.substituteVarsImpl(row, src, depth + 1);
                return if (next == row) id else self.intern(.{ .table = next });
            },
            .optional => |inner| {
                const next = try self.substituteVarsImpl(inner, src, depth + 1);
                return if (next == inner) id else self.intern(.{ .optional = next });
            },
            .task => |res| {
                const next = try self.substituteVarsImpl(res, src, depth + 1);
                return if (next == res) id else self.intern(.{ .task = next });
            },
            .widget => |row| {
                const next = try self.substituteVarsImpl(row, src, depth + 1);
                return if (next == row) id else self.intern(.{ .widget = next });
            },
            .face => |elem| {
                const next = try self.substituteVarsImpl(elem, src, depth + 1);
                return if (next == elem) id else self.intern(.{ .face = next });
            },
            .named_app => |app| {
                const next_nominal = if (src == .replace_nominal and app.nominal == src.replace_nominal.from)
                    src.replace_nominal.to
                else
                    app.nominal;
                var changed = next_nominal != app.nominal;
                const next_args = try self.allocator.alloc(TypeId, app.args.len);
                defer self.allocator.free(next_args);
                for (app.args, next_args) |arg, *dst| {
                    dst.* = try self.substituteVarsImpl(arg, src, depth + 1);
                    if (dst.* != arg) changed = true;
                }
                if (!changed) return id;
                return self.intern(.{ .named_app = .{ .nominal = next_nominal, .args = next_args } });
            },
            .record => |rec| self.substituteRowVars(id, rec, .record, src, depth),
            .variant => |rec| self.substituteRowVars(id, rec, .variant, src, depth),
            .func => |func| {
                var changed = false;
                const params = try self.allocator.alloc(TypeId, func.params.len);
                defer self.allocator.free(params);
                for (func.params, params) |param, *dst| {
                    dst.* = try self.substituteVarsImpl(param, src, depth + 1);
                    if (dst.* != param) changed = true;
                }
                const ret = try self.substituteVarsImpl(func.ret, src, depth + 1);
                if (ret != func.ret) changed = true;
                const effects = if (func.effects == .none)
                    TypeId.none
                else
                    try self.substituteVarsImpl(func.effects, src, depth + 1);
                if (effects != func.effects) changed = true;
                if (!changed) return id;
                return self.intern(.{ .func = .{ .params = params, .ret = ret, .effects = effects } });
            },
        };
    }

    fn substituteRowVars(
        self: *Table,
        id: TypeId,
        rec: RecordType,
        kind: enum { record, variant },
        src: SubstSource,
        depth: u32,
    ) std.mem.Allocator.Error!TypeId {
        var changed = false;
        var fields: std.ArrayList(Field) = .empty;
        defer fields.deinit(self.allocator);
        try fields.ensureTotalCapacity(self.allocator, rec.fields.len);
        const raw_tail = rec.tail;
        // Snapshot input fields before recursive interning can reallocate `self.records`.
        const orig_fields = try self.allocator.dupe(Field, rec.fields);
        defer self.allocator.free(orig_fields);
        for (orig_fields) |field| {
            const next_ty = try self.substituteVarsImpl(field.ty, src, depth + 1);
            if (next_ty != field.ty) changed = true;
            fields.appendAssumeCapacity(.{ .name = field.name, .ty = next_ty });
        }
        var tail = if (raw_tail == .none)
            TypeId.none
        else
            try self.substituteVarsImpl(raw_tail, src, depth + 1);
        if (tail != raw_tail) changed = true;
        // Flatten any nested record/variant segments produced by substituting a row-tail var
        // without re-substituting through `src` (which would collide with outer vars).
        var steps: u32 = 0;
        while (tail != .none and steps < max_subst_depth) : (steps += 1) {
            const ext_opt: ?RecordType = switch (kind) {
                .record => switch (self.get(tail)) {
                    .record => |ext| ext,
                    else => null,
                },
                .variant => switch (self.get(tail)) {
                    .variant => |ext| ext,
                    else => null,
                },
            };
            const ext = ext_opt orelse break;
            changed = true;
            try fields.appendSlice(self.allocator, ext.fields);
            if (ext.tail == tail) {
                tail = .none;
                break;
            }
            tail = ext.tail;
        }
        if (!changed) return id;
        const row: RecordType = .{ .fields = fields.items, .tail = tail, .ordered = rec.ordered };
        return switch (kind) {
            .record => self.intern(.{ .record = row }),
            .variant => self.intern(.{ .variant = row }),
        };
    }

    /// Whether `ty` is an unboxed scalar literal that can be inlined across modules without a slot.
    pub fn isScalar(ty: TypeId) bool {
        return switch (ty) {
            .int, .float, .bool, .type => true,
            else => false,
        };
    }

    /// Whether `ty` contains any type, row, or effect variable.
    pub fn hasTypeVar(self: *const Table, ty: TypeId) bool {
        return self.hasVar(ty, false);
    }

    /// Whether `ty` contains any type variable that affects runtime layout or monomorphization.
    /// Open variant tails and effect rows do not change uniform runtime representations.
    pub fn hasMonoTypeVar(self: *const Table, ty: TypeId) bool {
        return self.hasVar(ty, true);
    }

    fn hasVar(self: *const Table, ty: TypeId, mono_only: bool) bool {
        return switch (ty) {
            .none, .void, .type, .int, .float, .bool, .string, .decimal, .date, .time, .timestamp, .duration, .email, .url, .action, .view, .bytes, .chart, .dynamic, .data, .err => false,
            _ => switch (self.get(ty)) {
                .prim, .named => false,
                .named_app => |app| {
                    for (app.args) |arg| {
                        if (self.hasVar(arg, mono_only)) return true;
                    }
                    return false;
                },
                .@"var" => true,
                .list, .table, .optional, .task, .widget, .face => |inner| self.hasVar(inner, mono_only),
                .dict => |d| self.hasVar(d.key, mono_only) or self.hasVar(d.value, mono_only),
                .record => |rec| {
                    const closed = rec.tail == .none or rec.tail == .dynamic or (mono_only and rec.tail == .data);
                    if (!closed) return true;
                    for (rec.fields) |field| {
                        if (self.hasVar(field.ty, mono_only)) return true;
                    }
                    return false;
                },
                .variant => |rec| {
                    if (!mono_only and rec.tail != .none and rec.tail != .dynamic) return true;
                    for (rec.fields) |field| {
                        if (self.hasVar(field.ty, mono_only)) return true;
                    }
                    return false;
                },
                .func => |func| {
                    for (func.params) |param| {
                        if (self.hasVar(param, mono_only)) return true;
                    }
                    if (self.hasVar(func.ret, mono_only)) return true;
                    return !mono_only and func.effects != .none and self.hasVar(func.effects, mono_only);
                },
            },
        };
    }

    fn internFunc(self: *Table, func: Func) !TypeId {
        const ctx: MapContext = .{ .table = self };
        if (self.map.getKeyAdapted(LookupKey{ .func = func }, ctx)) |id| return id;

        const data = std.math.cast(u32, self.funcs.items.len) orelse return error.OutOfMemory;
        try self.funcs.ensureUnusedCapacity(self.allocator, 1);
        try self.items.ensureUnusedCapacity(self.allocator, 1);
        try self.map.ensureUnusedCapacityContext(self.allocator, 1, ctx);

        const params: []const TypeId = if (func.params.len == 0)
            &.{}
        else
            try self.extra_arena.allocator().dupe(TypeId, func.params);
        self.funcs.appendAssumeCapacity(.{
            .params = params,
            .ret = func.ret,
            .effects = func.effects,
        });
        return self.addItemAssumeCapacity(.{ .tag = .func, .data = data });
    }

    fn internRow(self: *Table, rec: RecordType, tag: Item.Tag) !TypeId {
        const ctx: MapContext = .{ .table = self };
        const already_canonical = rec.fields.len <= 1 or self.isCanonicalFieldOrder(rec.fields);
        const preserve_order = (tag == .record and rec.ordered and !already_canonical);

        const SortCtx = struct {
            table: *const Table,
            fields: []const Field,
            fn lessThan(c: @This(), a_wi: u32, b_wi: u32) bool {
                const a = c.fields[a_wi];
                const b = c.fields[b_wi];
                if (a.name == 0 and b.name == 0) return a_wi < b_wi;
                if (a.name == 0) return true;
                if (b.name == 0) return false;
                return switch (std.mem.order(u8, c.table.name(a.name), c.table.name(b.name))) {
                    .lt => true,
                    .gt => false,
                    .eq => a_wi < b_wi,
                };
            }
        };

        var sorted_buf: ?[]Field = null;
        defer if (sorted_buf) |buf| self.allocator.free(buf);
        const key_fields: []const Field = if (!preserve_order and !already_canonical) blk: {
            const order = try self.allocator.alloc(u32, rec.fields.len);
            defer self.allocator.free(order);
            for (order, 0..) |*idx, i| idx.* = @intCast(i);
            std.mem.sort(u32, order, SortCtx{ .table = self, .fields = rec.fields }, SortCtx.lessThan);
            const buf = try self.allocator.alloc(Field, rec.fields.len);
            sorted_buf = buf;
            for (order, 0..) |wi, slot| buf[slot] = rec.fields[wi];
            break :blk buf;
        } else rec.fields;

        const norm: RecordType = .{
            .fields = key_fields,
            .tail = rec.tail,
            .ordered = preserve_order,
        };
        const key: LookupKey = switch (tag) {
            .record => .{ .record = norm },
            .variant => .{ .variant = norm },
            else => unreachable,
        };
        if (self.map.getKeyAdapted(key, ctx)) |id| return id;

        const data = std.math.cast(u32, self.records.items.len) orelse return error.OutOfMemory;
        try self.records.ensureUnusedCapacity(self.allocator, 1);
        try self.items.ensureUnusedCapacity(self.allocator, 1);
        try self.map.ensureUnusedCapacityContext(self.allocator, 1, ctx);

        const fields: []const Field = if (key_fields.len == 0)
            &.{}
        else
            try self.extra_arena.allocator().dupe(Field, key_fields);
        var written_to_slot: ?[]const u32 = null;
        var slot_to_written: ?[]const u32 = null;
        if (preserve_order) {
            const arena = self.extra_arena.allocator();
            const s2w = try arena.alloc(u32, fields.len);
            const w2s = try arena.alloc(u32, fields.len);
            for (s2w, 0..) |*slot, i| slot.* = @intCast(i);
            std.mem.sort(u32, s2w, SortCtx{ .table = self, .fields = fields }, SortCtx.lessThan);
            for (s2w, 0..) |wi, slot| w2s[wi] = @intCast(slot);
            written_to_slot = w2s;
            slot_to_written = s2w;
        }
        self.records.appendAssumeCapacity(.{
            .fields = fields,
            .tail = rec.tail,
            .ordered = preserve_order,
            .written_to_slot = written_to_slot,
            .slot_to_written = slot_to_written,
        });
        return self.addItemAssumeCapacity(.{ .tag = tag, .data = data });
    }

    fn isCanonicalFieldOrder(self: *const Table, fields: []const Field) bool {
        var saw_named = false;
        var prev_name: []const u8 = "";
        for (fields) |field| {
            if (field.name == 0) {
                if (saw_named) return false;
                continue;
            }
            const cur_name = self.name(field.name);
            if (saw_named and std.mem.order(u8, prev_name, cur_name) == .gt) return false;
            saw_named = true;
            prev_name = cur_name;
        }
        return true;
    }

    fn addItem(self: *Table, item: Item) !TypeId {
        const ctx: MapContext = .{ .table = self };
        try self.items.ensureUnusedCapacity(self.allocator, 1);
        try self.map.ensureUnusedCapacityContext(self.allocator, 1, ctx);
        return self.addItemAssumeCapacity(item);
    }

    fn addItemAssumeCapacity(self: *Table, item: Item) TypeId {
        const ctx: MapContext = .{ .table = self };
        const id: TypeId = @fromBackingInt(@intCast(self.items.items.len));
        self.items.appendAssumeCapacity(item);
        self.map.putAssumeCapacityContext(id, {}, ctx);
        return id;
    }

    fn funcAt(self: *const Table, data: u32) Func {
        return self.funcs.items[data];
    }

    fn recordAt(self: *const Table, data: u32) RecordType {
        return self.records.items[data];
    }

    /// Position of a written field in the canonical runtime layout: unnamed fields first in
    /// written order, then named fields sorted by name. Layout depends only on the field
    /// set, so order-lenient unified row variants share it.
    pub fn canonicalIndexOfNames(self: *const Table, names: []const u32, written: usize) usize {
        const target = names[written];
        var rank: usize = 0;
        if (target == 0) {
            for (names[0..written]) |name_id| {
                if (name_id == 0) rank += 1;
            }
            return rank;
        }
        const target_name = self.name(target);
        for (names, 0..) |name_id, index| {
            if (name_id == 0) {
                rank += 1;
                continue;
            }
            if (index == written) continue;
            const ord = std.mem.order(u8, self.name(name_id), target_name);
            if (ord == .lt or (ord == .eq and index < written)) rank += 1;
        }
        return rank;
    }

    pub fn canonicalIndex(self: *const Table, fields: []const Field, written: usize) usize {
        const target = fields[written];
        var rank: usize = 0;
        if (target.name == 0) {
            for (fields[0..written]) |field| {
                if (field.name == 0) rank += 1;
            }
            return rank;
        }
        const target_name = self.name(target.name);
        for (fields, 0..) |field, index| {
            if (field.name == 0) {
                rank += 1;
                continue;
            }
            if (index == written) continue;
            const ord = std.mem.order(u8, self.name(field.name), target_name);
            if (ord == .lt or (ord == .eq and index < written)) rank += 1;
        }
        return rank;
    }

    /// Runtime Schema for a written-order row type: canonical slot storage with a
    /// written->canonical display permutation: the same convention emitted tables use, shared
    pub fn typeIsNullable(self: *const Table, ty: TypeId) bool {
        return switch (self.get(self.unfolded(ty))) {
            .optional => true,
            else => false,
        };
    }

    pub fn writtenIndexOfName(fields: []const Field, name_id: u32) ?usize {
        for (fields, 0..) |field, index| {
            if (field.name == name_id) return index;
        }
        return null;
    }

    /// Static field type at a runtime schema slot. Record fields retain their written order for
    /// display, while table columns and row `get` operations use canonical slots.
    pub fn recordFieldTypeForSlot(self: *const Table, record_ty: TypeId, slot: usize) ?TypeId {
        const rec = self.recordType(record_ty) orelse return null;
        if (slot >= rec.fields.len) return null;
        return rec.slotField(slot).ty;
    }

    /// The observable form of a type, as carried by type values: effect rows keep only
    /// their tag names: operation signatures and row tails are inference-internal and
    /// never printed, and type values compare by TypeId, so the value must carry exactly
    /// what the printer shows.
    pub fn observable(self: *Table, id: TypeId) std.mem.Allocator.Error!TypeId {
        switch (self.get(id)) {
            .prim, .@"var", .named => return id,
            .named_app => |app| {
                const args = try self.allocator.alloc(TypeId, app.args.len);
                defer self.allocator.free(args);
                for (app.args, args) |arg, *dst| dst.* = try self.observable(arg);
                return self.intern(.{ .named_app = .{ .nominal = app.nominal, .args = args } });
            },
            .list => |elem| return self.intern(.{ .list = try self.observable(elem) }),
            .dict => |d| return self.intern(.{ .dict = .{ .key = try self.observable(d.key), .value = try self.observable(d.value) } }),
            .table => |row| return self.intern(.{ .table = try self.observable(row) }),
            .optional => |inner| return self.intern(.{ .optional = try self.observable(inner) }),
            .task => |result| return self.intern(.{ .task = try self.observable(result) }),
            .face => |elem| return self.intern(.{ .face = try self.observable(elem) }),
            .widget => {
                const elem = try self.observable(self.widgetElem(id) orelse .none);
                const row = try self.intern(.{ .record = .{ .fields = &.{
                    .{ .name = try self.internName("default"), .ty = elem },
                }, .tail = .dynamic } });
                return self.intern(.{ .widget = row });
            },
            .record => |rec| return self.observableRow(rec, false, .record),
            .variant => |rec| return self.observableRow(rec, false, .variant),
            .func => |func| {
                var params: std.ArrayList(TypeId) = .empty;
                defer params.deinit(self.allocator);
                try params.appendSlice(self.allocator, func.params);
                for (params.items) |*param| param.* = try self.observable(param.*);
                const ret = try self.observable(func.ret);
                const effects = if (func.effects == .none)
                    TypeId.none
                else switch (self.get(func.effects)) {
                    .record => |rec| if (rec.fields.len == 0) TypeId.none else try self.observableRow(rec, true, .record),
                    else => TypeId.none,
                };
                return self.intern(.{ .func = .{
                    .params = params.items,
                    .ret = ret,
                    .effects = effects,
                } });
            },
        }
    }

    fn observableRow(
        self: *Table,
        rec: RecordType,
        erase_field_types: bool,
        kind: enum { record, variant },
    ) std.mem.Allocator.Error!TypeId {
        var fields: std.ArrayList(Field) = .empty;
        defer fields.deinit(self.allocator);
        try fields.appendSlice(self.allocator, rec.fields);
        for (fields.items) |*field| {
            field.ty = if (erase_field_types) .none else try self.observable(field.ty);
        }
        const tail = if (erase_field_types) .none else rec.tail;
        const row: RecordType = .{
            .fields = fields.items,
            .tail = tail,
            .ordered = !erase_field_types and rec.ordered,
        };
        return switch (kind) {
            .record => self.intern(.{ .record = row }),
            .variant => self.intern(.{ .variant = row }),
        };
    }

    /// Whether calling a value of this function type may perform an effect, a trap included:
    /// its effect row names one or carries an unresolved polymorphic effect-row tail. Anything
    /// that is not a function with a readable row is treated as performing.
    pub fn performs(self: *const Table, fn_ty: TypeId) bool {
        const func = switch (self.get(fn_ty)) {
            .func => |func| func,
            else => return true,
        };
        if (func.effects == .none) return false;
        return switch (self.get(func.effects)) {
            .record => |rec| rec.fields.len > 0 or rec.tail != .none,
            else => true,
        };
    }

    /// Structured effect summary derived from a function's effect row and SSA ops.
    /// Separates total functions, abort-only traps (still inlineable and batch-vectorizable
    /// under active masks), ambient reads, and general/resumable effects.
    pub const EffectSummary = packed struct(u8) {
        /// May raise an abort-only trap (`!div-by-zero`, `!null`, `!assert-failed`, `!parse-error`).
        abort_traps: bool = false,
        /// May read reactive cell slots or ambient parameters.
        reads_ambient: bool = false,
        /// May perform a general/resumable effect, I/O, or invoke an unresolved effect tail.
        general_effects: bool = false,
        _pad: u5 = 0,

        pub const pure: EffectSummary = .{};

        pub fn isTotal(self: EffectSummary) bool {
            return !self.abort_traps and !self.general_effects;
        }

        pub fn isInlineable(self: EffectSummary) bool {
            return !self.general_effects;
        }

        pub fn isBatchable(self: EffectSummary) bool {
            return !self.general_effects;
        }

        pub fn hasSideEffectsOrTraps(self: EffectSummary) bool {
            return self.abort_traps or self.general_effects;
        }

        pub fn merge(self: EffectSummary, other: EffectSummary) EffectSummary {
            return .{
                .abort_traps = self.abort_traps or other.abort_traps,
                .reads_ambient = self.reads_ambient or other.reads_ambient,
                .general_effects = self.general_effects or other.general_effects,
            };
        }

        pub fn bits(self: EffectSummary) u8 {
            return @bitCast(self);
        }
    };

    /// Classifies a function's effect row into an `EffectSummary`.
    pub fn classifyEffectRow(self: *const Table, effects: TypeId) EffectSummary {
        if (effects == .none) return .pure;
        return switch (self.get(effects)) {
            .record => |rec| blk: {
                var summary: EffectSummary = .{};
                if (rec.tail != .none) summary.general_effects = true;
                for (rec.fields) |field| {
                    const eff_name = self.name(field.name);
                    if (sym.isTrapEffectName(eff_name) or std.mem.eql(u8, eff_name, "parse-error")) {
                        summary.abort_traps = true;
                    } else {
                        summary.general_effects = true;
                    }
                }
                break :blk summary;
            },
            else => .{ .general_effects = true },
        };
    }

    /// Whether a Func's effect row records no general/resumable effects and carries no
    /// polymorphic tail (which could instantiate to an effectful callback).
    pub fn isPureEffectRow(self: *const Table, effects: TypeId) bool {
        return !self.classifyEffectRow(effects).general_effects;
    }

    pub fn get(self: *const Table, id: TypeId) Type {
        const item = self.items.items[@backingInt(id)];
        return switch (item.tag) {
            .prim => .{ .prim = @fromBackingInt(@intCast(item.data)) },
            .list => .{ .list = @fromBackingInt(item.data) },
            .dict => .{ .dict = self.dictAt(item.data) },
            .record => .{ .record = self.recordAt(item.data) },
            .variant => .{ .variant = self.recordAt(item.data) },
            .table => .{ .table = @fromBackingInt(item.data) },
            .func => .{ .func = self.funcAt(item.data) },
            .optional => .{ .optional = @fromBackingInt(item.data) },
            .task => .{ .task = @fromBackingInt(item.data) },
            .widget => .{ .widget = @fromBackingInt(item.data) },
            .face => .{ .face = @fromBackingInt(item.data) },
            .named => .{ .named = @fromBackingInt(item.data) },
            .named_app => .{ .named_app = self.namedAppAt(item.data) },
            .@"var" => .{ .@"var" = @bitCast(item.data) },
        };
    }

    pub fn hashInto(self: *const Table, id: TypeId, hasher: *std.hash.Wyhash) void {
        const item = self.items.items[@backingInt(id)];
        hasher.update(&.{@backingInt(item.tag)});
        switch (item.tag) {
            .prim, .@"var" => hasher.update(std.mem.asBytes(&item.data)),
            .named => {
                const info = self.nominalInfo(@fromBackingInt(item.data));
                hasher.update(std.mem.asBytes(&info.key.module));
                const named = self.name(info.name);
                const name_len: u32 = @intCast(named.len);
                hasher.update(std.mem.asBytes(&name_len));
                hasher.update(named);
            },
            .named_app => {
                const app = self.namedAppAt(item.data);
                const info = self.nominalInfo(app.nominal);
                hasher.update(std.mem.asBytes(&info.key.module));
                const named = self.name(info.name);
                const name_len: u32 = @intCast(named.len);
                hasher.update(std.mem.asBytes(&name_len));
                hasher.update(named);
                for (app.args) |arg| self.hashInto(arg, hasher);
                hasher.update(&.{0});
            },
            .list, .table, .optional, .task, .widget, .face => self.hashInto(@fromBackingInt(item.data), hasher),
            .dict => {
                const dict = self.dictAt(item.data);
                self.hashInto(dict.key, hasher);
                self.hashInto(dict.value, hasher);
            },
            .record, .variant => {
                const rec = self.recordAt(item.data);
                for (rec.fields) |field| {
                    const field_name = self.name(field.name);
                    const name_len: u32 = @intCast(field_name.len);
                    hasher.update(std.mem.asBytes(&name_len));
                    hasher.update(field_name);
                    self.hashInto(field.ty, hasher);
                }
                hasher.update(&.{0});
                if (rec.tail != .none) self.hashInto(rec.tail, hasher);
            },
            .func => {
                const func = self.funcAt(item.data);
                for (func.params) |param| self.hashInto(param, hasher);
                hasher.update(&.{0});
                self.hashInto(func.ret, hasher);
                if (func.effects != .none) self.hashInto(func.effects, hasher);
            },
        }
    }

    /// Formats in source syntax with a single leading colon: :int, :[int],
    /// :{name = string}, :(fn string -> int). Variables are lettered by first appearance
    /// within one format call.
    pub fn format(self: *const Table, id: TypeId, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var namer = VarNamer{};
        try writer.writeByte(':');
        try self.formatWith(id, &namer, writer);
    }

    fn formatWith(self: *const Table, id: TypeId, namer: *VarNamer, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.get(id)) {
            .prim => |prim| try writer.writeAll(@tagName(prim)),
            .list => |elem| {
                try writer.writeByte('[');
                try self.formatWith(elem, namer, writer);
                try writer.writeByte(']');
            },
            .record => |rec| {
                try writer.writeByte('{');
                for (rec.fields, 0..) |field, index| {
                    if (index > 0) try writer.writeByte(' ');
                    if (field.name != 0) try writeNameEq(writer, self.name(field.name));
                    try self.formatWith(field.ty, namer, writer);
                }
                if (rec.tail != .none and rec.tail != .dynamic and rec.tail != .data) {
                    if (rec.fields.len > 0) try writer.writeByte(' ');
                    try writer.writeAll("| ");
                    try self.formatWith(rec.tail, namer, writer);
                }
                try writer.writeByte('}');
            },
            .variant => |rec| {
                try writer.writeAll("(one-of");
                for (rec.fields) |field| {
                    try writer.writeByte(' ');
                    try writeName(writer, self.name(field.name));
                    if (field.ty != .void) {
                        try writer.writeAll(" = ");
                        try self.formatWith(field.ty, namer, writer);
                    }
                }
                if (rec.tail != .none and rec.tail != .dynamic and rec.tail != .data) {
                    try writer.writeAll(" | ");
                    try self.formatWith(rec.tail, namer, writer);
                }
                try writer.writeByte(')');
            },
            .table => |row| switch (self.get(row)) {
                .record => |rec| {
                    try writer.writeByte('|');
                    for (rec.fields, 0..) |field, index| {
                        if (index > 0) try writer.writeByte(' ');
                        if (field.name != 0) try writeNameEq(writer, self.name(field.name));
                        try self.formatWith(field.ty, namer, writer);
                    }
                    if (rec.tail != .none) {
                        try writer.writeAll(" | ");
                        try self.formatWith(rec.tail, namer, writer);
                    }
                    try writer.writeByte('|');
                },
                else => {
                    try writer.writeByte('|');
                    try self.formatWith(row, namer, writer);
                    try writer.writeByte('|');
                },
            },
            .func => |func| {
                try writer.writeAll("(fn");
                for (func.params) |param| {
                    try writer.writeByte(' ');
                    try self.formatWith(param, namer, writer);
                }
                try writer.writeAll(" -> ");
                try self.formatWith(func.ret, namer, writer);
                if (func.effects != .none) {
                    if (self.get(func.effects) == .record) {
                        for (self.get(func.effects).record.fields) |entry| {
                            try writer.print(" !{s}", .{self.name(entry.name)});
                        }
                    }
                }
                try writer.writeByte(')');
            },
            .optional => |inner| {
                try self.formatWith(inner, namer, writer);
                try writer.writeByte('?');
            },
            .task => |result| {
                try writer.writeAll("(task ");
                try self.formatWith(result, namer, writer);
                try writer.writeByte(')');
            },
            .face => |elem| {
                try writer.writeAll("(face ");
                try self.formatWith(elem, namer, writer);
                try writer.writeByte(')');
            },
            .dict => |d| {
                try writer.writeAll("(dict ");
                try self.formatWith(d.key, namer, writer);
                try writer.writeByte(' ');
                try self.formatWith(d.value, namer, writer);
                try writer.writeByte(')');
            },
            .widget => {
                try writer.writeAll("(state ");
                try self.formatWith(self.widgetElem(id) orelse .none, namer, writer);
                try writer.writeByte(')');
            },
            .named => |nid| try writer.writeAll(self.nominalName(nid)),
            .named_app => |app| {
                try writer.writeByte('(');
                try writer.writeAll(self.nominalName(app.nominal));
                for (app.args) |arg| {
                    try writer.writeByte(' ');
                    try self.formatWith(arg, namer, writer);
                }
                try writer.writeByte(')');
            },
            .@"var" => |v| try namer.write(v, writer),
        }
    }
};

/// Writes a field or tag name as source: backtick-quoted when it does not scan as a plain
/// identifier (a multi-word column), so printed types and values read back.
pub fn writeName(writer: *std.Io.Writer, name: []const u8) std.Io.Writer.Error!void {
    if (identifier.isPlain(name)) return writer.writeAll(name);
    try writer.print("`{s}`", .{name});
}

pub fn writeNameEq(writer: *std.Io.Writer, name: []const u8) std.Io.Writer.Error!void {
    try writeName(writer, name);
    try writer.writeAll(" = ");
}

const VarNamer = struct {
    seen: [26]Seen = undefined,
    count: usize = 0,

    const Seen = struct { index: u32, base: u8 };

    fn write(self: *VarNamer, v: Var, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const base = baseOf(v.constraint);
        var same_base: usize = 0;
        const position = for (self.seen[0..self.count]) |entry| {
            if (entry.base != base) continue;
            if (entry.index == v.index) break same_base;
            same_base += 1;
        } else blk: {
            if (self.count < self.seen.len) {
                self.seen[self.count] = .{ .index = v.index, .base = base };
                self.count += 1;
            }
            break :blk same_base;
        };
        if (base == 0) {
            return writer.writeByte('a' + @as(u8, @intCast(position % 26)));
        }
        try writer.writeAll(baseName(base));
        if (position > 0) try writer.print("{d}", .{position + 1});
    }

    fn baseOf(constraint: Constraint) u8 {
        if (constraint.frac) return 5;
        if (constraint.num) return 1;
        if (constraint.ord) return 2;
        if (constraint.eq) return 3;
        if (constraint.seq) return 4;
        return 0;
    }

    fn baseName(base: u8) []const u8 {
        return switch (base) {
            1 => "num",
            2 => "ord",
            3 => "eq",
            4 => "seq",
            5 => "frac",
            else => "",
        };
    }
};

fn structuralHash(table: *const Table, id: TypeId) u64 {
    var hasher = std.hash.Wyhash.init(0);
    table.hashInto(id, &hasher);
    return hasher.final();
}

test "primitives occupy reserved handles" {
    var table = try Table.init(std.testing.allocator);
    defer table.deinit();

    try std.testing.expectEqual(Type{ .prim = .none }, table.get(.none));
    try std.testing.expectEqual(Type{ .prim = .int }, table.get(.int));
    try std.testing.expectEqual(Type{ .prim = .float }, table.get(.float));
    try std.testing.expectEqual(Type{ .prim = .bool }, table.get(.bool));
    try std.testing.expectEqual(Type{ .prim = .type }, table.get(.type));
    try std.testing.expectEqual(Type{ .prim = .string }, table.get(.string));
}

test "structured types intern to deduplicated handles" {
    var table = try Table.init(std.testing.allocator);
    defer table.deinit();

    const a = try table.intern(.{ .list = .int });
    const b = try table.intern(.{ .list = .int });
    const c = try table.intern(.{ .list = .float });
    try std.testing.expectEqual(a, b);
    try std.testing.expect(a != c);
    try std.testing.expectEqual(Type{ .list = .int }, table.get(a));

    const f = try table.intern(.{ .func = .{ .params = &.{.int}, .ret = .float } });
    const g = try table.intern(.{ .func = .{ .params = &.{.int}, .ret = .float } });
    const h = try table.intern(.{ .func = .{ .params = &.{.float}, .ret = .float } });
    try std.testing.expectEqual(f, g);
    try std.testing.expect(f != h);

    const name = try table.internName("age");
    const r1 = try table.intern(.{ .record = .{ .fields = &.{.{ .name = name, .ty = .int }} } });
    const r2 = try table.intern(.{ .record = .{ .fields = &.{.{ .name = name, .ty = .int }} } });
    const r3 = try table.intern(.{ .record = .{ .fields = &.{.{ .name = name, .ty = .float }} } });
    try std.testing.expectEqual(r1, r2);
    try std.testing.expect(r1 != r3);
    try std.testing.expectEqualSlices(Field, &.{.{ .name = name, .ty = .int }}, table.get(r1).record.fields);
}

test "structural hash is stable across tables with different intern orders" {
    var first = try Table.init(std.testing.allocator);
    defer first.deinit();
    var second = try Table.init(std.testing.allocator);
    defer second.deinit();

    const direct = try first.intern(.{ .list = .int });
    _ = try second.intern(.{ .list = .float });
    const reordered = try second.intern(.{ .list = .int });

    try std.testing.expect(direct != reordered);
    try std.testing.expectEqual(structuralHash(&first, direct), structuralHash(&second, reordered));
    try std.testing.expect(structuralHash(&first, direct) != structuralHash(&first, .int));

    const name_a = try first.internName("age");
    const record_a = try first.intern(.{ .record = .{ .fields = &.{.{ .name = name_a, .ty = .int }} } });
    _ = try second.internName("padding");
    const name_b = try second.internName("age");
    const record_b = try second.intern(.{ .record = .{ .fields = &.{.{ .name = name_b, .ty = .int }} } });
    try std.testing.expectEqual(structuralHash(&first, record_a), structuralHash(&second, record_b));

    const named_a = try first.internNamed(.{ .module = 1, .binding = 10 }, "Widget");
    const named_b = try second.internNamed(.{ .module = 1, .binding = 99 }, "Widget");
    try std.testing.expectEqual(structuralHash(&first, named_a), structuralHash(&second, named_b));

    const other_mod = try first.internNamed(.{ .module = 2, .binding = 10 }, "Widget");
    try std.testing.expect(named_a != other_mod);
    try std.testing.expect(structuralHash(&first, named_a) != structuralHash(&first, other_mod));
}

test "cyclic named types do not overflow typeIsNullable" {
    var table = try Table.init(std.testing.allocator);
    defer table.deinit();

    const nid = try table.internNominal(.{ .module = 0, .binding = 1 }, "Loop");
    const loop_ty = try table.intern(.{ .named = nid });
    table.setNominalBody(nid, loop_ty);
    try std.testing.expect(!table.typeIsNullable(loop_ty));
}

test "nominal types are scoped by module and unfoldStructural preserves recursive cycles" {
    var table = try Table.init(std.testing.allocator);
    defer table.deinit();

    const a_id = try table.internNominal(.{ .module = 1, .binding = 5 }, "User");
    const b_id = try table.internNominal(.{ .module = 2, .binding = 5 }, "User");
    try std.testing.expect(a_id != b_id);
    const a_ty = try table.intern(.{ .named = a_id });
    const b_ty = try table.intern(.{ .named = b_id });
    try std.testing.expect(a_ty != b_ty);

    const id_name = try table.internName("id");
    const name_name = try table.internName("name");
    const a_body = try table.intern(.{ .record = .{ .fields = &.{.{ .name = id_name, .ty = .int }} } });
    const b_body = try table.intern(.{ .record = .{ .fields = &.{.{ .name = name_name, .ty = .string }} } });
    table.setNominalBody(a_id, a_body);
    table.setNominalBody(b_id, b_body);
    try std.testing.expectEqual(a_body, table.unfolded(a_ty));
    try std.testing.expectEqual(b_body, table.unfolded(b_ty));

    const list_a = try table.intern(.{ .list = a_ty });
    const expected_list = try table.intern(.{ .list = a_body });
    try std.testing.expectEqual(expected_list, try table.unfoldStructural(list_a));

    // Recursive nominal type unfolds outer layer while keeping back-edge nominal handle.
    const tree_id = try table.internNominal(.{ .module = 1, .binding = 6 }, "Tree");
    const tree_ty = try table.intern(.{ .named = tree_id });
    const tree_body = try table.intern(.{ .record = .{ .fields = &.{
        .{ .name = id_name, .ty = .int },
        .{ .name = name_name, .ty = try table.intern(.{ .optional = tree_ty }) },
    } } });
    table.setNominalBody(tree_id, tree_body);
    try std.testing.expectEqual(tree_body, try table.unfoldStructural(tree_ty));
}

test "types format structurally" {
    var table = try Table.init(std.testing.allocator);
    defer table.deinit();

    var buf: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try table.format(try table.intern(.{ .list = try table.intern(.{ .list = .bool }) }), &writer);
    try std.testing.expectEqualStrings(":[[bool]]", writer.buffered());

    const v0 = try table.intern(.{ .@"var" = .{ .index = 7 } });
    const identity = try table.intern(.{ .func = .{ .params = &.{v0}, .ret = v0 } });
    writer = .fixed(&buf);
    try table.format(identity, &writer);
    try std.testing.expectEqualStrings(":(fn a -> a)", writer.buffered());

    const n0 = try table.intern(.{ .@"var" = .{ .index = 0, .constraint = .numeric } });
    const n1 = try table.intern(.{ .@"var" = .{ .index = 1, .constraint = .numeric } });
    const arith = try table.intern(.{ .func = .{ .params = &.{ n0, n1 }, .ret = n0 } });
    writer = .fixed(&buf);
    try table.format(arith, &writer);
    try std.testing.expectEqualStrings(":(fn num num2 -> num)", writer.buffered());

    const name = try table.internName("name");
    const rec = try table.intern(.{ .record = .{ .fields = &.{
        .{ .name = name, .ty = .string },
        .{ .name = 0, .ty = .int },
    } } });
    writer = .fixed(&buf);
    try table.format(rec, &writer);
    try std.testing.expectEqualStrings(":{int name = string}", writer.buffered());
}

test "record and func slices remain pointer-stable across many intern calls" {
    var table = try Table.init(std.testing.allocator);
    defer table.deinit();

    const a_name = try table.internName("a");
    const rec_id = try table.intern(.{ .record = .{ .fields = &.{
        .{ .name = a_name, .ty = .int },
        .{ .name = 0, .ty = .string },
    } } });
    const fn_id = try table.intern(.{ .func = .{ .params = &.{ .int, .bool }, .ret = .string } });

    const rec_fields = table.get(rec_id).record.fields;
    const fn_params = table.get(fn_id).func.params;

    // Intern enough distinct records and functions to force multiple arena slabs and map rehashes,
    // including passing `rec_fields`/`fn_params` directly back into `intern`.
    for (0..512) |i| {
        const v = try table.intern(.{ .@"var" = .{ .index = @intCast(i) } });
        _ = try table.intern(.{ .record = .{ .fields = &.{ .{ .name = a_name, .ty = v }, .{ .name = 0, .ty = .int } } } });
        _ = try table.intern(.{ .func = .{ .params = &.{ v, .int, .string }, .ret = v } });
    }
    const same_rec = try table.intern(.{ .record = .{ .fields = rec_fields } });
    const same_fn = try table.intern(.{ .func = .{ .params = fn_params, .ret = .string } });
    try std.testing.expectEqual(rec_id, same_rec);
    try std.testing.expectEqual(fn_id, same_fn);
    try std.testing.expectEqual(@as(u32, 0), rec_fields[0].name);
    try std.testing.expectEqual(TypeId.string, rec_fields[0].ty);
    try std.testing.expectEqual(a_name, rec_fields[1].name);
    try std.testing.expectEqual(TypeId.bool, fn_params[1]);
}

test "RecordType precomputes O(1) canonical and written permutations" {
    var table = try Table.init(std.testing.allocator);
    defer table.deinit();

    const z = try table.internName("z");
    const a = try table.internName("a");
    const m = try table.internName("m");

    // Already canonical: unnamed then sorted named -> no permutation slices allocated.
    const sorted_id = try table.intern(.{ .record = .{ .fields = &.{
        .{ .name = 0, .ty = .bool },
        .{ .name = a, .ty = .int },
        .{ .name = m, .ty = .string },
    } } });
    const sorted_rec = table.get(sorted_id).record;
    try std.testing.expect(sorted_rec.written_to_slot == null);
    try std.testing.expect(sorted_rec.slot_to_written == null);
    try std.testing.expectEqual(@as(usize, 2), sorted_rec.canonicalSlot(2));
    try std.testing.expectEqual(TypeId.string, sorted_rec.slotField(2).ty);

    // Ordered table row (non-canonical): z, unnamed, a, unnamed2 -> canonical slots: [unnamed(1), unnamed2(3), a(2), z(0)]
    const mixed_id = try table.intern(.{ .record = .{ .fields = &.{
        .{ .name = z, .ty = .int },
        .{ .name = 0, .ty = .bool },
        .{ .name = a, .ty = .string },
        .{ .name = 0, .ty = .float },
    }, .ordered = true } });
    const mixed = table.get(mixed_id).record;
    try std.testing.expect(mixed.written_to_slot != null);
    for (0..mixed.fields.len) |wi| {
        const expected_slot = table.canonicalIndex(mixed.fields, wi);
        try std.testing.expectEqual(expected_slot, mixed.canonicalSlot(wi));
        try std.testing.expectEqual(wi, mixed.writtenIndex(expected_slot));
        try std.testing.expectEqual(mixed.fields[wi].ty, mixed.slotField(expected_slot).ty);
    }

    // Unordered records, variants, and effect rows canonicalize on intern so permutations share one TypeId.
    const r_za = try table.intern(.{ .record = .{ .fields = &.{
        .{ .name = z, .ty = .int },
        .{ .name = a, .ty = .string },
    } } });
    const r_az = try table.intern(.{ .record = .{ .fields = &.{
        .{ .name = a, .ty = .string },
        .{ .name = z, .ty = .int },
    } } });
    try std.testing.expectEqual(r_az, r_za);
    try std.testing.expect(table.get(r_za).record.written_to_slot == null);

    const v_za = try table.intern(.{ .variant = .{ .fields = &.{
        .{ .name = z, .ty = .void },
        .{ .name = a, .ty = .int },
    } } });
    const v_az = try table.intern(.{ .variant = .{ .fields = &.{
        .{ .name = a, .ty = .int },
        .{ .name = z, .ty = .void },
    } } });
    try std.testing.expectEqual(v_az, v_za);

    // Ordered table rows keep distinct TypeIds when column order differs, while matching canonical when already sorted.
    const t_za = try table.intern(.{ .record = .{ .fields = &.{
        .{ .name = z, .ty = .int },
        .{ .name = a, .ty = .string },
    }, .ordered = true } });
    const t_az = try table.intern(.{ .record = .{ .fields = &.{
        .{ .name = a, .ty = .string },
        .{ .name = z, .ty = .int },
    }, .ordered = true } });
    try std.testing.expect(t_za != t_az);
    try std.testing.expectEqual(r_az, t_az);
}
