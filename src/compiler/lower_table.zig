//! List, record, table literal, and CSV/JSON table-read lowering (`Builder` methods).

const std = @import("std");
const lower = @import("lower.zig");
const obj_mod = @import("../runtime/object.zig");
const decimal_mod = @import("../runtime/decimal.zig");
const sym = @import("../base/symbol.zig");
const table_parse = @import("../runtime/table_parse.zig");
const ssa = @import("../ir/ssa.zig");
const type_abi = @import("../runtime/type_abi.zig");
const type_table = @import("../runtime/type_table.zig");
const typed = @import("../ir/typed.zig");
const source_mod = @import("../base/source.zig");

const Atom = source_mod.Atom;
const Builder = lower.Builder;
const Error = lower.Error;

pub const ValidatedRow = struct {
    row_ty: typed.TypeId,
    fields: []const type_table.Field,
};

/// Unfolds and validates a closed table/record row (`1..=max_table_columns` storable columns, no open tail).
pub fn validatedClosedRow(self: *Builder, raw_row_ty: typed.TypeId, origin: Atom) Error!ValidatedRow {
    const row_ty = self.types.unfolded(raw_row_ty);
    const rec = switch (self.types.get(row_ty)) {
        .record => |r| r,
        else => return error.Unsupported,
    };
    if (rec.tail != .none) return self.unsupported(.open_row_unsupported, origin);
    if (rec.fields.len == 0 or rec.fields.len > obj_mod.max_table_columns) return self.unsupported(.record_width_exceeds_limit, origin);
    for (rec.fields) |field| {
        if (type_abi.dataTypeFor(self.types, field.ty) == null) return self.unsupported(.field_storage_unsupported, origin);
    }
    return .{
        .row_ty = row_ty,
        .fields = rec.fields,
    };
}

pub fn validatedClosedTableRow(self: *Builder, raw_table_ty: typed.TypeId, origin: Atom) Error!ValidatedRow {
    const table_ty = self.types.unfolded(raw_table_ty);
    const raw_row = switch (self.types.get(table_ty)) {
        .table => |r| r,
        else => return error.Unsupported,
    };
    return self.validatedClosedRow(raw_row, origin);
}

fn validateTableReadSchema(self: *Builder, raw_table_ty: typed.TypeId, origin: Atom) Error!struct { table_ty: typed.TypeId, dynamic: u64 } {
    const table_ty = self.types.unfolded(raw_table_ty);
    if (self.types.get(table_ty) != .table) {
        return self.unsupported(.read_table_needs_schema, origin);
    }
    if (self.typeHasVar(table_ty)) return self.unsupported(.polymorphic_value_unsupported, origin);
    const raw_row_ty = self.types.get(table_ty).table;
    const row_ty = self.types.unfolded(raw_row_ty);
    const rec = switch (self.types.get(row_ty)) {
        .record => |r| r,
        else => return self.unsupported(.read_table_needs_schema, origin),
    };
    const resolved_table_ty = if (row_ty == raw_row_ty) table_ty else try self.types.intern(.{ .table = row_ty });
    if (rec.tail == .data) {
        return .{ .table_ty = resolved_table_ty, .dynamic = 1 };
    }
    if (rec.tail != .none) return self.unsupported(.open_row_unsupported, origin);
    if (rec.fields.len == 0 or rec.fields.len > obj_mod.max_table_columns) return self.unsupported(.record_width_exceeds_limit, origin);
    for (rec.fields) |field| {
        if (type_abi.dataTypeFor(self.types, field.ty) == null) return self.unsupported(.field_storage_unsupported, origin);
    }
    return .{ .table_ty = resolved_table_ty, .dynamic = 0 };
}

