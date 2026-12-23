//! Runtime value formatting, literal cell encoding, and display width.

const std = @import("std");
const obj_mod = @import("object.zig");
const decimal_mod = @import("decimal.zig");
const temporal_mod = @import("temporal.zig");
const presentation = @import("kiki_presentation");
const sym = @import("../base/symbol.zig");
const table_view = @import("table_view.zig");
const type_abi = @import("type_abi.zig");
const type_table = @import("type_table.zig");

const Table = type_table.Table;
const TypeId = type_table.TypeId;
const Field = type_table.Field;
const writeName = type_table.writeName;
const writeNameEq = type_table.writeNameEq;
const RuntimeTableView = table_view.RuntimeTableView;

/// Like formatValue, but text types (string/email/url/view) render unquoted: the content
/// form used by prose splices and print, where a value is output rather than shown as a literal.
pub fn formatPlain(self: *const Table, id: TypeId, value_bits: u64, zone: temporal_mod.Zone, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (id) {
        .string, .email, .url, .action => {
            if (value_bits == 0) return writer.writeAll("null");
            try writer.writeAll(obj_mod.ptrFromInt(*obj_mod.StringObject, value_bits).asSlice());
        },
        .view => try formatViewValue(self, value_bits, null, zone, writer),
        .chart => try writer.writeAll("[chart]"),
        else => switch (self.get(id)) {
            // A present optional is output as its value, so `\(name)` reads the same whether
            // or not the name could have been missing.
            .optional => |inner| {
                if (value_bits == 0) return writer.writeAll("null");
                try formatPlain(self, inner, obj_mod.ptrFromInt(*obj_mod.Variant, value_bits).payload, zone, writer);
            },
            .named, .named_app => {
                const body = self.unfolded(id);
                if (body == id or self.isNamed(body)) return formatValue(self, id, value_bits, zone, writer);
                try formatPlain(self, body, value_bits, zone, writer);
            },
            else => try formatValue(self, id, value_bits, zone, writer),
        },
    }
}

pub fn formatPlainOrPresented(
    self: *const Table,
    id: TypeId,
    value_bits: u64,
    format: ?presentation.ValueFormat,
    zone: temporal_mod.Zone,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    if (format) |value_format| {
        const presented = formatPresented(self, id, value_bits, value_format, zone, writer) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            else => false,
        };
        if (presented) return;
    }
    try formatPlain(self, id, value_bits, zone, writer);
}

pub fn formatValueAlloc(self: *const Table, allocator: std.mem.Allocator, id: TypeId, value_bits: u64, zone: temporal_mod.Zone) ![]u8 {
    var text: std.Io.Writer.Allocating = .init(allocator);
    errdefer text.deinit();
    try formatValue(self, id, value_bits, zone, &text.writer);
    return text.toOwnedSlice();
}

pub fn formatPlainAlloc(self: *const Table, allocator: std.mem.Allocator, id: TypeId, value_bits: u64, zone: temporal_mod.Zone) ![]u8 {
    var text: std.Io.Writer.Allocating = .init(allocator);
    errdefer text.deinit();
    try formatPlain(self, id, value_bits, zone, &text.writer);
    return text.toOwnedSlice();
}

pub fn formatPresentedAlloc(
    self: *const Table,
    allocator: std.mem.Allocator,
    id: TypeId,
    value_bits: u64,
    format: presentation.ValueFormat,
    zone: temporal_mod.Zone,
) ![]u8 {
    var text: std.Io.Writer.Allocating = .init(allocator);
    errdefer text.deinit();
    try formatPlainOrPresented(self, id, value_bits, format, zone, &text.writer);
    return text.toOwnedSlice();
}

/// Formats a :view value without source access: authored words, string and computed leaves
/// print, cell refs (which need the document renderer) contribute nothing, a button frames
/// its label, and containers separate children. The document renderer owns the source-aware
/// walk.
fn formatViewValue(self: *const Table, value_bits: u64, enclosing: ?presentation.ValueFormat, zone: temporal_mod.Zone, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (value_bits == 0) return writer.writeAll("null");
    const view = obj_mod.ViewObject.fromBits(value_bits) orelse {
        return writer.writeAll(obj_mod.ptrFromInt(*obj_mod.StringObject, value_bits).asSlice());
    };
    const mark = view.markKind();
    if (mark == .schedule) {
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        defer buf.deinit();
        for (view.items()) |item| formatViewItem(self, item, enclosing, zone, &buf.writer) catch {};
        var it = std.mem.splitScalar(u8, buf.written(), '\n');
        const name = it.next() orelse "";
        _ = it.next();
        _ = it.next();
        _ = it.next();
        const desc = it.next() orelse "";
        try writer.writeAll("[schedule ");
        try writer.writeAll(name);
        if (desc.len > 0) {
            try writer.writeAll(": ");
            try writer.writeAll(desc);
        }
        return writer.writeByte(']');
    }
    if (mark == .button) try writer.writeAll("[button ");
    // A format mark's value leaves read as the value displays: the words of the view.
    const leaf_format = if (mark == .format and view.param != 0)
        presentation.valueFormat(view.paramText())
    else
        enclosing;
    const container = mark.isContainer();
    var first = true;
    for (view.items()) |item| {
        if (container and !first) try writer.writeAll(if (mark == .row) " " else "\n");
        first = false;
        try formatViewItem(self, item, leaf_format, zone, writer);
    }
    if (mark == .button) try writer.writeByte(']');
}

pub fn formatViewItem(
    self: *const Table,
    item: obj_mod.ViewItem,
    format: ?presentation.ValueFormat,
    zone: temporal_mod.Zone,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    switch (item.itemKind()) {
        .string, .view => try formatViewValue(self, item.a, format, zone, writer),
        .value, .object => {
            const ty: TypeId = @fromBackingInt(@as(u32, @truncate(item.b)));
            try formatPlainOrPresented(self, ty, item.a, format, zone, writer);
        },
        .span => try writer.writeAll(item.spanText()),
        .cell, .control => {},
    }
}

