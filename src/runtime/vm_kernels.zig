//! Out-of-line columnar, table, presentation, and parse VM opcode handlers.
//!
//! Kept out of `VM.runLoop` via `noinline` so heavy stack arrays (`[max_table_columns]...`)
//! stay off the hot scalar dispatch frame (important on wasm32's 1 MiB stack and for icache).

const std = @import("std");
const diagnostic_code = @import("../base/diagnostic_code.zig");
const presentation = @import("kiki_presentation");
const bytecode = @import("bytecode.zig");
const obj_mod = @import("object.zig");
const table_ops = @import("table_ops.zig");
const table_parse = @import("table_parse.zig");
const value_mod = @import("value.zig");
const vm_fiber = @import("vm_fiber.zig");

const Code = bytecode.Code;
const Fiber = vm_fiber.Fiber;
const Frame = vm_fiber.Frame;

pub fn columnReg(fiber: *const Fiber, frame: *const Frame, reg: usize) *obj_mod.Column {
    return obj_mod.ptrFromInt(*obj_mod.Column, fiber.getReg(frame.bp, @intCast(reg)));
}

/// Materializes a column register on the fiber's bump arena (reclaimed in bulk on fiber exit).
pub fn materializeColumnReg(
    allocator: std.mem.Allocator,
    fiber: *const Fiber,
    frame: *const Frame,
    reg: usize,
) !*obj_mod.Vector {
    return table_ops.materialize(allocator, columnReg(fiber, frame, reg));
}

pub fn storeColumnVector(
    allocator: std.mem.Allocator,
    fiber: *Fiber,
    frame: *const Frame,
    dest: bytecode.Register,
    vec: *obj_mod.Vector,
) !void {
    fiber.setReg(frame.bp, dest, @intFromPtr(try obj_mod.Column.fromVector(allocator, vec)));
}

fn nestProgram(bits: u64) ?*obj_mod.StringObject {
    return if (bits == 0) null else obj_mod.ptrFromInt(*obj_mod.StringObject, bits);
}

pub noinline fn execReverse(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const recv = fiber.getReg(frame.bp, inst.b);
    if (recv == 0) return error.NullPointerDereference;
    const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, recv);
    const result: *obj_mod.ObjectHeader = if (header.type_tag == .table)
        &(try table_ops.reverseTable(fiber_heap, @ptrCast(@alignCast(header)))).header
    else
        &(try table_ops.reverseSequence(fiber_heap, header)).header;
    fiber.setReg(frame.bp, inst.a, @intFromPtr(result));
}

pub noinline fn execDistinct(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const recv = fiber.getReg(frame.bp, inst.b);
    if (recv == 0) return error.NullPointerDereference;
    const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, recv);
    const result = try table_ops.distinctSequence(fiber_heap, header);
    fiber.setReg(frame.bp, inst.a, @intFromPtr(&result.header));
}

pub noinline fn execColConstant(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const anchor = obj_mod.ptrFromInt(*obj_mod.Column, fiber.getReg(frame.bp, inst.b));
    const dt = inst.auxDataType();
    const nullable = inst.auxNullable();
    const raw_bits = fiber.getReg(frame.bp, inst.c);
    // An optional scalar is boxed: null broadcasts to an all-null column, and a
    // present value broadcasts to a nullable column so downstream readers re-box it.
    const out = if (nullable and raw_bits == 0)
        try obj_mod.Vector.initAllNull(fiber_heap, dt, anchor.len)
    else if (nullable) blk: {
        var vec = try obj_mod.Vector.initFlatNullable(fiber_heap, dt, anchor.len);
        errdefer obj_mod.release(vec, fiber_heap);
        for (0..anchor.len) |i| {
            try value_mod.writeVectorRegisterValue(fiber_heap, &vec, i, raw_bits, .borrow);
        }
        break :blk vec;
    } else try obj_mod.Vector.initConstant(fiber_heap, dt, anchor.len, .{ .bits = raw_bits });
    try storeColumnVector(fiber_heap, fiber, frame, inst.a, out);
}

pub noinline fn execColCompact(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    if (fiber.getReg(frame.bp, inst.b) == 0) {
        fiber.setReg(frame.bp, inst.a, 0);
        return;
    }
    const col = columnReg(fiber, frame, inst.b);
    const mask = columnReg(fiber, frame, inst.c);
    const out = try table_ops.compactColumn(fiber_heap, col, mask);
    try storeColumnVector(fiber_heap, fiber, frame, inst.a, out);
}