pub fn lowerReadTable(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
    const node = self.typed_tree.node(node_id);
    const origin = self.typed_tree.nodeOrigin(node_id);
    const schema = try validateTableReadSchema(self, try self.substTy(node.ty), origin);
    const path = try self.lowerNode(node.a);
    const effect_id = try self.program.addOp(self.current_function, .{
        .tag = .const_val,
        .data = sym.Symbol.read.value(),
    }, origin, .int);
    const bytes = try self.program.addOp(self.current_function, .{
        .tag = .perform,
        .a = effect_id,
        .b = path,
    }, origin, try self.ssaTypeFor(.bytes));
    return self.program.addOp(self.current_function, .{
        .tag = .parse_table,
        .a = bytes,
        .b = @intCast(schema.dynamic),
        .c = @backingInt(self.readTableFormat(node.a)),
        .data = @backingInt(schema.table_ty),
    }, origin, try self.ssaTypeFor(schema.table_ty));
}

/// `concat xs` folds the list through the binary native from an empty sequence of the element
/// type, so an empty list is an empty table, list or string of the right type. A row type
/// known only at run time (a dynamic read) has no static empty table; the native then starts
/// from the first element and fails on an empty list.
pub fn lowerConcatAll(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
    const node = self.typed_tree.node(node_id);
    const origin = self.typed_tree.nodeOrigin(node_id);
    const list = try self.lowerNode(node.unary());
    const seed = try self.emptySequence(try self.substTy(node.ty), origin);
    return self.emitNative("__concat_all", &.{ list, seed }, origin);
}

/// An empty value of a sequence type, or 0 when the type has no static layout.
pub fn emptySequence(self: *Builder, named_ty: typed.TypeId, origin: Atom) Error!ssa.ValueId {
    const ty = self.types.unfolded(named_ty);
    if (ty == .string) return self.emitConstString("", origin);
    switch (self.types.get(ty)) {
        .list => |elem| {
            const dt = type_abi.dataTypeFor(self.types, elem) orelse return self.emitConst(0, origin);
            return self.program.addOp(self.current_function, .{
                .tag = .make_vector,
                .b = try self.addExtra(&.{}),
                .c = 0,
                .data = @backingInt(dt) | (@as(u64, @intFromBool(self.types.typeIsNullable(elem))) << 8),
            }, origin, ty);
        },
        .table => |raw_row_ty| {
            const row_ty = self.types.unfolded(raw_row_ty);
            const written = switch (self.types.get(row_ty)) {
                .record => |rec| rec,
                else => return self.emitConst(0, origin),
            };
            if (written.tail != .none or written.fields.len == 0 or written.fields.len > 64) return self.emitConst(0, origin);
            for (written.fields) |field| {
                if (type_abi.dataTypeFor(self.types, field.ty) == null) return self.emitConst(0, origin);
            }
            const table_ty = try self.types.intern(.{ .table = row_ty });
            return self.program.addOp(self.current_function, .{
                .tag = .make_table,
                .b = try self.addExtra(&.{0}),
                .c = 1,
                .data = @backingInt(table_ty),
            }, origin, table_ty);
        },
        else => return self.emitConst(0, origin),
    }
}

/// `table.of records` splits an in-memory record list (a Column of records at runtime) into
/// a read-only table. The row type serves as both schema halves: buildSchema canonicalizes
/// slots from the low id and takes display order from the high id, so the same written-order
/// row keeps the records' field order as the column order.
pub fn lowerTableOf(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
    const node = self.typed_tree.node(node_id);
    const origin = self.typed_tree.nodeOrigin(node_id);
    const validated = try self.validatedClosedTableRow(try self.substTy(node.ty), origin);
    const rows = try self.lowerNode(node.a);
    const no_keys = try self.program.addOp(self.current_function, .{
        .tag = .const_val,
        .data = 0,
    }, origin, .int);
    return self.program.addOp(self.current_function, .{
        .tag = .table_from_records,
        .a = rows,
        .b = no_keys,
        .data = @backingInt(validated.row_ty),
    }, origin, try self.ssaTypeFor(node.ty));
}

pub fn lowerParseTable(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
    const node = self.typed_tree.node(node_id);
    const origin = self.typed_tree.nodeOrigin(node_id);
    const schema = try validateTableReadSchema(self, try self.substTy(node.ty), origin);
    const text = try self.lowerNode(node.a);
    return self.program.addOp(self.current_function, .{
        .tag = .parse_table,
        .a = text,
        .b = @intCast(schema.dynamic),
        .c = @backingInt(table_parse.Format.csv),
        .data = @backingInt(schema.table_ty),
    }, origin, try self.ssaTypeFor(schema.table_ty));
}