/// The embedder's view of a state's spec record (a state def's committed value): the
/// default, the metadata `field` and `required` add, and the options of a `choice` computed
/// from data. The state's control is not here; it comes from the checked decoration of
/// its default. Borrowed strings are valid while the record is retained.
pub const RuntimeWidgetView = struct {
    default_bits: u64 = 0,
    /// The "\n"-joined options of a `choice` over computed options; null when the
    /// options are written out in source, or the control is not a select.
    options: ?[]const u8 = null,
    label: []const u8 = "",
    help: []const u8 = "",
    required: bool = false,
    required_message: []const u8 = "",
};

pub fn runtimeWidgetView(value_bits: u64) ?RuntimeWidgetView {
    if (value_bits == 0) return null;
    const header = obj_mod.ptrFromInt(*obj_mod.ObjectHeader, value_bits);
    if (header.type_tag != .record) return null;
    const rec = obj_mod.ptrFromInt(*obj_mod.Record, value_bits);
    const schema = rec.schema;
    var out: RuntimeWidgetView = .{};
    for (0..schema.fields_len) |i| {
        const field_name = schema.fieldName(i);
        const bits: u64 = rec.valuesPtr()[i].bits;
        if (std.mem.eql(u8, field_name, "default")) {
            out.default_bits = bits;
            continue;
        }
        const text = if (bits != 0 and obj_mod.isHeapBits(bits) and
            obj_mod.ptrFromInt(*obj_mod.ObjectHeader, bits).type_tag == .string)
            obj_mod.ptrFromInt(*obj_mod.StringObject, bits).asSlice()
        else
            null;
        if (std.mem.eql(u8, field_name, "options")) {
            out.options = text;
        } else if (std.mem.eql(u8, field_name, "label")) {
            out.label = text orelse "";
        } else if (std.mem.eql(u8, field_name, "help")) {
            out.help = text orelse "";
        } else if (std.mem.eql(u8, field_name, "required-message")) {
            out.required = true;
            out.required_message = text orelse "";
        }
    }
    return out;
}

/// Formats a runtime value of the given type, in source syntax. `zone` is the presentation
/// zone instants read in: `.utc` for canonical text (source, exports, value semantics),
/// the document's effective zone for display surfaces. Only timestamps consult it: date,
/// time, and duration are already civil/zone-free.
pub fn formatValue(self: *const Table, id: TypeId, value_bits: u64, zone: temporal_mod.Zone, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (id) {
        .bool => try writer.writeAll(if (value_bits == 0) "false" else "true"),
        .int => try writer.print("{d}", .{@as(i64, @bitCast(value_bits))}),
        .float => {
            const value: f64 = @bitCast(value_bits);
            try writer.print("{d}", .{value});
            if (std.math.isFinite(value) and @floor(value) == value) try writer.writeAll(".0");
        },
        .decimal => try decimal_mod.format(value_bits, writer),
        .date => try temporal_mod.formatDate(@bitCast(value_bits), writer),
        .time => try temporal_mod.formatTime(@bitCast(value_bits), writer),
        .timestamp => try temporal_mod.formatTimestamp(@bitCast(value_bits), zone, writer),
        .duration => try temporal_mod.formatDuration(@bitCast(value_bits), writer),
        .type => try self.format(@fromBackingInt(@as(u32, @truncate(value_bits))), writer),
        .string => {
            if (value_bits == 0) return writer.writeAll("null");
            const str = obj_mod.ptrFromInt(*obj_mod.StringObject, value_bits);
            try writer.print("\"{s}\"", .{str.asSlice()});
        },
        .email, .url => {
            if (value_bits == 0) return writer.writeAll("null");
            const str = obj_mod.ptrFromInt(*obj_mod.StringObject, value_bits);
            try writer.print("{s}", .{str.asSlice()});
        },
        .action => {
            if (value_bits == 0) return writer.writeAll("null");
            const str = obj_mod.ptrFromInt(*obj_mod.StringObject, value_bits);
            try writer.print("[button {s}]", .{str.asSlice()});
        },
        .view => try formatViewValue(self, value_bits, null, zone, writer),
        .bytes => {
            if (value_bits == 0) return writer.writeAll("null");
            const str = obj_mod.ptrFromInt(*obj_mod.StringObject, value_bits);
            try formatBytes(str.asSlice(), writer);
        },
        .chart => try writer.writeAll("[chart]"),
        else => switch (self.get(id)) {
            .task => {
                if (value_bits == 0) return writer.writeAll("null");
                try writer.writeAll("[task]");
            },
            .face => {
                if (value_bits == 0) return writer.writeAll("null");
                try writer.writeAll("[face]");
            },
            .list => |elem| try formatListValue(self, elem, value_bits, zone, writer),
            .dict => |d| try formatDictValue(self, d.key, d.value, value_bits, zone, writer),
            .record => |rec| try formatRecordValue(self, rec, value_bits, zone, writer),
            .variant => |rec| try formatVariantValue(self, rec.fields, value_bits, zone, writer),
            .table => |row| try formatTableValue(self, row, value_bits, zone, writer),
            .func => try self.format(id, writer),
            .optional => |inner| try formatOptionalValue(self, inner, value_bits, zone, writer),
            .named, .named_app => {
                const body = self.unfolded(id);
                if (body != id and !self.isNamed(body)) try formatValue(self, body, value_bits, zone, writer);
            },
            // A widget spec is a branded record; render the record literal: a widget
            // value must never print raw object bits.
            .widget => |row| try formatValue(self, row, value_bits, zone, writer),
            else => try writer.print("{d}", .{value_bits}),
        },
    }
}

pub fn formatRuntimeTableCell(
    self: *const Table,
    view: *const RuntimeTableView,
    display_column: usize,
    row: usize,
    zone: temporal_mod.Zone,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    if (row >= view.value.row_count or display_column >= view.value.schema.fields_len) {
        return writer.writeAll("?");
    }
    const slot = view.slot(display_column);
    return formatTableCell(self, view.value, view.columnType(display_column), slot, row, zone, writer);
}

