//! Host collections: tables a host serves and writes through one of its operations.
//!
//! A collection's reply builds a typed provider table whose row identity is the host's own
//! opaque key, interned here; a write to one is encoded as an envelope for the same operation.
//! The scheduler decides when a collection is read and how a pending reply is waited for.

const std = @import("std");
const obj_mod = @import("object.zig");
const table_parse = @import("table_parse.zig");
const type_abi = @import("type_abi.zig");
const type_table = @import("type_table.zig");
const scheduler_effects = @import("scheduler_effects.zig");

const HostTables = @This();

allocator: std.mem.Allocator,
/// The registered collections, indexed by the id a `!host-table` perform carries. Borrowed
/// from the workspace.
collections: []const Collection = &.{},
/// Interned row keys ("op\nkey"). Ids are 1-based indexes into `keys`; 0 is invalid.
keys: std.ArrayList([]u8) = .empty,
key_ids: std.StringHashMapUnmanaged(u64) = .empty,
/// Per collection id: the reply schema (leading key column) and the visible row schema.
schemas: std.AutoHashMapUnmanaged(u32, Schemas) = .empty,

/// One host-registered collection: `op` is the host capability that serves the read (empty
/// payload) and executes typed mutations (envelope payload); `row_ty` is the visible row type
/// whose write facts were registered with the type table.
pub const Collection = struct {
    op: []const u8,
    row_ty: type_table.TypeId,
};

pub const Schemas = struct {
    reply: *obj_mod.Schema,
    visible: *obj_mod.Schema,
};

pub fn deinit(self: *HostTables) void {
    for (self.keys.items) |key| self.allocator.free(key);
    self.keys.deinit(self.allocator);
    self.key_ids.deinit(self.allocator);
    var it = self.schemas.valueIterator();
    while (it.next()) |entry| {
        obj_mod.release(@ptrCast(entry.reply), self.allocator);
        obj_mod.release(@ptrCast(entry.visible), self.allocator);
    }
    self.schemas.deinit(self.allocator);
    self.* = undefined;
}

pub fn internKey(self: *HostTables, op: []const u8, key: []const u8) !u64 {
    const scoped = try self.allocator.print("{s}\n{s}", .{ op, key });
    if (self.key_ids.get(scoped)) |id| {
        self.allocator.free(scoped);
        return id;
    }
    errdefer self.allocator.free(scoped);
    try self.keys.append(self.allocator, scoped);
    errdefer _ = self.keys.pop();
    const id: u64 = self.keys.items.len;
    try self.key_ids.put(self.allocator, scoped, id);
    return id;
}

/// The bare key string for an interned host row key, without its op scope.
pub fn keyOf(self: *const HostTables, op: []const u8, id: u64) ?[]const u8 {
    if (id == 0 or id > self.keys.items.len) return null;
    const scoped = self.keys.items[@intCast(id - 1)];
    if (!std.mem.startsWith(u8, scoped, op) or scoped.len <= op.len or scoped[op.len] != '\n') return null;
    return scoped[op.len + 1 ..];
}

/// A collection read that terminally failed (host error, unavailable, malformed reply)
/// resolves as the empty typed table (the documented zero-row state) so documents render
/// their empty branch instead of a dead cell. The host-read dependency stays registered,
/// so the next host-state change re-fires the cell and refills the table.
pub fn emptyTable(self: *HostTables, heap: std.mem.Allocator, maybe_types: ?*type_table.Table, id: u32) !*obj_mod.Table {
    if (id >= self.collections.len) return error.InvalidCollection;
    const collection = self.collections[id];
    const schemas = try self.schemasFor(maybe_types, id);
    const n_fields = schemas.visible.fields_len;

    var columns: [obj_mod.max_table_columns]*obj_mod.Column = undefined;
    var built: usize = 0;
    defer for (columns[0..built]) |column| obj_mod.release(column, heap);
    for (0..n_fields) |slot| {
        const dt = schemas.visible.fieldType(slot);
        const vec = if (schemas.visible.fieldNullable(slot))
            try obj_mod.Vector.initFlatNullable(heap, dt, 0)
        else
            try obj_mod.Vector.initFlat(heap, dt, 0);
        columns[slot] = try obj_mod.Column.fromVector(heap, vec);
        built = slot + 1;
    }
    const key_vector = try obj_mod.Vector.initFlat(heap, .int64, 0);
    const row_keys = try obj_mod.Column.fromVector(heap, key_vector);
    defer obj_mod.release(row_keys, heap);
    const target_id = try self.internKey(collection.op, "");
    return obj_mod.Table.initLiteral(
        heap,
        schemas.visible,
        0,
        columns[0..n_fields],
        row_keys,
        .{ .target = target_id, .executor = .host, .role = .base },
    );
}