pub noinline fn execColOrder(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const desc = frame.proto.descriptors[inst.getU32()].col_order;
    const key_regs = desc.keys.slice(frame.proto.desc_regs);
    const count = key_regs.len;
    if (count == 0 or count > obj_mod.max_table_columns) return error.IndexOutOfBounds;
    var keys: [obj_mod.max_table_columns]*obj_mod.Vector = undefined;
    for (key_regs, 0..) |key_reg, k| {
        keys[k] = try materializeColumnReg(fiber_heap, fiber, frame, key_reg);
    }
    const out = try table_ops.orderVectors(fiber_heap, keys[0..count], desc.descending);
    try storeColumnVector(fiber_heap, fiber, frame, inst.a, out);
}

pub noinline fn execColGather(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    if (fiber.getReg(frame.bp, inst.b) == 0) {
        fiber.setReg(frame.bp, inst.a, 0);
        return;
    }
    const vec = try materializeColumnReg(fiber_heap, fiber, frame, inst.b);
    const perm = try materializeColumnReg(fiber_heap, fiber, frame, inst.c);
    const out = try table_ops.gatherVector(fiber_heap, vec, perm);
    try storeColumnVector(fiber_heap, fiber, frame, inst.a, out);
}

pub noinline fn execColTake(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const vec = try materializeColumnReg(fiber_heap, fiber, frame, inst.b);
    const indexes = try materializeColumnReg(fiber_heap, fiber, frame, inst.c);
    const out = try table_ops.takeVector(fiber_heap, vec, indexes);
    try storeColumnVector(fiber_heap, fiber, frame, inst.a, out);
}

pub noinline fn execColMatch(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const desc = frame.proto.descriptors[inst.getU32()].col_match;
    const regs = desc.regs.slice(frame.proto.desc_regs);
    const keys: usize = desc.key_count;
    if (keys == 0 or keys > obj_mod.max_table_columns) return error.IndexOutOfBounds;
    var sorted: [obj_mod.max_table_columns]*obj_mod.Vector = undefined;
    var probe: [obj_mod.max_table_columns]*obj_mod.Vector = undefined;
    for (0..keys) |j| {
        sorted[j] = try materializeColumnReg(fiber_heap, fiber, frame, regs[j]);
        probe[j] = try materializeColumnReg(fiber_heap, fiber, frame, regs[keys + j]);
    }
    const out = try table_ops.matchFirst(fiber_heap, sorted[0..keys], probe[0..keys]);
    try storeColumnVector(fiber_heap, fiber, frame, inst.a, out);
}

pub noinline fn execColCoalesce(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const dt = inst.auxDataType();
    const col = columnReg(fiber, frame, inst.b);
    const fallback: obj_mod.Value = .{ .bits = fiber.getReg(frame.bp, inst.c) };
    const out = try table_ops.coalesceColumn(fiber_heap, col, fallback, dt);
    try storeColumnVector(fiber_heap, fiber, frame, inst.a, out);
}

pub noinline fn execMakeTable(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const desc = frame.proto.descriptors[inst.getU32()].make_table;
    const cols_desc = desc.cols.slice(frame.proto.desc_table_cols);
    const len = cols_desc.len;
    if (len == 0 or len > obj_mod.max_table_columns) return error.IndexOutOfBounds;
    const row_keys_bits = fiber.getReg(frame.bp, desc.row_keys);
    const row_keys = if (row_keys_bits == 0) null else obj_mod.ptrFromInt(*obj_mod.Column, row_keys_bits);
    const source_bits = fiber.getReg(frame.bp, desc.lineage_source);
    var cols_buf: [obj_mod.max_table_columns]*obj_mod.Column = undefined;
    var lineage_buf: [obj_mod.max_table_columns]u64 = undefined;
    var programs_buf: [obj_mod.max_table_columns]?*obj_mod.StringObject = undefined;
    for (cols_desc, 0..) |col_regs, i| {
        cols_buf[i] = obj_mod.ptrFromInt(*obj_mod.Column, fiber.getReg(frame.bp, col_regs.value));
        lineage_buf[i] = fiber.getReg(frame.bp, col_regs.key);
        const pres_bits = fiber.getReg(frame.bp, col_regs.presentation);
        programs_buf[i] = if (pres_bits == 0) null else obj_mod.ptrFromInt(*obj_mod.StringObject, pres_bits);
    }
    const row_count: usize = cols_buf[0].len;
    const source = if (source_bits == 0)
        obj_mod.TableSource.none
    else
        obj_mod.ptrFromInt(*obj_mod.Table, source_bits).derivedSource(desc.schema, row_keys, lineage_buf[0..len]);
    const out = try obj_mod.Table.build(fiber_heap, desc.schema, row_count, cols_buf[0..len], .{
        .row_keys = row_keys,
        .lineage = lineage_buf[0..len],
        .programs = programs_buf[0..len],
        .source = source,
    });
    fiber.setReg(frame.bp, inst.a, @intFromPtr(out));
}