pub fn formatRuntimeTableCellJson(
    self: *const Table,
    view: *const RuntimeTableView,
    display_column: usize,
    row: usize,
    writer: *std.Io.Writer,
) !void {
    if (row >= view.value.row_count or display_column >= view.value.schema.fields_len) {
        return writer.writeAll("null");
    }
    const slot = view.slot(display_column);
    return formatColumnElementJson(self, view.columnType(display_column), view.value.col(slot).data, row, writer);
}

pub fn runtimeTableCellDisplayWidth(
    self: *const Table,
    view: *const RuntimeTableView,
    display_column: usize,
    row: usize,
    zone: temporal_mod.Zone,
) u32 {
    var counter: DisplayWidthCounter = undefined;
    counter.init();
    formatRuntimeTableCell(self, view, display_column, row, zone, &counter.writer) catch return displayWidth("?");
    return counter.finish() catch displayWidth("?");
}

/// An optional value is 0 for null, otherwise a Variant box carrying the inner value.
fn formatOptionalValue(self: *const Table, inner: TypeId, value_bits: u64, zone: temporal_mod.Zone, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (value_bits == 0) return writer.writeAll("null");
    const variant = obj_mod.ptrFromInt(*obj_mod.Variant, value_bits);
    return formatValue(self, inner, variant.payload, zone, writer);
}

fn formatVariantValue(self: *const Table, fields: []const Field, value_bits: u64, zone: temporal_mod.Zone, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeByte('\'');
    if (value_bits & 1 == 1) {
        const tag_id: u32 = @intCast(value_bits >> 1);
        for (fields) |field| {
            if (field.name == tag_id) return writer.writeAll(self.name(field.name));
        }
        return;
    }
    const variant = obj_mod.ptrFromInt(*obj_mod.Variant, value_bits);
    for (fields) |field| {
        if (field.name != variant.tag) continue;
        try writer.writeAll(self.name(field.name));
        if (field.ty != .void) {
            try writer.writeByte(' ');
            try formatValue(self, field.ty, variant.payload, zone, writer);
        }
        return;
    }
}

fn formatDictValue(self: *const Table, key_ty: TypeId, val_ty: TypeId, value_bits: u64, zone: temporal_mod.Zone, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (value_bits == 0) return writer.writeAll("null");
    const dict = obj_mod.ptrFromInt(*const obj_mod.DictObject, value_bits);
    try writer.writeAll("dict {");
    const ks = dict.keys();
    const vs = dict.vals();
    for (0..dict.len) |i| {
        if (i > 0) try writer.writeByte(' ');
        try formatValue(self, key_ty, ks[i], zone, writer);
        try writer.writeAll(" = ");
        try formatValue(self, val_ty, vs[i], zone, writer);
    }
    try writer.writeByte('}');
}

fn formatListValue(self: *const Table, elem: TypeId, value_bits: u64, zone: temporal_mod.Zone, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (value_bits == 0) return writer.writeAll("null");
    const column = obj_mod.ptrFromInt(*obj_mod.Column, value_bits);
    const cell_ty = switch (self.get(elem)) {
        .optional => |inner| inner,
        else => elem,
    };
    try writer.writeByte('[');
    for (0..column.len) |index| {
        if (index > 0) try writer.writeByte(' ');
        const ref = obj_mod.seqResolve(column, index);
        if (ref.vec.nullable != 0 and ref.vec.isNull(ref.idx)) {
            try writer.writeAll("null");
        } else {
            try formatElement(self, cell_ty, ref.vec, ref.idx, zone, writer);
        }
    }
    try writer.writeByte(']');
}

fn formatValueJsonString(self: *const Table, ty: TypeId, value_bits: u64, writer: *std.Io.Writer) !void {
    var buffer: std.Io.Writer.Allocating = .init(self.allocator);
    defer buffer.deinit();
    try formatValue(self, ty, value_bits, .utc, &buffer.writer);
    try writer.writeByte('"');
    try writeJsonStringContents(writer, buffer.written());
    try writer.writeByte('"');
}

fn vectorElementBits(vec: *obj_mod.Vector, index: usize) u64 {
    return switch (vec.data_type) {
        .int64, .decimal => @bitCast((obj_mod.VectorAccessor(i64){ .vector = vec }).get(index)),
        .float64 => @bitCast((obj_mod.VectorAccessor(f64){ .vector = vec }).get(index)),
        .boolean => @intFromBool((obj_mod.VectorAccessor(bool){ .vector = vec }).get(index)),
        .variant => (obj_mod.VectorAccessor(u64){ .vector = vec }).get(index),
        .record => obj_mod.intFromPtr((obj_mod.VectorAccessor(*obj_mod.Record){ .vector = vec }).get(index)),
        .string => unreachable,
    };
}

fn formatElementJson(self: *const Table, elem: TypeId, vec: *obj_mod.Vector, index: usize, writer: *std.Io.Writer) !void {
    if (vec.nullable != 0 and vec.isNull(index)) return writer.writeAll("null");
    const cell_ty = switch (self.get(elem)) {
        .optional => |inner| inner,
        else => elem,
    };
    switch (cell_ty) {
        .int => return writer.print("{d}", .{(obj_mod.VectorAccessor(i64){ .vector = vec }).get(index)}),
        .float => {
            const value = (obj_mod.VectorAccessor(f64){ .vector = vec }).get(index);
            if (!std.math.isFinite(value)) return writer.writeAll("null");
            return writer.print("{d}", .{value});
        },
        .decimal => return decimal_mod.format(vectorElementBits(vec, index), writer),
        .bool => return writer.writeAll(if ((obj_mod.VectorAccessor(bool){ .vector = vec }).get(index)) "true" else "false"),
        .string, .email, .url, .bytes, .chart, .action => {
            try writer.writeByte('"');
            try writeJsonStringContents(writer, obj_mod.vectorStringSlice(vec, index));
            return writer.writeByte('"');
        },
        else => return formatValueJsonString(self, cell_ty, vectorElementBits(vec, index), writer),
    }
}

