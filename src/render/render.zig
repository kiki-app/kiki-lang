//! Renders an evaluated document: each "> " block echoes its source line, followed by its
//! diagnostics and value.

const std = @import("std");
const source_mod = @import("../base/source.zig");
const module_mod = @import("../compiler/module.zig");
const workspace_mod = @import("../workspace/workspace.zig");
const diagnostic = @import("../compiler/diagnostic.zig");
const cell_mod = @import("../compiler/cell.zig");
const obj_mod = @import("../runtime/object.zig");
const temporal_mod = @import("../runtime/temporal.zig");
const table_view = @import("../runtime/table_view.zig");
const value_format = @import("../runtime/value_format.zig");
const table_text = @import("table_text.zig");
const syntax = @import("../ir/syntax.zig");
const layout = @import("layout.zig");
const output_mod = @import("output.zig");
const runner = @import("runner.zig");
const render_protocol = @import("kiki_render");
const kh = @import("kh");

pub const EvaluatedDoc = runner.EvaluatedDoc;
pub const renderSource = runner.renderSource;
pub const renderSourceAtPath = runner.renderSourceAtPath;
pub const renderCliAtPath = runner.renderCliAtPath;
pub const testSource = runner.testSource;
pub const testSourceAtPath = runner.testSourceAtPath;
pub const testCliAtPath = runner.testCliAtPath;
pub const TestSummary = runner.TestSummary;

pub fn renderDocument(
    workspace: *const workspace_mod.Workspace,
    source: []const u8,
    source_file: *const source_mod.Source,
    artifact: *const workspace_mod.Artifact,
    runtime: []const diagnostic.Diagnostic,
    output_format: []const u8,
    writer: *std.Io.Writer,
) !void {
    var lists: [6][]const diagnostic.Diagnostic = undefined;
    lists[0..5].* = artifact.stageDiagnostics();
    lists[5] = runtime;

    const tree = &artifact.parse.tree;
    const children = if (tree.nodeTag(tree.root) == .document) tree.extras(tree.root) else &.{};

    var renderer: Renderer = .{
        .workspace = workspace,
        .source = source,
        .source_file = source_file,
        .artifact = artifact,
        .lists = lists,
        .blocks = children,
        .html = std.mem.eql(u8, output_format, "html"),
        .writer = writer,
    };

    try renderer.renderDiagnostics(null);

    const ctx = workspace.diagnosticContext();
    const cells = artifact.cells.items;
    var cell_index: usize = 0;
    for (children, 0..) |child, child_index| {
        const child_tag = tree.nodeTag(child);
        switch (child_tag) {
            .block => {
                const span = tree.nodeSpan(child);
                if (renderer.html) {
                    try writer.writeAll("<pre class=\"code\">");
                    try writeHtmlEscaped(writer, source[span.start..][0..span.len]);
                    try writer.writeAll("</pre>\n");
                } else {
                    try writer.writeAll(source[span.start..][0..span.len]);
                    try writer.writeByte('\n');
                }
                try renderer.renderDiagnostics(child_index);
                while (cell_index < cells.len and cells[cell_index].span_end <= span.start) {
                    cell_index += 1;
                }
                while (cell_index < cells.len and
                    cells[cell_index].span_start >= span.start and
                    cells[cell_index].span_end <= span.end())
                {
                    const cell = cells[cell_index];
                    cell_index += 1;
                    switch (cell.kind) {
                        .expect, .splice => continue,
                        .expect_error, .expect_effect => {
                            if (try artifact.expectationSatisfied(source_file, ctx.symbols, &lists, cell)) continue;
                            try writer.print("expected {s} {s}\n", .{
                                cell.expectationNoun().?,
                                artifact.parse.tree.symbols.name(cell.expect_symbol),
                            });
                            continue;
                        },
                        .expr => {},
                    }
                    // The source/result transcript shows evaluated bare expressions only.
                    if (cell.isDef()) continue;
                    var attachment = (try output_mod.buildCell(
                        workspace.allocator,
                        workspace,
                        source,
                        source_file,
                        artifact,
                        cell,
                        .{},
                    )) orelse continue;
                    defer attachment.deinit(workspace.allocator);
                    try renderer.renderAttachment(attachment, .display);
                    try writer.writeByte('\n');
                }
            },
            .paragraph => {
                var arena = std.heap.ArenaAllocator.init(workspace.allocator);
                defer arena.deinit();
                const lines = try layout.build(arena.allocator(), tree, source, child);
                if (renderer.html) {
                    try renderHtmlLayout(&renderer, lines);
                } else {
                    try renderTextLayout(&renderer, lines);
                }
            },
            .example => {
                const span = tree.nodeSpan(child);
                try renderExample(workspace.allocator, workspace.runtime.scheduler.env.io, source[span.start..][0..span.len], writer);
            },
            else => {},
        }
    }
}