pub fn readTableFormat(self: *Builder, path_node_id: typed.NodeId) table_parse.Format {
    var current = path_node_id;
    while (self.typed_tree.node(current).tag == .brand_cast) {
        current = self.typed_tree.node(current).unary();
    }
    const path_node = self.typed_tree.node(current);
    const unfolded = self.types.unfolded(path_node.ty);
    if (path_node.tag == .literal and (unfolded == .string or unfolded == .url)) {
        const full = self.symbols.name(@intCast(path_node.literalValue()));
        const query_start = std.mem.findScalar(u8, full, '?') orelse full.len;
        const path = full[0..query_start];
        if (std.ascii.endsWithIgnoreCase(path, ".json")) return .json;
        if (std.ascii.endsWithIgnoreCase(path, ".kcl")) return .columnar;
    }
    return .csv;
}

pub fn lowerList(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
    const node = self.typed_tree.node(node_id);
    const origin = self.typed_tree.nodeOrigin(node_id);
    const list_ty = self.types.unfolded(try self.substTy(node.ty));
    const elem_ty = switch (self.types.get(list_ty)) {
        .list => |elem| elem,
        else => return error.Unsupported,
    };
    const dt = type_abi.dataTypeFor(self.types, elem_ty) orelse return self.unsupported(.field_storage_unsupported, origin);

    const children = self.typed_tree.extras(node_id);
    if (try self.literalBitsExtra(children, &.{elem_ty})) |span| {
        return self.program.addOp(self.current_function, .{
            .tag = .const_list,
            .b = span.start,
            .c = span.len,
            .data = @backingInt(list_ty),
        }, origin, list_ty);
    }

    // Large dynamic lists stream directly into a preallocated vector via `vec_alloc`/`vec_set`
    // so live register pressure stays O(1) regardless of element count.
    if (children.len > 64) {
        const len_val = try self.emitConst(children.len, origin);
        const vec = try self.program.addOp(self.current_function, .{
            .tag = .vec_alloc,
            .a = len_val,
            .data = @backingInt(dt) | (@as(u64, @intFromBool(self.types.typeIsNullable(elem_ty))) << 8),
        }, origin, ssa.opaque_object);
        for (children, 0..) |child, idx| {
            const elem_val = try self.lowerNode(child);
            const idx_val = try self.emitConst(idx, origin);
            _ = try self.program.addOp(self.current_function, .{
                .tag = .vec_set,
                .a = vec,
                .b = idx_val,
                .c = elem_val,
            }, origin, .void);
        }
        return self.program.addOp(self.current_function, .{
            .tag = .vec_seal,
            .a = vec,
            .data = @backingInt(dt),
        }, origin, list_ty);
    }

    var elems: std.ArrayList(u32) = .empty;
    defer elems.deinit(self.allocator);
    for (children) |child| {
        try elems.append(self.allocator, try self.lowerNode(child));
    }
    const start = try self.addExtra(elems.items);
    return self.program.addOp(self.current_function, .{
        .tag = .make_vector,
        .b = start,
        .c = @intCast(elems.items.len),
        .data = @backingInt(dt) | (@as(u64, @intFromBool(self.types.typeIsNullable(elem_ty))) << 8),
    }, origin, list_ty);
}