pub fn formatElement(self: *const Table, elem: TypeId, vec: *obj_mod.Vector, index: usize, zone: temporal_mod.Zone, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (elem) {
        .string => try writer.print("\"{s}\"", .{obj_mod.vectorStringSlice(vec, index)}),
        .email, .url => try writer.writeAll(obj_mod.vectorStringSlice(vec, index)),
        .bytes => try formatBytes(obj_mod.vectorStringSlice(vec, index), writer),
        .chart => try writer.writeAll("[chart]"),
        .action => try writer.print("[button {s}]", .{obj_mod.vectorStringSlice(vec, index)}),
        else => try formatValue(self, elem, vectorElementBits(vec, index), zone, writer),
    }
}

/// Formats one non-null vector element in plain canonical text (unquoted strings/emails/urls,
/// canonical numbers/dates/booleans/variants). Used by dynamic `choice` option builders.
pub fn formatPlainElement(self: *const Table, elem: TypeId, vec: *obj_mod.Vector, index: usize, zone: temporal_mod.Zone, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var ty = self.unfolded(elem);
    if (self.get(ty) == .optional) ty = self.unfolded(self.get(ty).optional);
    switch (ty) {
        .string, .email, .url, .action => try writer.writeAll(obj_mod.vectorStringSlice(vec, index)),
        else => try formatPlain(self, ty, vectorElementBits(vec, index), zone, writer),
    }
}

/// Whether `id` (after unfolding nominal aliases) is a closed or open variant whose known cases
/// are all nullary tags (e.g. `one-of open active done`).
pub fn isNullaryVariant(self: *const Table, id: TypeId) bool {
    const ty = self.unfolded(id);
    const variant = switch (self.get(ty)) {
        .variant => |v| v,
        else => return false,
    };
    if (variant.fields.len == 0) return false;
    for (variant.fields) |field| {
        if (field.ty != .void) return false;
    }
    return true;
}

/// Parses a nullary variant tag spelling (`'tag`) against `id` (unfolding nominal aliases),
/// returning its interned field name ID so immediate runtime bits are `(tag << 1) | 1`.
pub fn nullaryVariantTag(self: *const Table, id: TypeId, text: []const u8) ?u32 {
    if (text.len < 2 or text[0] != '\'') return null;
    const ty = self.unfolded(id);
    const variant = switch (self.get(ty)) {
        .variant => |v| v,
        else => return null,
    };
    const tag_slice = text[1..];
    for (variant.fields) |field| {
        if (field.ty != .void) continue;
        if (std.mem.eql(u8, self.name(field.name), tag_slice)) return field.name;
    }
    return null;
}

/// Whether `id` (unfolding nominal aliases) can be used as a `choice` option element type:
/// scalars with a canonical parse/format codec, or nullary variants.
pub fn isChoiceAdmissible(self: *const Table, id: TypeId) bool {
    const ty = self.unfolded(id);
    return switch (ty) {
        .string, .email, .url, .int, .decimal, .float, .bool, .date, .time, .timestamp, .duration => true,
        else => isNullaryVariant(self, ty),
    };
}

/// Typed equivalence between a canonical choice option and a submitted/cell text of type `elem`.
pub fn choiceOptionMatches(self: *const Table, elem: TypeId, option: []const u8, submitted: []const u8) bool {
    if (std.mem.eql(u8, option, submitted)) return true;
    var ty = self.unfolded(elem);
    if (self.get(ty) == .optional) ty = self.unfolded(self.get(ty).optional);
    return switch (ty) {
        .int => blk: {
            const a = std.fmt.parseInt(i64, option, 10) catch break :blk false;
            const b = std.fmt.parseInt(i64, submitted, 10) catch break :blk false;
            break :blk a == b;
        },
        .decimal => blk: {
            const a = decimal_mod.parse(option) catch break :blk false;
            const b = decimal_mod.parse(submitted) catch break :blk false;
            break :blk decimal_mod.compare(a, b) == .eq;
        },
        .float => blk: {
            const a = std.fmt.parseFloat(f64, option) catch break :blk false;
            const b = std.fmt.parseFloat(f64, submitted) catch break :blk false;
            break :blk a == b;
        },
        .date => blk: {
            const a = temporal_mod.parseDate(option) catch break :blk false;
            const b = temporal_mod.parseDate(submitted) catch break :blk false;
            break :blk a == b;
        },
        .time => blk: {
            const a = temporal_mod.parseTime(option) catch break :blk false;
            const b = temporal_mod.parseTime(submitted) catch break :blk false;
            break :blk a == b;
        },
        .timestamp => blk: {
            const a = temporal_mod.parseTimestamp(option) catch break :blk false;
            const b = temporal_mod.parseTimestamp(submitted) catch break :blk false;
            break :blk a == b;
        },
        .duration => blk: {
            const a = temporal_mod.parseDuration(option) catch break :blk false;
            const b = temporal_mod.parseDuration(submitted) catch break :blk false;
            break :blk a == b;
        },
        else => false,
    };
}

pub fn choiceOptionsContain(self: *const Table, elem: TypeId, options: []const u8, submitted: []const u8) bool {
    if (options.len == 0) return false;
    var it = std.mem.splitScalar(u8, options, '\n');
    while (it.next()) |option| {
        if (choiceOptionMatches(self, elem, option, submitted)) return true;
    }
    return false;
}

pub fn parseScalarBits(ty: TypeId, text: []const u8) ?u64 {
    return switch (ty) {
        .int => @bitCast(std.fmt.parseInt(i64, text, 10) catch return null),
        .decimal => decimal_mod.parse(text) catch return null,
        .float => @bitCast(std.fmt.parseFloat(f64, text) catch return null),
        .bool => if (std.mem.eql(u8, text, "true")) 1 else if (std.mem.eql(u8, text, "false")) 0 else null,
        .date => @bitCast(temporal_mod.parseDate(text) catch return null),
        .time => @bitCast(temporal_mod.parseTime(text) catch return null),
        .timestamp => @bitCast(temporal_mod.parseTimestamp(text) catch return null),
        .duration => @bitCast(temporal_mod.parseDuration(text) catch return null),
        else => null,
    };
}

