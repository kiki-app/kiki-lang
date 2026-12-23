const std = @import("std");
const obj = @import("object.zig");
const csv = @import("../base/csv.zig");
const identifier = @import("../base/identifier.zig");
const decimal = @import("decimal.zig");
const temporal = @import("temporal.zig");

pub const Format = enum(u8) { csv, json, columnar };

pub const Error = error{ CsvError, JsonError, ColumnarError, OutOfMemory };

/// Pluggable binary columnar table decoder (`.kcl`) registered by the embedding host.
pub const ColumnarDecoder = *const fn (
    allocator: std.mem.Allocator,
    hints: *obj.Schema,
    bytes: []const u8,
    dynamic: bool,
) Error!*obj.Table;

const WriteError = std.Io.Writer.Error || error{CsvError};

// Public facade.

/// What a read set aside, or why it failed as a whole. Messages are for the page's reader.
pub const Report = struct {
    allocator: std.mem.Allocator,
    /// Lines left out of the table.
    set_aside: u32 = 0,
    /// The first few of them, described: "line 413: 9 cells where the header has 13".
    examples: std.ArrayList([]u8) = .empty,
    /// Why the read failed, when it did: "the file has no column `Net`". Owned by the report
    /// until a caller takes it.
    failure: []u8 = "",
    /// For a read with no written type, the type its columns would be written as
    /// (`:|Name = string Age = int? Born = date|`): what the page writes before the read to use
    /// a column. Owned by the report until a caller takes it.
    columns: []u8 = "",

    pub const max_examples = 3;

    pub fn deinit(self: *Report) void {
        for (self.examples.items) |text| self.allocator.free(text);
        self.examples.deinit(self.allocator);
        if (self.failure.len != 0) self.allocator.free(self.failure);
        if (self.columns.len != 0) self.allocator.free(self.columns);
    }

    fn setAside(self: *Report, comptime fmt: []const u8, args: anytype) Error!void {
        self.set_aside += 1;
        if (self.examples.items.len == max_examples) return;
        const text = try std.fmt.allocPrint(self.allocator, fmt, args);
        errdefer self.allocator.free(text);
        try self.examples.append(self.allocator, text);
    }

    fn fail(self: *Report, comptime fmt: []const u8, args: anytype) Error {
        if (self.failure.len == 0) self.failure = try std.fmt.allocPrint(self.allocator, fmt, args);
        return error.CsvError;
    }

    /// "2 lines set aside: line 413: 9 cells where the header has 13; line 2201: Qty is empty".
    pub fn summary(self: *const Report, allocator: std.mem.Allocator) Error![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const w = &out.writer;
        w.print("{d} line{s} set aside: ", .{ self.set_aside, if (self.set_aside == 1) "" else "s" }) catch return error.OutOfMemory;
        for (self.examples.items, 0..) |text, index| {
            if (index > 0) w.writeAll("; ") catch return error.OutOfMemory;
            w.writeAll(text) catch return error.OutOfMemory;
        }
        if (self.set_aside > self.examples.items.len) w.writeAll("; ...") catch return error.OutOfMemory;
        return out.toOwnedSlice() catch error.OutOfMemory;
    }
};

/// Parses bytes into a table of `schema` (the leading columns, for a dynamic read). A CSV line
/// that does not fit is set aside in `report`; JSON and columnar reads fail as a whole.
pub fn parseTable(allocator: std.mem.Allocator, format: Format, schema: *obj.Schema, bytes: []const u8, dynamic: bool, report: *Report) Error!*obj.Table {
    return parseTableWithDecoder(allocator, format, schema, bytes, dynamic, report, null);
}

/// Like `parseTable`, using `columnar_decoder` when `format == .columnar`.
pub fn parseTableWithDecoder(
    allocator: std.mem.Allocator,
    format: Format,
    schema: *obj.Schema,
    bytes: []const u8,
    dynamic: bool,
    report: *Report,
    columnar_decoder: ?ColumnarDecoder,
) Error!*obj.Table {
    return switch (format) {
        .csv => if (dynamic)
            csvToTableDynamic(allocator, schema, bytes, report)
        else
            csvToTable(allocator, schema, bytes, report),
        .json => {
            const table = try jsonToTable(allocator, report.allocator, schema, bytes, dynamic);
            errdefer obj.release(table, allocator);
            if (dynamic) try suggestSchemaColumns(report, table.schema);
            return table;
        },
        .columnar => {
            const decode = columnar_decoder orelse return error.ColumnarError;
            const table = try decode(allocator, schema, bytes, dynamic);
            errdefer obj.release(table, allocator);
            if (dynamic) try suggestSchemaColumns(report, table.schema);
            return table;
        },
    };
}

/// Coerces canonical cell strings into a typed vector, using the same rules as CSV columns.
pub fn buildColumnFromStrings(
    allocator: std.mem.Allocator,
    data_type: obj.DataType,
    nullable: bool,
    cells: []const []const u8,
) Error!*obj.Vector {
    return buildVector(allocator, .{ .name = "", .data_type = data_type, .nullable = nullable, .source_col = 0 }, cells, 1);
}

