//! Table-family runtime objects: TableSource, Table, Schema, Record.

const std = @import("std");
const presentation = @import("kiki_presentation");
const obj = @import("object.zig");

const ObjectHeader = obj.ObjectHeader;
const DataType = obj.DataType;
const Value = obj.Value;
const StringView = obj.StringView;
const StringObject = obj.StringObject;
const Column = obj.Column;
const ownerFor = obj.ownerFor;
const retainFor = obj.retainFor;
const release = obj.release;
const seqResolve = obj.seqResolve;
const seqElement = obj.seqElement;

/// Zero means that a column was computed or otherwise has no writable source column.
pub const no_column_lineage: u64 = 0;
/// Durable source identity carried by a table row domain: which executor owns the collection,
/// which target within it, and whether this value is the base snapshot or an identity-preserving
/// selector over it. The source stays a by-value struct because every query kernel copies it into
/// derived tables; executor-specific state beyond (target, module) lives in the workspace-owned
/// target registry, never on the table value.
pub const TableSource = extern struct {
    /// Executor-specific target id: the table literal's source atom for `.literal`, an interned
    /// path id for `.files`.
    target: u64 = 0,
    /// The owning workspace module for `.literal`; zero for other executors.
    module: u32 = 0,
    executor: Executor = .none,
    role: Role = .none,
    /// 1-based source column lineage for `@key` and `@owner` schema roles (`0` = none).
    key_lineage: u8 = 0,
    owner_lineage: u8 = 0,

    /// Registered storage executors (`csv` and `database` are reserved for stable discriminants).
    pub const Executor = enum(u8) {
        none,
        literal,
        files,
        csv,
        database,
        host,
    };

    pub const Role = enum(u8) {
        none,
        base,
        selector,
    };

    pub const none: TableSource = .{};

    pub fn literal(module: u32, atom: u64) TableSource {
        return .{ .target = atom, .module = module, .executor = .literal, .role = .base };
    }

    pub fn literalWithRoles(module: u32, atom: u64, key_lineage: u8, owner_lineage: u8) TableSource {
        return .{
            .target = atom,
            .module = module,
            .executor = .literal,
            .role = .base,
            .key_lineage = key_lineage,
            .owner_lineage = owner_lineage,
        };
    }

    pub fn files(target_id: u64) TableSource {
        return .{ .target = target_id, .executor = .files, .role = .base };
    }

    pub fn asSelector(self: TableSource) TableSource {
        if (self.executor == .none) return .none;
        var out = self;
        out.role = .selector;
        return out;
    }

    /// Insert consumes no row identity, so any surviving (executor, target) pair names one
    /// unambiguous insertion target: filtered, sorted, and identity-preserving projected views
    /// keep insert authority. Operations that merge or synthesize rows produce `.none`.
    pub fn hasTarget(self: TableSource) bool {
        return self.executor != .none;
    }

    /// Whether this value is the unmodified base snapshot of its target.
    pub fn isBase(self: TableSource) bool {
        return self.executor != .none and self.role == .base;
    }

    /// Row-identity-bearing: delete selectors and cell/update writeback require it.
    pub fn isSelector(self: TableSource) bool {
        return self.role != .none;
    }

    pub fn sameTarget(self: TableSource, other: TableSource) bool {
        return self.executor != .none and self.executor == other.executor and
            self.target == other.target and self.module == other.module;
    }
};

// A table's optional row domain is an internal int64 Column. Its values are opaque u64 keys
// (bit-cast through the signed storage lane), transformed by the same slice/compact/gather kernels
// as data columns; pure/ephemeral tables omit it (`row_keys == null`) and synthesize 1-based keys
// on read. Column lineage is table-relative metadata in canonical slot order: a nonzero key names
// an identity-preserved source column, while zero marks a computed column.
//
// Layout: [header] [schema] [row_count] [row_keys] [source]
//         [columns: [schema.fields_len]TableColumn]
pub const TableColumn = extern struct {
    lineage: u64 = no_column_lineage,
    data: *Column,
    program: ?*StringObject = null,
};

