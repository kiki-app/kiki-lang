//! Table, chart, CSV, and cold table/action VM intrinsic natives.

const std = @import("std");
const obj = @import("object.zig");
const table_parse = @import("table_parse.zig");
const table_ops = @import("table_ops.zig");
const table_view = @import("table_view.zig");
const type_table = @import("type_table.zig");
const value_format = @import("value_format.zig");
const native_ctx = @import("native_ctx.zig");
const presentation_mod = @import("kiki_presentation");
const native_math = @import("native_math.zig");

const AllocError = std.mem.Allocator.Error;
const NativeError = error{ OutOfMemory, NativeFailed, EffectRaised };

fn fail(vm: *native_ctx.NativeContext, comptime fmt: []const u8, args: anytype) error{NativeFailed} {
    vm.fail(fmt, args);
    return error.NativeFailed;
}

pub fn writeJsonStringContents(writer: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    try std.json.Stringify.encodeJsonStringChars(bytes, .{}, writer);
}

pub fn jsonString(allocator: std.mem.Allocator, text: []const u8) AllocError!*obj.StringObject {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    out.writer.writeByte('"') catch return error.OutOfMemory;
    writeJsonStringContents(&out.writer, text) catch return error.OutOfMemory;
    out.writer.writeByte('"') catch return error.OutOfMemory;
    return obj.StringObject.init(allocator, out.written());
}

fn requireTableArg(vm: *native_ctx.NativeContext, op_name: []const u8, table: u64, typeid: i64) NativeError!*obj.Table {
    const types = vm.types orelse return fail(vm, "{s}: no type table", .{op_name});
    const ty = types.unfolded(@fromBackingInt(@as(u32, @intCast(typeid))));
    if (types.get(ty) != .table or !obj.isHeapBits(table)) {
        return fail(vm, "{s}: value is not a table", .{op_name});
    }
    const t: *obj.Table = obj.ptrFromInt(*obj.Table, table);
    if (t.header.type_tag != .table) return fail(vm, "{s}: value is not a table", .{op_name});
    return t;
}

pub fn toCsv(allocator: std.mem.Allocator, vm: *native_ctx.NativeContext, table: u64, typeid: i64) NativeError!*obj.StringObject {
    const t = try requireTableArg(vm, "to-csv", table, typeid);
    return table_parse.tableToCsv(allocator, t) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail(vm, "to-csv: table contains a column that cannot be written as CSV", .{}),
    };
}

const ColumnMismatch = struct { name: []const u8, problem: []const u8 };

fn concatMismatch(a: *obj.Schema, b: *obj.Schema) ?ColumnMismatch {
    for (0..a.fields_len) |i| {
        const name = a.fieldName(i);
        const j = for (0..b.fields_len) |j| {
            if (std.mem.eql(u8, b.fieldName(j), name)) break j;
        } else return .{ .name = name, .problem = "is only in the first" };
        if (a.fieldType(i) != b.fieldType(j)) return .{ .name = name, .problem = "holds different kinds of values" };
        if (a.fieldNullable(i) != b.fieldNullable(j)) return .{ .name = name, .problem = "has empty cells in only one" };
    }
    for (0..b.fields_len) |j| {
        const name = b.fieldName(j);
        for (0..a.fields_len) |i| {
            if (std.mem.eql(u8, a.fieldName(i), name)) break;
        } else return .{ .name = name, .problem = "is only in the second" };
    }
    return null;
}