/// The written type of a typed format's columns, in display order, from the table it built.
/// A column of nested values has a type the table cannot spell back (its inner columns), so a
/// read with one suggests nothing rather than something wrong.
fn suggestSchemaColumns(report: *Report, schema: *obj.Schema) Error!void {
    for (0..schema.fields_len) |slot| switch (schema.fieldType(slot)) {
        .record, .variant => return,
        else => {},
    };
    var out: std.Io.Writer.Allocating = .init(report.allocator);
    errdefer out.deinit();
    const w = &out.writer;
    w.writeAll(":|") catch return error.OutOfMemory;
    for (0..schema.fields_len) |index| {
        const slot = schema.displaySlot(index);
        if (index > 0) w.writeByte(' ') catch return error.OutOfMemory;
        writeColumnName(w, schema.fieldName(slot)) catch return error.OutOfMemory;
        const name = switch (schema.fieldType(slot)) {
            .int64 => "int",
            .float64 => "float",
            .decimal => "decimal",
            .boolean => "bool",
            .string => "string",
            .record, .variant => unreachable,
        };
        w.print(" = {s}{s}", .{ name, if (schema.fieldNullable(slot)) "?" else "" }) catch return error.OutOfMemory;
    }
    w.writeByte('|') catch return error.OutOfMemory;
    report.columns = out.toOwnedSlice() catch return error.OutOfMemory;
}

/// Serializes a table to RFC-4180 CSV: a header row of field names in schema order, then one row
/// per record with each cell rendered by its column DataType. Fields containing a comma, quote,
/// or newline are double-quoted with embedded quotes doubled. The inverse of csvToTable.
pub fn tableToCsv(allocator: std.mem.Allocator, table: *obj.Table) Error!*obj.StringObject {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    writeTable(&out.writer, table) catch |err| switch (err) {
        error.CsvError => return error.CsvError,
        else => return error.OutOfMemory,
    };
    return obj.StringObject.init(allocator, out.written());
}

// CSV serialization.

fn writeTable(writer: *std.Io.Writer, table: *obj.Table) WriteError!void {
    const ncols: usize = table.schema.fields_len;
    const columns = table.cols();

    for (0..ncols) |display| {
        const slot = table.schema.displaySlot(display);
        if (display != 0) try writer.writeByte(',');
        try writeField(writer, table.schema.fieldName(slot));
    }
    try writer.writeByte('\n');

    for (0..table.row_count) |row| {
        for (0..ncols) |display| {
            const slot = table.schema.displaySlot(display);
            if (display != 0) try writer.writeByte(',');
            try writeCell(writer, columns[slot].data, table.schema.fieldType(slot), row);
        }
        try writer.writeByte('\n');
    }
}

fn writeCell(writer: *std.Io.Writer, column: *obj.Column, dt: obj.DataType, row: usize) WriteError!void {
    const ref = obj.seqResolve(column, row);
    if (ref.vec.nullable != 0 and ref.vec.isNull(ref.idx)) return;
    switch (dt) {
        .string => try writeField(writer, obj.seqString(ref)),
        .int64 => try writer.print("{d}", .{obj.seqElement(i64, ref)}),
        .float64 => try writer.print("{d}", .{obj.seqElement(f64, ref)}),
        .decimal => try decimal.format(@bitCast(obj.seqElement(i64, ref)), writer),
        .boolean => try writer.writeAll(if (obj.seqElement(bool, ref)) "true" else "false"),
        .record, .variant => return error.CsvError,
    }
}

pub fn writeField(writer: *std.Io.Writer, field: []const u8) std.Io.Writer.Error!void {
    const needs_quote = std.mem.findAny(u8, field, ",\"\n\r") != null;
    if (!needs_quote) return writer.writeAll(field);
    try writer.writeByte('"');
    for (field) |c| {
        if (c == '"') try writer.writeByte('"');
        try writer.writeByte(c);
    }
    try writer.writeByte('"');
}

fn appendDup(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8), bytes: []const u8) !void {
    const copy = try allocator.dupe(u8, bytes);
    errdefer allocator.free(copy);
    try list.append(allocator, copy);
}

// CSV parsing.
//
// A file's lines are data someone else wrote, so one bad line does not fail the read: a line
// with the wrong number of cells, or a cell that does not read as its column's type, is set
// aside in the Report and the rest of the file still reads, the way a literal table sets a bad
// row aside. Only a file with no usable header, a header without a column the type names, or
// an unclosed quote fails as a whole.

/// One CSV data line per row, each with one cell per header column, row-major.
const CsvRows = struct {
    header: std.ArrayList([]const u8) = .empty,
    cells: std.ArrayList([]const u8) = .empty,
    /// The line each kept row starts on, for messages about its cells.
    lines: std.ArrayList(u32) = .empty,

    fn deinit(self: *CsvRows, allocator: std.mem.Allocator) void {
        for (self.header.items) |name| allocator.free(name);
        self.header.deinit(allocator);
        for (self.cells.items) |cell| allocator.free(cell);
        self.cells.deinit(allocator);
        self.lines.deinit(allocator);
    }

    fn width(self: *const CsvRows) usize {
        return self.header.items.len;
    }

    fn count(self: *const CsvRows) usize {
        return self.lines.items.len;
    }

    /// Keeps the rows `keep` marks, in order.
    fn retain(self: *CsvRows, allocator: std.mem.Allocator, keep: []const bool) void {
        const w = self.width();
        var out: usize = 0;
        for (keep, 0..) |kept, row| {
            const cells = self.cells.items[row * w ..][0..w];
            if (!kept) {
                for (cells) |cell| allocator.free(cell);
                continue;
            }
            if (out != row) {
                @memcpy(self.cells.items[out * w ..][0..w], cells);
                self.lines.items[out] = self.lines.items[row];
            }
            out += 1;
        }
        self.cells.shrinkRetainingCapacity(out * w);
        self.lines.shrinkRetainingCapacity(out);
    }
};