pub const Table = extern struct {
    header: ObjectHeader,
    schema: *Schema,
    row_count: usize,
    row_keys: ?*Column,
    source: TableSource,

    fn totalAllocationSize(columns: usize) usize {
        comptime std.debug.assert(@sizeOf(Table) % @alignOf(TableColumn) == 0);
        return @sizeOf(Table) + columns * @sizeOf(TableColumn);
    }

    pub fn cols(self: *Table) []TableColumn {
        const base = @as([*]u8, @ptrCast(self)) + @sizeOf(Table);
        return @as([*]TableColumn, @ptrCast(@alignCast(base)))[0..self.schema.fields_len];
    }

    pub fn col(self: *Table, canonical_slot: usize) *TableColumn {
        std.debug.assert(canonical_slot < self.schema.fields_len);
        return &self.cols()[canonical_slot];
    }

    pub fn columnData(self: *Table, canonical_slot: usize) *Column {
        return self.col(canonical_slot).data;
    }

    pub fn columnLineage(self: *Table, canonical_slot: usize) u64 {
        return self.col(canonical_slot).lineage;
    }

    pub fn columnIsKey(self: *Table, canonical_slot: usize) bool {
        return self.source.key_lineage != 0 and self.columnLineage(canonical_slot) == self.source.key_lineage;
    }

    pub fn columnIsOwner(self: *Table, canonical_slot: usize) bool {
        return self.source.owner_lineage != 0 and self.columnLineage(canonical_slot) == self.source.owner_lineage;
    }

    /// Stable identity of `row`, reading from the table's row-key lane when attached and
    /// falling back to a 1-based ordinal on ephemeral tables.
    pub fn rowKey(self: *const Table, row: usize) u64 {
        std.debug.assert(row < self.row_count);
        if (self.row_keys) |rk| return @bitCast(seqElement(i64, seqResolve(rk, row)));
        return @as(u64, row + 1);
    }

    /// The source identity of a table derived from this one. A derivation that keeps this
    /// table's row-key column and every one of its columns in display order is the same
    /// relation relabeled (a decorated literal header, a formatting `select`) so it keeps this
    /// table's role and stays a mutation target. A derivation that drops, reorders, or
    /// computes rows or columns is a selector into the source. `column_lineage` is indexed by
    /// the derived schema's value slots.
    pub fn derivedSource(
        self: *Table,
        schema: *Schema,
        row_keys: ?*Column,
        column_lineage: []const u64,
    ) TableSource {
        const relabeled = row_keys == self.row_keys and
            schema.fields_len == self.schema.fields_len and
            for (0..schema.fields_len) |display| {
                const lineage = column_lineage[schema.displaySlot(display)];
                if (lineage == no_column_lineage or
                    lineage != self.columnLineage(self.schema.displaySlot(display))) break false;
            } else true;
        return if (relabeled) self.source else self.source.asSelector();
    }

    pub fn columnProgramBytes(self: *Table, canonical_slot: usize) []const u8 {
        return if (self.col(canonical_slot).program) |p| p.asSlice() else "";
    }

    pub fn columnPresentation(self: *Table, canonical_slot: usize) presentation.Spec {
        const bytes = self.columnProgramBytes(canonical_slot);
        return if (bytes.len == 0) .{} else presentation.spec(bytes);
    }

    pub fn columnFormatPayload(self: *Table, canonical_slot: usize) []const u8 {
        const bytes = self.columnProgramBytes(canonical_slot);
        return if (bytes.len == 0) "" else presentation.formatPayload(bytes);
    }

    pub fn columnLabel(self: *Table, canonical_slot: usize) []const u8 {
        const bytes = self.columnProgramBytes(canonical_slot);
        return if (bytes.len == 0) "" else presentation.labelPayload(bytes);
    }

    pub fn columnControlPayload(self: *Table, canonical_slot: usize) []const u8 {
        const bytes = self.columnProgramBytes(canonical_slot);
        return if (bytes.len == 0) "" else presentation.controlPayload(bytes);
    }

    /// Constructs a detached table. Ephemeral tables omit `row_keys` (1-based on read);
    /// literal constructors pass source-atom `row_keys` instead.
    pub fn init(allocator: std.mem.Allocator, schema: *Schema, row_count: usize, columns: []const *Column) !*Table {
        return initLiteral(allocator, schema, row_count, columns, null, .none);
    }

    /// Constructs a literal domain. Base column lineage follows written order, independent of
    /// canonical storage order. `row_keys` are the stable atoms of the source rows.
    pub fn initLiteral(
        allocator: std.mem.Allocator,
        schema: *Schema,
        row_count: usize,
        columns: []const *Column,
        row_keys: ?*Column,
        source: TableSource,
    ) !*Table {
        return build(allocator, schema, row_count, columns, .{ .row_keys = row_keys, .source = source });
    }

    /// Constructs a table directly from fully-populated `TableColumn` entries. Takes its own
    /// reference to the schema, optional row keys, and every column's components when building
    /// durable tables.
    pub fn fromColumns(
        allocator: std.mem.Allocator,
        schema: *Schema,
        row_count: usize,
        columns: []const TableColumn,
        row_keys: ?*Column,
        source: TableSource,
    ) !*Table {
        const count = columns.len;
        std.debug.assert(schema.fields_len == count);
        if (row_keys) |rk| std.debug.assert(rk.data_type == .int64 and rk.len == row_count);

        const bytes = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(8), totalAllocationSize(count));
        const self = @as(*Table, @ptrCast(@alignCast(bytes.ptr)));
        self.* = .{
            .header = .{ .type_tag = .table, .owner = ownerFor(allocator) },
            .schema = schema,
            .row_count = row_count,
            .row_keys = row_keys,
            .source = source,
        };
        retainFor(allocator, schema);
        if (row_keys) |rk| retainFor(allocator, rk);
        const dest = self.cols();
        for (columns, 0..) |c, i| {
            retainFor(allocator, c.data);
            if (c.program) |p| retainFor(allocator, p);
            dest[i] = c;
        }
        return self;
    }

    /// What a table is made of beside its schema and data columns. Omitted parts stay plain:
    /// no row-key lane (1-based on read), lineage in written order, and plain presentation.
    pub const Parts = struct {
        /// The stable identity of each row when backed by a source table.
        row_keys: ?*Column = null,
        /// Per canonical slot, the source column it preserves (`no_column_lineage` if computed).
        lineage: ?[]const u64 = null,
        /// Per column, its presentation program; null is plain.
        programs: ?[]const ?*StringObject = null,
        /// The row domain the table reads from and writes to.
        source: TableSource = .none,
    };

    /// Builds a table from data columns and optional per-column metadata.
    pub fn build(
        allocator: std.mem.Allocator,
        schema: *Schema,
        row_count: usize,
        columns: []const *Column,
        parts: Parts,
    ) !*Table {
        const count = columns.len;
        std.debug.assert(schema.fields_len == count);
        if (parts.lineage) |lineage| std.debug.assert(lineage.len == count);
        if (parts.programs) |programs| std.debug.assert(programs.len == count);

        var bundled: [max_table_columns]TableColumn = undefined;
        for (0..count) |i| {
            const raw_program = if (parts.programs) |programs| programs[i] else null;
            const program = if (raw_program) |p|
                if (isPlainProgram(p.asSlice())) null else p
            else
                null;
            bundled[i] = .{
                .lineage = if (parts.lineage) |lineage| lineage[i] else no_column_lineage,
                .data = columns[i],
                .program = program,
            };
        }
        if (parts.lineage == null) {
            for (0..count) |display| bundled[schema.displaySlot(display)].lineage = display + 1;
        }
        return fromColumns(allocator, schema, row_count, bundled[0..count], parts.row_keys, parts.source);
    }

    fn isPlainProgram(bytes: []const u8) bool {
        if (bytes.len == 0) return true;
        if (bytes.len != presentation.program_header_len) return false;
        const spec = presentation.spec(bytes);
        return spec.bits() == (presentation.Spec{}).bits();
    }

    /// A table with this one's schema, lineage and presentation whose rows went through one
    /// transform (`rows.column` maps every data column and optional row keys).
    pub fn withRows(self: *Table, allocator: std.mem.Allocator, row_count: usize, rows: anytype) !*Table {
        const src_cols = self.cols();
        var out_cols: [max_table_columns]TableColumn = undefined;
        var built: usize = 0;
        defer for (out_cols[0..built]) |c| {
            release(c.data, allocator);
        };
        for (src_cols, 0..) |src, i| {
            const data = try rows.column(allocator, src.data);
            out_cols[i] = .{
                .lineage = src.lineage,
                .data = data,
                .program = src.program,
            };
            built = i + 1;
        }
        const row_keys = if (self.row_keys) |rk| try rows.column(allocator, rk) else null;
        defer if (row_keys) |rk| release(rk, allocator);
        return fromColumns(allocator, self.schema, row_count, out_cols[0..src_cols.len], row_keys, self.source.asSelector());
    }

    pub fn deinit(self: *Table, allocator: std.mem.Allocator) void {
        const table_cols = self.cols();
        for (table_cols) |c| {
            release(c.data, allocator);
            if (c.program) |p| release(p, allocator);
        }
        if (self.row_keys) |rk| release(rk, allocator);
        release(self.schema, allocator);

        const ptr = @as([*]align(8) u8, @ptrCast(@alignCast(self)));
        allocator.free(ptr[0..totalAllocationSize(table_cols.len)]);
    }
};