/// Encodes canonical `\n`-joined `options` into the control detail wire format, appending
/// `\t<display>` per option whenever `value_format` renders a label distinct from the canonical
/// value. Unformatted choices pass through unchanged.
pub fn formatChoiceOptionsDetail(
    self: *const Table,
    allocator: std.mem.Allocator,
    elem: TypeId,
    value_format: presentation.ValueFormat,
    zone: temporal_mod.Zone,
    options: []const u8,
    writer: *std.Io.Writer,
) (std.mem.Allocator.Error || std.Io.Writer.Error)!void {
    if (options.len == 0 or value_format.spec.format == .canonical) {
        return writer.writeAll(options);
    }
    var ty = self.unfolded(elem);
    if (self.get(ty) == .optional) ty = self.unfolded(self.get(ty).optional);
    var label_buf: std.Io.Writer.Allocating = .init(allocator);
    defer label_buf.deinit();
    var it = std.mem.splitScalar(u8, options, '\n');
    var first = true;
    while (it.next()) |option| {
        if (!first) try writer.writeByte('\n');
        first = false;
        try writer.writeAll(option);
        if (parseScalarBits(ty, option)) |bits| {
            label_buf.clearRetainingCapacity();
            const formatted = formatPresented(self, ty, bits, value_format, zone, &label_buf.writer) catch false;
            if (formatted) {
                const label = label_buf.written();
                if (label.len > 0 and !std.mem.eql(u8, label, option) and std.mem.findAny(u8, label, "\n\t") == null) {
                    try writer.writeByte(presentation.choice_label_sep);
                    try writer.writeAll(label);
                }
            }
        }
    }
}

/// Writes a value as its static format presents it, the text a table cell or a prose
/// escape shows. False when the format does not apply to the value's type; the caller
/// then writes the plain text.
pub fn formatPresented(
    self: *const Table,
    ty: TypeId,
    bits: u64,
    value_format: presentation.ValueFormat,
    zone: temporal_mod.Zone,
    writer: *std.Io.Writer,
) (presentation.TemporalPatternError || std.Io.Writer.Error)!bool {
    switch (self.get(ty)) {
        .optional => |inner| {
            if (bits == 0) {
                try writer.writeAll("null");
                return true;
            }
            const value = obj_mod.ptrFromInt(*obj_mod.Variant, bits);
            return formatPresented(self, inner, value.payload, value_format, zone, writer);
        },
        .named, .named_app => {
            const body = self.unfolded(ty);
            if (body == ty or self.isNamed(body)) return false;
            return formatPresented(self, body, bits, value_format, zone, writer);
        },
        else => {},
    }
    switch (value_format.spec.format) {
        .percent => {
            const number = presentedNumber(ty, bits) orelse return false;
            try presentation.writePercent(number, @intCast(value_format.spec.format_arg), writer);
            return true;
        },
        .progress => {
            const number = presentedNumber(ty, bits) orelse return false;
            try presentation.writeProgress(number, writer);
            return true;
        },
        .number => {
            const number = presentedNumber(ty, bits) orelse return false;
            try presentation.writeNumber(
                presentation.NumberOptions.fromBits(value_format.spec.format_arg),
                number,
                writer,
            );
            return true;
        },
        .money => {
            const number = presentedNumber(ty, bits) orelse return false;
            const money = value_format.money orelse return false;
            try presentation.writeMoney(money, number, writer);
            return true;
        },
        .date => {
            if (ty != .date) return false;
            const pattern = value_format.temporal orelse return false;
            try presentation.writeTemporal(pattern.slice(), .{
                .year = temporal_mod.yearOf(@bitCast(bits)),
                .month = @intCast(temporal_mod.monthOf(@bitCast(bits))),
                .day = @intCast(temporal_mod.dayOf(@bitCast(bits))),
            }, writer);
            return true;
        },
        .time => {
            if (ty != .time) return false;
            const pattern = value_format.temporal orelse return false;
            const time_us: i64 = @bitCast(bits);
            try presentation.writeTemporal(pattern.slice(), .{
                .year = 0,
                .month = 1,
                .day = 1,
                .hour = @intCast(temporal_mod.hourOf(time_us)),
                .minute = @intCast(temporal_mod.minuteOf(time_us)),
                .second = @intCast(temporal_mod.secondOf(time_us)),
            }, writer);
            return true;
        },
        // A timestamp pattern renders the instant's wall clock in the presentation zone.
        .timestamp => {
            if (ty != .timestamp) return false;
            const pattern = value_format.temporal orelse return false;
            const instant: i64 = @bitCast(bits);
            const days = temporal_mod.timestampDate(instant, zone);
            const clock = temporal_mod.timestampTime(instant, zone);
            try presentation.writeTemporal(pattern.slice(), .{
                .year = temporal_mod.yearOf(days),
                .month = @intCast(temporal_mod.monthOf(days)),
                .day = @intCast(temporal_mod.dayOf(days)),
                .hour = @intCast(temporal_mod.hourOf(clock)),
                .minute = @intCast(temporal_mod.minuteOf(clock)),
                .second = @intCast(temporal_mod.secondOf(clock)),
            }, writer);
            return true;
        },
        .check => {
            if (ty != .bool) return false;
            try presentation.writeCheck(bits != 0, writer);
            return true;
        },
        .size => {
            if (ty != .int) return false;
            try presentation.writeByteSize(@bitCast(bits), writer);
            return true;
        },
        .weekday => {
            if (ty != .int) return false;
            try presentation.writeWeekday(@bitCast(bits), value_format.spec.format_arg != 0, writer);
            return true;
        },
        else => {
            // The toggle control's resting face is the check glyph; the logical value stays
            // a canonical bool for copy and export.
            if (value_format.spec.control == .toggle and ty == .bool) {
                try presentation.writeCheck(bits != 0, writer);
                return true;
            }
            return false;
        },
    }
}