/// Reads the header and every data line, setting aside a line whose cell count differs from
/// the header's. A blank line is skipped without a note.
fn readCsvRows(allocator: std.mem.Allocator, bytes: []const u8, report: *Report) Error!CsvRows {
    var rows: CsvRows = .{};
    errdefer rows.deinit(allocator);

    var parser = csv.Parser.init(bytes);
    defer parser.deinit(allocator);
    var fields: std.ArrayList([]const u8) = .empty;
    defer {
        for (fields.items) |field| allocator.free(field);
        fields.deinit(allocator);
    }

    var line: u32 = 1;
    var row_line: u32 = 1;
    var in_header = true;
    while (true) {
        if (fields.items.len == 0) row_line = line;
        const before = parser.pos;
        var row_end = false;
        const field = parser.nextField(allocator, &row_end) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnterminatedQuote => return report.fail("line {d} opens a quote it never closes", .{row_line}),
            error.InvalidQuote => return report.fail("line {d} has unexpected text after a closing quote", .{row_line}),
        } orelse break;
        line += @intCast(std.mem.count(u8, bytes[before..parser.pos], "\n"));
        try appendDup(allocator, &fields, field);
        if (!row_end) continue;

        if (fields.items.len == 1 and fields.items[0].len == 0) {
            // A blank line.
        } else if (in_header) {
            try rows.header.appendSlice(allocator, fields.items);
            fields.clearRetainingCapacity();
            in_header = false;
            continue;
        } else if (fields.items.len != rows.width()) {
            const n = fields.items.len;
            try report.setAside("line {d}: {d} cell{s} where the header has {d}", .{ row_line, n, if (n == 1) "" else "s", rows.width() });
        } else {
            try rows.cells.ensureUnusedCapacity(allocator, fields.items.len);
            try rows.lines.ensureUnusedCapacity(allocator, 1);
            rows.cells.appendSliceAssumeCapacity(fields.items);
            rows.lines.appendAssumeCapacity(row_line);
            fields.clearRetainingCapacity();
            continue;
        }
        for (fields.items) |f| allocator.free(f);
        fields.clearRetainingCapacity();
    }
    if (rows.width() == 0) return report.fail("the file has no header line", .{});
    return rows;
}

/// A typed column of the result and the header column it reads.
const CsvField = struct {
    name: []const u8,
    data_type: obj.DataType,
    nullable: bool,
    source_col: usize,
};

/// The source column of each field the type names; a header without one fails the read.
fn sourceColumns(allocator: std.mem.Allocator, schema: *obj.Schema, header: []const []const u8, report: *Report) Error![]CsvField {
    const fields = try allocator.alloc(CsvField, schema.fields_len);
    errdefer allocator.free(fields);
    for (fields, 0..) |*field, slot| {
        const name = schema.fieldName(slot);
        field.* = .{
            .name = name,
            .data_type = schema.fieldType(slot),
            .nullable = schema.fieldNullable(slot),
            .source_col = indexOfName(header, name) orelse return report.fail("the file has no column `{s}`", .{name}),
        };
    }
    return fields;
}

/// Sets aside every row with a cell that does not read as its field's type.
fn setAsideMisfits(allocator: std.mem.Allocator, rows: *CsvRows, fields: []const CsvField, report: *Report) Error!void {
    const keep = try allocator.alloc(bool, rows.count());
    defer allocator.free(keep);
    var dropped = false;
    for (keep, 0..) |*kept, row| {
        kept.* = true;
        for (fields) |field| {
            const cell = rows.cells.items[row * rows.width() + field.source_col];
            if (cellFits(field, cell)) continue;
            if (cell.len == 0) {
                try report.setAside("line {d}: {s} is empty", .{ rows.lines.items[row], field.name });
            } else {
                try report.setAside("line {d}: {s} cannot be \"{s}\"", .{ rows.lines.items[row], field.name, cell });
            }
            kept.* = false;
            dropped = true;
            break;
        }
    }
    if (dropped) rows.retain(allocator, keep);
}

fn cellFits(field: CsvField, cell: []const u8) bool {
    if (field.data_type == .string) return true;
    if (cell.len == 0) return field.nullable;
    return parseCell(field.data_type, cell) != null;
}

/// The storage bits of one non-empty cell of a scalar column, or null when its text does not
/// read as the type. Temporal columns share int64 storage, so canonical temporal text lands in
/// the int lane: 2026-08-02T14:03:00 (timestamp, UTC us), 2026-08-02 (date, days), 14:03:00
/// (time, us), 3h30m (duration, us).
fn parseCell(data_type: obj.DataType, cell: []const u8) ?u64 {
    return switch (data_type) {
        .int64 => @bitCast(std.fmt.parseInt(i64, cell, 10) catch blk: {
            const kind = temporal.classify(cell) orelse return null;
            break :blk switch (kind) {
                .date => temporal.parseDate(cell),
                .time => temporal.parseTime(cell),
                .timestamp => temporal.parseTimestamp(cell),
                .duration => temporal.parseDuration(cell),
            } catch return null;
        }),
        .float64 => @bitCast(std.fmt.parseFloat(f64, cell) catch return null),
        .decimal => @bitCast(decimal.parse(cell) catch return null),
        .boolean => if (std.mem.eql(u8, cell, "true")) 1 else if (std.mem.eql(u8, cell, "false")) 0 else null,
        .string, .record, .variant => null,
    };
}