pub fn concatTables(allocator: std.mem.Allocator, vm: *native_ctx.NativeContext, a_bits: u64, b_bits: u64) NativeError!*obj.Table {
    const a: *obj.Table = obj.ptrFromInt(*obj.Table, a_bits);
    const b: *obj.Table = obj.ptrFromInt(*obj.Table, b_bits);
    if (a.header.type_tag != .table or b.header.type_tag != .table) return fail(vm, "concat: value is not a table", .{});
    if (concatMismatch(a.schema, b.schema)) |column| {
        return fail(vm, "concat: the tables' columns differ; column `{s}` {s}", .{ column.name, column.problem });
    }
    const a_cols = a.cols();
    const b_cols = b.cols();
    for (a_cols, 0..) |ac, i| {
        const name = a.schema.fieldName(i);
        const j = for (0..b.schema.fields_len) |j| {
            if (std.mem.eql(u8, b.schema.fieldName(j), name)) break j;
        } else unreachable;
        const bc = b_cols[j];
        const a_prog = if (ac.program) |p| p.asSlice() else "";
        const b_prog = if (bc.program) |p| p.asSlice() else "";
        if (!std.mem.eql(u8, a_prog, b_prog)) {
            return fail(vm, "concat: column `{s}` is formatted differently in the two tables; give both the same format before joining them", .{name});
        }
    }
    const n = a_cols.len;
    const total_rows = std.math.add(u32, std.math.cast(u32, a.row_count) orelse return error.OutOfMemory, std.math.cast(u32, b.row_count) orelse return error.OutOfMemory) catch return error.OutOfMemory;
    var out_cols: [obj.max_table_columns]obj.TableColumn = undefined;
    var built: usize = 0;
    defer for (out_cols[0..built]) |c| {
        obj.release(c.data, allocator);
    };
    for (a_cols, 0..) |ac, i| {
        const name = a.schema.fieldName(i);
        const other_index = for (0..b.schema.fields_len) |j| {
            if (std.mem.eql(u8, b.schema.fieldName(j), name)) break j;
        } else unreachable;
        const bc = b_cols[other_index];
        const data = try obj.concatColumns(allocator, ac.data, bc.data);
        out_cols[i] = .{
            .lineage = obj.no_column_lineage,
            .data = data,
            .program = ac.program,
        };
        built = i + 1;
    }
    return obj.Table.fromColumns(allocator, a.schema, total_rows, out_cols[0..n], null, .none);
}

pub fn tableColumns(allocator: std.mem.Allocator, vm: *native_ctx.NativeContext, table: u64, typeid: i64) NativeError!*obj.Column {
    const t = try requireTableArg(vm, "columns", table, typeid);
    const n = t.schema.fields_len;
    const names = try allocator.alloc([]const u8, n);
    defer allocator.free(names);
    for (0..n) |i| names[i] = t.schema.fieldName(t.schema.displaySlot(i));
    const vec = try obj.Vector.initFlatString(allocator, names);
    return obj.Column.fromVector(allocator, vec);
}

pub fn nextCode(allocator: std.mem.Allocator, vm: *native_ctx.NativeContext, list: u64, prefix: []const u8, digits: i64) NativeError!*obj.StringObject {
    if (digits > native_math.max_generated) {
        return fail(vm, "next-code: width {d} is more than the {d} one call may make", .{ digits, native_math.max_generated });
    }
    const pad_width: usize = @intCast(@max(digits, 0));
    const col: *obj.Column = obj.ptrFromInt(*obj.Column, list);
    var highest: i64 = 0;
    for (col.chunks()) |chunk| {
        var i: u32 = 0;
        while (i < chunk.len) : (i += 1) {
            if (chunk.vec.nullable != 0 and chunk.vec.isNull(chunk.offset + i)) continue;
            const code = obj.vectorStringSlice(chunk.vec, chunk.offset + i);
            if (!std.mem.startsWith(u8, code, prefix)) continue;
            const rest = code[prefix.len..];
            if (rest.len == 0) continue;
            const all_digits = for (rest) |c| {
                if (c < '0' or c > '9') break false;
            } else true;
            if (!all_digits) continue;
            const n = std.fmt.parseInt(i64, rest, 10) catch continue;
            if (n > highest) highest = n;
        }
    }
    const next = std.math.add(i64, highest, 1) catch {
        return fail(vm, "next-code: sequence overflow past {d}", .{highest});
    };
    var num_buf: [32]u8 = undefined;
    const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{next}) catch unreachable;
    const zeroes = if (pad_width > num_str.len) pad_width - num_str.len else 0;
    const total_len = std.math.add(usize, std.math.add(usize, prefix.len, zeroes) catch return error.OutOfMemory, num_str.len) catch return error.OutOfMemory;
    const str = try obj.StringObject.allocUninitialized(allocator, total_len);
    const out = str.bytesSliceMut();
    @memcpy(out[0..prefix.len], prefix);
    @memset(out[prefix.len .. prefix.len + zeroes], '0');
    @memcpy(out[prefix.len + zeroes ..], num_str);
    return str;
}