/// Echoes the example block verbatim, then re-renders its input half and compares against the
/// expected half. A mismatch is reported inline so kiki render and kiki test both surface it.
fn renderExample(allocator: std.mem.Allocator, io: ?std.Io, raw: []const u8, writer: *std.Io.Writer) !void {
    try writer.writeAll(raw);
    if (raw.len == 0 or raw[raw.len - 1] != '\n') try writer.writeByte('\n');
    if (try runner.exampleMismatch(allocator, io, raw)) |message| {
        defer allocator.free(message);
        try writer.writeAll(message);
        try writer.writeByte('\n');
    }
}

/// Walks layout lines to emit HTML block transitions (headings, open/close lists, paragraphs)
/// and inline spans/escapes.
fn renderHtmlLayout(r: *Renderer, lines: []const layout.Line) !void {
    var w: HtmlWalk = .{ .r = r };
    for (lines) |line| {
        switch (line.role) {
            .blank => try w.closePara(),
            .heading => {
                try w.closePara();
                try w.closeLists(0);
                try r.writer.print("<h{d}", .{line.level});
                if (r.heading_anchor) |anchor| try anchor.write(anchor.context, line, r.writer);
                try r.writer.writeByte('>');
                try r.emitInlines(line);
                try r.writer.print("</h{d}>\n", .{line.level});
            },
            .item => {
                try w.closePara();
                const target = line.level;
                try w.closeLists(target);
                if (w.depth == target and w.ordered[target - 1] != line.ordered) {
                    try w.closeItem(target - 1);
                    try r.writer.writeAll(if (w.ordered[target - 1]) "</ol>\n" else "</ul>\n");
                    w.depth -= 1;
                }
                while (w.depth < target) {
                    try r.writer.writeAll(if (line.ordered) "<ol>\n" else "<ul>\n");
                    w.ordered[w.depth] = line.ordered;
                    w.item_open[w.depth] = false;
                    w.depth += 1;
                }
                try w.closeItem(target - 1);
                try r.writer.writeAll("<li>");
                w.item_open[target - 1] = true;
                if (line.loose) try w.openPara();
                try r.emitInlines(line);
            },
            .continuation => {
                if (line.starts_para) {
                    try w.closePara();
                    try w.openPara();
                } else {
                    try r.writer.writeAll("<br>");
                }
                try r.emitInlines(line);
            },
            .paragraph => {
                try w.closeLists(0);
                if (line.starts_para) {
                    try w.closePara();
                    try w.openPara();
                } else {
                    try r.writer.writeAll("<br>");
                }
                try r.emitInlines(line);
            },
        }
    }
    try w.closePara();
    try w.closeLists(0);
}

const HtmlWalk = struct {
    r: *Renderer,
    ordered: [16]bool = undefined,
    item_open: [16]bool = undefined,
    depth: usize = 0,
    para_open: bool = false,

    fn openPara(self: *HtmlWalk) !void {
        try self.r.writer.writeAll("<p>");
        self.para_open = true;
    }
    fn closePara(self: *HtmlWalk) !void {
        if (self.para_open) try self.r.writer.writeAll("</p>\n");
        self.para_open = false;
    }
    fn closeItem(self: *HtmlWalk, level_index: usize) !void {
        if (self.item_open[level_index]) {
            try self.closePara();
            try self.r.writer.writeAll("</li>\n");
        }
    }
    fn closeLists(self: *HtmlWalk, target: usize) !void {
        while (self.depth > target) {
            try self.closeItem(self.depth - 1);
            try self.r.writer.writeAll(if (self.ordered[self.depth - 1]) "</ol>\n" else "</ul>\n");
            self.depth -= 1;
        }
    }
};

/// The text backend over layout lines: each line re-emits its authored prefix (indentation,
/// heading and list markers) from the source span, inline escapes splice their values, and
/// every line ends with a newline.
fn renderTextLayout(r: *Renderer, lines: []const layout.Line) !void {
    for (lines) |line| {
        switch (line.role) {
            .blank => try r.writer.writeByte('\n'),
            .heading, .item, .continuation, .paragraph => {
                const prefix_end = if (line.inlines.len > 0) line.inlines[0].start else line.source_end;
                try r.writer.writeAll(r.source[line.source_start..prefix_end]);
                try r.emitInlines(line);
                try r.writer.writeByte('\n');
            },
        }
    }
}