fn csvToTable(allocator: std.mem.Allocator, schema: *obj.Schema, bytes: []const u8, report: *Report) Error!*obj.Table {
    const scratch = report.allocator;
    var rows = try readCsvRows(scratch, bytes, report);
    defer rows.deinit(scratch);
    const fields = try sourceColumns(scratch, schema, rows.header.items, report);
    defer scratch.free(fields);
    try setAsideMisfits(scratch, &rows, fields, report);
    return buildTable(allocator, scratch, schema, fields, &rows);
}

fn buildTable(allocator: std.mem.Allocator, scratch: std.mem.Allocator, schema: *obj.Schema, fields: []const CsvField, rows: *const CsvRows) Error!*obj.Table {
    const columns = try scratch.alloc(*obj.Column, fields.len);
    defer scratch.free(columns);
    var built: usize = 0;
    errdefer for (columns[0..built]) |column| obj.release(column, allocator);
    for (fields, 0..) |field, slot| {
        columns[slot] = try obj.Column.fromVector(allocator, try buildVector(allocator, field, rows.cells.items, rows.width()));
        built += 1;
    }
    const table = try obj.Table.init(allocator, schema, rows.count(), columns);
    for (columns) |column| obj.release(column, allocator);
    return table;
}

fn csvToTableDynamic(allocator: std.mem.Allocator, hints: *obj.Schema, bytes: []const u8, report: *Report) Error!*obj.Table {
    const scratch = report.allocator;
    var rows = try readCsvRows(scratch, bytes, report);
    defer rows.deinit(scratch);
    for (rows.header.items, 0..) |name, i| {
        if (indexOfName(rows.header.items[0..i], name) != null) {
            return report.fail("duplicate column `{s}` in header", .{name});
        }
    }
    const hinted = try sourceColumns(scratch, hints, rows.header.items, report);
    defer scratch.free(hinted);
    try setAsideMisfits(scratch, &rows, hinted, report);

    // The header's other columns follow the hinted ones, each typed from its cells.
    var fields: std.ArrayList(CsvField) = .empty;
    defer fields.deinit(scratch);
    try fields.appendSlice(scratch, hinted);
    for (rows.header.items, 0..) |name, source_col| {
        if (indexOfSchemaName(hints, name) != null) continue;
        const inferred = inferColumn(&rows, source_col);
        try fields.append(scratch, .{ .name = name, .data_type = inferred.dt, .nullable = inferred.nullable, .source_col = source_col });
    }
    if (fields.items.len > obj.max_table_columns) return report.fail("the file has more than {d} columns", .{obj.max_table_columns});
    try suggestCsvColumns(&rows, report);

    const n = fields.items.len;
    var specs: [obj.max_table_columns]obj.Schema.FieldSpec = undefined;
    var display: [obj.max_table_columns]u16 = undefined;
    for (fields.items, 0..) |field, slot| {
        specs[slot] = .{ .name = field.name, .data_type = field.data_type, .nullable = field.nullable };
        // Columns display in the file's order.
        std.debug.assert(field.source_col < n);
        display[field.source_col] = @intCast(slot);
    }

    const result_schema = try obj.Schema.initFromFields(allocator, specs[0..n], display[0..n]);
    defer obj.release(result_schema, allocator);
    return buildTable(allocator, scratch, result_schema, fields.items, &rows);
}

fn indexOfName(header: []const []const u8, name: []const u8) ?usize {
    for (header, 0..) |candidate, index| {
        if (std.mem.eql(u8, candidate, name)) return index;
    }
    return null;
}

fn indexOfSchemaName(schema: *obj.Schema, name: []const u8) ?usize {
    for (0..schema.fields_len) |index| {
        if (std.mem.eql(u8, schema.fieldName(index), name)) return index;
    }
    return null;
}

const CsvColumn = struct {
    dt: obj.DataType,
    nullable: bool = false,
};

/// The written type of a CSV file's columns, in the file's order, for the page to put before
/// its read. Unlike the storage a dynamic read picks (`inferColumn`, which keeps dates as text
/// because an untyped table shows its cells as stored), this names what each column holds:
/// a column whose every cell is a date is a `date`.
fn suggestCsvColumns(rows: *const CsvRows, report: *Report) Error!void {
    var out: std.Io.Writer.Allocating = .init(report.allocator);
    errdefer out.deinit();
    const w = &out.writer;
    w.writeAll(":|") catch return error.OutOfMemory;
    for (rows.header.items, 0..) |name, source_col| {
        if (source_col > 0) w.writeByte(' ') catch return error.OutOfMemory;
        writeColumnName(w, name) catch return error.OutOfMemory;
        const suggested = suggestColumn(rows, source_col);
        w.print(" = {s}{s}", .{ suggested.name, if (suggested.nullable) "?" else "" }) catch return error.OutOfMemory;
    }
    w.writeByte('|') catch return error.OutOfMemory;
    report.columns = out.toOwnedSlice() catch return error.OutOfMemory;
}

const SuggestedColumn = struct { name: []const u8, nullable: bool };

