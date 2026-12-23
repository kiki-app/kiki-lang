//! Source-literal cell encoding for table authoring and control seat writeback.
//!
//! Converts host-submitted `LiteralCellValue`s and runtime column/cell values into valid Kiki
//! source syntax while preserving column quoting conventions.

const std = @import("std");
const refined = @import("../base/refined.zig");
const obj_mod = @import("../runtime/object.zig");
const type_table = @import("../runtime/type_table.zig");
const value_format = @import("../runtime/value_format.zig");

const Table = type_table.Table;
const TypeId = type_table.TypeId;

pub const CellQuoting = value_format.CellQuoting;
pub const isBareword = value_format.isBareword;

/// A host-submitted scalar ready to serialize into a table literal or expression seat.
pub const LiteralCellValue = union(enum) {
    null,
    text: []const u8,
    boolean: bool,
    integer: i64,
    float: f64,
    decimal: u64,
    date: i64,
    time: i64,
    timestamp: i64,
    duration: i64,

    // A string is what was entered, spaces and line breaks included; every other element
    // parses from the trimmed text.
    pub fn fromText(types: *const Table, elem: TypeId, text: []const u8) ?LiteralCellValue {
        var ty = types.unfolded(elem);
        if (types.get(ty) == .optional) ty = types.unfolded(types.get(ty).optional);
        const trimmed = std.mem.trim(u8, text, " \t");
        if (value_format.parseScalarBits(ty, trimmed)) |bits| {
            return switch (ty) {
                .bool => .{ .boolean = bits != 0 },
                .int => .{ .integer = @bitCast(bits) },
                .float => .{ .float = @bitCast(bits) },
                .decimal => .{ .decimal = bits },
                .date => .{ .date = @bitCast(bits) },
                .time => .{ .time = @bitCast(bits) },
                .timestamp => .{ .timestamp = @bitCast(bits) },
                .duration => .{ .duration = @bitCast(bits) },
                else => unreachable,
            };
        }
        return switch (ty) {
            .string => .{ .text = text },
            .email => if (refined.isValidEmail(trimmed)) .{ .text = trimmed } else null,
            .url => if (refined.isValidUrl(trimmed)) .{ .text = trimmed } else null,
            else => if (value_format.nullaryVariantTag(types, ty, trimmed) != null) .{ .text = trimmed } else null,
        };
    }
};

/// The source position a literal is written into. A table-literal cell follows its
/// column's quoting; an expression operand (a scalar control seat) must re-lex as the same
/// typed literal, so strings always carry their quotes there.
pub const LiteralSourceContext = enum { table_cell, expression };

/// One column slot of a runtime table row in source syntax.
pub fn formatColumnSlot(
    types: *const Table,
    ty: TypeId,
    column: *obj_mod.Column,
    row: usize,
    quoting: CellQuoting,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    try value_format.formatColumnElement(types, ty, column, row, .utc, quoting, writer);
}

pub fn formatSourceCell(
    types: *const Table,
    ty: TypeId,
    bits: u64,
    quoting: CellQuoting,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    if (ty == .string) {
        if (bits == 0) return writer.writeByte('_');
        return value_format.formatTableString(obj_mod.ptrFromInt(*obj_mod.StringObject, bits).asSlice(), quoting, writer);
    }
    return switch (types.get(ty)) {
        .optional => |inner| {
            if (bits == 0) return writer.writeByte('_');
            const variant = obj_mod.ptrFromInt(*obj_mod.Variant, bits);
            return formatSourceCell(types, inner, variant.payload, quoting, writer);
        },
        else => value_format.formatValue(types, ty, bits, .utc, writer),
    };
}

/// Validates and formats one host-submitted scalar with the same literal codec used by bulk
/// append. False means the value does not inhabit the requested logical type.
pub fn formatLiteralCellValue(
    types: *const Table,
    ty: TypeId,
    value: LiteralCellValue,
    context: LiteralSourceContext,
    quoting: CellQuoting,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!bool {
    if (value == .null) {
        switch (types.get(ty)) {
            .optional => {
                try writer.writeByte('_');
                return true;
            },
            else => return false,
        }
    }
    switch (types.get(ty)) {
        .optional => |inner| return formatLiteralCellValue(types, inner, value, context, quoting, writer),
        .named, .named_app => {
            const body = types.unfolded(ty);
            if (body != ty and !types.isNamed(body)) {
                return formatLiteralCellValue(types, body, value, context, quoting, writer);
            }
        },
        else => {},
    }
    const bits: u64 = switch (value) {
        .null => unreachable,
        .text => |text| {
            switch (ty) {
                .string, .email, .url => switch (context) {
                    .table_cell => try value_format.formatTableString(text, quoting, writer),
                    .expression => if (ty == .string) {
                        try writer.writeByte('"');
                        try value_format.writeKikiStringContents(writer, text);
                        try writer.writeByte('"');
                    } else try writer.writeAll(text),
                },
                else => {
                    if (value_format.nullaryVariantTag(types, ty, text) != null) {
                        try writer.writeAll(text);
                        return true;
                    }
                    return false;
                },
            }
            return true;
        },
        .boolean => |boolean| if (ty == .bool) @intFromBool(boolean) else return false,
        .integer => |integer| if (ty == .int) @bitCast(integer) else return false,
        .float => |float| if (ty == .float) @bitCast(float) else return false,
        .decimal => |decimal| if (ty == .decimal) decimal else return false,
        .date => |date| if (ty == .date) @bitCast(date) else return false,
        .time => |time| if (ty == .time) @bitCast(time) else return false,
        .timestamp => |timestamp| if (ty == .timestamp) @bitCast(timestamp) else return false,
        .duration => |duration| if (ty == .duration) @bitCast(duration) else return false,
    };
    try value_format.formatValue(types, ty, bits, .utc, writer);
    return true;
}

test "formatLiteralCellValue encodes table cells and expression seats" {
    var types = try Table.init(std.testing.allocator);
    defer types.deinit();

    const optional_int = try types.intern(.{ .optional = .int });
    var buf: [128]u8 = undefined;

    var writer: std.Io.Writer = .fixed(&buf);
    try std.testing.expect(try formatLiteralCellValue(&types, optional_int, .null, .table_cell, .bare_if_legal, &writer));
    try std.testing.expectEqualStrings("_", writer.buffered());

    writer = .fixed(&buf);
    try std.testing.expect(!try formatLiteralCellValue(&types, .int, .null, .table_cell, .bare_if_legal, &writer));

    writer = .fixed(&buf);
    try std.testing.expect(try formatLiteralCellValue(&types, .string, .{ .text = "light" }, .table_cell, .bare_if_legal, &writer));
    try std.testing.expectEqualStrings("light", writer.buffered());

    writer = .fixed(&buf);
    try std.testing.expect(try formatLiteralCellValue(&types, .string, .{ .text = "light" }, .table_cell, .quoted, &writer));
    try std.testing.expectEqualStrings("\"light\"", writer.buffered());

    writer = .fixed(&buf);
    try std.testing.expect(try formatLiteralCellValue(&types, .string, .{ .text = "light" }, .expression, .bare_if_legal, &writer));
    try std.testing.expectEqualStrings("\"light\"", writer.buffered());

    writer = .fixed(&buf);
    try std.testing.expect(try formatLiteralCellValue(&types, .email, .{ .text = "a@b.com" }, .expression, .bare_if_legal, &writer));
    try std.testing.expectEqualStrings("a@b.com", writer.buffered());
}