pub const HeadingAnchor = struct {
    context: *anyopaque,
    write: *const fn (context: *anyopaque, line: layout.Line, writer: *std.Io.Writer) anyerror!void,
};

pub const HtmlOptions = struct {
    heading_anchor: ?HeadingAnchor = null,
};

/// Renders one `.paragraph` prose syntax node as HTML, splicing evaluated inline escapes.
pub fn writeHtmlProse(
    workspace: *const workspace_mod.Workspace,
    source: []const u8,
    source_file: *const source_mod.Source,
    artifact: *const workspace_mod.Artifact,
    runtime_items: []const diagnostic.Diagnostic,
    prose_node: syntax.NodeId,
    options: HtmlOptions,
    writer: *std.Io.Writer,
) !void {
    var lists: [6][]const diagnostic.Diagnostic = undefined;
    lists[0..5].* = artifact.stageDiagnostics();
    lists[5] = runtime_items;
    const tree = &artifact.parse.tree;
    const children = if (tree.nodeTag(tree.root) == .document) tree.extras(tree.root) else &.{};
    var renderer: Renderer = .{
        .workspace = workspace,
        .source = source,
        .source_file = source_file,
        .artifact = artifact,
        .lists = lists,
        .blocks = children,
        .html = true,
        .heading_anchor = options.heading_anchor,
        .writer = writer,
    };
    var arena = std.heap.ArenaAllocator.init(workspace.allocator);
    defer arena.deinit();
    const lines = try layout.build(arena.allocator(), tree, source, prose_node);
    try renderHtmlLayout(&renderer, lines);
}

/// Renders one evaluated attachment as HTML (tables, blocks, flows, and scalars). When
/// `scalar_as_paragraph` is true, string/email/url scalars emit `<p class="ki-status">` instead
/// of `<pre class="ki-value">`.
pub fn writeHtmlAttachment(
    workspace: *const workspace_mod.Workspace,
    source: []const u8,
    source_file: *const source_mod.Source,
    artifact: *const workspace_mod.Artifact,
    runtime_items: []const diagnostic.Diagnostic,
    attachment: output_mod.Attachment,
    scalar_as_paragraph: bool,
    writer: *std.Io.Writer,
) !void {
    var lists: [6][]const diagnostic.Diagnostic = undefined;
    lists[0..5].* = artifact.stageDiagnostics();
    lists[5] = runtime_items;
    const tree = &artifact.parse.tree;
    const children = if (tree.nodeTag(tree.root) == .document) tree.extras(tree.root) else &.{};
    var renderer: Renderer = .{
        .workspace = workspace,
        .source = source,
        .source_file = source_file,
        .artifact = artifact,
        .lists = lists,
        .blocks = children,
        .html = true,
        .writer = writer,
    };
    try renderer.renderAttachment(attachment, if (scalar_as_paragraph) .reading else .display);
}

pub fn writeHtmlEscaped(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |byte| switch (byte) {
        '<' => try writer.writeAll("&lt;"),
        '>' => try writer.writeAll("&gt;"),
        '&' => try writer.writeAll("&amp;"),
        '"' => try writer.writeAll("&quot;"),
        else => try writer.writeByte(byte),
    };
}

/// Flattened text of a flow subtree: leaf labels in order. A code element's body is a string
/// leaf, so this recovers exactly the source the author wrote.
fn collectFlowText(
    nodes: []const render_protocol.Flow.Node,
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
) !void {
    for (nodes) |node| switch (node.content) {
        .leaf => |leaf| try out.appendSlice(allocator, leaf.label),
        .element => |element| try collectFlowText(element.children, allocator, out),
        .container => |container| try collectFlowText(container.children, allocator, out),
        .attachment => {},
    };
}