fn suggestColumn(rows: *const CsvRows, source_col: usize) SuggestedColumn {
    const Candidate = enum { boolean, int, decimal, date, time, timestamp, duration, string };
    var candidate: ?Candidate = null;
    var nullable = false;
    var ints_fit_decimal = true;
    for (0..rows.count()) |row| {
        const cell = rows.cells.items[row * rows.width() + source_col];
        if (cell.len == 0) {
            nullable = true;
            continue;
        }
        var cell_fits_decimal = false;
        const kind: Candidate = if (std.mem.eql(u8, cell, "true") or std.mem.eql(u8, cell, "false"))
            .boolean
        else if (std.fmt.parseInt(i64, cell, 10)) |v| blk: {
            cell_fits_decimal = decimal.fromInt(v) != null;
            break :blk .int;
        } else |_| if (decimal.parse(cell)) |_|
            .decimal
        else |_| if (temporal.classify(cell)) |temporal_kind| switch (temporal_kind) {
            .date => if (temporal.parseDate(cell)) |_| .date else |_| .string,
            .time => if (temporal.parseTime(cell)) |_| .time else |_| .string,
            .timestamp => if (temporal.parseTimestamp(cell)) |_| .timestamp else |_| .string,
            .duration => if (temporal.parseDuration(cell)) |_| .duration else |_| .string,
        } else .string;
        if (kind == .int and !cell_fits_decimal) ints_fit_decimal = false;
        candidate = if (candidate) |seen| switch (seen) {
            // An int column with one fractional cell is a decimal column if all ints fit decimal;
            // any other mix is text.
            .int => if (kind == .int) .int else if (kind == .decimal and ints_fit_decimal) .decimal else .string,
            .decimal => if (kind == .decimal or (kind == .int and cell_fits_decimal)) .decimal else .string,
            else => if (kind == seen) seen else .string,
        } else kind;
    }
    const name = if (candidate) |seen| switch (seen) {
        .boolean => "bool",
        .int => "int",
        .decimal => "decimal",
        .date => "date",
        .time => "time",
        .timestamp => "timestamp",
        .duration => "duration",
        .string => "string",
    } else "string";
    return .{ .name = name, .nullable = nullable or candidate == null };
}

/// A column name as a type writes it: bare when it is a plain name, in backticks otherwise.
fn writeColumnName(w: *std.Io.Writer, name: []const u8) std.Io.Writer.Error!void {
    if (identifier.isPlain(name)) return w.writeAll(name);
    try w.writeByte('`');
    try w.writeAll(name);
    try w.writeByte('`');
}

fn inferColumn(rows: *const CsvRows, source_col: usize) CsvColumn {
    var candidate: enum { boolean, int64, decimal, string } = .boolean;
    var nullable = false;
    var saw_value = false;
    var ints_fit_decimal = true;
    for (0..rows.count()) |row| {
        const cell = rows.cells.items[row * rows.width() + source_col];
        if (cell.len == 0) {
            nullable = true;
            continue;
        }
        saw_value = true;
        if (candidate == .string) continue;
        if (candidate == .boolean) {
            if (std.mem.eql(u8, cell, "true") or std.mem.eql(u8, cell, "false")) continue;
            candidate = .int64;
        }
        switch (candidate) {
            .int64 => {
                if (std.fmt.parseInt(i64, cell, 10)) |v| {
                    if (decimal.fromInt(v) == null) ints_fit_decimal = false;
                } else |_| {
                    if (ints_fit_decimal) {
                        if (decimal.parse(cell)) |_| {
                            candidate = .decimal;
                        } else |_| {
                            candidate = .string;
                        }
                    } else {
                        candidate = .string;
                    }
                }
            },
            .decimal => {
                _ = decimal.parse(cell) catch {
                    candidate = .string;
                };
            },
            .boolean, .string => unreachable,
        }
    }
    if (!saw_value) return .{ .dt = .string, .nullable = true };
    return .{ .dt = switch (candidate) {
        .boolean => .boolean,
        .int64 => .int64,
        .decimal => .decimal,
        .string => .string,
    }, .nullable = nullable };
}

/// One field's vector over row-major `cells`, `width` cells a row. A cell that does not read as
/// the field's type fails; CSV reads set those rows aside first (setAsideMisfits).
fn buildVector(allocator: std.mem.Allocator, field: CsvField, cells: []const []const u8, width: usize) Error!*obj.Vector {
    const nrows = cells.len / width;
    switch (field.data_type) {
        .string => {
            if (field.nullable) {
                const slices = try allocator.alloc(?[]const u8, nrows);
                defer allocator.free(slices);
                for (slices, 0..) |*slice, row| {
                    const cell = cells[row * width + field.source_col];
                    slice.* = if (cell.len == 0) null else cell;
                }
                return obj.Vector.initFlatStringNullable(allocator, slices);
            }
            const slices = try allocator.alloc([]const u8, nrows);
            defer allocator.free(slices);
            for (slices, 0..) |*slice, row| slice.* = cells[row * width + field.source_col];
            return obj.Vector.initFlatString(allocator, slices);
        },
        .int64, .float64, .decimal, .boolean => {
            const n: u32 = @intCast(nrows);
            const vec = if (field.nullable) try obj.Vector.initFlatNullable(allocator, field.data_type, n) else try obj.Vector.initFlat(allocator, field.data_type, n);
            errdefer obj.release(vec, allocator);
            for (0..nrows) |row| {
                const cell = cells[row * width + field.source_col];
                if (cell.len == 0) {
                    if (!field.nullable) return error.CsvError;
                    vec.setNull(row);
                    continue;
                }
                const bits = parseCell(field.data_type, cell) orelse return error.CsvError;
                if (field.data_type == .boolean) {
                    if (bits != 0) vec.dataPtr(u64)[row / 64] |= @as(u64, 1) << @intCast(row % 64);
                } else {
                    vec.dataPtr(u64)[row] = bits;
                }
            }
            return vec;
        },
        .record, .variant => return error.CsvError,
    }
}