/// The most columns a table (or fields a record) has in stack-buffered VM kernels.
pub const max_table_columns = 256;

/// Per-field storage metadata packed into 1 byte: storage `DataType` (low 3 bits), object
/// ownership flag (bit 3), and nullability flag (bit 4).
pub const FieldMeta = packed struct(u8) {
    raw_dt: u3,
    is_object: bool = false,
    nullable: bool = false,
    _pad: u3 = 0,

    pub inline fn init(dt: DataType, is_object: bool, nullable: bool) FieldMeta {
        return .{
            .raw_dt = @intCast(@backingInt(dt)),
            .is_object = is_object,
            .nullable = nullable,
        };
    }

    pub inline fn fromSpec(dt: DataType, nullable: bool) FieldMeta {
        return init(dt, dt.isObject() or nullable, nullable);
    }

    pub inline fn dataType(self: FieldMeta) DataType {
        return @fromBackingInt(@intCast(self.raw_dt));
    }
};

test "Table trailing TableColumn slice stays aligned for every column count" {
    try std.testing.expect(@sizeOf(Table) % @alignOf(TableColumn) == 0);
    try std.testing.expect(@sizeOf(TableColumn) % @alignOf(TableColumn) == 0);
    for (0..max_table_columns + 1) |columns| {
        try std.testing.expect(Table.totalAllocationSize(columns) % @alignOf(TableColumn) == 0);
    }
}