fn formatRecordValue(self: *const Table, rec_ty: type_table.RecordType, value_bits: u64, zone: temporal_mod.Zone, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (value_bits == 0) return writer.writeAll("null");
    const rec = obj_mod.ptrFromInt(*obj_mod.Record, value_bits);
    const values = rec.valuesPtr();
    try writer.writeByte('{');
    for (0..rec_ty.fields.len) |index| {
        const slot = type_abi.displaySlot(rec.schema, rec_ty, index);
        const field = rec_ty.slotField(slot);
        if (index > 0) try writer.writeByte(' ');
        if (field.name != 0) try writeNameEq(writer, self.name(field.name));
        try formatValue(self, field.ty, values[slot].bits, zone, writer);
    }
    try writer.writeByte('}');
}

fn formatTableValue(self: *const Table, row: TypeId, value_bits: u64, zone: temporal_mod.Zone, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (value_bits == 0) return writer.writeAll("null");
    const tbl = obj_mod.ptrFromInt(*obj_mod.Table, value_bits);
    const rec = self.get(row).record;
    const fields = rec.fields;
    const dynamic = rec.tail == .dynamic;
    const display_cols: usize = if (dynamic) tbl.schema.fields_len else fields.len;
    try writer.writeByte('|');
    for (0..display_cols) |c| {
        const slot = type_abi.displaySlot(tbl.schema, rec, c);
        if (c > 0) try writer.writeByte(' ');
        if (type_abi.runtimeFieldForSlot(self, tbl.schema, rec, slot, dynamic)) |field| {
            // A nested column carries its sub-table type (a prefix :type annotation, like a
            // fn parameter) so the parenthesized cells round-trip.
            if (isNestedType(self, field.ty)) {
                try self.format(field.ty, writer);
                try writer.writeByte(' ');
            }
            try writeName(writer, self.name(field.name));
        } else {
            try writeName(writer, tbl.schema.fieldName(slot));
        }
    }
    try writer.writeByte('|');
    for (0..tbl.row_count) |r| {
        for (0..display_cols) |c| {
            const slot = type_abi.displaySlot(tbl.schema, rec, c);
            try writer.writeByte(' ');
            const ty = if (type_abi.runtimeFieldForSlot(self, tbl.schema, rec, slot, dynamic)) |field| field.ty else table_view.typeForDataType(tbl.schema.fieldType(slot));
            try formatTableCell(self, tbl, ty, slot, r, zone, writer);
        }
    }
}

/// How a string is written into a table cell. The planner decides from the cell being
/// replaced and its column: a quoted cell stays quoted, a column whose other cells are quoted
/// gets a quoted cell, and otherwise a string that re-lexes as a bareword is written bare. One
/// rule for insert, update and cell edit, so a write never changes a column's look.
pub const CellQuoting = enum { bare_if_legal, quoted };

fn isNestedType(self: *const Table, ty: TypeId) bool {
    return switch (self.get(ty)) {
        .table, .list => true,
        else => false,
    };
}

/// A nested sub-table cell, rendered as a parenthesized flat row-major sequence (v v ...) (the
/// header annotation supplies its schema). Recurses through formatColumnElement, so deeper
/// nests parenthesize and string cells drop their quotes too.
fn formatNestedCell(self: *const Table, row: TypeId, value_bits: u64, zone: temporal_mod.Zone, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (value_bits == 0) return writer.writeByte('_');
    const tbl = obj_mod.ptrFromInt(*obj_mod.Table, value_bits);
    const rec = self.get(row).record;
    try writer.writeByte('(');
    var first = true;
    for (0..tbl.row_count) |r| {
        for (0..rec.fields.len) |c| {
            const slot = type_abi.displaySlot(tbl.schema, rec, c);
            if (!first) try writer.writeByte(' ');
            first = false;
            try formatTableCell(self, tbl, rec.slotField(slot).ty, slot, r, zone, writer);
        }
    }
    try writer.writeByte(')');
}

fn formatTableCell(self: *const Table, tbl: *obj_mod.Table, ty: TypeId, slot: usize, row: usize, zone: temporal_mod.Zone, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    return formatColumnElement(self, ty, tbl.col(slot).data, row, zone, .bare_if_legal, writer);
}

pub fn formatColumnElement(self: *const Table, ty: TypeId, column: *obj_mod.Column, row: usize, zone: temporal_mod.Zone, quoting: CellQuoting, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (row >= column.len) return writer.writeAll("?");
    const ref = obj_mod.seqResolve(column, row);
    if (ref.vec.nullable != 0 and ref.vec.isNull(ref.idx)) return writer.writeByte('_');
    const cell_ty = switch (self.get(ty)) {
        .optional => |inner| inner,
        else => ty,
    };
    // A nested sub-table cell -> parenthesized; a string -> bareword when it is a safe
    // identifier; otherwise the ordinary element rendering.
    switch (self.get(cell_ty)) {
        .table => |sub_row| {
            return formatNestedCell(self, sub_row, obj_mod.intFromPtr(obj_mod.seqElement(*obj_mod.Record, ref)), zone, writer);
        },
        else => {},
    }
    if (cell_ty == .string and column.data_type == .record) {
        return formatDynamicRecordCell(self, obj_mod.seqElement(*obj_mod.Record, ref), writer);
    }
    if (cell_ty == .string) {
        return formatTableString(obj_mod.seqString(ref), quoting, writer);
    }
    return formatElement(self, cell_ty, ref.vec, ref.idx, zone, writer);
}