pub fn schemasFor(self: *HostTables, maybe_types: ?*type_table.Table, id: u32) !Schemas {
    if (id >= self.collections.len) return error.InvalidCollection;
    if (self.schemas.get(id)) |schemas| return schemas;
    const types = maybe_types orelse return error.NoTypes;
    const collection = self.collections[id];
    const visible_fields = types.get(collection.row_ty).record.fields;
    if (visible_fields.len >= 64) return error.TooManyColumns;
    var reply_fields: [64]type_table.Field = undefined;
    reply_fields[0] = .{ .name = try types.internName("key"), .ty = .string };
    for (visible_fields, 0..) |field, index| reply_fields[index + 1] = field;
    const reply_ty = try types.intern(.{ .record = .{ .fields = reply_fields[0 .. visible_fields.len + 1], .ordered = true } });
    const reply = try type_abi.buildRowSchema(types, self.allocator, reply_ty);
    errdefer obj_mod.release(@ptrCast(reply), self.allocator);
    const visible = try type_abi.buildRowSchema(types, self.allocator, collection.row_ty);
    errdefer obj_mod.release(@ptrCast(visible), self.allocator);
    const schemas: Schemas = .{ .reply = reply, .visible = visible };
    try self.schemas.put(self.allocator, id, schemas);
    return schemas;
}

/// Builds the typed provider table for one collection reply. The host reply is a table
/// encoding whose leading `key` column carries opaque per-row identity; keys intern into
/// the host key domain and never appear as a visible column.
pub fn buildTable(self: *HostTables, heap: std.mem.Allocator, maybe_types: ?*type_table.Table, id: u32, bytes: []const u8) !*obj_mod.Table {
    if (id >= self.collections.len) return error.InvalidCollection;
    const collection = self.collections[id];
    const schemas = try self.schemasFor(maybe_types, id);
    // A host reply is generated, so a line that does not fit is the host's bug, not data.
    var report: table_parse.Report = .{ .allocator = self.allocator };
    defer report.deinit();
    const parsed = try table_parse.parseTable(heap, .csv, schemas.reply, bytes, false, &report);
    defer obj_mod.release(parsed, heap);
    if (report.set_aside != 0) return error.CsvError;

    const key_slot = for (0..schemas.reply.fields_len) |slot| {
        if (std.mem.eql(u8, schemas.reply.fieldName(slot), "key")) break slot;
    } else return error.MissingKeyColumn;
    const n: u32 = @intCast(parsed.row_count);
    const key_vector = try obj_mod.Vector.initFlat(heap, .int64, n);
    var key_vec_owned = true;
    errdefer if (key_vec_owned) obj_mod.release(key_vector, heap);
    const key_column = parsed.col(key_slot).data;
    for (0..parsed.row_count) |row| {
        const key = obj_mod.seqString(obj_mod.seqResolve(key_column, row));
        key_vector.dataPtr(i64)[row] = @bitCast(try self.internKey(collection.op, key));
    }
    key_vec_owned = false;
    const row_keys = try obj_mod.Column.fromVector(heap, key_vector);
    defer obj_mod.release(row_keys, heap);

    var columns: [64]*obj_mod.Column = undefined;
    for (0..schemas.visible.fields_len) |slot| {
        const name = schemas.visible.fieldName(slot);
        const reply_slot = for (0..schemas.reply.fields_len) |candidate| {
            if (std.mem.eql(u8, schemas.reply.fieldName(candidate), name)) break candidate;
        } else return error.MissingColumn;
        columns[slot] = parsed.col(reply_slot).data;
    }
    const target_id = try self.internKey(collection.op, "");
    return obj_mod.Table.initLiteral(
        heap,
        schemas.visible,
        parsed.row_count,
        columns[0..schemas.visible.fields_len],
        row_keys,
        .{ .target = target_id, .executor = .host, .role = .base },
    );
}

/// The registered collection backing a runtime table value, matched by durable target
/// identity. Identity-preserving projections keep the source, so a projected view still
/// resolves to its collection: and to the write facts registered with its row type.
pub fn collectionFor(self: *const HostTables, source: obj_mod.TableSource) ?Collection {
    if (source.executor != .host) return null;
    for (self.collections) |collection| {
        if (self.keyOf(collection.op, source.target)) |bare| {
            if (bare.len == 0) return collection;
        }
    }
    return null;
}

