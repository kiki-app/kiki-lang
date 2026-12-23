//! Runtime storage ABI metadata mapping `type_table.TypeId` to `object.DataType` and `object.Schema`.
//! Keeps `type_table.zig` free of runtime heap/object layout dependencies.

const std = @import("std");
const obj_mod = @import("object.zig");
const type_table = @import("type_table.zig");

const Table = type_table.Table;
const TypeId = type_table.TypeId;
const RecordType = type_table.RecordType;
const Field = type_table.Field;

/// Builds a runtime `Schema` from a static row `TypeId` so runtime-constructed provider tables
/// match statically compiled column access. Ownership follows `allocator`.
pub fn buildRowSchema(types: *const Table, allocator: std.mem.Allocator, row_ty: TypeId) !*obj_mod.Schema {
    const rec = types.recordType(row_ty) orelse return error.UnsupportedFieldType;
    const fields = rec.fields;
    const n = fields.len;
    if (n > obj_mod.max_table_columns) return error.UnsupportedFieldType;

    var specs: [obj_mod.max_table_columns]obj_mod.Schema.FieldSpec = undefined;
    var display_buf: [obj_mod.max_table_columns]u16 = undefined;
    for (fields, 0..) |field, wi| {
        const ci = rec.canonicalSlot(wi);
        const dt = dataTypeFor(types, field.ty) orelse return error.UnsupportedFieldType;
        specs[ci] = .{
            .name = types.name(field.name),
            .data_type = dt,
            .nullable = types.typeIsNullable(field.ty),
        };
        display_buf[wi] = @intCast(ci);
    }
    return obj_mod.Schema.initFromFields(allocator, specs[0..n], display_buf[0..n]);
}

/// Storage `DataType` of a value type: the columnar/runtime payload shape a cell of this type
/// occupies. Returns null for types that have no storage form (`none`/`type`/`void`/`err`).
pub fn dataTypeFor(types: *const Table, ty: TypeId) ?obj_mod.DataType {
    const resolved = types.unfolded(ty);
    return switch (resolved) {
        .int => .int64,
        .float => .float64,
        .decimal => .decimal,
        .date, .time, .timestamp, .duration => .int64,
        .bool => .boolean,
        .string, .email, .url, .bytes, .chart, .action => .string,
        .view => .record,
        .none, .type, .void, .dynamic, .data, .err => null,
        _ => switch (types.get(resolved)) {
            .record, .table, .list, .dict, .task => .record,
            .face => .string,
            .variant => .variant,
            .optional => |inner| dataTypeFor(types, inner),
            else => null,
        },
    };
}

/// Display order comes from the value's schema (its construction site's written order);
/// stale or hand-built schemas without a matching width fall back to the type's order.
pub fn displaySlot(schema: *obj_mod.Schema, rec: RecordType, index: usize) usize {
    if (schema.fields_len != rec.fields.len) {
        if (index < schema.fields_len) return schema.displaySlot(index);
        return rec.canonicalSlot(index);
    }
    return schema.displaySlot(index);
}

fn dynamicFieldForSlot(types: *const Table, schema: *obj_mod.Schema, fields: []const Field, slot: usize) ?Field {
    const field_name = schema.fieldName(slot);
    for (fields) |field| {
        if (field.name != 0 and std.mem.eql(u8, types.name(field.name), field_name)) return field;
    }
    return null;
}

pub fn runtimeFieldForSlot(types: *const Table, schema: *obj_mod.Schema, rec: RecordType, slot: usize, dynamic: bool) ?Field {
    if (dynamic) return dynamicFieldForSlot(types, schema, rec.fields, slot);
    if (slot < rec.fields.len) return rec.slotField(slot);
    return null;
}

pub fn fieldsRepresentable(types: *const Table, fields: []const Field) bool {
    if (fields.len > obj_mod.max_table_columns) return false;
    for (fields) |field| {
        if (dataTypeFor(types, field.ty) == null) return false;
    }
    return true;
}

pub fn isRuntimeRepresentable(types: *const Table, ty: TypeId) bool {
    var seen: [16]TypeId = undefined;
    return isRuntimeRepresentableInner(types, ty, &seen, 0);
}

fn isRuntimeRepresentableInner(types: *const Table, ty: TypeId, seen: *[16]TypeId, depth: usize) bool {
    return switch (ty) {
        .int, .float, .decimal, .date, .time, .timestamp, .duration, .email, .url, .bool, .type, .string, .action, .view, .bytes, .chart => true,
        .none, .void, .dynamic, .data, .err => false,
        _ => switch (types.get(ty)) {
            .task, .widget, .face => true,
            .optional => |inner| isRuntimeRepresentableInner(types, inner, seen, depth),
            .list => |elem| dataTypeFor(types, elem) != null,
            .dict => |d| dataTypeFor(types, d.key) != null and dataTypeFor(types, d.value) != null,
            .record => |rec| (rec.tail == .none or rec.tail == .dynamic) and fieldsRepresentable(types, rec.fields),
            .variant => |v| blk: {
                if (v.tail != .none and v.tail != .dynamic) break :blk false;
                for (v.fields) |field| {
                    if (field.ty != .void and !isRuntimeRepresentableInner(types, field.ty, seen, depth)) {
                        break :blk false;
                    }
                }
                break :blk true;
            },
            .table => |row| switch (types.get(row)) {
                .record => |rec| ((rec.tail == .dynamic or rec.tail == .data) or (rec.tail == .none and rec.fields.len > 0)) and
                    fieldsRepresentable(types, rec.fields),
                else => false,
            },
            .func => |func| {
                for (func.params) |param| {
                    if (!isRuntimeRepresentableInner(types, param, seen, depth)) return false;
                }
                return isRuntimeRepresentableInner(types, func.ret, seen, depth);
            },
            .named, .named_app => {
                for (seen[0..depth]) |prev| {
                    if (prev == ty) return true;
                }
                if (depth >= seen.len) return false;
                seen[depth] = ty;
                const body = types.namedBody(ty);
                return body != .none and isRuntimeRepresentableInner(types, body, seen, depth + 1);
            },
            else => false,
        },
    };
}

test "cyclic named types do not overflow dataTypeFor" {
    var table = try Table.init(std.testing.allocator);
    defer table.deinit();

    const nid = try table.internNominal(.{ .module = 0, .binding = 1 }, "Loop");
    const loop_ty = try table.intern(.{ .named = nid });
    table.setNominalBody(nid, loop_ty);
    try std.testing.expectEqual(@as(?obj_mod.DataType, null), dataTypeFor(&table, loop_ty));
    try std.testing.expect(!table.typeIsNullable(loop_ty));
}

test "buildRowSchema preserves display order across canonical slots" {
    var table = try Table.init(std.testing.allocator);
    defer table.deinit();

    const z = try table.internName("z");
    const a = try table.internName("a");
    const mixed_id = try table.intern(.{ .record = .{ .fields = &.{
        .{ .name = z, .ty = .int },
        .{ .name = 0, .ty = .bool },
        .{ .name = a, .ty = .string },
        .{ .name = 0, .ty = .float },
    }, .ordered = true } });
    const schema = try buildRowSchema(&table, std.testing.allocator, mixed_id);
    defer obj_mod.release(schema, std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), schema.displaySlot(0)); // z -> slot 3
    try std.testing.expectEqual(@as(usize, 0), schema.displaySlot(1)); // unnamed -> slot 0
    try std.testing.expectEqual(@as(usize, 2), schema.displaySlot(2)); // a -> slot 2
    try std.testing.expectEqual(@as(usize, 1), schema.displaySlot(3)); // unnamed2 -> slot 1
}
