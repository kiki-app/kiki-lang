//! Self-contained inline-styled HTML serialization for `:view` values (e.g. email bodies).
//! Document-bound controls are omitted; tables render as preformatted text.

const std = @import("std");

const obj = @import("object.zig");
const presentation = @import("kiki_presentation");
const temporal = @import("temporal.zig");
const type_table = @import("type_table.zig");
const value_format = @import("value_format.zig");

const Error = std.Io.Writer.Error;

pub fn write(types: *const type_table.Table, value_bits: u64, zone: temporal.Zone, writer: *std.Io.Writer) Error!void {
    const walker: Walker = .{ .types = types, .zone = zone, .writer = writer };
    try walker.value(value_bits, .flow);
}

/// How text lays out where it lands: in running text a line break is a `<br>`; inside a
/// preformatted block it is kept as written.
const Whitespace = enum { flow, preformatted };

const Walker = struct {
    types: *const type_table.Table,
    zone: temporal.Zone,
    writer: *std.Io.Writer,
    /// The program of the innermost enclosing `format` mark, for the value leaves inside it.
    format: ?presentation.ValueFormat = null,

    fn value(self: Walker, bits: u64, whitespace: Whitespace) Error!void {
        if (bits == 0) return;
        const view = obj.ViewObject.fromBits(bits) orelse {
            return self.text(obj.ptrFromInt(*obj.StringObject, bits).asSlice(), whitespace);
        };
        const mark = view.markKind();
        switch (mark) {
            .none, .table_view, .board_view, .calendar_view => try self.items(view, whitespace),
            .bold => try self.wrapped(view, "<b>", "</b>", whitespace),
            .italic => try self.wrapped(view, "<i>", "</i>", whitespace),
            .underline => try self.wrapped(view, "<u>", "</u>", whitespace),
            .strikethrough => try self.wrapped(view, "<s>", "</s>", whitespace),
            .backtick => try self.wrapped(view, "<code>", "</code>", whitespace),
            .dim => try self.wrapped(view, "<span style=\"color:#6b7280\">", "</span>", whitespace),
            .success => try self.wrapped(view, "<span style=\"color:#15803d\">", "</span>", whitespace),
            .warning => try self.wrapped(view, "<span style=\"color:#b45309\">", "</span>", whitespace),
            .danger => try self.wrapped(view, "<span style=\"color:#b91c1c\">", "</span>", whitespace),
            .info => try self.wrapped(view, "<span style=\"color:#1d4ed8\">", "</span>", whitespace),
            .code => try self.wrapped(
                view,
                "<pre style=\"margin:0 0 1em;padding:8px 12px;background:#f6f8fa;overflow:auto\"><code>",
                "</code></pre>",
                .preformatted,
            ),
            .link => {
                try self.writer.writeAll("<a href=\"");
                try self.escaped(view.paramText(), .preformatted);
                try self.writer.writeAll("\">");
                try self.items(view, whitespace);
                try self.writer.writeAll("</a>");
            },
            .image => {
                try self.writer.writeAll("<img src=\"");
                try self.escaped(view.paramText(), .preformatted);
                try self.writer.writeAll("\" alt=\"");
                var alt: std.Io.Writer.Allocating = .init(self.types.allocator);
                defer alt.deinit();
                try value_format.formatPlain(self.types, .view, bits, self.zone, &alt.writer);
                try self.escaped(alt.written(), .preformatted);
                try self.writer.writeAll("\" style=\"max-width:100%\">");
            },
            .heading => {
                const level = @max(1, @min(view.param, 6));
                try self.writer.print("<h{d} style=\"margin:0 0 0.5em\">", .{level});
                try self.items(view, whitespace);
                try self.writer.print("</h{d}>", .{level});
            },
            .callout => try self.wrapped(
                view,
                "<blockquote style=\"margin:0 0 1em;padding:8px 12px;border-left:3px solid #d0d7de;background:#f6f8fa\">",
                "</blockquote>",
                whitespace,
            ),
            .bullet => try self.wrapped(view, "<div style=\"margin-left:1.5em\">&bull; ", "</div>", whitespace),
            .ordered => try self.wrapped(view, "<div style=\"margin-left:1.5em\">", "</div>", whitespace),
            .col => for (view.items()) |entry| {
                try self.writer.writeAll("<div>");
                try self.item(entry, whitespace);
                try self.writer.writeAll("</div>");
            },
            .row => {
                try self.writer.writeAll("<div>");
                for (view.items(), 0..) |entry, index| {
                    if (index > 0) try self.writer.writeByte(' ');
                    try self.item(entry, whitespace);
                }
                try self.writer.writeAll("</div>");
            },
            .grid => try self.grid(view, whitespace),
            .button, .schedule, .disabled, .confirm, .field, .hint => {},
            .format => {
                var inner = self;
                if (view.param != 0) inner.format = presentation.valueFormat(view.paramText());
                try inner.items(view, whitespace);
            },
        }
    }

    fn grid(self: Walker, view: *obj.ViewObject, whitespace: Whitespace) Error!void {
        const tracks: usize = @intCast(@max(1, view.param));
        try self.writer.writeAll("<table style=\"border-collapse:collapse\">");
        for (view.items(), 0..) |entry, index| {
            if (index % tracks == 0) try self.writer.writeAll("<tr>");
            try self.writer.writeAll("<td style=\"padding:2px 12px 2px 0;vertical-align:top\">");
            try self.item(entry, whitespace);
            try self.writer.writeAll("</td>");
            if (index % tracks == tracks - 1 or index + 1 == view.count) try self.writer.writeAll("</tr>");
        }
        try self.writer.writeAll("</table>");
    }

    fn wrapped(self: Walker, view: *obj.ViewObject, open: []const u8, close: []const u8, whitespace: Whitespace) Error!void {
        try self.writer.writeAll(open);
        try self.items(view, whitespace);
        try self.writer.writeAll(close);
    }

    fn items(self: Walker, view: *obj.ViewObject, whitespace: Whitespace) Error!void {
        for (view.items()) |entry| try self.item(entry, whitespace);
    }

    fn item(self: Walker, entry: obj.ViewItem, whitespace: Whitespace) Error!void {
        switch (entry.itemKind()) {
            .span => try self.text(entry.spanText(), whitespace),
            .string, .view => try self.value(entry.a, whitespace),
            .value => try self.plain(@fromBackingInt(@as(u32, @truncate(entry.b))), entry.a, whitespace),
            .object => {
                try self.writer.writeAll("<pre style=\"margin:0 0 1em\">");
                try self.plain(@fromBackingInt(@as(u32, @truncate(entry.b))), entry.a, .preformatted);
                try self.writer.writeAll("</pre>");
            },
            // An escape left as a reference is resolved by the document renderer only.
            .cell, .control => {},
        }
    }

    fn plain(self: Walker, ty: type_table.TypeId, bits: u64, whitespace: Whitespace) Error!void {
        var buffer: std.Io.Writer.Allocating = .init(self.types.allocator);
        defer buffer.deinit();
        try value_format.formatPlainOrPresented(self.types, ty, bits, self.format, self.zone, &buffer.writer);
        try self.text(buffer.written(), whitespace);
    }

    fn text(self: Walker, bytes: []const u8, whitespace: Whitespace) Error!void {
        try self.escaped(bytes, whitespace);
    }

    fn escaped(self: Walker, bytes: []const u8, whitespace: Whitespace) Error!void {
        for (bytes) |byte| {
            switch (byte) {
                '&' => try self.writer.writeAll("&amp;"),
                '<' => try self.writer.writeAll("&lt;"),
                '>' => try self.writer.writeAll("&gt;"),
                '"' => try self.writer.writeAll("&quot;"),
                '\n' => try self.writer.writeAll(if (whitespace == .flow) "<br>\n" else "\n"),
                else => try self.writer.writeByte(byte),
            }
        }
    }
};