pub noinline fn execMakeTableLiteral(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const desc = frame.proto.descriptors[inst.getU32()].make_table_literal;
    const col_regs = desc.cols.slice(frame.proto.desc_regs);
    const len = col_regs.len;
    if (len == 0 or len > obj_mod.max_table_columns) return error.IndexOutOfBounds;
    var cols_buf: [obj_mod.max_table_columns]*obj_mod.Column = undefined;
    for (col_regs, 0..) |col_reg, i| {
        cols_buf[i] = obj_mod.ptrFromInt(*obj_mod.Column, fiber.getReg(frame.bp, col_reg));
    }
    const out = try obj_mod.Table.initLiteral(
        fiber_heap,
        desc.schema,
        desc.row_count,
        cols_buf[0..len],
        desc.row_keys,
        .literalWithRoles(desc.origin_module, desc.origin_atom, desc.key_lineage, desc.owner_lineage),
    );
    fiber.setReg(frame.bp, inst.a, @intFromPtr(out));
}

pub noinline fn execTableColumnMeta(fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const tbl = obj_mod.ptrFromInt(*obj_mod.Table, fiber.getReg(frame.bp, inst.b));
    if (inst.c >= tbl.schema.fields_len) return error.IndexOutOfBounds;
    const val: u64 = switch (inst.auxColLane()) {
        .key => tbl.columnLineage(inst.c),
        .presentation => if (tbl.col(inst.c).program) |p| obj_mod.intFromPtr(p) else 0,
    };
    fiber.setReg(frame.bp, inst.a, val);
}

pub noinline fn execMakePresentation(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const spec = presentation.Spec.fromBits(fiber.getReg(frame.bp, inst.b));
    if (inst.c != presentation.payloadLen(spec)) return error.InvalidPresentation;
    // Registers hold a string object for a pattern, currency or options, raw bits
    // for a slider bound, then a string object for a label; `build` owns the order.
    var payloads: [presentation.max_payloads]presentation.Payload = undefined;
    var count: usize = 0;
    const temporal = switch (spec.format) {
        .date, .time, .timestamp => spec.format_arg == 1,
        else => false,
    };
    const text_count: usize = @as(usize, @intFromBool(temporal)) +
        @intFromBool(spec.format == .money) + @intFromBool(spec.control == .choice);
    const bits_end: usize = text_count + @as(usize, if (spec.control == .slider) 3 else 0);
    while (count < inst.c) : (count += 1) {
        const bits = fiber.getReg(frame.bp, inst.b + 1 + @as(bytecode.Register, @intCast(count)));
        payloads[count] = if (count < text_count or count >= bits_end)
            .{ .text = obj_mod.ptrFromInt(*obj_mod.StringObject, bits).asSlice() }
        else
            .{ .bits = bits };
    }
    var bytes: [presentation.program_max_len]u8 = undefined;
    const encoded = presentation.build(&bytes, spec, payloads[0..count]) catch
        return error.InvalidPresentation;
    const program = try obj_mod.StringObject.init(fiber_heap, encoded);
    fiber.setReg(frame.bp, inst.a, obj_mod.intFromPtr(program));
}

