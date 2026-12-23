//! Read-only display-order projection over a runtime columnar `Table`.

const std = @import("std");
const obj_mod = @import("object.zig");
const page_memory = @import("page_memory.zig");
const presentation = @import("kiki_presentation");
const type_abi = @import("type_abi.zig");
const type_table = @import("type_table.zig");

const Table = type_table.Table;
const TypeId = type_table.TypeId;
const Field = type_table.Field;

pub const RuntimeTableCell = struct {
    ty: TypeId,
    ref: obj_mod.SeqRef,
    is_null: bool,
};

pub const TableFace = enum(u8) {
    table = 0,
    board = 1,
    calendar = 2,
};

pub const RuntimeTableView = struct {
    table_ty: TypeId = .none,
    row_type: TypeId,
    value: *obj_mod.Table,
    face: TableFace = .table,
    face_column: ?*obj_mod.StringObject = null,
    /// Optional refcounted `MemoryLedger` from the producing scheduler so releasing the last
    /// external view reference still decrements the page's live durable memory counter.
    ledger: ?*page_memory.MemoryLedger = null,
    /// Each display column's canonical slot and static field, resolved once when the view is
    /// made. A slot's field is found by ranking the row type's field names, too slow to
    /// repeat for every cell of a large table; every per-cell helper indexes these instead.
    columns: [obj_mod.max_table_columns]Column = undefined,

    pub const Column = struct {
        slot: u16,
        /// Null for a column only the runtime schema knows (a dynamic read's extra column).
        field: ?Field,
    };

    pub fn fromViewObject(types: *const Table, view_obj: *obj_mod.ViewObject) ?RuntimeTableView {
        const mark = view_obj.markKind();
        const face: TableFace = switch (mark) {
            .table_view => .table,
            .board_view => .board,
            .calendar_view => .calendar,
            else => return null,
        };
        if (view_obj.count == 0) return null;
        const item = view_obj.items()[0];
        if (item.itemKind() != .object or item.a == 0) return null;
        const table_ty: TypeId = @fromBackingInt(@as(u32, @truncate(item.b)));
        var view = initTable(types, table_ty, item.a) orelse return null;
        view.face = face;
        view.face_column = if (view_obj.param != 0) obj_mod.ptrFromInt(*obj_mod.StringObject, view_obj.param) else null;
        return view;
    }

    pub fn init(types: *const Table, id: TypeId, value_bits: u64) ?RuntimeTableView {
        if (value_bits == 0) return null;
        if (types.unfolded(id) == .view) {
            if (obj_mod.ViewObject.fromBits(value_bits)) |view_obj| return fromViewObject(types, view_obj);
            return null;
        }
        return initTable(types, id, value_bits);
    }

    fn initTable(types: *const Table, id: TypeId, value_bits: u64) ?RuntimeTableView {
        if (value_bits == 0) return null;
        const row = tableRowType(types, id) orelse return null;
        const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, value_bits);
        if (header.type_tag != .table) return null;
        const tbl: *obj_mod.Table = @ptrCast(@alignCast(header));
        var view: RuntimeTableView = .{ .table_ty = id, .row_type = row, .value = tbl };
        const rec = types.get(row).record;
        for (0..tbl.schema.fields_len) |display_column| {
            const s = type_abi.displaySlot(tbl.schema, rec, display_column);
            view.columns[display_column] = .{
                .slot = @intCast(s),
                .field = type_abi.runtimeFieldForSlot(types, tbl.schema, rec, s, rec.tail == .dynamic),
            };
        }
        return view;
    }

    pub fn withLedger(self: RuntimeTableView, ledger: ?*page_memory.MemoryLedger) RuntimeTableView {
        var copy = self;
        copy.ledger = ledger;
        return copy;
    }

    pub fn retain(self: RuntimeTableView) void {
        obj_mod.retain(@ptrCast(self.value));
        if (self.face_column) |col| obj_mod.retain(@ptrCast(col));
        if (self.ledger) |l| l.retain();
    }

    pub fn release(self: RuntimeTableView, allocator: std.mem.Allocator) void {
        obj_mod.releaseTracked(@ptrCast(self.value), allocator, self.ledger);
        if (self.face_column) |col| obj_mod.releaseTracked(@ptrCast(col), allocator, self.ledger);
        if (self.ledger) |l| l.release();
    }

    pub fn faceColumn(self: *const RuntimeTableView) []const u8 {
        return if (self.face_column) |col| col.asSlice() else "";
    }

    /// Raw heap pointer bits of a `:view` cell (which may be a `*ViewObject` or a zero-copy
    /// coerced `*StringObject`), or null when out of range, non-view, or null.
    pub fn cellViewBits(self: *const RuntimeTableView, display_column: usize, row: usize) ?u64 {
        if (row >= self.value.row_count or display_column >= self.value.schema.fields_len) return null;
        const s = self.slot(display_column);
        if (self.value.schema.fieldType(s) != .record) return null;
        const ref = obj_mod.seqResolve(self.value.col(s).data, row);
        if (ref.isNull()) return null;
        const bits = obj_mod.intFromPtr(obj_mod.seqElement(*obj_mod.Record, ref));
        if (bits == 0) return null;
        const tag = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, bits).type_tag;
        if (tag != .view and tag != .string) return null;
        return bits;
    }

    pub fn cellView(self: *const RuntimeTableView, display_column: usize, row: usize) ?*obj_mod.ViewObject {
        const bits = self.cellViewBits(display_column, row) orelse return null;
        return obj_mod.ViewObject.fromBits(bits);
    }

    pub fn slot(self: *const RuntimeTableView, display_column: usize) usize {
        return self.columns[display_column].slot;
    }

    pub fn rowCount(self: *const RuntimeTableView) usize {
        return self.value.row_count;
    }

    pub fn columnCount(self: *const RuntimeTableView) usize {
        return self.value.schema.fields_len;
    }

    pub fn columnName(self: *const RuntimeTableView, types: *const Table, display_column: usize) []const u8 {
        if (display_column >= self.value.schema.fields_len) return "";
        const col = self.columns[display_column];
        const field = col.field orelse return self.value.schema.fieldName(col.slot);
        return types.name(field.name);
    }

    /// What a reader sees over a column: its label when the column has one, else its name. Code
    /// and lookups keep using `columnName`.
    pub fn columnLabel(self: *const RuntimeTableView, types: *const Table, display_column: usize) []const u8 {
        if (display_column >= self.value.schema.fields_len) return "";
        const label = self.value.columnLabel(self.slot(display_column));
        return if (label.len != 0) label else self.columnName(types, display_column);
    }

    /// A display column's static type, or the type its runtime storage implies when the row
    /// type does not name it.
    pub fn columnType(self: *const RuntimeTableView, display_column: usize) TypeId {
        if (display_column >= self.value.schema.fields_len) return .none;
        const col = self.columns[display_column];
        if (col.field) |field| return field.ty;
        return typeForDataType(self.value.schema.fieldType(col.slot));
    }

    /// Runtime nullability follows the value schema, including dynamically discovered columns
    /// whose static fallback type contains only the payload type.
    pub fn columnNullable(self: *const RuntimeTableView, display_column: usize) bool {
        if (display_column >= self.value.schema.fields_len) return false;
        return self.value.schema.fieldNullable(self.slot(display_column));
    }

    /// Stable identity of a visible column within the table's source lineage. Zero means the
    /// column is computed and does not name a writable source column.
    pub fn columnLineage(self: *const RuntimeTableView, display_column: usize) u64 {
        if (display_column >= self.value.schema.fields_len) return obj_mod.no_column_lineage;
        return self.value.columnLineage(self.slot(display_column));
    }

    /// Table-scoped identity for a visible column, separate from source
    /// lineage: computed, action, and state columns still need a stable address even though they
    /// do not write through to an input column. Record field names are unique, so their stable
    /// hash survives filter/sort and column reorder without adding another shadow data column.
    pub fn columnKey(self: *const RuntimeTableView, types: *const Table, display_column: usize) ?u64 {
        if (display_column >= self.value.schema.fields_len) return null;
        const column_name = self.columnName(types, display_column);
        const hash = std.hash.Wyhash.hash(0x6b696b692d636f6c, column_name);
        return if (hash == 0) std.math.maxInt(u64) else hash;
    }

    pub fn columnOfKey(self: *const RuntimeTableView, types: *const Table, key: u64) ?usize {
        var column: usize = 0;
        while (column < self.value.schema.fields_len) : (column += 1) {
            if (self.columnKey(types, column).? == key) return column;
        }
        return null;
    }

    pub fn columnPresentation(self: *const RuntimeTableView, display_column: usize) presentation.Spec {
        if (display_column >= self.value.schema.fields_len) return .{};
        return self.value.columnPresentation(self.slot(display_column));
    }

    pub fn columnFormatPayload(self: *const RuntimeTableView, display_column: usize) []const u8 {
        if (display_column >= self.value.schema.fields_len) return "";
        return self.value.columnFormatPayload(self.slot(display_column));
    }

    pub fn columnControlPayload(self: *const RuntimeTableView, display_column: usize) []const u8 {
        if (display_column >= self.value.schema.fields_len) return "";
        return self.value.columnControlPayload(self.slot(display_column));
    }

    /// Stable source identity and role retained by this table value.
    pub fn source(self: *const RuntimeTableView) obj_mod.TableSource {
        return self.value.source;
    }

    /// Opaque identity from the table's internal row domain.
    pub fn rowKey(self: *const RuntimeTableView, row: usize) ?u64 {
        if (row >= self.value.row_count) return null;
        return self.value.rowKey(row);
    }

    pub fn rowOfKey(self: *const RuntimeTableView, key: u64) ?usize {
        var row: usize = 0;
        while (row < self.value.row_count) : (row += 1) {
            if (self.rowKey(row).? == key) return row;
        }
        return null;
    }

    /// A borrowed typed reference to a visible runtime table cell. Embedders can consume native
    /// scalar storage column-wise without formatting each value into an intermediate string.
    pub fn cell(self: *const RuntimeTableView, display_column: usize, row: usize) ?RuntimeTableCell {
        if (row >= self.value.row_count or display_column >= self.value.schema.fields_len) return null;
        const s = self.slot(display_column);
        const ref = obj_mod.seqResolve(self.value.col(s).data, row);
        return .{
            .ty = self.columnType(display_column),
            .ref = ref,
            .is_null = ref.isNull(),
        };
    }

    /// The raw bytes of a string cell (no display quoting) or null when the cell is out of
    /// range, not a string, or null. Lenses use this to recover the underlying value (a file
    /// name in a listing) from a rendered table.
    pub fn cellString(self: *const RuntimeTableView, display_column: usize, row: usize) ?[]const u8 {
        if (row >= self.value.row_count or display_column >= self.value.schema.fields_len) return null;
        const s = self.slot(display_column);
        if (self.value.schema.fieldType(s) != .string) return null;
        const ref = obj_mod.seqResolve(self.value.col(s).data, row);
        if (ref.isNull()) return null;
        return ref.string();
    }

    /// Numbers line up on their last digit, so a column of numbers aligns to its end, as the
    /// app's grid does (`provider.alignsEnd`).
    pub fn columnAlignsEnd(self: *const RuntimeTableView, types: *const Table, display_column: usize) bool {
        return alignsEnd(types, self.columnType(display_column));
    }
};

pub fn alignsEnd(types: *const Table, ty: TypeId) bool {
    return switch (types.get(ty)) {
        .prim => |prim| switch (prim) {
            .int, .float, .decimal, .duration => true,
            else => false,
        },
        .optional => |inner| alignsEnd(types, inner),
        .named, .named_app => {
            const body = types.unfolded(ty);
            if (body == ty or types.isNamed(body)) return false;
            return alignsEnd(types, body);
        },
        else => false,
    };
}

fn tableRowType(types: *const Table, id: TypeId) ?TypeId {
    var current = id;
    var depth: u8 = 0;
    while (depth < 32) : (depth += 1) {
        switch (types.get(current)) {
            .table => |row| return row,
            .named, .named_app => {
                const body = types.namedBody(current);
                if (body == .none) return null;
                current = body;
            },
            else => return null,
        }
    }
    return null;
}

pub fn typeForDataType(dt: obj_mod.DataType) TypeId {
    return switch (dt) {
        .int64 => .int,
        .float64 => .float,
        .decimal => .decimal,
        .boolean => .bool,
        .string, .record, .variant => .string,
    };
}