fn formatDynamicRecordCell(self: *const Table, ptr: *obj_mod.Record, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (@intFromPtr(ptr) == 0) return writer.writeByte('_');
    const header = @as(*obj_mod.ObjectHeader, @ptrCast(@alignCast(ptr)));
    switch (header.type_tag) {
        .table => return formatDynamicNestedTable(self, @ptrCast(@alignCast(header)), writer),
        .record => {
            const rec: *obj_mod.Record = @ptrCast(@alignCast(header));
            try writer.writeByte('{');
            for (0..rec.schema.fields_len) |display| {
                const slot = rec.schema.displaySlot(display);
                if (display > 0) try writer.writeByte(' ');
                try writeNameEq(writer, rec.schema.fieldName(slot));
                try formatDynamicValue(self, rec.schema.fieldType(slot), rec.valuesPtr()[slot], writer);
            }
            return writer.writeByte('}');
        },
        else => return writer.writeAll("[object]"),
    }
}

fn formatDynamicNestedTable(self: *const Table, tbl: *obj_mod.Table, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeByte('(');
    var first = true;
    for (0..tbl.row_count) |row| {
        for (0..tbl.schema.fields_len) |display| {
            const slot = tbl.schema.displaySlot(display);
            if (!first) try writer.writeByte(' ');
            first = false;
            try formatDynamicColumnCell(self, tbl.schema.fieldType(slot), tbl.col(slot).data, row, writer);
        }
    }
    return writer.writeByte(')');
}

fn formatDynamicColumnCell(self: *const Table, dt: obj_mod.DataType, column: *obj_mod.Column, row: usize, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const ref = obj_mod.seqResolve(column, row);
    if (ref.vec.nullable != 0 and ref.vec.isNull(ref.idx)) return writer.writeByte('_');
    return switch (dt) {
        .int64 => writer.print("{d}", .{obj_mod.seqElement(i64, ref)}),
        .float64 => writer.print("{d}", .{obj_mod.seqElement(f64, ref)}),
        .decimal => decimal_mod.format(@bitCast(obj_mod.seqElement(i64, ref)), writer),
        .boolean => writer.writeAll(if (obj_mod.seqElement(bool, ref)) "true" else "false"),
        .string => formatTableString(obj_mod.seqString(ref), .bare_if_legal, writer),
        .record => formatDynamicRecordCell(self, obj_mod.seqElement(*obj_mod.Record, ref), writer),
        .variant => writer.writeAll("[choice]"),
    };
}

fn formatDynamicValue(self: *const Table, dt: obj_mod.DataType, value: obj_mod.Value, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    return switch (dt) {
        .int64 => writer.print("{d}", .{value.asInt()}),
        .float64 => writer.print("{d}", .{value.asFloat()}),
        .decimal => decimal_mod.format(value.bits, writer),
        .boolean => writer.writeAll(if (value.asBool()) "true" else "false"),
        .string => {
            if (value.bits == 0) return writer.writeAll("null");
            const str = obj_mod.ptrFromInt(*obj_mod.StringObject, value.bits);
            try writer.print("\"{s}\"", .{str.asSlice()});
        },
        .record => formatDynamicRecordCell(self, @ptrCast(@alignCast(value.asObject())), writer),
        .variant => writer.writeAll("[choice]"),
    };
}

fn formatColumnElementJson(self: *const Table, ty: TypeId, column: *obj_mod.Column, row: usize, writer: *std.Io.Writer) !void {
    if (row >= column.len) return writer.writeAll("null");
    const ref = obj_mod.seqResolve(column, row);
    return formatElementJson(self, ty, ref.vec, ref.idx, writer);
}

/// A table string cell: bare when it is a safe bareword (an identifier that is not a reserved
/// word, so it re-lexes as a string), otherwise quoted.
pub fn formatTableString(str: []const u8, quoting: CellQuoting, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (quoting == .bare_if_legal and isBareword(str)) return writer.writeAll(str);
    try writer.writeByte('"');
    try writeKikiStringContents(writer, str);
    try writer.writeByte('"');
}

/// Whether a string re-lexes as a bare table-literal cell (an identifier that is not a
/// reserved word). Public for the grid's literal writeback lens, which quotes on the way
/// in exactly when display would quote on the way out.
pub fn isBareword(str: []const u8) bool {
    if (str.len == 0 or !std.ascii.isAlphabetic(str[0])) return false;
    for (str) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    }
    return !sym.Symbol.isReserved(str);
}

pub fn writeKikiStringContents(writer: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    for (bytes) |byte| switch (byte) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        else => try writer.writeByte(byte),
    };
}

fn presentedNumber(ty: TypeId, bits: u64) ?presentation.Number {
    return switch (ty) {
        .int => .{ .integer = @as(i64, @bitCast(bits)) },
        .float => .{ .float = @bitCast(bits) },
        .decimal => blk: {
            const value = decimal_mod.unpack(bits);
            break :blk .{ .decimal = .{
                .coefficient = value.coeff,
                .scale = value.scale,
            } };
        },
        else => null,
    };
}

fn formatBytes(data: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (imageKind(data)) |kind| return writer.print("<{s} {d} bytes>", .{ kind, data.len });
    if (isPrintable(data)) return writer.print("b\"{s}\"", .{data});
    try writer.writeAll("0x");
    for (data) |byte| try writer.print("{x:0>2}", .{byte});
}

fn writeJsonStringContents(writer: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    try std.json.Stringify.encodeJsonStringChars(bytes, .{}, writer);
}

fn imageKind(data: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) return "png";
    if (std.mem.startsWith(u8, data, "\xff\xd8\xff")) return "jpeg";
    if (std.mem.startsWith(u8, data, "GIF87a") or std.mem.startsWith(u8, data, "GIF89a")) return "gif";
    return null;
}

fn isPrintable(data: []const u8) bool {
    for (data) |byte| {
        if (byte >= 0x20 and byte < 0x7f) continue;
        if (byte == '\t' or byte == '\n' or byte == '\r') continue;
        return false;
    }
    return true;
}

pub const DisplayWidthCounter = presentation.DisplayWidthCounter;
pub const displayWidth = presentation.displayWidth;