pub noinline fn execTableFromRecords(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const desc = frame.proto.descriptors[inst.getU32()].table_from_records;
    const schema = desc.schema;
    const recs = try materializeColumnReg(fiber_heap, fiber, frame, desc.records);
    if (recs.data_type != .record) return error.UnsupportedTypeForOperation;
    const n: usize = recs.len;
    const fields_len = schema.fields_len;
    if (fields_len > obj_mod.max_table_columns) return error.IndexOutOfBounds;

    var columns: [obj_mod.max_table_columns]*obj_mod.Column = undefined;
    const cells = obj_mod.VectorAccessor(*obj_mod.Record){ .vector = recs };
    for (0..fields_len) |f| {
        const dt = schema.fieldType(f);
        const nullable = schema.fieldNullable(f);
        var vec = if (nullable)
            try obj_mod.Vector.initFlatNullable(fiber_heap, dt, @intCast(n))
        else
            try obj_mod.Vector.initFlat(fiber_heap, dt, @intCast(n));
        for (0..n) |i| {
            const record = cells.get(i);
            if (@intFromPtr(record) == 0) return error.NullPointerDereference;
            try value_mod.writeVectorRegisterValue(fiber_heap, &vec, i, record.valuesPtr()[f].bits, .borrow);
        }
        columns[f] = try obj_mod.Column.fromVector(fiber_heap, vec);
    }
    const row_keys_bits = fiber.getReg(frame.bp, desc.row_keys);
    const row_keys = if (row_keys_bits == 0) null else obj_mod.ptrFromInt(*obj_mod.Column, row_keys_bits);
    var lineage_buf: [obj_mod.max_table_columns]u64 = @splat(obj_mod.no_column_lineage);
    const out = try obj_mod.Table.build(fiber_heap, schema, n, columns[0..fields_len], .{
        .row_keys = row_keys,
        .lineage = lineage_buf[0..fields_len],
    });
    fiber.setReg(frame.bp, inst.a, @intFromPtr(out));
}

pub noinline fn execReshapePivot(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const desc = frame.proto.descriptors[inst.getU32()].reshape_pivot;
    const tbl = obj_mod.ptrFromInt(*obj_mod.Table, fiber.getReg(frame.bp, desc.table));
    const out = try table_ops.pivotTable(fiber_heap, tbl, desc.keys.slice(frame.proto.desc_u32s), desc.axis, desc.value, desc.reducer, desc.dt);
    fiber.setReg(frame.bp, inst.a, @intFromPtr(out));
}

pub noinline fn execReshapeUnpivot(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const desc = frame.proto.descriptors[inst.getU32()].reshape_unpivot;
    const indexes = desc.indexes.slice(frame.proto.desc_u32s);
    const tbl = obj_mod.ptrFromInt(*obj_mod.Table, fiber.getReg(frame.bp, desc.table));
    const out = try table_ops.unpivotTable(
        fiber_heap,
        desc.schema,
        tbl,
        indexes[0..desc.key_count],
        indexes[desc.key_count..],
    );
    fiber.setReg(frame.bp, inst.a, @intFromPtr(out));
}

pub noinline fn execColReduce(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const desc = frame.proto.descriptors[inst.getU32()].col_reduce;
    const col = columnReg(fiber, frame, desc.col);
    fiber.setReg(frame.bp, inst.a, try table_ops.reduceColumn(fiber_heap, col, desc.reducer, desc.dt, desc.count_mode));
}

pub noinline fn execColSegment(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const key_regs = frame.proto.descriptors[inst.getU32()].col_segment.slice(frame.proto.desc_regs);
    const count = key_regs.len;
    if (count == 0 or count > obj_mod.max_table_columns) return error.IndexOutOfBounds;
    var keys: [obj_mod.max_table_columns]*obj_mod.Vector = undefined;
    for (key_regs, 0..) |key_reg, k| {
        keys[k] = try materializeColumnReg(fiber_heap, fiber, frame, key_reg);
    }
    const out = try table_ops.segmentStarts(fiber_heap, keys[0..count]);
    try storeColumnVector(fiber_heap, fiber, frame, inst.a, out);
}

pub noinline fn execColScanSeg(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const desc = frame.proto.descriptors[inst.getU32()].col_scan_seg;
    const vec = try materializeColumnReg(fiber_heap, fiber, frame, desc.values);
    const starts = try materializeColumnReg(fiber_heap, fiber, frame, desc.starts);
    const out = try table_ops.scanSegments(fiber_heap, vec, starts, desc.reducer, desc.dt, desc.count_mode, desc.offset);
    try storeColumnVector(fiber_heap, fiber, frame, inst.a, out);
}

pub noinline fn execColReduceSeg(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const desc = frame.proto.descriptors[inst.getU32()].col_reduce_seg;
    const vec = try materializeColumnReg(fiber_heap, fiber, frame, desc.values);
    const starts = try materializeColumnReg(fiber_heap, fiber, frame, desc.starts);
    const out = try table_ops.reduceSegments(fiber_heap, vec, starts, desc.reducer, desc.dt, desc.count_mode);
    try storeColumnVector(fiber_heap, fiber, frame, inst.a, out);
}