/// One cell edit as the typed update envelope the host gateway executes: the same JSON
/// shape `hostMutationEnvelope` emits for `table.update`, addressed by the host's own
/// opaque row key. Null when the row key is no longer interned (the collection refreshed).
pub fn encodeCellUpdate(
    self: *HostTables,
    allocator: std.mem.Allocator,
    op: []const u8,
    row_key: u64,
    column: []const u8,
    text: []const u8,
) !?[]u8 {
    const key = self.keyOf(op, row_key) orelse return null;
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var write: std.json.Stringify = .{ .writer = &out.writer };
    try write.beginObject();
    try write.objectField("kind");
    try write.write("update");
    try write.objectField("keys");
    try write.beginArray();
    try write.write(key);
    try write.endArray();
    try write.objectField("patch");
    try write.beginObject();
    try write.objectField(column);
    try write.write(text);
    try write.endObject();
    try write.endObject();
    return try out.toOwnedSlice();
}

/// The typed mutation request for a host-executor collection, encoded for the host gateway.
/// Interim transport: a JSON envelope of strings, replaced by the typed columnar codec when
/// the gateway grows an encoder. Row identity crosses as the host's own opaque keys.
pub fn mutationEnvelope(self: *HostTables, mutation: scheduler_effects.TableMutation) !struct { op: []const u8, payload: []u8 } {
    const source = mutation.target.source;
    const collection = self.collectionFor(source) orelse return error.TableMutationFailed;
    const op = collection.op;

    var out: std.Io.Writer.Allocating = .init(self.allocator);
    errdefer out.deinit();
    var write: std.json.Stringify = .{ .writer = &out.writer };
    try write.beginObject();
    try write.objectField("kind");
    try write.write(@tagName(mutation.kind));
    switch (mutation.kind) {
        .insert => {
            try write.objectField("rows");
            try write.beginArray();
            try self.writeEnvelopeRows(&write, mutation.rows);
            try write.endArray();
        },
        .delete, .update => {
            try write.objectField("keys");
            try write.beginArray();
            if (mutation.rows.type_tag != .table) return error.TableMutationFailed;
            const selected: *obj_mod.Table = @ptrCast(@alignCast(mutation.rows));
            if (!selected.source.isSelector() or !selected.source.sameTarget(source)) return error.TableMutationFailed;
            for (0..selected.row_count) |row| {
                const key_id = selected.rowKey(row);
                const key = self.keyOf(op, key_id) orelse return error.TableMutationFailed;
                try write.write(key);
            }
            try write.endArray();
            if (mutation.kind == .update) {
                const patch = mutation.patch orelse return error.TableMutationFailed;
                try write.objectField("patch");
                try write.beginObject();
                for (0..patch.schema.fields_len) |index| {
                    try write.objectField(patch.schema.fieldName(index));
                    try writeEnvelopeString(&write, patch.valuesPtr()[index]);
                }
                try write.endObject();
            }
        },
    }
    try write.endObject();
    return .{ .op = op, .payload = try out.toOwnedSlice() };
}

fn writeEnvelopeString(write: *std.json.Stringify, value: obj_mod.Value) !void {
    if (!obj_mod.isHeapBits(value.bits)) return error.TableMutationFailed;
    const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, value.bits);
    if (header.type_tag != .string) return error.TableMutationFailed;
    try write.write(@as(*obj_mod.StringObject, @ptrCast(@alignCast(header))).asSlice());
}

fn writeEnvelopeRows(self: *HostTables, write: *std.json.Stringify, rows: *obj_mod.ObjectHeader) !void {
    _ = self;
    switch (rows.type_tag) {
        .table => {
            const batch: *obj_mod.Table = @ptrCast(@alignCast(rows));
            for (0..batch.row_count) |row| {
                try write.beginObject();
                for (0..batch.schema.fields_len) |slot| {
                    if (batch.schema.fieldType(slot) != .string) return error.TableMutationFailed;
                    try write.objectField(batch.schema.fieldName(slot));
                    const ref = obj_mod.seqResolve(batch.col(slot).data, row);
                    if (ref.vec.nullable != 0 and ref.vec.isNull(ref.idx)) return error.TableMutationFailed;
                    try write.write(obj_mod.seqString(ref));
                }
                try write.endObject();
            }
        },
        .vector, .column => {
            const sequence: *anyopaque = @ptrCast(rows);
            const info = obj_mod.seqInfo(sequence);
            if (info.data_type != .record) return error.TableMutationFailed;
            for (0..info.len) |row| {
                const record = obj_mod.seqElement(*obj_mod.Record, obj_mod.seqResolve(sequence, row));
                if (@intFromPtr(record) == 0 or record.header.type_tag != .record) return error.TableMutationFailed;
                try write.beginObject();
                for (0..record.schema.fields_len) |index| {
                    try write.objectField(record.schema.fieldName(index));
                    try writeEnvelopeString(write, record.valuesPtr()[index]);
                }
                try write.endObject();
            }
        },
        else => return error.TableMutationFailed,
    }
}