/// Appends literal value bits as `(lo, hi)` pairs followed by a per-cell null mask
/// (`(nodes.len + 31) / 32` words, set bit = null) into `out`. Returns `false` if any node
/// cannot be folded to a constant flat-vector cell.
fn appendLiteralBits(self: *Builder, out: *std.ArrayList(u32), nodes: []const u32, slot_types: []const typed.TypeId) Error!bool {
    const mask_len = (nodes.len + 31) / 32;
    const base = out.items.len;
    try out.ensureUnusedCapacity(self.allocator, nodes.len * 2 + mask_len);
    var mask: std.ArrayList(u32) = .empty;
    defer mask.deinit(self.allocator);
    try mask.appendNTimes(self.allocator, 0, mask_len);
    for (nodes, 0..) |child, index| {
        const cell = (try self.literalCell(child, slot_types[index % slot_types.len])) orelse {
            out.shrinkRetainingCapacity(base);
            return false;
        };
        out.appendAssumeCapacity(@truncate(cell.bits));
        out.appendAssumeCapacity(@intCast(cell.bits >> 32));
        if (cell.is_null) mask.items[index / 32] |= @as(u32, 1) << @intCast(index % 32);
    }
    out.appendSliceAssumeCapacity(mask.items);
    return true;
}

/// When every element is literal-shaped and storable in a constant vector, stores
/// `[pair_words_len, (lo, hi) pairs..., null_mask...]` in one extra span and returns `(start, len)`.
pub fn literalBitsExtra(self: *Builder, nodes: []const u32, slot_types: []const typed.TypeId) Error!?struct { start: u32, len: u32 } {
    var words: std.ArrayList(u32) = .empty;
    defer words.deinit(self.allocator);
    try words.append(self.allocator, @intCast(nodes.len * 2));
    if (!try appendLiteralBits(self, &words, nodes, slot_types)) return null;
    return .{
        .start = try self.addExtra(words.items),
        .len = @intCast(words.items.len),
    };
}

const LiteralCell = struct { bits: u64, is_null: bool };

fn foldLiteralBits(self: *Builder, lit_node: typed.Node) Error!?u64 {
    const ty = self.types.unfolded(try self.substTy(lit_node.ty));
    var bits = lit_node.literalValue();
    if (ty == .float and lit_node.ty != .float) {
        bits = @bitCast(@as(f64, @floatFromInt(@as(i64, @bitCast(bits)))));
    } else if (ty == .decimal and lit_node.ty != .decimal) {
        bits = decimal_mod.fromInt(@bitCast(bits)) orelse return null;
    }
    return bits;
}

/// A cell qualifies for the constant lane when its value is knowable here and its column
/// storage is a flat scalar/string vector (`buildConstVector` does not bake `.record` views
/// or `.variant` payloads). In a nullable slot the checker wraps every non-null value in
/// wrap_cast, so a bare literal there is the null literal itself (bits 0) and a wrap_cast of
/// a literal is a value (except nested optionals `T??`, where `wrap_cast(null)` is `Some(null)`).
pub fn literalCell(self: *Builder, node_id: u32, slot_ty: typed.TypeId) Error!?LiteralCell {
    const dt = type_abi.dataTypeFor(self.types, slot_ty) orelse return null;
    switch (dt) {
        .int64, .float64, .decimal, .boolean, .string => {},
        .record, .variant => return null,
    }
    const nullable = self.types.typeIsNullable(slot_ty);
    const node = self.typed_tree.node(node_id);
    switch (node.tag) {
        .literal => {
            if (nullable) {
                if (node.literalValue() != 0) return null;
                return .{ .bits = 0, .is_null = true };
            }
            const bits = (try foldLiteralBits(self, node)) orelse return null;
            return .{ .bits = bits, .is_null = false };
        },
        .wrap_cast => {
            if (!nullable) return null;
            const inner_slot = switch (self.types.get(self.types.unfolded(slot_ty))) {
                .optional => |in| in,
                else => return null,
            };
            // Nested optionals box `Some(null)` as a Variant; fall back to runtime construction.
            if (self.types.typeIsNullable(inner_slot)) return null;
            const inner = self.typed_tree.node(node.unary());
            if (inner.tag != .literal) return null;
            const bits = (try foldLiteralBits(self, inner)) orelse return null;
            return .{ .bits = bits, .is_null = false };
        },
        else => return null,
    }
}