// JSON parsing.

const JsonValue = std.json.Value;

const JsonColumn = struct {
    name: []const u8,
    dt: obj.DataType,
    nullable: bool = false,
};

fn jsonToTable(allocator: std.mem.Allocator, scratch: std.mem.Allocator, hints: *obj.Schema, bytes: []const u8, dynamic: bool) Error!*obj.Table {
    var parsed = std.json.parseFromSlice(JsonValue, scratch, bytes, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.JsonError,
    };
    defer parsed.deinit();
    if (parsed.value != .array) return error.JsonError;
    return jsonArrayToTable(allocator, scratch, hints, parsed.value.array.items, dynamic);
}

fn jsonArrayToTable(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    hints: *obj.Schema,
    rows: []const JsonValue,
    dynamic: bool,
) Error!*obj.Table {
    var inferred: std.ArrayList(JsonColumn) = .empty;
    defer inferred.deinit(scratch);

    const hinted_ncols: usize = hints.fields_len;
    for (0..hinted_ncols) |slot| {
        try inferred.append(scratch, .{ .name = hints.fieldName(slot), .dt = hints.fieldType(slot), .nullable = hints.fieldNullable(slot) });
    }
    if (dynamic) {
        for (rows) |row| {
            if (row != .object) return error.JsonError;
            var it = row.object.iterator();
            while (it.next()) |entry| {
                if (indexOfJsonColumn(inferred.items, entry.key_ptr.*) == null) {
                    try inferred.append(scratch, try inferJsonColumn(rows, entry.key_ptr.*));
                }
            }
        }
    }

    const ncols = inferred.items.len;
    if (ncols > obj.max_table_columns) return error.JsonError;
    var specs: [obj.max_table_columns]obj.Schema.FieldSpec = undefined;
    var display: [obj.max_table_columns]u16 = undefined;
    for (inferred.items, 0..) |col, slot| {
        specs[slot] = .{ .name = col.name, .data_type = col.dt, .nullable = col.nullable };
    }
    buildJsonDisplay(rows, inferred.items, display[0..ncols]) catch return error.JsonError;

    const schema = try obj.Schema.initFromFields(allocator, specs[0..ncols], display[0..ncols]);
    errdefer obj.release(schema, allocator);

    const columns = try scratch.alloc(*obj.Column, ncols);
    defer scratch.free(columns);
    var built: usize = 0;
    errdefer for (columns[0..built]) |column| obj.release(column, allocator);
    for (inferred.items, 0..) |col, slot| {
        columns[slot] = try buildJsonColumn(allocator, scratch, rows, col.name, col.dt, col.nullable);
        built += 1;
    }

    const table = try obj.Table.init(allocator, schema, rows.len, columns);
    obj.release(schema, allocator);
    for (columns) |column| obj.release(column, allocator);
    return table;
}

fn buildJsonDisplay(rows: []const JsonValue, cols: []const JsonColumn, display: []u16) Error!void {
    if (rows.len == 0) {
        for (display, 0..) |*slot, index| slot.* = @intCast(index);
        return;
    }
    if (rows[0] != .object) return error.JsonError;
    var written: usize = 0;
    var it = rows[0].object.iterator();
    while (it.next()) |entry| {
        if (indexOfJsonColumn(cols, entry.key_ptr.*)) |slot| {
            display[written] = @intCast(slot);
            written += 1;
        }
    }
    for (cols, 0..) |_, slot| {
        var seen = false;
        for (display[0..written]) |existing| {
            if (existing == slot) {
                seen = true;
                break;
            }
        }
        if (!seen) {
            display[written] = @intCast(slot);
            written += 1;
        }
    }
}

fn indexOfJsonColumn(cols: []const JsonColumn, name: []const u8) ?usize {
    for (cols, 0..) |col, index| {
        if (std.mem.eql(u8, col.name, name)) return index;
    }
    return null;
}

fn jsonObjectField(row: JsonValue, name: []const u8) ?JsonValue {
    if (row != .object) return null;
    return row.object.get(name);
}

fn inferJsonColumn(rows: []const JsonValue, name: []const u8) Error!JsonColumn {
    var dt: ?obj.DataType = null;
    var nullable = false;
    for (rows) |row| {
        const value = jsonObjectField(row, name) orelse {
            nullable = true;
            continue;
        };
        if (value == .null) {
            nullable = true;
            continue;
        }
        const value_dt = try jsonValueDataType(value);
        if (dt) |existing| {
            dt = try mergeJsonDataType(existing, value_dt);
        } else {
            dt = value_dt;
        }
    }
    return .{ .name = name, .dt = dt orelse .string, .nullable = nullable };
}

fn jsonValueDataType(value: JsonValue) Error!obj.DataType {
    return switch (value) {
        .string => .string,
        .bool => .boolean,
        .number_string => |num| jsonNumberDataType(num),
        .array => |array| blk: {
            for (array.items) |item| {
                if (item != .object) return error.JsonError;
            }
            break :blk .record;
        },
        else => error.JsonError,
    };
}

fn jsonNumberDataType(num: []const u8) obj.DataType {
    _ = std.fmt.parseInt(i64, num, 10) catch {
        _ = decimal.parse(num) catch return .float64;
        return .decimal;
    };
    return .int64;
}

