//! Compile-time constant baking for literal vectors, tables, and row-key columns emitted into
//! bytecode prototype `owned_objects`.

const std = @import("std");
const obj_mod = @import("../runtime/object.zig");
const symbol_table = @import("../base/symbol_table.zig");
const type_abi = @import("../runtime/type_abi.zig");
const type_table = @import("../runtime/type_table.zig");

pub fn literalBitsAt(pairs: []const u32, index: usize) u64 {
    return (@as(u64, pairs[index * 2 + 1]) << 32) | pairs[index * 2];
}

pub fn maskIsNull(mask: []const u32, index: usize) bool {
    return (mask[index / 32] >> @intCast(index % 32)) & 1 != 0;
}

pub fn buildConstVector(
    allocator: std.mem.Allocator,
    types: *const type_table.Table,
    symbols: *const symbol_table.Table,
    elem_ty: type_table.TypeId,
    pairs: []const u32,
    nulls: []const bool,
) !*obj_mod.Vector {
    const len: u32 = @intCast(pairs.len / 2);
    const dt = type_abi.dataTypeFor(types, elem_ty) orelse return error.UnsupportedFieldType;
    const nullable = types.typeIsNullable(elem_ty);
    if (dt == .string) {
        if (nullable) {
            const texts = try allocator.alloc(?[]const u8, len);
            defer allocator.free(texts);
            for (0..len) |i| {
                texts[i] = if (nulls[i]) null else symbols.name(@intCast(literalBitsAt(pairs, i)));
            }
            return obj_mod.Vector.initFlatStringNullable(allocator, texts);
        }
        const texts = try allocator.alloc([]const u8, len);
        defer allocator.free(texts);
        for (0..len) |i| texts[i] = symbols.name(@intCast(literalBitsAt(pairs, i)));
        return obj_mod.Vector.initFlatString(allocator, texts);
    }
    const vec = if (nullable)
        try obj_mod.Vector.initFlatNullable(allocator, dt, len)
    else
        try obj_mod.Vector.initFlat(allocator, dt, len);
    for (0..len) |i| {
        const bits = literalBitsAt(pairs, i);
        if (nullable and nulls[i]) {
            vec.setNull(i);
            continue;
        }
        switch (dt) {
            .int64, .decimal => vec.dataPtr(i64)[i] = @bitCast(bits),
            .float64 => vec.dataPtr(f64)[i] = @bitCast(bits),
            .boolean => {
                if (bits != 0) {
                    vec.dataPtr(u64)[i / 64] |= (@as(u64, 1) << @as(u6, @intCast(i % 64)));
                }
            },
            .string, .record, .variant => unreachable,
        }
    }
    return vec;
}

pub fn buildConstTable(
    allocator: std.mem.Allocator,
    types: *const type_table.Table,
    symbols: *const symbol_table.Table,
    table_ty: type_table.TypeId,
    pairs: []const u32,
    null_mask: []const u32,
    row_key_pairs: []const u32,
    source: obj_mod.TableSource,
) !*obj_mod.Table {
    const row_ty = types.tableRow(table_ty).?;
    const rec = types.structural(row_ty).record;
    const column_count = rec.fields.len;
    if (column_count == 0) return error.UnsupportedFieldType;
    const row_count: u32 = @intCast(pairs.len / 2 / column_count);

    const schema = try type_abi.buildRowSchema(types, allocator, row_ty);
    defer obj_mod.release(schema, allocator);

    const columns = try allocator.alloc(*obj_mod.Column, column_count);
    defer allocator.free(columns);
    var built_cols: usize = 0;
    errdefer for (columns[0..built_cols]) |col| obj_mod.release(col, allocator);

    const column_pairs = try allocator.alloc(u32, row_count * 2);
    defer allocator.free(column_pairs);
    const column_nulls = try allocator.alloc(bool, row_count);
    defer allocator.free(column_nulls);

    for (0..column_count) |c| {
        const field = rec.slotField(c);
        for (0..row_count) |r| {
            const cell = r * column_count + c;
            column_pairs[r * 2] = pairs[cell * 2];
            column_pairs[r * 2 + 1] = pairs[cell * 2 + 1];
            column_nulls[r] = maskIsNull(null_mask, cell);
        }
        const vec = try buildConstVector(allocator, types, symbols, field.ty, column_pairs, column_nulls);
        columns[c] = try obj_mod.Column.fromVector(allocator, vec);
        built_cols = c + 1;
    }

    const row_keys = try buildRowKeys(allocator, row_key_pairs);
    defer obj_mod.release(row_keys, allocator);
    const tbl = try obj_mod.Table.initLiteral(allocator, schema, row_count, columns, row_keys, source);
    for (columns) |col| obj_mod.release(col, allocator);
    return tbl;
}

pub fn buildRowKeys(allocator: std.mem.Allocator, pairs: []const u32) !*obj_mod.Column {
    std.debug.assert(pairs.len % 2 == 0);
    const vector = try obj_mod.Vector.initFlat(allocator, .int64, @intCast(pairs.len / 2));
    errdefer obj_mod.release(vector, allocator);
    for (0..pairs.len / 2) |i| {
        const bits = @as(u64, pairs[2 * i]) | (@as(u64, pairs[2 * i + 1]) << 32);
        vector.dataPtr(i64)[i] = @bitCast(bits);
    }
    return obj_mod.Column.fromVector(allocator, vector);
}