pub fn chart(allocator: std.mem.Allocator, vm: *native_ctx.NativeContext, table: u64, spec_json: []const u8, typeid: i64) NativeError!*obj.StringObject {
    const types = vm.types orelse return fail(vm, "__chart: no type table", .{});
    const table_ty: type_table.TypeId = @fromBackingInt(@as(u32, @intCast(typeid)));
    const view = table_view.RuntimeTableView.init(types, table_ty, table) orelse return fail(vm, "__chart: value is not a table", .{});

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    out.writer.writeAll("{\"version\":1,\"data\":[") catch return error.OutOfMemory;
    for (0..view.rowCount()) |row| {
        if (row > 0) out.writer.writeByte(',') catch return error.OutOfMemory;
        out.writer.writeByte('{') catch return error.OutOfMemory;
        for (0..view.columnCount()) |column| {
            if (column > 0) out.writer.writeByte(',') catch return error.OutOfMemory;
            out.writer.writeByte('"') catch return error.OutOfMemory;
            writeJsonStringContents(&out.writer, view.columnName(types, column)) catch return error.OutOfMemory;
            out.writer.writeAll("\":") catch return error.OutOfMemory;
            value_format.formatRuntimeTableCellJson(types, &view, column, row, &out.writer) catch return error.OutOfMemory;
        }
        out.writer.writeByte('}') catch return error.OutOfMemory;
    }

    out.writer.writeAll("],\"schema\":{") catch return error.OutOfMemory;
    for (0..view.columnCount()) |column| {
        if (column > 0) out.writer.writeByte(',') catch return error.OutOfMemory;
        out.writer.writeByte('"') catch return error.OutOfMemory;
        writeJsonStringContents(&out.writer, view.columnName(types, column)) catch return error.OutOfMemory;
        out.writer.writeAll("\":\"") catch return error.OutOfMemory;
        var ty_buf: std.Io.Writer.Allocating = .init(allocator);
        defer ty_buf.deinit();
        types.format(view.columnType(column), &ty_buf.writer) catch return error.OutOfMemory;
        const ty_text = ty_buf.written();
        writeJsonStringContents(&out.writer, if (std.mem.startsWith(u8, ty_text, ":")) ty_text[1..] else ty_text) catch return error.OutOfMemory;
        out.writer.writeByte('"') catch return error.OutOfMemory;
    }

    out.writer.writeAll("},\"formats\":{") catch return error.OutOfMemory;
    var first_format = true;
    for (0..view.columnCount()) |column| {
        const spec = view.columnPresentation(column);
        if (spec.format == .canonical) continue;
        if (!first_format) out.writer.writeByte(',') catch return error.OutOfMemory;
        first_format = false;
        out.writer.writeByte('"') catch return error.OutOfMemory;
        writeJsonStringContents(
            &out.writer,
            view.columnName(types, column),
        ) catch return error.OutOfMemory;
        out.writer.writeAll("\":") catch return error.OutOfMemory;
        writeChartValueFormat(
            &out.writer,
            spec,
            view.columnFormatPayload(column),
        ) catch |err| switch (err) {
            error.InvalidPresentation => return fail(vm, "__chart: invalid presentation format", .{}),
            else => return error.OutOfMemory,
        };
    }
    out.writer.writeAll("},\"columns\":[") catch return error.OutOfMemory;
    for (0..view.columnCount()) |column| {
        if (column > 0) out.writer.writeByte(',') catch return error.OutOfMemory;
        out.writer.writeByte('"') catch return error.OutOfMemory;
        writeJsonStringContents(&out.writer, view.columnName(types, column)) catch return error.OutOfMemory;
        out.writer.writeByte('"') catch return error.OutOfMemory;
    }
    out.writer.writeAll("],") catch return error.OutOfMemory;
    const trimmed_spec = std.mem.trim(u8, spec_json, " \t\r\n");
    const inner_spec = if (trimmed_spec.len >= 2 and trimmed_spec[0] == '{' and trimmed_spec[trimmed_spec.len - 1] == '}')
        std.mem.trim(u8, trimmed_spec[1 .. trimmed_spec.len - 1], " \t\r\n")
    else
        "";
    if (inner_spec.len > 0) {
        out.writer.writeAll(inner_spec) catch return error.OutOfMemory;
    } else {
        out.writer.writeAll("\"layers\":[]") catch return error.OutOfMemory;
    }
    out.writer.writeByte('}') catch return error.OutOfMemory;

    return obj.StringObject.init(allocator, out.written());
}