/// A literal row's key is its source anchor (syntax.Node.Table.rowAnchor), carried on the
/// typed node by the checker: the line break before the row, which no cell edit rewrites. A
/// table node without anchors (a nested cell) keys each row by its first cell's atom. Query
/// kernels carry the key beside the data, and the mutation planner resolves it back to the
/// source row.
/// Appends `[rk_word_count, row_key_anchor_pairs...]` to `out`.
fn appendTableRowKeys(self: *Builder, out: *std.ArrayList(u32), node: typed.Node, cells: []const u32, column_count: usize) Error!void {
    const anchors = node.tableLayout(self.typed_tree).anchors;
    if (anchors.len != 0) {
        try out.append(self.allocator, @intCast(anchors.len));
        try out.appendSlice(self.allocator, anchors);
        return;
    }
    const row_count = if (column_count == 0) 0 else cells.len / column_count;
    try out.append(self.allocator, @intCast(row_count * 2));
    var row: usize = 0;
    while (row * column_count < cells.len) : (row += 1) {
        const atom: u64 = @bitCast(self.typed_tree.nodeOrigin(cells[row * column_count]));
        try out.append(self.allocator, @truncate(atom));
        try out.append(self.allocator, @intCast(atom >> 32));
    }
}

/// Record values are laid out in canonical field order so that order-lenient unified
/// row variants share one runtime layout; the construction permutes here, at compile
/// time, and the op carries the row type (which encodes both display order and canonical slots).
pub fn lowerRecord(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
    const node = self.typed_tree.node(node_id);
    const origin = self.typed_tree.nodeOrigin(node_id);
    const record_ty = self.types.unfolded(try self.substTy(node.ty));
    const rec = switch (self.types.get(record_ty)) {
        .record => |r| r,
        else => return error.Unsupported,
    };
    if (rec.tail != .none) return self.unsupported(.open_row_unsupported, origin);
    if (rec.fields.len > obj_mod.max_table_columns) return self.unsupported(.record_width_exceeds_limit, origin);

    for (rec.fields) |field| {
        if (type_abi.dataTypeFor(self.types, field.ty) == null) return self.unsupported(.field_storage_unsupported, origin);
    }

    const field_ids = self.typed_tree.extra.slice(node.range());
    var values: std.ArrayList(u32) = .empty;
    defer values.deinit(self.allocator);
    for (field_ids) |child| {
        try values.append(self.allocator, try self.lowerNode(child));
    }

    const slots = try self.allocator.alloc(u32, values.items.len);
    defer self.allocator.free(slots);
    for (values.items, 0..) |value, index| {
        slots[node.recordSlot(self.typed_tree, index)] = value;
    }
    const start = try self.addExtra(slots);
    return self.program.addOp(self.current_function, .{
        .tag = .make_record,
        .b = start,
        .c = @intCast(slots.len),
        .data = @backingInt(record_ty),
    }, origin, record_ty);
}