test "runtime table view formats visible cells from columnar storage" {
    const allocator = std.testing.allocator;
    var types = try Table.init(allocator);
    defer types.deinit();

    const name_name = try types.internName("name");
    const age_name = try types.internName("age");
    const row_ty = try types.intern(.{ .record = .{ .fields = &.{
        .{ .name = name_name, .ty = .string },
        .{ .name = age_name, .ty = .int },
    }, .ordered = true } });
    const table_ty = try types.intern(.{ .table = row_ty });

    const age_vec = try obj_mod.Vector.initFlat(allocator, .int64, 2);
    age_vec.dataPtr(i64)[0] = 10;
    age_vec.dataPtr(i64)[1] = 20;
    const age_col = try obj_mod.Column.fromVector(allocator, age_vec);
    defer obj_mod.release(age_col, allocator);

    const name_vec = try obj_mod.Vector.initFlatString(allocator, &.{ "Alice", "北京" });
    const name_col = try obj_mod.Column.fromVector(allocator, name_vec);
    defer obj_mod.release(name_col, allocator);

    const schema_types = [_]obj_mod.DataType{ .int64, .string };
    const schema = try obj_mod.Schema.init(allocator, &.{ "age", "name" }, &schema_types, &.{ 1, 0 });
    defer obj_mod.release(schema, allocator);

    const columns = [_]*obj_mod.Column{ age_col, name_col };
    const runtime_table = try obj_mod.Table.init(allocator, schema, 2, &columns);
    defer obj_mod.release(runtime_table, allocator);

    const view = RuntimeTableView.init(&types, table_ty, obj_mod.intFromPtr(runtime_table)).?;
    try std.testing.expectEqual(@as(usize, 2), view.rowCount());
    try std.testing.expectEqual(@as(usize, 2), view.columnCount());
    try std.testing.expectEqualStrings("name", view.columnName(&types, 0));
    try std.testing.expectEqualStrings("age", view.columnName(&types, 1));
    try std.testing.expectEqual(TypeId.string, view.columnType(0));
    try std.testing.expectEqual(TypeId.int, view.columnType(1));
    const first_name = view.cell(0, 0).?;
    try std.testing.expectEqual(TypeId.string, first_name.ty);
    try std.testing.expectEqualStrings("Alice", obj_mod.seqString(first_name.ref));

    var buf: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try formatRuntimeTableCell(&types, &view, 0, 1, .utc, &writer);
    try std.testing.expectEqualStrings("\"北京\"", writer.buffered());
    try std.testing.expectEqual(@as(u32, 6), runtimeTableCellDisplayWidth(&types, &view, 0, 1, .utc));

    writer = .fixed(&buf);
    try formatRuntimeTableCell(&types, &view, 1, 0, .utc, &writer);
    try std.testing.expectEqualStrings("10", writer.buffered());
    try std.testing.expectEqual(@as(u32, 2), runtimeTableCellDisplayWidth(&types, &view, 1, 0, .utc));
}

test "runtime table view exposes semantic null state" {
    const allocator = std.testing.allocator;
    var types = try Table.init(allocator);
    defer types.deinit();

    const optional_int = try types.intern(.{ .optional = .int });
    const value_name = try types.internName("value");
    const row_ty = try types.intern(.{ .record = .{ .fields = &.{
        .{ .name = value_name, .ty = optional_int },
    } } });
    const table_ty = try types.intern(.{ .table = row_ty });

    const values = try obj_mod.Vector.initFlatNullable(allocator, .int64, 2);
    values.dataPtr(i64)[1] = 20;
    values.setNull(0);
    const value_col = try obj_mod.Column.fromVector(allocator, values);
    defer obj_mod.release(value_col, allocator);

    const schema = try obj_mod.Schema.initFromFields(allocator, &.{
        .{ .name = "value", .data_type = .int64, .nullable = true },
    }, null);
    defer obj_mod.release(schema, allocator);

    const runtime_table = try obj_mod.Table.init(allocator, schema, 2, &.{value_col});
    defer obj_mod.release(runtime_table, allocator);

    const view = RuntimeTableView.init(&types, table_ty, obj_mod.intFromPtr(runtime_table)).?;
    try std.testing.expect(view.columnNullable(0));
    try std.testing.expectEqual(optional_int, view.cell(0, 0).?.ty);
    try std.testing.expectEqual(true, view.cell(0, 0).?.is_null);
    try std.testing.expectEqual(false, view.cell(0, 1).?.is_null);
    try std.testing.expect(view.cell(0, 2) == null);

    var buf: [16]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try formatRuntimeTableCell(&types, &view, 0, 0, .utc, &writer);
    try std.testing.expectEqualStrings("_", writer.buffered());
}

test "runtime table formatter reads decimal cells as 64-bit values" {
    const allocator = std.testing.allocator;
    var types = try Table.init(allocator);
    defer types.deinit();

    const decimals = try obj_mod.Vector.initFlat(allocator, .decimal, 2);
    decimals.dataPtr(i64)[0] = @bitCast(decimal_mod.fromInt(21).?);
    decimals.dataPtr(i64)[1] = @bitCast(decimal_mod.fromInt(5).?);
    defer obj_mod.release(decimals, allocator);

    var buf: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try formatElement(&types, .decimal, decimals, 1, .utc, &writer);
    try std.testing.expectEqualStrings("5", writer.buffered());
}

test "formatters terminate cleanly on cyclic named types" {
    const allocator = std.testing.allocator;
    var types = try Table.init(allocator);
    defer types.deinit();

    const nid = try types.internNominal(.{ .module = 0, .binding = 1 }, "Loop");
    const loop_id = try types.intern(.{ .named = nid });
    types.setNominalBody(nid, loop_id);

    const plain = try formatPlainAlloc(&types, allocator, loop_id, 0, .utc);
    defer allocator.free(plain);
    const val = try formatValueAlloc(&types, allocator, loop_id, 0, .utc);
    defer allocator.free(val);
    try std.testing.expect(!table_view.alignsEnd(&types, loop_id));
    var buf: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try std.testing.expect(!try formatPresented(&types, loop_id, 0, .{ .spec = .{ .format = .percent } }, .utc, &writer));
}