fn mergeJsonDataType(a: obj.DataType, b: obj.DataType) Error!obj.DataType {
    if (a == b) return a;
    if ((a == .int64 and b == .decimal) or (a == .decimal and b == .int64)) return .decimal;
    if ((a == .int64 or a == .decimal or a == .float64) and
        (b == .int64 or b == .decimal or b == .float64))
    {
        return .float64;
    }
    return error.JsonError;
}

fn buildJsonColumn(allocator: std.mem.Allocator, scratch: std.mem.Allocator, rows: []const JsonValue, name: []const u8, dt: obj.DataType, nullable: bool) Error!*obj.Column {
    const vec = try buildJsonVector(allocator, scratch, rows, name, dt, nullable);
    return obj.Column.fromVector(allocator, vec);
}

fn jsonNullOrMissing(row: JsonValue, name: []const u8) bool {
    const value = jsonObjectField(row, name) orelse return true;
    return value == .null;
}

fn buildJsonVector(allocator: std.mem.Allocator, scratch: std.mem.Allocator, rows: []const JsonValue, name: []const u8, dt: obj.DataType, nullable: bool) Error!*obj.Vector {
    switch (dt) {
        .string => {
            if (nullable) {
                const strings = try scratch.alloc(?[]const u8, rows.len);
                defer scratch.free(strings);
                for (rows, 0..) |row, index| {
                    const value = jsonObjectField(row, name) orelse {
                        strings[index] = null;
                        continue;
                    };
                    if (value == .null) {
                        strings[index] = null;
                        continue;
                    }
                    if (value != .string) return error.JsonError;
                    strings[index] = value.string;
                }
                return obj.Vector.initFlatStringNullable(allocator, strings);
            }
            const strings = try scratch.alloc([]const u8, rows.len);
            defer scratch.free(strings);
            for (rows, 0..) |row, index| {
                const value = jsonObjectField(row, name) orelse return error.JsonError;
                if (value != .string) return error.JsonError;
                strings[index] = value.string;
            }
            return obj.Vector.initFlatString(allocator, strings);
        },
        .int64 => {
            const vec = if (nullable) try obj.Vector.initFlatNullable(allocator, .int64, @intCast(rows.len)) else try obj.Vector.initFlat(allocator, .int64, @intCast(rows.len));
            errdefer obj.release(vec, allocator);
            const data = vec.dataPtr(i64);
            for (rows, 0..) |row, index| {
                if (nullable and jsonNullOrMissing(row, name)) {
                    vec.setNull(index);
                    continue;
                }
                const value = jsonObjectField(row, name) orelse return error.JsonError;
                data[index] = switch (value) {
                    .number_string => |num| std.fmt.parseInt(i64, num, 10) catch return error.JsonError,
                    .string => |str| @bitCast(parseCell(.int64, str) orelse return error.JsonError),
                    else => return error.JsonError,
                };
            }
            return vec;
        },
        .float64 => {
            const vec = if (nullable) try obj.Vector.initFlatNullable(allocator, .float64, @intCast(rows.len)) else try obj.Vector.initFlat(allocator, .float64, @intCast(rows.len));
            errdefer obj.release(vec, allocator);
            const data = vec.dataPtr(f64);
            for (rows, 0..) |row, index| {
                if (nullable and jsonNullOrMissing(row, name)) {
                    vec.setNull(index);
                    continue;
                }
                const value = jsonObjectField(row, name) orelse return error.JsonError;
                if (value != .number_string) return error.JsonError;
                data[index] = std.fmt.parseFloat(f64, value.number_string) catch return error.JsonError;
            }
            return vec;
        },
        .decimal => {
            const vec = if (nullable) try obj.Vector.initFlatNullable(allocator, .decimal, @intCast(rows.len)) else try obj.Vector.initFlat(allocator, .decimal, @intCast(rows.len));
            errdefer obj.release(vec, allocator);
            const data = vec.dataPtr(i64);
            for (rows, 0..) |row, index| {
                if (nullable and jsonNullOrMissing(row, name)) {
                    vec.setNull(index);
                    continue;
                }
                const value = jsonObjectField(row, name) orelse return error.JsonError;
                if (value != .number_string) return error.JsonError;
                data[index] = @bitCast(decimal.parse(value.number_string) catch return error.JsonError);
            }
            return vec;
        },
        .boolean => {
            const vec = if (nullable) try obj.Vector.initFlatNullable(allocator, .boolean, @intCast(rows.len)) else try obj.Vector.initFlat(allocator, .boolean, @intCast(rows.len));
            errdefer obj.release(vec, allocator);
            const words = vec.dataPtr(u64);
            for (rows, 0..) |row, index| {
                if (nullable and jsonNullOrMissing(row, name)) {
                    vec.setNull(index);
                    continue;
                }
                const value = jsonObjectField(row, name) orelse return error.JsonError;
                if (value != .bool) return error.JsonError;
                if (value.bool) words[index / 64] |= @as(u64, 1) << @intCast(index % 64);
            }
            return vec;
        },
        .record => {
            const vec = if (nullable) try obj.Vector.initFlatNullable(allocator, .record, @intCast(rows.len)) else try obj.Vector.initFlat(allocator, .record, @intCast(rows.len));
            errdefer obj.release(vec, allocator);
            const data = vec.dataPtr(*obj.Table);
            for (rows, 0..) |row, index| {
                if (nullable and jsonNullOrMissing(row, name)) {
                    vec.setNull(index);
                    continue;
                }
                const value = jsonObjectField(row, name) orelse return error.JsonError;
                if (value != .array) return error.JsonError;
                data[index] = try jsonArrayToTable(
                    allocator,
                    scratch,
                    emptySchema(),
                    value.array.items,
                    true,
                );
            }
            return vec;
        },
        .variant => return error.JsonError,
    }
}