pub noinline fn execColNest(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const desc = frame.proto.descriptors[inst.getU32()].col_nest;
    const regs = desc.regs.slice(frame.proto.desc_regs);
    const count: usize = desc.col_count;
    if (count > obj_mod.max_table_columns) return error.IndexOutOfBounds;
    const starts = try materializeColumnReg(fiber_heap, fiber, frame, desc.starts);
    var vecs: [obj_mod.max_table_columns]*obj_mod.Vector = undefined;
    for (0..count) |k| {
        vecs[k] = try materializeColumnReg(fiber_heap, fiber, frame, regs[k]);
    }
    var programs: [obj_mod.max_table_columns]?*obj_mod.StringObject = undefined;
    for (programs[0..count], 0..) |*program, j| program.* = nestProgram(fiber.getReg(frame.bp, regs[count + j]));
    const out = try table_ops.nestTables(fiber_heap, desc.schema, starts, vecs[0..count], programs[0..count]);
    try storeColumnVector(fiber_heap, fiber, frame, inst.a, out);
}

pub noinline fn execColNestJoin(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const desc = frame.proto.descriptors[inst.getU32()].col_nest_join;
    const regs = desc.regs.slice(frame.proto.desc_regs);
    const count: usize = desc.col_count;
    const keys: usize = desc.key_count;
    if (count > obj_mod.max_table_columns or keys == 0 or keys > obj_mod.max_table_columns) return error.IndexOutOfBounds;
    var vecs: [obj_mod.max_table_columns]*obj_mod.Vector = undefined;
    var sorted: [obj_mod.max_table_columns]*obj_mod.Vector = undefined;
    var probe: [obj_mod.max_table_columns]*obj_mod.Vector = undefined;
    for (0..count) |i| {
        vecs[i] = try materializeColumnReg(fiber_heap, fiber, frame, regs[i]);
    }
    var programs: [obj_mod.max_table_columns]?*obj_mod.StringObject = undefined;
    for (programs[0..count], 0..) |*program, j| program.* = nestProgram(fiber.getReg(frame.bp, regs[count + j]));
    for (0..keys) |j| {
        sorted[j] = try materializeColumnReg(fiber_heap, fiber, frame, regs[2 * count + j]);
    }
    for (0..keys) |j| {
        probe[j] = try materializeColumnReg(fiber_heap, fiber, frame, regs[2 * count + keys + j]);
    }
    const out = try table_ops.nestJoin(fiber_heap, desc.schema, sorted[0..keys], probe[0..keys], vecs[0..count], programs[0..count]);
    try storeColumnVector(fiber_heap, fiber, frame, inst.a, out);
}

pub noinline fn execFlattenTable(fiber_heap: std.mem.Allocator, fiber: *Fiber, frame: *const Frame, inst: Code) !void {
    const desc = frame.proto.descriptors[inst.getU32()].flatten_table;
    const input = obj_mod.ptrFromInt(*obj_mod.Table, fiber.getReg(frame.bp, desc.table));
    const out = try table_ops.flattenTable(fiber_heap, desc.schema, input, desc.nest_index);
    fiber.setReg(frame.bp, inst.a, @intFromPtr(out));
}

pub noinline fn execParseTable(
    fiber_heap: std.mem.Allocator,
    fiber: *Fiber,
    frame: *const Frame,
    inst: Code,
    origin: ?u64,
    columnar_decoder: ?table_parse.ColumnarDecoder,
) !void {
    const desc = frame.proto.descriptors[inst.getU32()].parse_table;
    const bytes = obj_mod.ptrFromInt(*obj_mod.StringObject, fiber.getReg(frame.bp, desc.bytes));
    const format: table_parse.Format = @fromBackingInt(desc.format);
    var report: table_parse.Report = .{ .allocator = fiber.allocator };
    defer report.deinit();
    const out = table_parse.parseTableWithDecoder(fiber_heap, format, desc.schema, bytes.asSlice(), desc.dynamic, &report, columnar_decoder) catch |err| {
        fiber.err_detail = report.failure;
        report.failure = "";
        return err;
    };
    if (report.set_aside > 0) {
        const root = fiber.writeRoot();
        const message = try report.summary(root.allocator);
        errdefer root.allocator.free(message);
        try root.notes.append(root.allocator, .{ .origin = origin, .message = message });
    }
    if (report.columns.len > 0) {
        const root = fiber.writeRoot();
        const message = try std.fmt.allocPrint(root.allocator, "{s}{s}", .{ diagnostic_code.read_columns_prefix, report.columns });
        errdefer root.allocator.free(message);
        try root.notes.append(root.allocator, .{ .origin = origin, .kind = .columns, .message = message });
    }
    fiber.setReg(frame.bp, inst.a, @intFromPtr(out));
}