// Layout: [header (8B)] [fields_len (4B)] [name_buffer_len (4B)]
//         [names: [fields_len]StringView (16B each)]
//         [display: [fields_len]u16 (written order -> slot, naturally aligned)]
//         [meta: [fields_len]FieldMeta (1B each)]
//         [name bytes (trailing)]
//
// Slot order is the canonical value layout; the display permutation remembers the written
// field order of the construction site, so values stay order-faithful while order-lenient
// unified types share one layout.
pub const Schema = extern struct {
    header: ObjectHeader,
    fields_len: u32,
    name_buffer_len: u32,

    pub fn namesPtr(self: *Schema) [*]StringView {
        const self_ptr = @as([*]u8, @ptrCast(self));
        const offset = @sizeOf(Schema);
        return @as([*]StringView, @ptrCast(@alignCast(self_ptr + offset)));
    }

    pub fn displayPtr(self: *Schema) [*]u16 {
        const self_ptr = @as([*]u8, @ptrCast(self));
        const offset = @sizeOf(Schema) + @as(usize, self.fields_len) * @sizeOf(StringView);
        return @as([*]u16, @ptrCast(@alignCast(self_ptr + offset)));
    }

    pub fn displayPtrConst(self: *const Schema) [*]const u16 {
        const self_ptr = @as([*]const u8, @ptrCast(self));
        const offset = @sizeOf(Schema) + @as(usize, self.fields_len) * @sizeOf(StringView);
        return @as([*]const u16, @ptrCast(@alignCast(self_ptr + offset)));
    }

    pub fn metaPtrMut(self: *Schema) [*]FieldMeta {
        const self_ptr = @as([*]u8, @ptrCast(self));
        const n: usize = self.fields_len;
        const offset = @sizeOf(Schema) + n * @sizeOf(StringView) + n * @sizeOf(u16);
        return @as([*]FieldMeta, @ptrCast(self_ptr + offset));
    }

    pub fn metaPtr(self: *const Schema) [*]const FieldMeta {
        const self_ptr = @as([*]const u8, @ptrCast(self));
        const n: usize = self.fields_len;
        const offset = @sizeOf(Schema) + n * @sizeOf(StringView) + n * @sizeOf(u16);
        return @as([*]const FieldMeta, @ptrCast(self_ptr + offset));
    }

    /// The value slot shown at display position index.
    pub inline fn displaySlot(self: *const Schema, index: usize) usize {
        return self.displayPtrConst()[index];
    }

    fn nameBufferPtr(self: *Schema) [*]u8 {
        const self_ptr = @as([*]u8, @ptrCast(self));
        const n: usize = self.fields_len;
        const offset = @sizeOf(Schema) + n * @sizeOf(StringView) + n * @sizeOf(u16) + n * @sizeOf(FieldMeta);
        return @as([*]u8, @ptrCast(self_ptr + offset));
    }

    pub fn fieldName(self: *Schema, index: usize) []const u8 {
        return self.namesPtr()[index].asSlice(self.nameBufferPtr());
    }

    pub fn totalAllocationSize(self: *const Schema) usize {
        const n: usize = self.fields_len;
        return @sizeOf(Schema) + n * @sizeOf(StringView) + n * @sizeOf(u16) + n * @sizeOf(FieldMeta) +
            self.name_buffer_len;
    }

    /// Builds a non-nullable `Schema` from field names and `DataType`s, deriving object flags.
    pub fn init(
        allocator: std.mem.Allocator,
        names: []const []const u8,
        types: []const DataType,
        display: ?[]const u16,
    ) !*Schema {
        std.debug.assert(names.len == types.len);
        std.debug.assert(names.len <= max_table_columns);
        var metas_buf: [max_table_columns]FieldMeta = undefined;
        for (types, 0..) |dt, i| metas_buf[i] = FieldMeta.fromSpec(dt, false);
        return initMeta(allocator, names, metas_buf[0..types.len], display);
    }

    pub fn initMeta(
        allocator: std.mem.Allocator,
        names: []const []const u8,
        metas: []const FieldMeta,
        display: ?[]const u16,
    ) !*Schema {
        std.debug.assert(names.len == metas.len);
        std.debug.assert(names.len <= max_table_columns);
        const fields_len: u32 = @intCast(names.len);

        var name_buffer_len: u32 = 0;
        for (names) |name| {
            if (name.len > 12) {
                const add = std.math.cast(u32, name.len) orelse return error.OutOfMemory;
                name_buffer_len = std.math.add(u32, name_buffer_len, add) catch return error.OutOfMemory;
            }
        }

        const n: usize = fields_len;
        const total_size = @sizeOf(Schema) + n * @sizeOf(StringView) +
            n * @sizeOf(u16) + n * @sizeOf(FieldMeta) + name_buffer_len;
        const bytes = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(8), total_size);
        errdefer allocator.free(bytes);

        const self = @as(*Schema, @ptrCast(@alignCast(bytes.ptr)));
        self.* = .{
            .header = .{ .type_tag = .schema, .owner = ownerFor(allocator) },
            .fields_len = fields_len,
            .name_buffer_len = name_buffer_len,
        };

        const dest_display = self.displayPtr();
        if (display) |order| {
            std.debug.assert(order.len == names.len);
            @memcpy(dest_display[0..fields_len], order);
        } else {
            for (0..fields_len) |index| dest_display[index] = @intCast(index);
        }

        const dest_names = self.namesPtr();
        const buffer = self.nameBufferPtr();
        var buffer_offset: u32 = 0;
        for (names, 0..) |name, index| {
            if (name.len <= 12) {
                dest_names[index] = StringView.initInline(name);
            } else {
                @memcpy(buffer[buffer_offset .. buffer_offset + name.len], name);
                dest_names[index] = StringView.initOutOfLine(name, buffer_offset);
                buffer_offset += @intCast(name.len);
            }
        }

        const dest_meta = self.metaPtrMut();
        @memcpy(dest_meta[0..fields_len], metas);

        return self;
    }

    pub const FieldSpec = struct {
        name: []const u8,
        data_type: DataType,
        nullable: bool = false,
        /// Optional override when an object slot's ownership differs from `data_type.isObject() or nullable`.
        is_object: ?bool = null,
    };

    /// Builds a `Schema` whose slots follow `fields` directly, deriving `FieldMeta` per field.
    pub fn initFromFields(
        allocator: std.mem.Allocator,
        fields: []const FieldSpec,
        display: ?[]const u16,
    ) !*Schema {
        std.debug.assert(fields.len <= max_table_columns);
        var names_buf: [max_table_columns][]const u8 = undefined;
        var metas_buf: [max_table_columns]FieldMeta = undefined;
        for (fields, 0..) |field, slot| {
            names_buf[slot] = field.name;
            metas_buf[slot] = FieldMeta.init(
                field.data_type,
                field.is_object orelse (field.data_type.isObject() or field.nullable),
                field.nullable,
            );
        }
        return initMeta(allocator, names_buf[0..fields.len], metas_buf[0..fields.len], display);
    }

    /// Builds a `Schema` in canonical name-sorted slot order from written-order `fields`,
    /// recording the written -> canonical `display` permutation.
    pub fn initCanonical(allocator: std.mem.Allocator, fields: []const FieldSpec) !*Schema {
        std.debug.assert(fields.len <= max_table_columns);
        const n = fields.len;
        var order: [max_table_columns]u16 = undefined;
        for (0..n) |i| order[i] = @intCast(i);
        std.mem.sort(u16, order[0..n], fields, struct {
            fn lessThan(fs: []const FieldSpec, a: u16, b: u16) bool {
                return std.mem.lessThan(u8, fs[a].name, fs[b].name);
            }
        }.lessThan);

        var canonical: [max_table_columns]FieldSpec = undefined;
        var display: [max_table_columns]u16 = undefined;
        for (order[0..n], 0..) |written, slot| {
            canonical[slot] = fields[written];
            display[written] = @intCast(slot);
        }
        return initFromFields(allocator, canonical[0..n], display[0..n]);
    }

    pub inline fn fieldMeta(self: *const Schema, index: usize) FieldMeta {
        return self.metaPtr()[index];
    }

    pub inline fn fieldType(self: *const Schema, index: usize) DataType {
        return self.fieldMeta(index).dataType();
    }

    pub inline fn fieldIsObject(self: *const Schema, index: usize) bool {
        return self.fieldMeta(index).is_object;
    }

    pub inline fn fieldNullable(self: *const Schema, index: usize) bool {
        return self.fieldMeta(index).nullable;
    }

    pub fn fieldIndex(self: *Schema, name: []const u8) ?usize {
        for (0..self.fields_len) |i| {
            if (std.mem.eql(u8, self.fieldName(i), name)) return i;
        }
        return null;
    }

    pub fn deinit(self: *Schema, allocator: std.mem.Allocator) void {
        const total_size = self.totalAllocationSize();
        const ptr = @as([*]align(8) u8, @ptrCast(@alignCast(self)));
        allocator.free(ptr[0..total_size]);
    }
};