fn emptySchema() *obj.Schema {
    return @constCast(&empty_schema);
}

const empty_schema = obj.Schema{
    .header = .{ .refcount = obj.immortal_refcount, .type_tag = .schema, .owner = .durable },
    .fields_len = 0,
    .name_buffer_len = 0,
};

/// A test read that sets nothing aside.
fn parseWhole(allocator: std.mem.Allocator, format: Format, schema: *obj.Schema, bytes: []const u8, dynamic: bool) Error!*obj.Table {
    var report: Report = .{ .allocator = allocator };
    defer report.deinit();
    const table = try parseTable(allocator, format, schema, bytes, dynamic, &report);
    std.debug.assert(report.set_aside == 0);
    return table;
}

test "columnar read without a registered decoder returns ColumnarError" {
    try std.testing.expectError(
        error.ColumnarError,
        parseWhole(std.testing.allocator, .columnar, emptySchema(), "not a columnar file at all", true),
    );
}

test "a csv line with the wrong number of cells is set aside and the rest reads" {
    const allocator = std.testing.allocator;
    var report: Report = .{ .allocator = allocator };
    defer report.deinit();
    const table = try parseTable(allocator, .csv, emptySchema(), "a,b\n1,2\n3\n\n4,5,6\n7,8\n", true, &report);
    defer obj.release(table, allocator);

    try std.testing.expectEqual(@as(usize, 2), table.row_count);
    const summary = try report.summary(allocator);
    defer allocator.free(summary);
    try std.testing.expectEqualStrings("2 lines set aside: line 3: 1 cell where the header has 2; line 5: 3 cells where the header has 2", summary);
}

test "a csv read fails as a whole only for its header or an unclosed quote" {
    const allocator = std.testing.allocator;
    {
        var report: Report = .{ .allocator = allocator };
        defer report.deinit();
        try std.testing.expectError(error.CsvError, parseTable(allocator, .csv, emptySchema(), "", true, &report));
        try std.testing.expectEqualStrings("the file has no header line", report.failure);
    }
    {
        var report: Report = .{ .allocator = allocator };
        defer report.deinit();
        try std.testing.expectError(error.CsvError, parseTable(allocator, .csv, emptySchema(), "a,b\n1,\"2\n3,4\n", true, &report));
        try std.testing.expectEqualStrings("line 2 opens a quote it never closes", report.failure);
    }
}

test "dynamic csv rejects duplicate header columns cleanly" {
    const allocator = std.testing.allocator;
    const hints = try obj.Schema.init(allocator, &.{"b"}, &.{.int64}, null);
    defer obj.release(hints, allocator);
    var report: Report = .{ .allocator = allocator };
    defer report.deinit();
    try std.testing.expectError(error.CsvError, parseTable(allocator, .csv, hints, "b,b,c\n1,2,3\n", true, &report));
    try std.testing.expectEqualStrings("duplicate column `b` in header", report.failure);
}

test "dynamic csv inference preserves nullability regardless of row order" {
    const allocator = std.testing.allocator;
    const t1 = try parseWhole(allocator, .csv, emptySchema(), "k,a\n1,hello\n2,\n", true);
    defer obj.release(t1, allocator);
    try std.testing.expectEqual(obj.DataType.string, t1.schema.fieldType(1));
    try std.testing.expect(t1.schema.fieldNullable(1));

    const t2 = try parseWhole(allocator, .csv, emptySchema(), "k,a\n1,\n2,hello\n", true);
    defer obj.release(t2, allocator);
    try std.testing.expectEqual(obj.DataType.string, t2.schema.fieldType(1));
    try std.testing.expect(t2.schema.fieldNullable(1));
}

test "dynamic csv widens large int mixed with decimal to string" {
    const allocator = std.testing.allocator;
    for (&[_][]const u8{
        "a\n100000000000000000\n1.5\n",
        "a\n1.5\n100000000000000000\n",
    }) |csv_bytes| {
        var report: Report = .{ .allocator = allocator };
        defer report.deinit();
        const tbl = try parseTable(allocator, .csv, emptySchema(), csv_bytes, true, &report);
        defer obj.release(tbl, allocator);
        try std.testing.expectEqual(obj.DataType.string, tbl.schema.fieldType(0));
        try std.testing.expectEqualStrings(":|a = string|", report.columns);
    }
}

test "parseTable infers wide CSV tables beyond 64 columns" {
    const allocator = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    for (0..80) |i| {
        if (i > 0) try buf.append(allocator, ',');
        try buf.print(allocator, "c{d}", .{i});
    }
    try buf.append(allocator, '\n');
    for (0..80) |i| {
        if (i > 0) try buf.append(allocator, ',');
        try buf.print(allocator, "{d}", .{i * 2});
    }
    try buf.append(allocator, '\n');

    const tbl = try parseWhole(allocator, .csv, emptySchema(), buf.items, true);
    defer obj.release(tbl, allocator);
    try std.testing.expectEqual(@as(u32, 80), tbl.schema.fields_len);
    try std.testing.expectEqual(@as(usize, 1), tbl.row_count);
    const slot = tbl.schema.displaySlot(79);
    try std.testing.expectEqualStrings("c79", tbl.schema.fieldName(slot));
    try std.testing.expectEqual(@as(i64, 158), obj.seqElement(i64, obj.seqResolve(tbl.col(slot).data, 0)));
}
