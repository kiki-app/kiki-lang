//! ASCII padded table grid formatting for CLI and text document rendering.

const std = @import("std");
const presentation = @import("kiki_presentation");
const temporal_mod = @import("../runtime/temporal.zig");
const table_view = @import("../runtime/table_view.zig");
const type_table = @import("../runtime/type_table.zig");
const value_format = @import("../runtime/value_format.zig");

const Table = type_table.Table;
const TypeId = type_table.TypeId;
const RuntimeTableView = table_view.RuntimeTableView;

/// Formats a runtime value for document display: scalars use canonical syntax, while tables
/// render as a padded ASCII row grid for CLI and text output readability.
pub fn formatDisplayValue(
    types: *const Table,
    id: TypeId,
    value_bits: u64,
    zone: temporal_mod.Zone,
    writer: *std.Io.Writer,
) !void {
    if (RuntimeTableView.init(types, id, value_bits)) |view| {
        return formatDisplayTable(types, view, zone, writer);
    }
    return value_format.formatValue(types, id, value_bits, zone, writer);
}

pub fn formatDisplayTable(
    types: *const Table,
    view: RuntimeTableView,
    zone: temporal_mod.Zone,
    writer: *std.Io.Writer,
) !void {
    const column_count = view.columnCount();
    if (column_count == 0) return;

    const widths = try types.allocator.alloc(u32, column_count);
    defer types.allocator.free(widths);
    const ends = try types.allocator.alloc(bool, column_count);
    defer types.allocator.free(ends);

    for (0..column_count) |column| {
        widths[column] = presentation.displayWidth(view.columnLabel(types, column));
        ends[column] = view.columnAlignsEnd(types, column);
    }
    for (0..view.rowCount()) |row| {
        for (0..column_count) |column| {
            widths[column] = @max(widths[column], value_format.runtimeTableCellDisplayWidth(types, &view, column, row, zone));
        }
    }

    for (0..column_count) |column| {
        if (column > 0) try writer.writeByte(' ');
        const column_name = view.columnLabel(types, column);
        const pad = widths[column] -| presentation.displayWidth(column_name);
        if (ends[column]) try writeSpaces(writer, pad);
        try writer.writeAll(column_name);
        if (!ends[column] and column + 1 < column_count) try writeSpaces(writer, pad);
    }

    for (0..view.rowCount()) |row| {
        try writer.writeByte('\n');
        for (0..column_count) |column| {
            if (column > 0) try writer.writeByte(' ');
            const pad = widths[column] -| value_format.runtimeTableCellDisplayWidth(types, &view, column, row, zone);
            if (ends[column]) try writeSpaces(writer, pad);
            try value_format.formatRuntimeTableCell(types, &view, column, row, zone, writer);
            if (!ends[column] and column + 1 < column_count) try writeSpaces(writer, pad);
        }
    }
}

fn writeSpaces(writer: *std.Io.Writer, count: u32) std.Io.Writer.Error!void {
    var remaining = count;
    while (remaining > 0) : (remaining -= 1) {
        try writer.writeByte(' ');
    }
}