/// Tables permute their columns into canonical order like records (see lowerRecord).
pub fn lowerTable(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
    const node = self.typed_tree.node(node_id);
    const origin = self.typed_tree.nodeOrigin(node_id);
    const validated = try self.validatedClosedTableRow(try self.substTy(node.ty), origin);
    const row_ty = validated.row_ty;
    const table_ty = try self.types.intern(.{ .table = row_ty });
    const rec = self.types.structural(row_ty).record;

    const cell_ids = self.typed_tree.extra.slice(node.range());
    const column_count = rec.fields.len;
    var extra_words: std.ArrayList(u32) = .empty;
    defer extra_words.deinit(self.allocator);
    try appendTableRowKeys(self, &extra_words, node, cell_ids, column_count);
    const rk_prefix_len = extra_words.items.len;
    const layout = node.tableLayout(self.typed_tree);
    const roles_word = ssa.Op.tableRolesWord(layout.key_lineage, layout.owner_lineage);
    // The cells follow the literal's own column order, which may differ from the written
    // order its unified type settled on: place each column by name.
    const cell_columns = layout.columns;
    if (cell_columns.len != column_count) return error.Unsupported;
    const canonical_of = try self.allocator.alloc(usize, column_count);
    defer self.allocator.free(canonical_of);
    for (cell_columns, canonical_of) |name, *canonical| {
        const wi = type_table.Table.writtenIndexOfName(rec.fields, name) orelse return error.Unsupported;
        canonical.* = rec.canonicalSlot(wi);
    }
    const permuted = try self.allocator.alloc(u32, cell_ids.len);
    defer self.allocator.free(permuted);
    for (cell_ids, 0..) |cell, index| {
        const row = index / column_count;
        permuted[row * column_count + canonical_of[index % column_count]] = cell;
    }

    const column_types = try self.allocator.alloc(typed.TypeId, column_count);
    defer self.allocator.free(column_types);
    for (0..column_count) |c| column_types[c] = rec.slotField(c).ty;

    try extra_words.append(self.allocator, @intCast(permuted.len * 2));
    if (try appendLiteralBits(self, &extra_words, permuted, column_types)) {
        const start = try self.addExtra(extra_words.items);
        return self.program.addOp(self.current_function, .{
            .tag = .const_table,
            .a = roles_word,
            .b = start,
            .c = @intCast(extra_words.items.len),
            .data = @backingInt(table_ty),
        }, origin, table_ty);
    }
    extra_words.shrinkRetainingCapacity(rk_prefix_len);

    // Large dynamic tables stream each cell into per-column vectors in written source order so
    // live register pressure scales with column count rather than total cell count.
    if (cell_ids.len > 64) {
        const row_count = cell_ids.len / column_count;
        const row_count_val = try self.emitConst(row_count, origin);
        const col_vecs = try self.allocator.alloc(ssa.ValueId, column_count);
        defer self.allocator.free(col_vecs);
        const col_dts = try self.allocator.alloc(obj_mod.DataType, column_count);
        defer self.allocator.free(col_dts);
        for (0..column_count) |c| {
            const col_ty = column_types[c];
            const dt = type_abi.dataTypeFor(self.types, col_ty) orelse return self.unsupported(.field_storage_unsupported, origin);
            col_dts[c] = dt;
            col_vecs[c] = try self.program.addOp(self.current_function, .{
                .tag = .vec_alloc,
                .a = row_count_val,
                .data = @backingInt(dt) | (@as(u64, @intFromBool(self.types.typeIsNullable(col_ty))) << 8),
            }, origin, ssa.opaque_object);
        }
        for (cell_ids, 0..) |child, index| {
            const row = index / column_count;
            const slot = canonical_of[index % column_count];
            const val = try self.lowerNode(child);
            const row_val = try self.emitConst(row, origin);
            _ = try self.program.addOp(self.current_function, .{
                .tag = .vec_set,
                .a = col_vecs[slot],
                .b = row_val,
                .c = val,
            }, origin, .void);
        }
        for (0..column_count) |c| {
            const sealed = try self.program.addOp(self.current_function, .{
                .tag = .vec_seal,
                .a = col_vecs[c],
                .data = @backingInt(col_dts[c]),
            }, origin, ssa.opaque_object);
            try extra_words.append(self.allocator, sealed);
        }
        const start = try self.addExtra(extra_words.items);
        return self.program.addOp(self.current_function, .{
            .tag = .make_table,
            .a = roles_word,
            .b = start,
            .c = @intCast(extra_words.items.len),
            .data = ssa.Op.makeTableColumnsData(table_ty, row_count),
        }, origin, table_ty);
    }

    // Evaluate non-literal cells in written source order, then scatter their SSA values
    // into canonical column slots so side effects and traps follow source order.
    const cells = try self.allocator.alloc(u32, cell_ids.len);
    defer self.allocator.free(cells);
    for (cell_ids, 0..) |child, index| {
        const row = index / column_count;
        cells[row * column_count + canonical_of[index % column_count]] = try self.lowerNode(child);
    }
    try extra_words.appendSlice(self.allocator, cells);
    const start = try self.addExtra(extra_words.items);
    return self.program.addOp(self.current_function, .{
        .tag = .make_table,
        .a = roles_word,
        .b = start,
        .c = @intCast(extra_words.items.len),
        .data = @backingInt(table_ty),
    }, origin, table_ty);
}