/// Escaped source with kiki-highlight token spans in the shared five-level `ki-hl-*` vocabulary.
/// `normal` runs stay bare text; an unknown language or highlighter failure degrades to plain.
pub fn writeHighlightedCode(
    writer: *std.Io.Writer,
    allocator: std.mem.Allocator,
    lang: []const u8,
    source: []const u8,
) !void {
    const decorations: []const kh.Decoration = kh.generate(allocator, lang, source) catch &.{};
    defer if (decorations.len > 0) allocator.free(decorations);
    var cursor: usize = 0;
    for (decorations) |decoration| {
        if (decoration.start > cursor) try writeHtmlEscaped(writer, source[cursor..decoration.start]);
        cursor = decoration.end;
        if (decoration.tag == .normal) {
            try writeHtmlEscaped(writer, source[decoration.start..decoration.end]);
            continue;
        }
        try writer.print("<span class=\"ki-hl-{s}\">", .{@tagName(decoration.tag)});
        try writeHtmlEscaped(writer, source[decoration.start..decoration.end]);
        try writer.writeAll("</span>");
    }
    if (cursor < source.len) try writeHtmlEscaped(writer, source[cursor..]);
}

pub const CellValue = output_mod.CellValue;
pub const committedCellValue = output_mod.committedCellValue;
const AttachmentContext = enum { display, reading, splice };