fn writeChartValueFormat(
    writer: *std.Io.Writer,
    spec: presentation_mod.Spec,
    detail: []const u8,
) !void {
    switch (spec.format) {
        .canonical => try writer.writeAll("{\"kind\":\"canonical\"}"),
        .percent => try writer.print(
            "{{\"kind\":\"percent\",\"fractionDigits\":{d}}}",
            .{spec.format_arg},
        ),
        .progress => try writer.writeAll("{\"kind\":\"percent\",\"fractionDigits\":0}"),
        .number => {
            const options = presentation_mod.NumberOptions.fromBits(spec.format_arg);
            try writer.print(
                "{{\"kind\":\"number\",\"minFraction\":{d},\"maxFraction\":{d}," ++
                    "\"grouping\":{},\"compact\":{},\"alwaysSign\":{}}}",
                .{
                    options.min_fraction,
                    options.max_fraction,
                    options.grouping,
                    options.compact,
                    options.always_sign,
                },
            );
        },
        .money => {
            const money = presentation_mod.decodeMoney(detail) orelse
                return error.InvalidPresentation;
            try writer.writeAll("{\"kind\":\"money\",\"currency\":\"");
            try writeJsonStringContents(writer, &money.currency);
            try writer.writeAll("\",\"prefix\":\"");
            var prefix_buf: [16]u8 = undefined;
            var prefix_writer: std.Io.Writer = .fixed(&prefix_buf);
            presentation_mod.writeCurrencyPrefix(money.currency, &prefix_writer) catch return error.InvalidPresentation;
            try writeJsonStringContents(writer, prefix_writer.buffered());
            try writer.print("\",\"fractionDigits\":{d},\"compact\":{}}}", .{ money.fraction_digits, money.compact });
        },
        .date, .time, .timestamp => |format| {
            var tokens = presentation_mod.temporalPatternIterator(detail) catch
                return error.InvalidPresentation;
            while (tokens.next() != null) {}
            if (!tokens.isValid()) return error.InvalidPresentation;
            try writer.print("{{\"kind\":\"{s}\",\"program\":[", .{@tagName(format)});
            for (detail, 0..) |byte, index| {
                if (index > 0) try writer.writeByte(',');
                try writer.print("{d}", .{byte});
            }
            try writer.writeAll("]}");
        },
        .weekday => try writer.print("{{\"kind\":\"weekday\",\"long\":{}}}", .{spec.format_arg != 0}),
        .duration, .check, .size => try writer.writeAll("{\"kind\":\"canonical\"}"),
    }
}

pub fn tableCompactIntrinsic(allocator: std.mem.Allocator, table_bits: u64, mask_bits: u64) !*obj.Table {
    const tbl = obj.ptrFromInt(*obj.Table, table_bits);
    const mask = obj.ptrFromInt(*obj.Column, mask_bits);
    return table_ops.compactTable(allocator, tbl, mask);
}

pub fn tableGatherIntrinsic(allocator: std.mem.Allocator, table_bits: u64, index_bits: u64) !*obj.Table {
    const tbl = obj.ptrFromInt(*obj.Table, table_bits);
    const index = obj.ptrFromInt(*obj.Column, index_bits);
    return table_ops.gatherTable(allocator, tbl, index);
}

pub fn tableDistinctIntrinsic(allocator: std.mem.Allocator, table_bits: u64) !*obj.Table {
    const tbl = obj.ptrFromInt(*obj.Table, table_bits);
    return table_ops.distinctTable(allocator, tbl);
}

pub fn tableRowKeysIntrinsic(table_bits: u64) u64 {
    const tbl = obj.ptrFromInt(*obj.Table, table_bits);
    return if (tbl.row_keys) |rk| @intFromPtr(rk) else 0;
}