pub const Record = extern struct {
    header: ObjectHeader,
    schema: *Schema,

    pub fn valuesPtr(self: *Record) [*]Value {
        const self_ptr = @as([*]u8, @ptrCast(self));
        const offset = @sizeOf(Record);
        return @as([*]Value, @ptrCast(@alignCast(self_ptr + offset)));
    }

    pub fn fieldValue(self: *Record, name: []const u8) ?Value {
        const idx = self.schema.fieldIndex(name) orelse return null;
        return self.valuesPtr()[idx];
    }

    pub fn fieldString(self: *Record, name: []const u8) ?[]const u8 {
        const idx = self.schema.fieldIndex(name) orelse return null;
        if (self.schema.fieldType(idx) != .string) return null;
        const val = self.valuesPtr()[idx];
        if (val.bits == 0) return null;
        if (self.schema.fieldNullable(idx)) {
            const payload = obj.ptrFromInt(*obj.Variant, val.bits).payload;
            if (payload == 0) return null;
            return obj.ptrFromInt(*StringObject, payload).asSlice();
        }
        return obj.ptrFromInt(*StringObject, val.bits).asSlice();
    }

    pub fn init(allocator: std.mem.Allocator, schema: *Schema, values: []const Value) !*Record {
        std.debug.assert(schema.fields_len == values.len);
        const total_size = @sizeOf(Record) + @as(usize, schema.fields_len) * @sizeOf(Value);
        const bytes = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(8), total_size);
        errdefer allocator.free(bytes);

        const self = @as(*Record, @ptrCast(@alignCast(bytes.ptr)));
        self.* = .{
            .header = .{ .type_tag = .record, .owner = ownerFor(allocator) },
            .schema = schema,
        };
        retainFor(allocator, schema);

        const dest_values = self.valuesPtr();
        @memcpy(dest_values[0..schema.fields_len], values.ptr);

        // Retain object fields when building a durable record.
        for (0..schema.fields_len) |i| {
            if (schema.fieldIsObject(i) and dest_values[i].bits != 0) {
                retainFor(allocator, dest_values[i].asObject());
            }
        }

        return self;
    }

    pub fn deinit(self: *Record, allocator: std.mem.Allocator) void {
        const schema = self.schema;
        const values = self.valuesPtr();
        const fields_len = schema.fields_len;

        for (0..fields_len) |i| {
            if (schema.fieldIsObject(i) and values[i].bits != 0) {
                release(values[i].asObject(), allocator);
            }
        }

        release(schema, allocator);

        const total_size = @sizeOf(Record) + @as(usize, fields_len) * @sizeOf(Value);
        const ptr = @as([*]align(8) u8, @ptrCast(@alignCast(self)));
        allocator.free(ptr[0..total_size]);
    }
};