const Renderer = struct {
    workspace: *const workspace_mod.Workspace,
    source: []const u8,
    source_file: *const source_mod.Source,
    artifact: *const workspace_mod.Artifact,
    lists: [6][]const diagnostic.Diagnostic,
    blocks: []const u32,
    html: bool,
    append_link_targets: bool = true,
    heading_anchor: ?HeadingAnchor = null,
    writer: *std.Io.Writer,

    fn renderAttachment(self: *Renderer, attachment: output_mod.Attachment, context: AttachmentContext) !void {
        // A scalar one-leaf tree keeps its dedicated projection: framed display text from the
        // tree, unframed splice text from the metadata beside it.
        if (attachment.metadata.scalar) |scalar| {
            const display = attachment.scalarDisplay() orelse "";
            const text = if (context == .splice) scalar.plain else display;
            if (context == .reading) {
                if (scalar.ty == .string or scalar.ty == .email or scalar.ty == .url) {
                    try self.writer.writeAll("<p class=\"ki-status\">");
                    try writeHtmlEscaped(self.writer, scalar.plain);
                    try self.writer.writeAll("</p>\n");
                } else {
                    try self.writer.writeAll("<pre class=\"ki-value\">");
                    try writeHtmlEscaped(self.writer, display);
                    try self.writer.writeAll("</pre>\n");
                }
            } else if (self.html and context == .display) {
                try self.writer.writeAll("<pre class=\"ki-value\">");
                try writeHtmlEscaped(self.writer, text);
                try self.writer.writeAll("</pre>");
            } else if (self.html) {
                try writeHtmlEscaped(self.writer, text);
            } else {
                try self.writer.writeAll(text);
            }
            return;
        }
        switch (attachment.payload) {
            .table => |table| {
                if (self.html and context != .splice) {
                    try self.renderHtmlTable(table, "ki-table");
                    try self.writer.writeByte('\n');
                } else {
                    try self.renderTextTable(table);
                }
            },
            .block => |block| {
                if (self.html and context != .splice and block.kind == .chart) {
                    try self.writer.writeAll("<div class=\"ki-chart\">[chart]</div>\n");
                } else if (self.html and context == .display) {
                    try self.writer.writeAll("<pre class=\"ki-value\">");
                    try writeHtmlEscaped(self.writer, block.payload);
                    try self.writer.writeAll("</pre>");
                } else {
                    try self.writeText(block.payload);
                }
            },
            .flow => |flow| {
                if (self.html and context != .splice) try self.writer.writeAll("<div class=\"ki-out\">");
                try self.renderFlowNodes(flow.flow.nodes, flow.attachments);
                if (self.html and context != .splice) try self.writer.writeAll("</div>\n");
            },
        }
    }

    /// A table as the padded text grid the CLI and spliced prose read.
    fn renderTextTable(self: *Renderer, table: output_mod.TableValue) !void {
        var text: std.Io.Writer.Allocating = .init(self.workspace.allocator);
        defer text.deinit();
        try table_text.formatDisplayValue(
            &self.workspace.types,
            table.ty,
            obj_mod.intFromPtr(table.view.value),
            self.workspace.displayZoneFor(self.artifact.context),
            &text.writer,
        );
        try self.writeText(text.written());
    }

    /// A table as html: a header row of column labels, then one row per record, each cell the
    /// same text the grid shows. A number column is marked so it aligns to its end, as the
    /// grid's padding does. The wrapper scrolls a table wider than the page.
    fn renderHtmlTable(self: *Renderer, table: output_mod.TableValue, class: []const u8) !void {
        const types = &self.workspace.types;
        const view = table.view;
        const zone = self.workspace.displayZoneFor(self.artifact.context);
        const column_count = view.columnCount();
        try self.writer.print("<div class=\"{s}\"><table>", .{class});
        if (column_count > 0) {
            try self.writer.writeAll("<thead><tr>");
            for (0..column_count) |column| {
                try self.writer.writeAll(if (view.columnAlignsEnd(types, column)) "<th class=\"ki-num\">" else "<th>");
                try writeHtmlEscaped(self.writer, view.columnLabel(types, column));
                try self.writer.writeAll("</th>");
            }
            try self.writer.writeAll("</tr></thead>");
        }
        try self.writer.writeAll("<tbody>");
        var cell: std.Io.Writer.Allocating = .init(self.workspace.allocator);
        defer cell.deinit();
        for (0..view.rowCount()) |row| {
            try self.writer.writeAll("<tr>");
            for (0..column_count) |column| {
                try self.writer.writeAll(if (view.columnAlignsEnd(types, column)) "<td class=\"ki-num\">" else "<td>");
                try self.writeHtmlTableCell(&view, column, row, zone, &cell);
                try self.writer.writeAll("</td>");
            }
            try self.writer.writeAll("</tr>");
        }
        try self.writer.writeAll("</tbody></table></div>");
    }

    /// Formats a table cell for HTML output: strings unquoted, nulls empty, other values as text.
    fn writeHtmlTableCell(
        self: *Renderer,
        view: *const table_view.RuntimeTableView,
        column: usize,
        row: usize,
        zone: temporal_mod.Zone,
        scratch: *std.Io.Writer.Allocating,
    ) !void {
        const types = &self.workspace.types;
        const runtime_cell = view.cell(column, row) orelse return;
        if (runtime_cell.is_null) return;
        const ty = switch (types.get(runtime_cell.ty)) {
            .optional => |inner| inner,
            else => runtime_cell.ty,
        };
        switch (ty) {
            .string, .email, .url, .action => return writeHtmlEscaped(self.writer, obj_mod.seqString(runtime_cell.ref)),
            else => {},
        }
        scratch.clearRetainingCapacity();
        try value_format.formatRuntimeTableCell(types, view, column, row, zone, &scratch.writer);
        try writeHtmlEscaped(self.writer, scratch.written());
    }

    const FlowRenderError = std.mem.Allocator.Error || std.Io.Writer.Error || error{InvalidAttachmentReference};

    fn renderFlowNodes(
        self: *Renderer,
        nodes: []const render_protocol.Flow.Node,
        attachments: []const output_mod.NestedAttachment,
    ) FlowRenderError!void {
        if (!self.html) {
            return output_mod.writeFlowPlain(
                nodes,
                attachments,
                &self.workspace.types,
                self.workspace.displayZoneFor(self.artifact.context),
                .{ .mode = .document, .append_link_targets = self.append_link_targets },
                self.writer,
            );
        }
        for (nodes) |node| try self.renderHtmlFlowNode(node, attachments);
    }

    fn renderHtmlFlowNode(
        self: *Renderer,
        node: render_protocol.Flow.Node,
        attachments: []const output_mod.NestedAttachment,
    ) FlowRenderError!void {
        switch (node.content) {
            .container => |container| {
                try self.writer.print("<div class=\"ki-{s}\">", .{@tagName(container.kind)});
                for (container.children) |child| {
                    try self.writer.writeAll("<div class=\"ki-cell\">");
                    try self.renderHtmlFlowNode(child, attachments);
                    try self.writer.writeAll("</div>");
                }
                try self.writer.writeAll("</div>");
            },
            .element => |element| try self.renderHtmlFlowElement(element, attachments),
            .leaf => |leaf| try self.renderHtmlFlowLeaf(leaf, attachments),
            .attachment => |child_ref| {
                if (child_ref.index >= attachments.len) return error.InvalidAttachmentReference;
                try self.renderNestedAttachment(attachments[child_ref.index]);
            },
        }
    }

    fn renderHtmlFlowElement(
        self: *Renderer,
        element: render_protocol.Flow.Node.Element,
        attachments: []const output_mod.NestedAttachment,
    ) FlowRenderError!void {

        // Semantic code renders its flattened source through kiki-highlight: one `<code>` block,
        // token spans in the shared five-level ki-hl-* vocabulary, verbatim whitespace.
        if (element.kind == .code) {
            const allocator = self.workspace.allocator;
            var source: std.ArrayList(u8) = .empty;
            defer source.deinit(allocator);
            try collectFlowText(element.children, allocator, &source);
            try self.writer.writeAll("<code class=\"ki-code\">");
            try writeHighlightedCode(self.writer, allocator, element.parameter, source.items);
            try self.writer.writeAll("</code>");
            return;
        }

        const close_tag: []const u8 = switch (element.kind) {
            .none => blk: {
                if (element.tags.len == 0) break :blk "";
                try self.writer.writeAll("<span class=\"");
                try self.writeFlowTagClasses(element.tags);
                try self.writer.writeAll("\">");
                break :blk "</span>";
            },
            .bold => blk: {
                try self.writer.writeAll("<b>");
                break :blk "</b>";
            },
            .italic => blk: {
                try self.writer.writeAll("<i>");
                break :blk "</i>";
            },
            .code => unreachable,
            .backtick => blk: {
                try self.writer.writeAll("<code>");
                break :blk "</code>";
            },
            .dim => blk: {
                try self.writer.writeAll("<span class=\"dim\">");
                break :blk "</span>";
            },
            .underline => blk: {
                try self.writer.writeAll("<u>");
                break :blk "</u>";
            },
            .strikethrough => blk: {
                try self.writer.writeAll("<s>");
                break :blk "</s>";
            },
            .success, .warning, .danger, .info => blk: {
                try self.writer.print("<span class=\"ki-tone-{s}\">", .{@tagName(element.kind)});
                break :blk "</span>";
            },
            .link => blk: {
                try self.writer.writeAll("<a href=\"");
                try writeHtmlEscaped(self.writer, element.parameter);
                try self.writer.writeAll("\">");
                break :blk "</a>";
            },
            .bullet, .ordered => blk: {
                try self.writer.print("<div class=\"ki-{s}\">", .{@tagName(element.kind)});
                break :blk "</div>";
            },
            .heading => blk: {
                try self.writer.print("<h{d}>", .{@max(1, @min(element.level, 6))});
                break :blk "";
            },
            .callout => blk: {
                try self.writer.writeAll("<aside class=\"ki-callout");
                if (element.tags.len > 0) {
                    try self.writer.writeByte(' ');
                    try self.writeFlowTagClasses(element.tags);
                }
                try self.writer.writeAll("\">");
                break :blk "</aside>";
            },
            .field, .disabled => blk: {
                const is_disabled = element.kind == .disabled;
                try self.writer.writeAll(if (is_disabled) "<fieldset class=\"ki-disabled\" disabled>" else "<fieldset class=\"ki-field\">");
                if (element.parameter.len > 0) {
                    try self.writer.writeAll(if (is_disabled) "<legend class=\"ki-disabled-reason\">" else "<legend class=\"ki-field-label\">");
                    try writeHtmlEscaped(self.writer, element.parameter);
                    try self.writer.writeAll("</legend>");
                }
                break :blk "</fieldset>";
            },
            .confirm => blk: {
                try self.writer.writeAll("<div class=\"ki-confirm\" data-confirm=\"");
                try writeHtmlEscaped(self.writer, element.parameter);
                try self.writer.writeAll("\">");
                break :blk "</div>";
            },
            .image => blk: {
                try self.writer.writeAll("<figure><img src=\"");
                try writeHtmlEscaped(self.writer, element.parameter);
                try self.writer.writeAll("\"><figcaption>");
                break :blk "</figcaption></figure>";
            },
        };
        for (element.children) |child| try self.renderHtmlFlowNode(child, attachments);
        if (element.kind == .heading) {
            try self.writer.print("</h{d}>", .{@max(1, @min(element.level, 6))});
        } else if (close_tag.len > 0) {
            try self.writer.writeAll(close_tag);
        }
    }

    fn renderHtmlFlowLeaf(
        self: *Renderer,
        leaf: render_protocol.Flow.Leaf,
        attachments: []const output_mod.NestedAttachment,
    ) FlowRenderError!void {
        const binding_key: []const u8 = switch (leaf.binding) {
            .none => "",
            .runtime => |binding| binding.key,
            .source => |binding| binding.key,
            .host => |binding| binding.key,
        };
        switch (leaf.kind) {
            .status => {
                if (leaf.tone != .plain) try self.writer.print("<span class=\"ki-{s}\">", .{@tagName(leaf.tone)});
                try writeHtmlEscaped(self.writer, leaf.label);
                if (leaf.tone != .plain) try self.writer.writeAll("</span>");
            },
            .button, .task => {
                try self.writer.writeAll("<button class=\"ki-button\"");
                if (leaf.action == .runtime) try self.writer.print(" data-cell=\"{x}\" data-action=\"{d}\"", .{
                    leaf.action.runtime.producer,
                    leaf.action.runtime.action,
                });
                try self.writer.writeAll(">");
                try writeHtmlEscaped(self.writer, leaf.label);
                try self.writer.writeAll("</button>");
            },
            .input, .message, .date => {
                try self.writer.print("<input type=\"{s}\" class=\"ki-input\"", .{if (leaf.kind == .date) "date" else "text"});
                try self.writeFlowBinding(binding_key);
                if (leaf.tone == .invalid) try self.writer.writeAll(" aria-invalid=\"true\"");
                try self.writer.writeAll(" value=\"");
                try writeHtmlEscaped(self.writer, leaf.label);
                try self.writer.writeAll("\">");
            },
            .area => {
                try self.writer.writeAll("<textarea class=\"ki-input ki-area\"");
                try self.writeFlowBinding(binding_key);
                if (leaf.tone == .invalid) try self.writer.writeAll(" aria-invalid=\"true\"");
                try self.writer.writeAll(">");
                try writeHtmlEscaped(self.writer, leaf.label);
                try self.writer.writeAll("</textarea>");
            },
            .toggle => {
                try self.writer.writeAll("<input type=\"checkbox\" class=\"ki-toggle\"");
                try self.writeFlowBinding(binding_key);
                if (leaf.tone == .invalid) try self.writer.writeAll(" aria-invalid=\"true\"");
                if (std.mem.eql(u8, leaf.label, "true")) try self.writer.writeAll(" checked");
                try self.writer.writeAll(">");
            },
            .choice => {
                try self.writer.writeAll("<select class=\"ki-select\"");
                try self.writeFlowBinding(binding_key);
                if (leaf.tone == .invalid) try self.writer.writeAll(" aria-invalid=\"true\"");
                try self.writer.writeAll(">");
                var options = leaf.typedDetail().choice.iterator();
                while (options.next()) |opt| {
                    try self.writer.writeAll("<option");
                    if (!std.mem.eql(u8, opt.value, opt.label)) {
                        try self.writer.writeAll(" value=\"");
                        try writeHtmlEscaped(self.writer, opt.value);
                        try self.writer.writeByte('"');
                    }
                    if (std.mem.eql(u8, opt.value, leaf.label)) try self.writer.writeAll(" selected");
                    try self.writer.writeAll(">");
                    try writeHtmlEscaped(self.writer, opt.label);
                    try self.writer.writeAll("</option>");
                }
                try self.writer.writeAll("</select>");
            },
            .slider => {
                const slider = leaf.typedDetail().slider;
                try self.writer.writeAll("<input type=\"range\" class=\"ki-slider\"");
                try self.writeFlowBinding(binding_key);
                if (leaf.tone == .invalid) try self.writer.writeAll(" aria-invalid=\"true\"");
                try self.writer.writeAll(" min=\"");
                try writeHtmlEscaped(self.writer, slider.min);
                try self.writer.writeAll("\" max=\"");
                try writeHtmlEscaped(self.writer, slider.max);
                try self.writer.writeAll("\" step=\"");
                try writeHtmlEscaped(self.writer, slider.step);
                try self.writer.writeAll("\" value=\"");
                try writeHtmlEscaped(self.writer, leaf.label);
                try self.writer.writeAll("\">");
            },
        }
        if (leaf.feedback.len > 0) {
            try self.writer.writeAll("<div class=\"ki-feedback\">");
            try self.renderFlowNodes(leaf.feedback, attachments);
            try self.writer.writeAll("</div>");
        }
    }

    fn renderNestedAttachment(self: *Renderer, attachment: output_mod.NestedAttachment) !void {
        switch (attachment.payload) {
            .table => |table| {
                if (self.html) {
                    try self.renderHtmlTable(table, "ki-table ki-nested-table");
                } else {
                    try self.renderTextTable(table);
                }
            },
            .block => |block| {
                if (block.kind == .chart) {
                    try self.writer.writeAll(if (self.html) "<div class=\"ki-chart\">[chart]</div>" else "[chart]");
                } else {
                    try self.writeText(block.payload);
                }
            },
        }
    }

    fn emitInlines(self: *Renderer, line: layout.Line) !void {
        for (line.inlines) |inl| {
            switch (inl.kind) {
                .escape => if (!try self.renderInlineValue(inl.atom)) {
                    if (self.html)
                        try self.writeSpanText(self.source[inl.start..inl.end])
                    else
                        try self.writer.writeAll(self.source[inl.start..inl.end]);
                },
                .text, .escaped => try self.writeSpanText(self.source[inl.start..inl.end]),
                .code => {
                    try self.writer.writeAll(if (self.html) "<code>" else "`");
                    try self.writeSpanText(self.source[inl.start + 1 .. inl.end - 1]);
                    try self.writer.writeAll(if (self.html) "</code>" else "`");
                },
            }
        }
    }

    fn writeFlowBinding(self: *Renderer, key: []const u8) !void {
        if (key.len == 0) return;
        try self.writer.writeAll(" data-param=\"");
        try writeHtmlEscaped(self.writer, key);
        try self.writer.writeByte('"');
    }

    fn writeFlowTagClasses(self: *Renderer, tags: []const u8) !void {
        var it = std.mem.tokenizeScalar(u8, tags, ' ');
        var first = true;
        while (it.next()) |tag| {
            if (!first) try self.writer.writeByte(' ');
            first = false;
            try self.writer.writeAll("ki-t-");
            try writeHtmlEscaped(self.writer, tag);
        }
    }

    /// Splices the value of the cell identified by an inline escape's atom. Returns false when no
    /// valid value exists so prose rendering can preserve the authored escape source.
    fn renderInlineValue(self: *Renderer, atom: source_mod.Atom) !bool {
        const id: cell_mod.CellId = .{ .module = self.artifact.module, .atom = atom };
        const cell = self.artifact.cellById(id) orelse return false;
        var attachment = (try output_mod.buildCell(
            self.workspace.allocator,
            self.workspace,
            self.source,
            self.source_file,
            self.artifact,
            cell,
            .{},
        )) orelse return false;
        defer attachment.deinit(self.workspace.allocator);
        try self.renderAttachment(attachment, .splice);
        return true;
    }

    /// Writes prose text, HTML-escaping when the backend is html.
    fn writeText(self: *Renderer, text: []const u8) !void {
        if (self.html) return writeHtmlEscaped(self.writer, text);
        try self.writer.writeAll(text);
    }

    /// Writes authored span text, dropping the escape backslash from `\\(` and from an escaped
    /// mention (`\@name`). A lone `\(` never appears here because the parser already lifted live
    /// inline code out of the span.
    fn writeSpanText(self: *Renderer, text: []const u8) !void {
        var i: usize = 0;
        var run_start: usize = 0;
        while (i < text.len) {
            if (text[i] == '\\' and i + 2 < text.len and text[i + 1] == '\\' and text[i + 2] == '(') {
                try self.writeText(text[run_start..i]);
                try self.writeText("\\");
                i += 2;
                run_start = i;
            } else if (text[i] == '\\' and i + 2 < text.len and text[i + 1] == '@' and
                std.ascii.isAlphabetic(text[i + 2]))
            {
                try self.writeText(text[run_start..i]);
                i += 1;
                run_start = i;
            } else {
                i += 1;
            }
        }
        try self.writeText(text[run_start..]);
    }

    /// Writes every diagnostic pinned inside the given document child; null collects the
    /// ones that resolve to no block, rendered at the top of the document.
    fn renderDiagnostics(self: *Renderer, target: ?usize) !void {
        const ctx = self.workspace.diagnosticContext();
        for (self.lists) |list| {
            for (list) |item| {
                if (try self.artifact.diagnosticClaimedByExpectation(self.source_file, item)) continue;
                if (!std.meta.eql(try self.blockIndexFor(item), target)) continue;
                try diagnostic.formatMessage(item, ctx, self.writer);
                try self.writer.writeByte('\n');
                if (item.note) |note| try self.writer.print("note: {s}\n", .{note.message});
            }
        }
    }

    fn blockIndexFor(self: *Renderer, item: diagnostic.Diagnostic) !?usize {
        const tree = &self.artifact.parse.tree;
        const range = (try diagnostic.resolveRange(item.location, self.source_file, tree)) orelse return null;
        const doc = if (range.module != module_mod.none) range.module else item.owner.module;
        if (doc != self.artifact.module) return null;
        for (self.blocks, 0..) |child, index| {
            const node = tree.node(child);
            if (node.tag != .block) continue;
            if (range.start >= tree.nodeStart(child) and range.start <= tree.nodeEnd(child)) return index;
        }
        return null;
    }
};
