//! Producer-owned evaluated output attachments.
//!
//! This is the only runtime-value classification and ViewObject-to-Flow walk. Editor adapters,
//! static renderers, and runners consume `Attachment`; none should inspect runtime view objects or
//! invent a second output union.

const std = @import("std");
const render = @import("kiki_render");
const cell_mod = @import("../compiler/cell.zig");
const check = @import("../compiler/check.zig");
const source_mod = @import("../base/source.zig");
const type_table = @import("../runtime/type_table.zig");
const value_format = @import("../runtime/value_format.zig");
const table_text = @import("table_text.zig");
const workspace_mod = @import("../workspace/workspace.zig");
const obj = @import("../runtime/object.zig");
const table_view = @import("../runtime/table_view.zig");
const decimal = @import("../runtime/decimal.zig");
const temporal = @import("../runtime/temporal.zig");
const presentation = @import("kiki_presentation");
const typed = @import("../ir/typed.zig");

const Allocator = std.mem.Allocator;
const Cell = cell_mod.Cell;
const CellId = cell_mod.CellId;
const Source = source_mod.Source;
const Workspace = workspace_mod.Workspace;
const Artifact = workspace_mod.Artifact;
const Flow = render.Flow;
const RuntimeTableView = table_view.RuntimeTableView;

pub const TableValue = struct {
    ty: type_table.TypeId,
    view: RuntimeTableView,
};

pub const Block = struct {
    kind: Kind,
    payload: []const u8,

    pub const Kind = enum(u8) {
        chart,
    };
};

/// Auxiliary semantic facts that do not alter the Kiki value.
pub const Metadata = struct {
    // Present when the value is a scalar rendered as a one-leaf tree: the logical type and the
    // unframed text used when the value splices into prose or a passive HTML element. The framed
    // display text lives in the tree itself. A scalar tree does not own its cell's face.
    scalar: ?ScalarProjection = null,

    pub const ScalarProjection = struct {
        ty: type_table.TypeId,
        plain: []const u8,
    };
};

/// A table or block nested inside one Flow tree. It carries the same identity, freshness, and
/// payload type as a top-level attachment without recursively allowing another Flow owner.
pub const NestedAttachment = struct {
    cell_id: CellId,
    value_revision: u64,
    freshness: render.Freshness,
    payload: Payload,

    pub const Payload = union(enum) {
        table: TableValue,
        block: Block,
    };

    pub fn deinit(self: *NestedAttachment, allocator: Allocator) void {
        switch (self.payload) {
            .table => |table| table.view.release(allocator),
            .block => |block| allocator.free(block.payload),
        }
        self.* = undefined;
    }

    pub fn clone(self: NestedAttachment, allocator: Allocator) !NestedAttachment {
        const payload: Payload = switch (self.payload) {
            .table => |table| blk: {
                table.view.retain();
                break :blk .{ .table = table };
            },
            .block => |block| .{ .block = .{
                .kind = block.kind,
                .payload = try allocator.dupe(u8, block.payload),
            } },
        };
        return .{
            .cell_id = self.cell_id,
            .value_revision = self.value_revision,
            .freshness = self.freshness,
            .payload = payload,
        };
    }

    pub fn eql(a: NestedAttachment, b: NestedAttachment) bool {
        if (!std.meta.eql(a.cell_id, b.cell_id) or a.value_revision != b.value_revision or
            a.freshness != b.freshness) return false;
        return switch (a.payload) {
            .table => |left| b.payload == .table and left.ty == b.payload.table.ty and
                left.view.row_type == b.payload.table.view.row_type and left.view.value == b.payload.table.view.value and
                left.view.face == b.payload.table.view.face and std.mem.eql(u8, left.view.faceColumn(), b.payload.table.view.faceColumn()),
            .block => |left| b.payload == .block and left.kind == b.payload.block.kind and
                std.mem.eql(u8, left.payload, b.payload.block.payload),
        };
    }
};

pub const FlowValue = struct {
    flow: Flow,
    attachments: []NestedAttachment = &.{},

    pub fn deinit(self: *FlowValue, allocator: Allocator) void {
        self.flow.deinit(allocator);
        for (self.attachments) |*attachment| attachment.deinit(allocator);
        allocator.free(self.attachments);
        self.* = undefined;
    }

    pub fn clone(self: FlowValue, allocator: Allocator) !FlowValue {
        var flow = try self.flow.clone(allocator);
        errdefer flow.deinit(allocator);
        const attachments = try allocator.alloc(NestedAttachment, self.attachments.len);
        var built: usize = 0;
        errdefer {
            for (attachments[0..built]) |*attachment| attachment.deinit(allocator);
            allocator.free(attachments);
        }
        for (self.attachments, 0..) |attachment, index| {
            attachments[index] = try attachment.clone(allocator);
            built += 1;
        }
        return .{ .flow = flow, .attachments = attachments };
    }

    pub fn eql(a: FlowValue, b: FlowValue) bool {
        if (a.flow.version != b.flow.version or !Flow.nodesEql(a.flow.nodes, b.flow.nodes) or
            a.attachments.len != b.attachments.len) return false;
        for (a.attachments, b.attachments) |left, right| {
            if (!NestedAttachment.eql(left, right)) return false;
        }
        return true;
    }

    pub fn fingerprint(self: FlowValue, base: u64) u64 {
        var hasher = std.hash.Wyhash.init(self.flow.fingerprint(base));
        for (self.attachments) |attachment| {
            hasher.update(std.mem.asBytes(&attachment.cell_id));
            hasher.update(std.mem.asBytes(&attachment.value_revision));
            hasher.update(&.{@backingInt(attachment.freshness)});
            switch (attachment.payload) {
                .table => |table| {
                    hasher.update(&.{0});
                    hasher.update(std.mem.asBytes(&table.ty));
                    hasher.update(std.mem.asBytes(&table.view.row_type));
                },
                .block => |block| {
                    hasher.update(&.{ 1, @backingInt(block.kind) });
                    hasher.update(block.payload);
                },
            }
        }
        return hasher.final();
    }

    pub fn writePlain(
        self: FlowValue,
        types: *const type_table.Table,
        zone: temporal.Zone,
        writer: *std.Io.Writer,
    ) !void {
        return writeFlowPlain(self.flow.nodes, self.attachments, types, zone, .{}, writer);
    }
};

pub const PlainFlowOptions = struct {
    /// `.compact` flattens wrapper elements for inline splices and plain-text summaries;
    /// `.document` preserves field labels, disabled reasons, control formatting, and feedback
    /// for document text rendering.
    mode: enum { compact, document } = .compact,
    append_link_targets: bool = false,
};

/// Single plain-text renderer for `Flow` trees, shared by `FlowValue.writePlain` and
/// `render/render.zig`'s text backend.
pub fn writeFlowPlain(
    nodes: []const Flow.Node,
    attachments: []const NestedAttachment,
    types: *const type_table.Table,
    zone: temporal.Zone,
    options: PlainFlowOptions,
    writer: *std.Io.Writer,
) (std.mem.Allocator.Error || std.Io.Writer.Error || error{InvalidAttachmentReference})!void {
    for (nodes, 0..) |node, index| {
        if (index > 0) try writer.writeByte('\n');
        switch (node.content) {
            .container => |container| for (container.children, 0..) |child, child_index| {
                if (child_index > 0) try writer.writeAll(if (container.kind == .row) " " else "\n");
                try writeFlowPlain(&.{child}, attachments, types, zone, options, writer);
            },
            .element => |element| {
                if (options.mode == .compact) {
                    for (element.children) |child| try writeFlowPlain(&.{child}, attachments, types, zone, options, writer);
                } else switch (element.kind) {
                    .field => {
                        if (element.parameter.len > 0) {
                            try writer.writeAll(element.parameter);
                            try writer.writeAll(": ");
                        }
                        for (element.children, 0..) |child, child_index| {
                            if (child_index > 0) try writer.writeAll(" — ");
                            try writeFlowPlain(&.{child}, attachments, types, zone, options, writer);
                        }
                    },
                    .disabled => {
                        for (element.children) |child| try writeFlowPlain(&.{child}, attachments, types, zone, options, writer);
                        if (element.parameter.len > 0) {
                            try writer.writeAll(" (disabled: ");
                            try writer.writeAll(element.parameter);
                            try writer.writeByte(')');
                        }
                    },
                    .image, .link => {
                        for (element.children) |child| try writeFlowPlain(&.{child}, attachments, types, zone, options, writer);
                        if (options.append_link_targets and element.parameter.len > 0) {
                            try writer.print(" ({s})", .{element.parameter});
                        }
                    },
                    else => for (element.children) |child| try writeFlowPlain(&.{child}, attachments, types, zone, options, writer),
                }
            },
            .leaf => |leaf| {
                switch (leaf.kind) {
                    .button => {
                        try writer.writeAll("[button ");
                        try writer.writeAll(leaf.label);
                        try writer.writeByte(']');
                    },
                    .task => try writer.writeAll("[task]"),
                    .toggle => if (options.mode == .document)
                        try presentation.writeCheck(std.mem.eql(u8, leaf.label, "true"), writer)
                    else
                        try writer.writeAll(leaf.label),
                    .choice => if (options.mode == .document) switch (leaf.typedDetail()) {
                        .choice => |c| try writer.writeAll(c.displayLabel(leaf.label)),
                        else => try writer.writeAll(leaf.label),
                    } else try writer.writeAll(leaf.label),
                    else => try writer.writeAll(leaf.label),
                }
                if (options.mode == .document and leaf.feedback.len > 0) {
                    try writer.writeByte('\n');
                    try writeFlowPlain(leaf.feedback, attachments, types, zone, options, writer);
                }
            },
            .attachment => |child_ref| {
                if (child_ref.index >= attachments.len) return error.InvalidAttachmentReference;
                switch (attachments[child_ref.index].payload) {
                    .table => |table| try table_text.formatDisplayValue(
                        types,
                        table.ty,
                        obj.intFromPtr(table.view.value),
                        zone,
                        writer,
                    ),
                    .block => |block| if (block.kind == .chart)
                        try writer.writeAll("[chart]")
                    else
                        try writer.writeAll(block.payload),
                }
            },
        }
    }
}

pub const CellValue = struct {
    ty: typed.TypeId,
    value: u64,
};

/// The committed value of the cell a prose escape or prose item references, with its type.
/// Null when the cell is absent, valueless (none/void), or not yet committed: every prose
/// backend treats those alike by preserving the authored source instead.
pub fn committedCellValue(
    workspace: *const Workspace,
    artifact: *const Artifact,
    id: CellId,
) ?CellValue {
    const cell = artifact.cellById(id) orelse return null;
    if (cell.ty == .none or cell.ty == .void) return null;
    const value = workspace.cellValue(id) orelse return null;
    return .{ .ty = cell.ty, .value = value };
}

pub const Attachment = struct {
    cell_id: CellId,
    value_revision: u64,
    freshness: render.Freshness,
    payload: Payload,
    metadata: Metadata = .{},

    pub const Payload = union(enum) {
        table: TableValue,
        block: Block,
        flow: FlowValue,
    };

    pub fn deinit(self: *Attachment, allocator: Allocator) void {
        freePayload(allocator, self.payload);
        if (self.metadata.scalar) |value| allocator.free(value.plain);
        self.* = undefined;
    }

    pub fn clone(self: Attachment, allocator: Allocator) !Attachment {
        const scalar: ?Metadata.ScalarProjection = if (self.metadata.scalar) |value| .{
            .ty = value.ty,
            .plain = try allocator.dupe(u8, value.plain),
        } else null;
        errdefer if (scalar) |value| allocator.free(value.plain);
        return .{
            .cell_id = self.cell_id,
            .value_revision = self.value_revision,
            .freshness = self.freshness,
            .payload = try clonePayload(allocator, self.payload),
            .metadata = .{ .scalar = scalar },
        };
    }

    pub fn eql(a: Attachment, b: Attachment) bool {
        if (!std.meta.eql(a.cell_id, b.cell_id) or a.value_revision != b.value_revision or
            a.freshness != b.freshness or (a.metadata.scalar == null) != (b.metadata.scalar == null)) return false;
        if (a.metadata.scalar) |left| {
            const right = b.metadata.scalar.?;
            if (left.ty != right.ty or !std.mem.eql(u8, left.plain, right.plain)) return false;
        }
        return switch (a.payload) {
            .table => |left| b.payload == .table and left.ty == b.payload.table.ty and
                left.view.row_type == b.payload.table.view.row_type and left.view.value == b.payload.table.view.value and
                left.view.face == b.payload.table.view.face and std.mem.eql(u8, left.view.faceColumn(), b.payload.table.view.faceColumn()),
            .block => |left| b.payload == .block and left.kind == b.payload.block.kind and
                std.mem.eql(u8, left.payload, b.payload.block.payload),
            .flow => |left| b.payload == .flow and FlowValue.eql(left, b.payload.flow),
        };
    }

    pub fn hasFace(self: Attachment) bool {
        return self.payload == .flow and self.metadata.scalar == null;
    }

    /// The framed display text of a scalar one-leaf tree, under the element its style paints if
    /// it has one; null for every other value shape.
    pub fn scalarDisplay(self: Attachment) ?[]const u8 {
        if (self.metadata.scalar == null or self.payload != .flow) return null;
        var nodes = self.payload.flow.flow.nodes;
        if (nodes.len == 1 and nodes[0].content == .element) nodes = nodes[0].content.element.children;
        if (nodes.len != 1 or nodes[0].content != .leaf) return null;
        return nodes[0].content.leaf.label;
    }
};

/// Returns the single leaf for attachments that fit inline in a source/text row. Structural
/// wrappers (`field`, `confirm`, card, containers) stay as Flow layout rather than unwrapping.
pub fn compactRootLeaf(attachment: *const Attachment) ?*const Flow.Leaf {
    if (attachment.payload != .flow) return null;
    const nodes = attachment.payload.flow.flow.nodes;
    if (nodes.len != 1 or nodes[0].content != .leaf) return null;
    const leaf = &nodes[0].content.leaf;
    // Feedback is additional authored UI (status lines or a parked stdin field), even though it
    // hangs from the action leaf in the wire tree. It needs the comfortable Flow layout.
    if (leaf.feedback.len > 0) return null;
    return switch (leaf.kind) {
        .input, .area, .toggle, .choice, .slider, .date, .button, .task => leaf,
        .status, .message => null,
    };
}

fn freePayload(allocator: Allocator, payload: Attachment.Payload) void {
    switch (payload) {
        .table => |table| table.view.release(allocator),
        .block => |block| allocator.free(block.payload),
        .flow => |flow| {
            var owned = flow;
            owned.deinit(allocator);
        },
    }
}

fn clonePayload(allocator: Allocator, payload: Attachment.Payload) !Attachment.Payload {
    return switch (payload) {
        .table => |table| blk: {
            table.view.retain();
            break :blk .{ .table = table };
        },
        .block => |block| .{ .block = .{
            .kind = block.kind,
            .payload = try allocator.dupe(u8, block.payload),
        } },
        .flow => |flow| .{ .flow = try flow.clone(allocator) },
    };
}

pub const BuildOptions = struct {
    /// The action whose feedback is visible in this host. It remains host selection state; the
    /// feedback nodes themselves are producer semantics.
    feedback: ?render.ActionRef = null,
};

/// Build the semantic attachment for one committed cell value. Placement policy (source/value/
/// show/hide, direct-literal suppression) belongs to the consuming document host.
pub fn buildCell(
    allocator: Allocator,
    workspace: *const Workspace,
    source: []const u8,
    source_file: *const Source,
    artifact: *const Artifact,
    cell: Cell,
    options: BuildOptions,
) !?Attachment {
    if (cell.status != .ok) return null;
    if (cell.kind != .expr and cell.kind != .splice) return null;
    const cell_view = workspace.cellView(cell.id) orelse return null;
    const value = cell_view.value orelse return null;
    var presented_cell = cell;
    // A binding cell evaluates as a void statement, but its authored face is the value bound by
    // that statement. Output/projection must use the checked def type or a named button degrades
    // into a formatted pointer while anonymous expressions render correctly.
    presented_cell.ty = cellValueType(artifact, cell);
    return try buildValue(
        allocator,
        workspace,
        source,
        source_file,
        artifact,
        presented_cell,
        cell_view.version,
        freshnessOf(cell_view.state),
        value,
        options,
    );
}

/// The logical value a cell presents. Expression cells already carry it directly; binding cells
/// carry the statement's `.void` type and recover the bound value type from `CheckedMetadata`.
pub fn cellValueType(artifact: *const Artifact, cell: Cell) typed.TypeId {
    if (!cell.isDef()) return cell.ty;
    const checked = if (artifact.check) |*value| value else return cell.ty;
    const def = checked.metadata.defBySymbol(checked.defs.items, cell.name) orelse return cell.ty;
    return def.ty;
}

/// Whether the cell's value is prose under `rich-text`: a block the document keeps standing as
/// its own editing surface in every view.
pub fn cellIsRichText(workspace: *const Workspace, artifact: *const Artifact, cell: Cell) bool {
    _ = workspace;
    const checked = if (artifact.check) |*value| value else return false;
    const decorated = checked.metadata.decoratedControlFor(cell.id.atom) orelse return false;
    return decorated.spec.control == .rich_text;
}

pub fn buildValue(
    allocator: Allocator,
    workspace: *const Workspace,
    source: []const u8,
    source_file: *const Source,
    artifact: *const Artifact,
    cell: Cell,
    revision: u64,
    freshness: render.Freshness,
    value: u64,
    options: BuildOptions,
) !Attachment {
    _ = source_file;
    if (widgetParamDef(workspace, artifact, cell)) |def| {
        const decorated = paramDecoratedControl(workspace, artifact, cell);
        var flow = try flowFromParamDef(allocator, workspace, artifact, def, cell.id, revision, value, decorated, "", "");
        const version = flow.fingerprint(revision);
        flow.flow.version = version;
        return .{ .cell_id = cell.id, .value_revision = version, .freshness = freshness, .payload = .{ .flow = flow } };
    }
    if (try flowFromValue(allocator, workspace, source, artifact, cell, revision, freshness, value, options)) |flow_value| {
        var flow = flow_value;
        const version = flow.fingerprint(revision);
        flow.flow.version = version;
        return .{ .cell_id = cell.id, .value_revision = version, .freshness = freshness, .payload = .{ .flow = flow } };
    }
    if (cell.ty == .chart) {
        const chart = obj.ptrFromInt(*obj.StringObject, value).asSlice();
        return .{
            .cell_id = cell.id,
            .value_revision = revision,
            .freshness = freshness,
            .payload = .{ .block = .{ .kind = .chart, .payload = try allocator.dupe(u8, chart) } },
        };
    }
    if (RuntimeTableView.init(&workspace.types, cell.ty, value)) |raw_table| {
        const table = raw_table.withLedger(workspace.runtime.scheduler.ledger);
        table.retain();
        return .{
            .cell_id = cell.id,
            .value_revision = revision,
            .freshness = freshness,
            .payload = .{ .table = .{ .ty = table.table_ty, .view = table } },
        };
    }

    // A control decorator over a writable literal is a live source seat: the flow leaf's
    // binding carries the literal's atom, and interaction plans a one-atom source edit.
    if (sourceSeatControl(workspace, artifact, cell)) |seated| {
        if (try flowFromSourceSeat(allocator, workspace, artifact, cell, revision, value, seated, "", "")) |built_flow| {
            var flow = built_flow;
            const version = flow.fingerprint(revision);
            flow.flow.version = version;
            // No scalar metadata: the control IS the cell's face (hasFace), replacing source
            // at rest exactly like a state control; the caret reveals canonical source.
            return .{
                .cell_id = cell.id,
                .value_revision = version,
                .freshness = freshness,
                .payload = .{ .flow = flow },
            };
        }
    }

    // A scalar becomes a single-leaf tree; the unframed splice text is stored alongside as metadata.
    const static_format = cellPresentation(workspace, artifact, cell.id);
    const zone = workspace.displayZoneFor(artifact.context);
    const display = if (static_format) |format|
        try formatPresentedAlloc(allocator, workspace, cell.ty, value, format, zone)
    else
        try value_format.formatValueAlloc(&workspace.types, allocator, cell.ty, value, zone);
    errdefer allocator.free(display);
    const plain = if (static_format) |format|
        try formatPresentedAlloc(allocator, workspace, cell.ty, value, format, zone)
    else
        try value_format.formatPlainAlloc(&workspace.types, allocator, cell.ty, value, zone);
    errdefer allocator.free(plain);
    const nodes = try allocator.alloc(Flow.Node, 1);
    nodes[0] = .{ .content = .{ .leaf = .{ .kind = .status, .label = display } } };
    var flow: FlowValue = .{ .flow = .{ .nodes = nodes } };
    const version = flow.fingerprint(revision);
    flow.flow.version = version;
    return .{
        .cell_id = cell.id,
        .value_revision = version,
        .freshness = freshness,
        .payload = .{ .flow = flow },
        .metadata = .{ .scalar = .{ .ty = cell.ty, .plain = plain } },
    };
}

/// The flow control a seated decoration renders, gated on the element type its submit codec
/// can parse. Null keeps the passive resting face.
fn seatLeafKind(types: *const type_table.Table, control: presentation.Control, elem: typed.TypeId) ?Flow.Leaf.Kind {
    const ty = types.unfolded(elem);
    return switch (control) {
        .toggle => if (ty == .bool) .toggle else null,
        .date_picker => if (ty == .date) .date else null,
        .slider => switch (ty) {
            .int, .float, .decimal => .slider,
            else => null,
        },
        .choice => if (value_format.isChoiceAdmissible(types, ty)) .choice else null,
        .text => if (ty == .string) .input else null,
        .long_text => if (ty == .string) .area else null,
        else => null,
    };
}

/// The seat-bearing control decoration of a non-param cell: `> done = toggle false` and a bare
/// `> toggle false` both seat their literal; a param def's decoration belongs to its face and a
/// computed operand has no seat.
pub fn sourceSeatControl(
    workspace: *const Workspace,
    artifact: *const Artifact,
    cell: Cell,
) ?check.DecoratedControl {
    if (widgetParamDef(workspace, artifact, cell) != null) return null;
    const decorated = paramDecoratedControl(workspace, artifact, cell) orelse return null;
    if (decorated.seat == null) return null;
    return switch (decorated.spec.control) {
        .toggle, .date_picker, .slider, .choice, .text, .long_text => decorated,
        else => null,
    };
}

/// The submit element type of a seated cell, for the editor's seat-edit planning. Null when
/// the cell has no interactive seat.
pub fn sourceSeatElem(
    workspace: *const Workspace,
    artifact: *const Artifact,
    cell: Cell,
) ?typed.TypeId {
    const seated = sourceSeatControl(workspace, artifact, cell) orelse return null;
    const elem = cellValueType(artifact, cell);
    if (seatLeafKind(&workspace.types, seated.spec.control, elem) == null) return null;
    return elem;
}

/// Whether a submitted text is admissible at the cell's seat. A choice seat accepts only its
/// static options: the same membership rule choice columns enforce on grid writeback; every
/// other control validates through its element codec when the edit is planned.
pub fn sourceSeatAccepts(
    workspace: *const Workspace,
    artifact: *const Artifact,
    cell: Cell,
    text: []const u8,
) bool {
    const seated = sourceSeatControl(workspace, artifact, cell) orelse return false;
    if (seated.spec.control != .choice) return true;
    const elem = cellValueType(artifact, cell);
    const candidate = if (workspace.types.unfolded(elem) == .string) text else std.mem.trim(u8, text, " \t");
    return value_format.choiceOptionsContain(&workspace.types, elem, seated.options(&workspace.symbols), candidate);
}

pub fn freshnessOf(state: workspace_mod.CellView.State) render.Freshness {
    return switch (state) {
        .fresh => .fresh,
        .stale => .stale,
        .running => .running,
        .blocked => .blocked,
        .failed => .failed,
    };
}

pub fn widgetParamDef(workspace: *const Workspace, artifact: *const Artifact, cell: Cell) ?check.CheckedDef {
    if (!cell.isDef()) return null;
    const checked = if (artifact.check) |*value| value else return null;
    const def = checked.metadata.defBySymbol(checked.defs.items, cell.name) orelse return null;
    if (def.param_elem == .none) return null;
    const value = workspace.cellValue(cell.id) orelse return null;
    _ = value_format.runtimeWidgetView(value) orelse return null;
    // A state is visible when a control on its default gives it one (`state (toggle false)`), or
    // when its element type infers one: the writable-seat rule. An explicit `plain`, or an
    // element no submit codec can parse, keeps it an invisible knob.
    if (paramDecoratedControl(workspace, artifact, cell)) |decorated| {
        switch (decorated.spec.control) {
            .none => return null,
            .inferred => if (!inferredParamFace(def.param_elem)) return null,
            else => {},
        }
    } else if (!inferredParamFace(def.param_elem)) return null;
    return def;
}

/// Element types whose inferred state face has a working submit codec; everything else stays
/// an invisible knob unless a decorator seats a control explicitly.
fn inferredParamFace(elem: typed.TypeId) bool {
    return switch (elem) {
        .bool, .int, .float, .decimal, .date, .string, .email, .url => true,
        else => false,
    };
}

fn paramDecoratedControl(
    workspace: *const Workspace,
    artifact: *const Artifact,
    cell: Cell,
) ?check.DecoratedControl {
    _ = workspace;
    const checked = if (artifact.check) |*value| value else return null;
    return checked.metadata.decoratedControlFor(cell.id.atom);
}

pub fn isTaskCell(workspace: *const Workspace, artifact: *const Artifact, cell: Cell) bool {
    if (workspace.types.isTask(cell.ty)) return true;
    if (!cell.isDef()) return false;
    const checked = if (artifact.check) |*value| value else return false;
    const def = checked.metadata.defBySymbol(checked.defs.items, cell.name) orelse return false;
    return workspace.types.isTask(def.ty);
}

fn flowFromValue(
    allocator: Allocator,
    workspace: *const Workspace,
    source: []const u8,
    artifact: *const Artifact,
    cell: Cell,
    revision: u64,
    freshness: render.Freshness,
    value: u64,
    options: BuildOptions,
) !?FlowValue {
    var builder: FlowBuilder = .{
        .allocator = allocator,
        .workspace = workspace,
        .source = source,
        .artifact = artifact,
        .feedback = options.feedback,
        .freshness = freshness,
    };
    errdefer builder.deinit();

    if (cell.ty == .view and value != 0) {
        if (obj.ViewObject.fromBits(value)) |root| {
            // An untagged table/board/calendar view renders as a top-level Table attachment.
            if (root.tags == 0 and root.markKind().isTableView()) return null;
            try builder.appendRuntimeView(&builder.roots, root, @bitCast(cell.id), revision);
        } else {
            const text = try value_format.formatPlainAlloc(&workspace.types, allocator, .view, value, workspace.displayZoneFor(artifact.context));
            defer allocator.free(text);
            try builder.appendLeaf(&builder.roots, .status, text, .none, .none, "");
        }
    } else if (viewListValue(workspace, cell, value)) |seq| {
        for (0..obj.seqInfo(seq).len) |index| {
            const elem_bits = obj.intFromPtr(obj.seqElement(*obj.Record, obj.seqResolve(seq, index)));
            if (obj.ViewObject.fromBits(elem_bits)) |child| {
                if (child.markKind() == .button) {
                    var leaf = try builder.buttonLeaf(child, @bitCast(cell.id), revision, @intCast(index));
                    builder.attachFeedback(&leaf) catch |err| {
                        Flow.freeNode(allocator, .{ .content = .{ .leaf = leaf } });
                        return err;
                    };
                    try builder.appendOwned(&builder.roots, .{ .content = .{ .leaf = leaf } });
                    continue;
                }
            }
            const text = try value_format.formatPlainAlloc(&workspace.types, allocator, .view, elem_bits, workspace.displayZoneFor(artifact.context));
            defer allocator.free(text);
            try builder.appendLeaf(&builder.roots, .status, text, .none, .none, "");
        }
    } else if (isTaskCell(workspace, artifact, cell)) {
        var leaf = try builder.makeLeaf(.task, taskCellLabel(workspace, source, cell), .{ .runtime = .{
            .producer = @bitCast(cell.id),
            .revision = revision,
            .action = render.ActionRef.whole_task,
        } }, .none, "");
        builder.attachFeedback(&leaf) catch |err| {
            Flow.freeNode(allocator, .{ .content = .{ .leaf = leaf } });
            return err;
        };
        try builder.appendOwned(&builder.roots, .{ .content = .{ .leaf = leaf } });
    } else return null;

    return try builder.finish();
}

/// Build a standalone `:view` value for source previews and inline host consumption. Cell output
/// construction uses `buildCell`; this entry exists for view values nested in the source
/// projection which do not have their own output attachment.
pub fn buildFlowValue(
    allocator: Allocator,
    workspace: *const Workspace,
    source: []const u8,
    source_file: *const Source,
    artifact: *const Artifact,
    producer: CellId,
    revision: u64,
    value: u64,
) !FlowValue {
    _ = source_file;
    var builder: FlowBuilder = .{
        .allocator = allocator,
        .workspace = workspace,
        .source = source,
        .artifact = artifact,
        .freshness = .fresh,
    };
    errdefer builder.deinit();
    if (value != 0) {
        if (obj.ViewObject.fromBits(value)) |root| {
            try builder.appendRuntimeView(&builder.roots, root, @bitCast(producer), revision);
        } else {
            const text = try value_format.formatPlainAlloc(&workspace.types, allocator, .view, value, workspace.displayZoneFor(artifact.context));
            defer allocator.free(text);
            try builder.appendLeaf(&builder.roots, .status, text, .none, .none, "");
        }
    }
    return try builder.finish();
}

fn writeControlDetailWithValue(
    allocator: Allocator,
    workspace: *const Workspace,
    zone: temporal.Zone,
    kind: Flow.Leaf.Kind,
    elem: typed.TypeId,
    reading: u64,
    dec: check.DecoratedControl,
    options: []const u8,
    writer: *std.Io.Writer,
) !void {
    if (kind == .choice) {
        try value_format.formatChoiceOptionsDetail(&workspace.types, 
            allocator,
            elem,
            .{ .spec = dec.spec, .temporal = dec.temporal, .money = dec.money },
            zone,
            options,
            writer,
        );
        return;
    }
    try writeControlDetail(workspace, zone, kind, dec.slider, options, writer);
    if (kind == .slider and dec.spec.format != .canonical) {
        const formatted = try formatPresentedAlloc(
            allocator,
            workspace,
            elem,
            reading,
            .{ .spec = dec.spec, .money = dec.money },
            zone,
        );
        defer allocator.free(formatted);
        try writer.writeByte('\n');
        try writer.writeAll(formatted);
    }
}

fn flowFromSourceSeat(
    allocator: Allocator,
    workspace: *const Workspace,
    artifact: *const Artifact,
    cell: Cell,
    revision: u64,
    value: u64,
    seated: check.DecoratedControl,
    field_label: []const u8,
    field_help: []const u8,
) !?FlowValue {
    const elem = cellValueType(artifact, cell);
    const kind = seatLeafKind(&workspace.types, seated.spec.control, elem) orelse return null;
    var key_buffer: [24]u8 = undefined;
    const key = std.mem.print(&key_buffer, "{d}", .{@as(u64, @bitCast(seated.seat.?))}) catch
        unreachable;
    const binding: render.Binding = .{ .runtime = .{
        .producer = @bitCast(cell.id),
        .revision = revision,
        .kind = .seat,
        .key = key,
    } };
    const zone = workspace.displayZoneFor(artifact.context);
    var detail: std.Io.Writer.Allocating = .init(allocator);
    defer detail.deinit();
    try writeControlDetailWithValue(allocator, workspace, zone, kind, elem, value, seated, seated.options(&workspace.symbols), &detail.writer);
    var label: std.Io.Writer.Allocating = .init(allocator);
    defer label.deinit();
    try writeControlLabel(workspace, zone, kind, elem, value, &label.writer);
    const leaf = try ownedLeaf(
        allocator,
        kind,
        label.written(),
        .none,
        binding,
        detail.written(),
    );
    return try controlFlow(allocator, leaf, field_label, field_help, null);
}

fn flowFromParamDef(
    allocator: Allocator,
    workspace: *const Workspace,
    artifact: *const Artifact,
    def: check.CheckedDef,
    producer: CellId,
    revision: u64,
    value: u64,
    decorated: ?check.DecoratedControl,
    field_label: []const u8,
    field_help: []const u8,
) !FlowValue {
    const name = workspace.symbols.name(def.symbol);
    // A state belongs to its page: the producer is a cell of the page that defines it.
    const module = producer.module;
    const override = workspace.paramOverrideSymbol(module, def.symbol);
    const widget = value_format.runtimeWidgetView(value) orelse return .{ .flow = .{} };
    const binding: render.Binding = .{ .runtime = .{
        .producer = @bitCast(producer),
        .revision = revision,
        .kind = .parameter,
        .key = name,
    } };
    const elem = def.param_elem;
    var detail: std.Io.Writer.Allocating = .init(allocator);
    defer detail.deinit();
    const kind: Flow.Leaf.Kind = blk: {
        // State controls come from the default's decorator (e.g. `state (toggle false)` ->
        // toggle, `state ((slider 0 1 0.01) 0.5)` -> slider).
        if (decorated) |dec| switch (dec.spec.control) {
            .toggle => break :blk .toggle,
            .date_picker => break :blk .date,
            .slider => break :blk .slider,
            .choice => break :blk .choice,
            .long_text => if (elem == .string) break :blk .area,
            else => {},
        };
        // Default control inference (matching table columns): bool -> toggle, date -> date picker,
        // otherwise typed input.
        if (elem == .bool) break :blk .toggle;
        if (elem == .date) break :blk .date;
        break :blk .input;
    };
    const zone = workspace.displayZoneFor(artifact.context);
    const reading = override orelse widget.default_bits;
    if (decorated) |dec| {
        try writeControlDetailWithValue(allocator, workspace, zone, kind, elem, reading, dec, widget.options orelse dec.options(&workspace.symbols), &detail.writer);
    } else if (kind == .choice and widget.options != null) {
        try detail.writer.writeAll(widget.options.?);
    }
    const draft = workspace.paramDraftSymbol(module, def.symbol);
    var label_buf: std.Io.Writer.Allocating = .init(allocator);
    defer label_buf.deinit();
    if (draft) |invalid| {
        try label_buf.writer.writeAll(invalid.text);
    } else {
        try writeControlLabel(workspace, zone, kind, elem, reading, &label_buf.writer);
    }
    var leaf = try ownedLeaf(allocator, kind, label_buf.written(), .none, binding, detail.written());
    if (draft != null) leaf.tone = .invalid;

    return controlFlow(allocator, leaf, field_label, field_help, draft);
}

fn writeControlDetail(
    workspace: *const Workspace,
    zone: temporal.Zone,
    kind: Flow.Leaf.Kind,
    slider: [3]u64,
    options: []const u8,
    writer: *std.Io.Writer,
) !void {
    switch (kind) {
        .slider => {
            try value_format.formatPlain(&workspace.types, .decimal, slider[0], zone, writer);
            try writer.writeByte('\n');
            try value_format.formatPlain(&workspace.types, .decimal, slider[1], zone, writer);
            try writer.writeByte('\n');
            try value_format.formatPlain(&workspace.types, .decimal, slider[2], zone, writer);
        },
        .choice => try writer.writeAll(options),
        else => {},
    }
}

fn writeControlLabel(
    workspace: *const Workspace,
    zone: temporal.Zone,
    kind: Flow.Leaf.Kind,
    elem: typed.TypeId,
    value: u64,
    writer: *std.Io.Writer,
) !void {
    if (kind == .toggle) {
        try writer.writeAll(if (value != 0) "true" else "false");
    } else {
        try value_format.formatPlain(&workspace.types, elem, value, zone, writer);
    }
}

fn dimStatusNode(allocator: Allocator, text: []const u8, tone: render.Tone) !Flow.Node {
    const children = try allocator.alloc(Flow.Node, 1);
    errdefer allocator.free(children);
    var leaf = try ownedLeaf(allocator, .status, text, .none, .none, "");
    leaf.tone = tone;
    children[0] = .{ .content = .{ .leaf = leaf } };
    return .{ .content = .{ .element = .{ .kind = .dim, .children = children } } };
}

/// One control as a flow: bare, or inside a field element when it has a label or a rejected
/// draft to report. Takes ownership of `leaf`.
fn controlFlow(
    allocator: Allocator,
    leaf: Flow.Leaf,
    label: []const u8,
    help: []const u8,
    draft: ?@import("../runtime/scheduler.zig").ParamDraft,
) !FlowValue {
    if (label.len > 0 or help.len > 0 or draft != null) {
        const child_count: usize = 1 + @as(usize, @intFromBool(help.len > 0)) +
            @as(usize, @intFromBool(draft != null));
        const children = allocator.alloc(Flow.Node, child_count) catch |err| {
            Flow.freeNode(allocator, .{ .content = .{ .leaf = leaf } });
            return err;
        };
        var built: usize = 0;
        errdefer {
            for (children[0..built]) |child| Flow.freeNode(allocator, child);
            allocator.free(children);
        }
        children[0] = .{ .content = .{ .leaf = leaf } };
        built = 1;
        if (help.len > 0) {
            children[built] = try dimStatusNode(allocator, help, .plain);
            built += 1;
        }
        if (draft) |invalid| {
            children[built] = try dimStatusNode(allocator, invalid.message, .invalid);
            built += 1;
        }
        const owned_label = if (label.len > 0) try allocator.dupe(u8, label) else "";
        errdefer if (owned_label.len > 0) allocator.free(owned_label);
        const nodes = try allocator.alloc(Flow.Node, 1);
        nodes[0] = .{ .content = .{ .element = .{
            .kind = .field,
            .parameter = owned_label,
            .children = children,
        } } };
        return .{ .flow = .{ .nodes = nodes } };
    }

    errdefer Flow.freeNode(allocator, .{ .content = .{ .leaf = leaf } });
    const nodes = try allocator.alloc(Flow.Node, 1);
    nodes[0] = .{ .content = .{ .leaf = leaf } };
    return .{ .flow = .{ .nodes = nodes } };
}

const FlowBuilder = struct {
    allocator: Allocator,
    workspace: *const Workspace,
    source: []const u8,
    artifact: *const Artifact,
    feedback: ?render.ActionRef = null,
    freshness: render.Freshness,
    roots: std.ArrayList(Flow.Node) = .empty,
    attachments: std.ArrayList(NestedAttachment) = .empty,
    /// The program of the innermost enclosing `format` mark, for the value leaves inside it.
    format_program: u64 = 0,
    /// The label and help text of enclosing `field` / `hint` marks, for `.control` items inside.
    field_label: []const u8 = "",
    field_help: []const u8 = "",

    fn zone(self: *const FlowBuilder) temporal.Zone {
        return self.workspace.displayZoneFor(self.artifact.context);
    }

    fn deinit(self: *FlowBuilder) void {
        for (self.roots.items) |node| Flow.freeNode(self.allocator, node);
        self.roots.deinit(self.allocator);
        for (self.attachments.items) |*attachment| attachment.deinit(self.allocator);
        self.attachments.deinit(self.allocator);
    }

    fn finish(self: *FlowBuilder) !FlowValue {
        const nodes = try self.roots.toOwnedSlice(self.allocator);
        errdefer Flow.freeNodes(self.allocator, nodes);
        const attachments = try self.attachments.toOwnedSlice(self.allocator);
        return .{ .flow = .{ .nodes = nodes }, .attachments = attachments };
    }

    fn appendOwned(self: *FlowBuilder, out: *std.ArrayList(Flow.Node), node: Flow.Node) !void {
        errdefer Flow.freeNode(self.allocator, node);
        try out.append(self.allocator, node);
    }

    fn makeLeaf(
        self: *FlowBuilder,
        kind: Flow.Leaf.Kind,
        label: []const u8,
        action: render.Action,
        binding: render.Binding,
        detail: []const u8,
    ) !Flow.Leaf {
        return ownedLeaf(self.allocator, kind, label, action, binding, detail);
    }

    fn appendLeaf(
        self: *FlowBuilder,
        out: *std.ArrayList(Flow.Node),
        kind: Flow.Leaf.Kind,
        label: []const u8,
        action: render.Action,
        binding: render.Binding,
        detail: []const u8,
    ) !void {
        try self.appendOwned(out, .{ .content = .{ .leaf = try self.makeLeaf(kind, label, action, binding, detail) } });
    }

    const FlowError = Allocator.Error || source_mod.Error || std.Io.Writer.Error;

    fn appendRuntimeView(
        self: *FlowBuilder,
        out: *std.ArrayList(Flow.Node),
        root: *obj.ViewObject,
        producer: u128,
        revision: u64,
    ) FlowError!void {
        var ordinal: u32 = 0;
        try self.appendView(out, root, producer, revision, 0, &ordinal);
    }

    fn appendView(
        self: *FlowBuilder,
        out: *std.ArrayList(Flow.Node),
        view: *obj.ViewObject,
        producer: u128,
        revision: u64,
        depth: u32,
        ordinal: *u32,
    ) FlowError!void {
        const mark = view.markKind();
        if (mark == .button or mark == .schedule) {
            const current = ordinal.*;
            ordinal.* += 1;
            var leaf = try self.buttonLeaf(view, producer, revision, if (depth == 0) null else current);
            self.attachFeedback(&leaf) catch |err| {
                Flow.freeNode(self.allocator, .{ .content = .{ .leaf = leaf } });
                return err;
            };
            return self.appendTagged(out, .{ .content = .{ .leaf = leaf } }, view.tagsText());
        }

        // A format mark is no element: its value leaves present with its program.
        if (mark == .format) {
            const saved = self.format_program;
            self.format_program = view.param;
            defer self.format_program = saved;
            for (view.items()) |item| try self.appendItem(out, item, producer, revision, depth, ordinal);
            return;
        }

        if (mark.isTableView()) {
            const table = RuntimeTableView.fromViewObject(&self.workspace.types, view) orelse return;
            var nested_producer: CellId = @bitCast(producer);
            var nested_revision = revision;
            var nested_freshness = self.freshness;
            if (view.count > 0 and view.items()[0].origin != 0) {
                const candidate: CellId = .{
                    .module = @truncate(view.items()[0].len),
                    .atom = @bitCast(view.items()[0].origin),
                };
                if (self.workspace.cellView(candidate)) |child_view| {
                    nested_producer = candidate;
                    nested_revision = child_view.version;
                    nested_freshness = freshnessOf(child_view.state);
                }
            }
            const tags = view.tagsText();
            if (tags.len == 0) {
                try self.appendTableViewAttachment(out, nested_producer, nested_revision, nested_freshness, table);
                return;
            }
            var inner: std.ArrayList(Flow.Node) = .empty;
            var moved: usize = 0;
            errdefer {
                for (inner.items[moved..]) |node| Flow.freeNode(self.allocator, node);
                inner.deinit(self.allocator);
            }
            try self.appendTableViewAttachment(&inner, nested_producer, nested_revision, nested_freshness, table);
            for (inner.items) |node| {
                moved += 1;
                try self.appendTagged(out, node, tags);
            }
            inner.deinit(self.allocator);
            return;
        }

        // A bare control placement (`input x`) emits its control directly without an extra `.none` wrapper.
        if (mark == .none and view.count == 1 and view.items()[0].itemKind() == .control) {
            const tags = view.tagsText();
            if (tags.len == 0) {
                return self.appendItem(out, view.items()[0], producer, revision, depth, ordinal);
            }
            var inner: std.ArrayList(Flow.Node) = .empty;
            var moved: usize = 0;
            errdefer {
                for (inner.items[moved..]) |node| Flow.freeNode(self.allocator, node);
                inner.deinit(self.allocator);
            }
            try self.appendItem(&inner, view.items()[0], producer, revision, depth, ordinal);
            for (inner.items) |node| {
                moved += 1;
                try self.appendTagged(out, node, tags);
            }
            inner.deinit(self.allocator);
            return;
        }

        // `field` and `hint` carry label/help metadata to the `.control` leaf inside them.
        if (mark == .field or mark == .hint) {
            const saved_label = self.field_label;
            const saved_help = self.field_help;
            if (mark == .field and view.param != 0) self.field_label = view.paramText();
            if (mark == .hint and view.param != 0) self.field_help = view.paramText();
            defer {
                self.field_label = saved_label;
                self.field_help = saved_help;
            }
            const tags = view.tagsText();
            if (tags.len == 0) {
                for (view.items()) |item| try self.appendItem(out, item, producer, revision, depth, ordinal);
                return;
            }
            var inner: std.ArrayList(Flow.Node) = .empty;
            var moved: usize = 0;
            errdefer {
                for (inner.items[moved..]) |node| Flow.freeNode(self.allocator, node);
                inner.deinit(self.allocator);
            }
            for (view.items()) |item| try self.appendItem(&inner, item, producer, revision, depth, ordinal);
            for (inner.items) |node| {
                moved += 1;
                try self.appendTagged(out, node, tags);
            }
            inner.deinit(self.allocator);
            return;
        }

        var children: std.ArrayList(Flow.Node) = .empty;
        errdefer {
            for (children.items) |node| Flow.freeNode(self.allocator, node);
            children.deinit(self.allocator);
        }
        for (view.items()) |item| try self.appendItem(&children, item, producer, revision, depth, ordinal);
        const owned_children = try children.toOwnedSlice(self.allocator);
        if (mark == .disabled) revokeRuntimeInteraction(owned_children);
        if (mark.isContainer()) {
            const node: Flow.Node = .{ .content = .{ .container = .{
                .kind = containerKind(mark),
                .tracks = if (mark == .grid) @truncate(view.param) else 0,
                .children = owned_children,
            } } };
            return self.appendTagged(out, node, view.tagsText());
        }

        const has_parameter = (mark == .link or mark == .image or mark == .disabled or mark == .confirm or mark == .code) and
            view.param != 0;
        const raw_parameter = if (has_parameter) view.paramText() else "";
        const parameter = if (has_parameter)
            self.allocator.dupe(u8, raw_parameter) catch |err| {
                Flow.freeNodes(self.allocator, owned_children);
                return err;
            }
        else
            "";
        const tags = if (view.tags != 0)
            self.allocator.dupe(u8, view.tagsText()) catch |err| {
                if (parameter.len > 0) self.allocator.free(parameter);
                Flow.freeNodes(self.allocator, owned_children);
                return err;
            }
        else
            "";
        return self.appendOwned(out, .{ .content = .{ .element = .{
            .kind = elementKind(mark),
            .parameter = parameter,
            .target_kind = if (mark == .link or mark == .image) targetKind(raw_parameter) else .none,
            .level = if (mark == .heading) @intCast(@min(view.param, 6)) else 0,
            .tags = tags,
            .children = owned_children,
        } } });
    }

    /// `input pick` / `field "Pick" pick`: the state or source control, built with any enclosing
    /// `field` label and `hint` help text, bound to the target cell so a submit lands in it.
    fn appendControl(self: *FlowBuilder, out: *std.ArrayList(Flow.Node), target: CellId) !void {
        if (target.module != self.artifact.module) return;
        const cell = self.artifact.cellById(target) orelse return;
        const value = self.workspace.cellValue(target) orelse return;
        const cell_view = self.workspace.cellView(target) orelse return;
        var built = if (widgetParamDef(self.workspace, self.artifact, cell)) |def|
            try flowFromParamDef(
                self.allocator,
                self.workspace,
                self.artifact,
                def,
                target,
                cell_view.version,
                value,
                paramDecoratedControl(self.workspace, self.artifact, cell),
                self.field_label,
                self.field_help,
            )
        else if (sourceSeatControl(self.workspace, self.artifact, cell)) |seated|
            (try flowFromSourceSeat(
                self.allocator,
                self.workspace,
                self.artifact,
                cell,
                cell_view.version,
                value,
                seated,
                self.field_label,
                self.field_help,
            )) orelse return
        else
            return;
        defer built.deinit(self.allocator);
        // The control's nodes move into this flow; only its root slice is left to free.
        try out.ensureUnusedCapacity(self.allocator, built.flow.nodes.len);
        out.appendSliceAssumeCapacity(built.flow.nodes);
        self.allocator.free(built.flow.nodes);
        built.flow.nodes = &.{};
    }

    fn appendItem(
        self: *FlowBuilder,
        out: *std.ArrayList(Flow.Node),
        item: obj.ViewItem,
        producer: u128,
        revision: u64,
        depth: u32,
        ordinal: *u32,
    ) FlowError!void {
        switch (item.itemKind()) {
            .span => {
                const text = item.spanText();
                if (text.len > 0) try self.appendLeaf(out, .status, text, .none, .none, "");
            },
            .control => try self.appendControl(out, .{ .module = @truncate(item.len), .atom = @bitCast(item.origin) }),
            .cell => {
                const id: CellId = .{ .module = self.artifact.module, .atom = @bitCast(item.a) };
                const cell = self.artifact.cellById(id) orelse return;
                if (cell.ty == .none or cell.ty == .void) return;
                const value = self.workspace.cellValue(id) orelse return;
                const cell_view = self.workspace.cellView(id) orelse return;
                if (try self.appendNestedValue(
                    out,
                    id,
                    cell_view.version,
                    freshnessOf(cell_view.state),
                    cell.ty,
                    value,
                )) return;
                if (cell.ty == .view) if (obj.ViewObject.fromBits(value)) |child| {
                    return self.appendRuntimeView(out, child, @bitCast(id), cell_view.version);
                };
                const text = if (cellPresentation(self.workspace, self.artifact, cell.id)) |format|
                    try formatPresentedAlloc(
                        self.allocator,
                        self.workspace,
                        cell.ty,
                        value,
                        format,
                        self.zone(),
                    )
                else
                    try value_format.formatValueAlloc(&self.workspace.types, self.allocator, cell.ty, value, self.zone());
                defer self.allocator.free(text);
                if (text.len > 0) {
                    try self.appendLeaf(out, .status, text, .none, .none, "");
                }
            },
            .view => if (obj.ViewObject.fromBits(item.a)) |child| {
                try self.appendView(out, child, producer, revision, depth + 1, ordinal);
            } else {
                const text = try value_format.formatPlainAlloc(&self.workspace.types, self.allocator, .view, item.a, self.zone());
                defer self.allocator.free(text);
                if (text.len > 0) try self.appendLeaf(out, .status, text, .none, .none, "");
            },
            .string => {
                const text = try value_format.formatPlainAlloc(&self.workspace.types, self.allocator, .view, item.a, self.zone());
                defer self.allocator.free(text);
                if (text.len > 0) try self.appendLeaf(out, .status, text, .none, .none, "");
            },
            .value, .object => {
                const ty: type_table.TypeId = @fromBackingInt(@as(u32, @truncate(item.b)));
                var nested_producer: CellId = @bitCast(producer);
                var nested_revision = revision;
                var nested_freshness = self.freshness;
                if (item.origin != 0) {
                    const candidate: CellId = .{
                        .module = @truncate(item.len),
                        .atom = @bitCast(item.origin),
                    };
                    if (self.workspace.cellView(candidate)) |child_view| {
                        nested_producer = candidate;
                        nested_revision = child_view.version;
                        nested_freshness = freshnessOf(child_view.state);
                    }
                }
                if (try self.appendNestedValue(
                    out,
                    nested_producer,
                    nested_revision,
                    nested_freshness,
                    ty,
                    item.a,
                )) return;
                // A scalar escape (`.value`) presents with the program of the format mark the
                // presentation pass wrapped around it, so `bold ~ \(usd spent)` renders the
                // money face like the bare cell `> usd spent` does. An `.object` leaf's origin
                // is a producer cell (atom + module), so it presents as that cell does.
                const text = blk: {
                    const format: ?StaticPresentation = switch (item.itemKind()) {
                        .value => programPresentation(self.format_program),
                        else => if (item.origin != 0) cellPresentation(self.workspace, self.artifact, nested_producer) else null,
                    };
                    if (format) |value| break :blk try formatPresentedAlloc(
                        self.allocator,
                        self.workspace,
                        ty,
                        item.a,
                        value,
                        self.zone(),
                    );
                    break :blk try value_format.formatPlainAlloc(&self.workspace.types, self.allocator, ty, item.a, self.zone());
                };
                defer self.allocator.free(text);
                if (text.len > 0) try self.appendLeaf(out, .status, text, .none, .none, "");
            },
        }
    }

    fn appendNestedValue(
        self: *FlowBuilder,
        out: *std.ArrayList(Flow.Node),
        producer: CellId,
        revision: u64,
        freshness: render.Freshness,
        ty: type_table.TypeId,
        value: u64,
    ) !bool {
        const attachment: NestedAttachment = if (ty == .chart) blk: {
            const chart = obj.ptrFromInt(*obj.StringObject, value).asSlice();
            break :blk .{
                .cell_id = producer,
                .value_revision = revision,
                .freshness = freshness,
                .payload = .{ .block = .{
                    .kind = .chart,
                    .payload = try self.allocator.dupe(u8, chart),
                } },
            };
        } else if (RuntimeTableView.init(&self.workspace.types, ty, value)) |raw_table| blk: {
            const table = raw_table.withLedger(self.workspace.runtime.scheduler.ledger);
            table.retain();
            break :blk .{
                .cell_id = producer,
                .value_revision = revision,
                .freshness = freshness,
                .payload = .{ .table = .{ .ty = table.table_ty, .view = table } },
            };
        } else return false;

        self.attachments.append(self.allocator, attachment) catch |err| {
            var owned = attachment;
            owned.deinit(self.allocator);
            return err;
        };
        const index: u32 = @intCast(self.attachments.items.len - 1);
        const kind: Flow.Node.Attachment.Kind = switch (attachment.payload) {
            .table => .table,
            .block => .block,
        };
        self.appendOwned(out, .{ .content = .{ .attachment = .{
            .kind = kind,
            .index = index,
        } } }) catch |err| {
            var removed = self.attachments.pop().?;
            removed.deinit(self.allocator);
            return err;
        };
        return true;
    }

    fn appendTableViewAttachment(
        self: *FlowBuilder,
        out: *std.ArrayList(Flow.Node),
        producer: CellId,
        revision: u64,
        freshness: render.Freshness,
        raw_table: RuntimeTableView,
    ) !void {
        const table = raw_table.withLedger(self.workspace.runtime.scheduler.ledger);
        table.retain();
        const attachment: NestedAttachment = .{
            .cell_id = producer,
            .value_revision = revision,
            .freshness = freshness,
            .payload = .{ .table = .{ .ty = table.table_ty, .view = table } },
        };
        self.attachments.append(self.allocator, attachment) catch |err| {
            var owned = attachment;
            owned.deinit(self.allocator);
            return err;
        };
        const index: u32 = @intCast(self.attachments.items.len - 1);
        self.appendOwned(out, .{ .content = .{ .attachment = .{
            .kind = .table,
            .index = index,
        } } }) catch |err| {
            var removed = self.attachments.pop().?;
            removed.deinit(self.allocator);
            return err;
        };
    }

    fn buttonLeaf(
        self: *FlowBuilder,
        button: *obj.ViewObject,
        producer: u128,
        revision: u64,
        index: ?u32,
    ) !Flow.Leaf {
        var label: std.Io.Writer.Allocating = .init(self.allocator);
        defer label.deinit();
        for (button.items()) |item| try writeItemText(&self.workspace.types, item, self.zone(), &label.writer);
        if (button.markKind() == .schedule) {
            var it = std.mem.splitScalar(u8, label.written(), '\n');
            const name = it.next() orelse "";
            _ = it.next(); // every
            _ = it.next(); // day
            _ = it.next(); // minutes
            const desc = it.next() orelse "";
            var pretty: std.Io.Writer.Allocating = .init(self.allocator);
            defer pretty.deinit();
            try pretty.writer.print("Run now · {s} ({s})", .{ name, desc });
            return self.makeLeaf(.button, pretty.written(), .{ .runtime = .{
                .producer = producer,
                .revision = revision,
                .action = index orelse render.ActionRef.whole_task,
            } }, .none, "");
        }
        return self.makeLeaf(.button, label.written(), .{ .runtime = .{
            .producer = producer,
            .revision = revision,
            .action = index orelse render.ActionRef.whole_task,
        } }, .none, "");
    }

    fn attachFeedback(self: *FlowBuilder, leaf: *Flow.Leaf) !void {
        const action = switch (leaf.action) {
            .runtime => |value| value,
            else => return,
        };
        const selected = self.feedback orelse return;
        if (!std.meta.eql(selected, action)) return;

        var nodes: std.ArrayList(Flow.Node) = .empty;
        errdefer {
            for (nodes.items) |node| Flow.freeNode(self.allocator, node);
            nodes.deinit(self.allocator);
        }
        const cell_id: CellId = @bitCast(action.producer);
        const view = self.workspace.cellView(cell_id);
        if (self.workspace.taskFailure(cell_id)) |failure| {
            const label = try self.allocator.print("Failed: {s}", .{failure.description()});
            defer self.allocator.free(label);
            var status = try self.makeLeaf(.status, label, .none, .none, "");
            status.tone = .invalid;
            try self.appendOwned(&nodes, .{ .content = .{ .leaf = status } });
        } else if (view) |current| switch (current.state) {
            .running => try self.appendStatus(&nodes, "Working…", .low),
            .stale, .blocked => try self.appendStatus(&nodes, "Waiting…", .low),
            .failed, .fresh => {},
        };
        var lines = std.mem.splitScalar(u8, self.workspace.taskOutput(cell_id), '\n');
        while (lines.next()) |line| {
            if (line.len == 0 and lines.peek() == null) break;
            try self.appendStatus(&nodes, line, .plain);
        }
        if (self.workspace.awaitingInput(cell_id)) {
            try self.appendLeaf(&nodes, .input, "", .none, .{ .runtime = .{
                .producer = action.producer,
                .revision = action.revision,
                .kind = .stdin,
            } }, "");
        }
        leaf.feedback = try nodes.toOwnedSlice(self.allocator);
    }

    fn appendStatus(self: *FlowBuilder, out: *std.ArrayList(Flow.Node), label: []const u8, tone: render.Tone) !void {
        var leaf = try self.makeLeaf(.status, label, .none, .none, "");
        leaf.tone = tone;
        try self.appendOwned(out, .{ .content = .{ .leaf = leaf } });
    }

    fn appendTagged(self: *FlowBuilder, out: *std.ArrayList(Flow.Node), node: Flow.Node, tags: []const u8) !void {
        if (tags.len == 0) return self.appendOwned(out, node);
        const children = self.allocator.alloc(Flow.Node, 1) catch |err| {
            Flow.freeNode(self.allocator, node);
            return err;
        };
        children[0] = node;
        const owned_tags = self.allocator.dupe(u8, tags) catch |err| {
            self.allocator.free(children);
            Flow.freeNode(self.allocator, node);
            return err;
        };
        return self.appendOwned(out, .{ .content = .{ .element = .{
            .kind = .none,
            .tags = owned_tags,
            .children = children,
        } } });
    }
};

fn ownedLeaf(
    allocator: Allocator,
    kind: Flow.Leaf.Kind,
    label: []const u8,
    action: render.Action,
    binding: render.Binding,
    detail: []const u8,
) !Flow.Leaf {
    return Flow.cloneLeaf(allocator, .{
        .kind = kind,
        .label = label,
        .action = action,
        .binding = binding,
        .detail = detail,
    });
}

fn viewListValue(workspace: *const Workspace, cell: Cell, value: u64) ?*anyopaque {
    const elem = switch (workspace.types.get(cell.ty)) {
        .list => |inner| inner,
        else => return null,
    };
    if (elem != .view or value == 0) return null;
    const header = obj.ptrFromInt(*obj.ObjectHeader, value);
    return switch (header.type_tag) {
        .vector, .column => obj.ptrFromInt(*anyopaque, value),
        else => null,
    };
}

fn containerKind(mark: obj.Mark) Flow.ContainerKind {
    return switch (mark) {
        .col => .col,
        .row => .row,
        .grid => .grid,
        else => unreachable,
    };
}

fn elementKind(mark: obj.Mark) Flow.ElementKind {
    return switch (mark) {
        .none => .none,
        .bold => .bold,
        .italic => .italic,
        .code => .code,
        .backtick => .backtick,
        .dim => .dim,
        .underline => .underline,
        .strikethrough => .strikethrough,
        .success => .success,
        .warning => .warning,
        .danger => .danger,
        .info => .info,
        .link => .link,
        .bullet => .bullet,
        .ordered => .ordered,
        .heading => .heading,
        .callout => .callout,
        .disabled => .disabled,
        .confirm => .confirm,
        .image => .image,
        // Containers, buttons, format, field, and hint marks never reach here: appendView handles each.
        .col, .row, .grid, .button, .format, .schedule, .field, .hint, .table_view, .board_view, .calendar_view => unreachable,
    };
}

/// A disabled Kiki view is not merely painted disabled: remove its producer-issued interaction
/// capabilities before any host receives the tree. Host-only bindings never originate inside a
/// runtime ViewObject and are left untouched.
fn revokeRuntimeInteraction(nodes: []Flow.Node) void {
    for (nodes) |*node| switch (node.content) {
        .container => |container| revokeRuntimeInteraction(@constCast(container.children)),
        .element => |element| revokeRuntimeInteraction(@constCast(element.children)),
        .leaf => |*leaf| {
            if (leaf.action == .runtime) leaf.action = .none;
            if (leaf.binding == .runtime) leaf.binding = .none;
            revokeRuntimeInteraction(@constCast(leaf.feedback));
        },
        .attachment => {},
    };
}

fn targetKind(target: []const u8) Flow.TargetKind {
    if (target.len == 0) return .none;
    if (std.mem.find(u8, target, "://") != null) return .url;
    inline for (.{ "mailto:", "tel:", "data:", "javascript:" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(target, prefix)) return .url;
    }
    return .workspace;
}

fn taskCellLabel(workspace: *const Workspace, source: []const u8, cell: Cell) []const u8 {
    if (cell.isDef()) return workspace.symbols.name(cell.name);
    const text = std.mem.trim(u8, source[cell.span_start..cell.span_end], " \t\r\n");
    if (std.mem.startsWith(u8, text, ">")) return std.mem.trimStart(u8, text[1..], " \t");
    return text;
}

fn writeItemText(types: *const type_table.Table, item: obj.ViewItem, zone: temporal.Zone, writer: *std.Io.Writer) !void {
    try value_format.formatViewItem(types, item, null, zone, writer);
}

/// One column's (or one scalar seat's) statically discharged presentation: value format,
/// control lane, and passive style: everything a resting source face needs without
/// evaluating the value.
pub const StaticPresentation = struct {
    spec: presentation.Spec = .{},
    /// The compiled pattern behind a date/time/timestamp format; the spec says which kind.
    temporal: ?presentation.TemporalProgram = null,
    money: ?presentation.Money = null,
    /// Slider minimum, maximum, and step as decimal bits when spec.control == .slider.
    slider: [3]u64 = .{ 0, 0, 0 },
    /// The "\n"-joined static options when spec.control == .choice; borrowed from the workspace
    /// symbol table or a live program string.
    options: []const u8 = "",

    pub fn valueFormat(self: StaticPresentation) presentation.ValueFormat {
        return .{ .spec = self.spec, .temporal = self.temporal, .money = self.money };
    }

    /// The presentation a program's bytes describe.
    pub fn fromProgram(bytes: []const u8) StaticPresentation {
        const format = presentation.valueFormat(bytes);
        var result: StaticPresentation = .{
            .spec = format.spec,
            .temporal = format.temporal,
            .money = format.money,
        };
        const control = presentation.controlPayload(bytes);
        switch (format.spec.control) {
            .slider => if (presentation.decodeSlider(control)) |slider| {
                result.slider = .{ slider.minimum, slider.maximum, slider.step };
            },
            .choice => result.options = control,
            else => {},
        }
        return result;
    }
};

/// The static presentation a cell's value carries, as `format_flow` propagated it over the
/// checked AST (`check.Output.formats`). Null when the value has no format and no control face
/// to rest in, so the renderer shows the canonical text.
pub fn cellPresentation(workspace: *const Workspace, artifact: *const Artifact, id: CellId) ?StaticPresentation {
    const checked = if (artifact.check) |*value| value else return null;
    const fmt = checked.formats.cellFormat(id.atom);
    if (fmt == 0) return null;
    const bytes = workspace.symbols.name(fmt);
    if (bytes.len == 0) return null;
    const result = StaticPresentation.fromProgram(bytes);
    // A toggle control has a resting glyph even without a value format; other controls rest
    // as their canonical text.
    if (result.spec.format == .canonical and result.spec.control != .toggle) return null;
    return result;
}

/// The format a view's `format` mark carries for the value leaves inside it.
pub fn programPresentation(program: u64) ?StaticPresentation {
    if (program == 0) return null;
    return StaticPresentation.fromProgram(obj.ptrFromInt(*obj.StringObject, program).asSlice());
}

/// The statically discharged presentation of one written column of a decorated table literal,
/// keyed by the literal's source atom and written column index. Read in O(1) from
/// `check.CheckedMetadata`.
pub fn staticPresentationForTableColumn(
    workspace: *const Workspace,
    artifact: *const Artifact,
    table_atom: source_mod.Atom,
    column_index: u32,
) ?StaticPresentation {
    const checked = if (artifact.check) |*value| value else return null;
    const decorated = checked.metadata.tableColumnPresentation(table_atom, column_index) orelse return null;
    return .{
        .spec = decorated.spec,
        .temporal = decorated.temporal,
        .money = decorated.money,
        .slider = decorated.slider,
        .options = decorated.options(&workspace.symbols),
    };
}

/// The checked element type of one literal-table cell seat: read in O(1) from
/// `check.CheckedMetadata`.
pub fn literalSeatElem(artifact: *const Artifact, atom: source_mod.Atom) ?typed.TypeId {
    const checked = if (artifact.check) |*value| value else return null;
    return checked.metadata.literalSeat(atom);
}

pub fn formatPresentedAlloc(
    allocator: Allocator,
    workspace: *const Workspace,
    ty: type_table.TypeId,
    bits: u64,
    format: StaticPresentation,
    zone: temporal.Zone,
) ![]u8 {
    return value_format.formatPresentedAlloc(&workspace.types, allocator, ty, bits, format.valueFormat(), zone);
}

test "a bare string shows as its literal and styled text as a view flow" {
    const source =
        \\> "hi"
        \\> ""
        \\> dim "hi"
        \\> dim ""
        \\
    ;
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const file = try workspace.repo.createFile("output.ki", 0o100644);
    try file.insert(0, source);
    const source_file = file.asConst();
    var artifact = try workspace.update(&source_file);
    defer artifact.deinit(std.testing.allocator);
    try workspace.runToIdle();

    const expected_scalars = [_][]const u8{ "\"hi\"", "\"\"" };
    const expected_views = [_][]const u8{ "hi", "" };
    var seen: usize = 0;
    for (artifact.cells.items) |cell| {
        var attachment = (try buildCell(std.testing.allocator, &workspace, source, &source_file, &artifact, cell, .{})) orelse continue;
        defer attachment.deinit(std.testing.allocator);
        if (seen < expected_scalars.len) {
            try std.testing.expectEqualStrings(expected_scalars[seen], attachment.scalarDisplay().?);
        } else {
            try std.testing.expect(attachment.scalarDisplay() == null);
            var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer buf.deinit();
            try writeFlowPlain(
                attachment.payload.flow.flow.nodes,
                attachment.payload.flow.attachments,
                &workspace.types,
                .utc,
                .{},
                &buf.writer,
            );
            try std.testing.expectEqualStrings(expected_views[seen - expected_scalars.len], buf.written());
        }
        seen += 1;
    }
    try std.testing.expectEqual(expected_scalars.len + expected_views.len, seen);
}

test "a prose escape of an optional value reads as the value's plain text" {
    // The escape's value is a box on the heap, which the leaf holds; its text splices in
    // unquoted, as a plain string's does.
    const source =
        \\> sup = $ |> choice ["Fish" "Farm"]
        \\> a = |K :decimal N| x 1 y 2
        \\> b = |K (S |> sup)| x Fish y Farm
        \\> g = a |> lookup b K
        \\> col (g |> map (heading 3 ~ \(S)))
        \\
    ;
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const file = try workspace.repo.createFile("output.ki", 0o100644);
    try file.insert(0, source);
    const source_file = file.asConst();
    var artifact = try workspace.update(&source_file);
    defer artifact.deinit(std.testing.allocator);
    try workspace.runToIdle();
    const cell = artifact.cells.items[artifact.cells.items.len - 1];
    const bits = workspace.cellValue(cell.id).?;
    const text = try value_format.formatPlainAlloc(&workspace.types, std.testing.allocator, .view, bits, .utc);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("Fish\nFarm", text);
}

test "attachments classify scalar table Flow controls and actions once" {
    const source =
        \\> name = state "World"
        \\> button "Run" (1 + 1)
        \\> |A| 1
        \\> 40 + 2
        \\
    ;
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const file = try workspace.repo.createFile("output.ki", 0o100644);
    try file.insert(0, source);
    const source_file = file.asConst();
    var artifact = try workspace.update(&source_file);
    defer artifact.deinit(std.testing.allocator);
    try workspace.runToIdle();

    var saw_binding = false;
    var saw_action = false;
    var saw_table = false;
    var saw_scalar = false;
    for (artifact.cells.items) |cell| {
        var attachment = (try buildCell(
            std.testing.allocator,
            &workspace,
            source,
            &source_file,
            &artifact,
            cell,
            .{},
        )) orelse continue;
        defer attachment.deinit(std.testing.allocator);
        if (attachment.scalarDisplay()) |display| saw_scalar = saw_scalar or std.mem.eql(u8, display, "42");
        switch (attachment.payload) {
            .flow => |flow| {
                const count = Flow.nodeCount(flow.flow.nodes);
                for (0..count) |index| {
                    const node = flow.flow.nodeAt(@intCast(index)) orelse continue;
                    if (node.content != .leaf) continue;
                    saw_binding = saw_binding or node.content.leaf.binding == .runtime;
                    saw_action = saw_action or node.content.leaf.action == .runtime;
                }
            },
            .table => saw_table = true,
            .block => {},
        }
    }
    try std.testing.expect(saw_binding);
    try std.testing.expect(saw_action);
    try std.testing.expect(saw_table);
    try std.testing.expect(saw_scalar);
}

test "a source-seated toggle publishes an interactive flow leaf" {
    const source =
        \\> done = toggle false
        \\> toggle true
        \\> when = 2026-08-14 |> date-picker
        \\> vol = 50 |> slider 0 100 1
        \\> pick = "sync" |> choice ["sync" "pro"]
        \\
    ;
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const file = try workspace.repo.createFile("seat.ki", 0o100644);
    try file.insert(0, source);
    const source_file = file.asConst();
    var artifact = try workspace.update(&source_file);
    defer artifact.deinit(std.testing.allocator);
    try workspace.runToIdle();

    var seats: usize = 0;
    for (artifact.cells.items) |cell| {
        var attachment = (try buildCell(
            std.testing.allocator,
            &workspace,
            source,
            &source_file,
            &artifact,
            cell,
            .{},
        )) orelse continue;
        defer attachment.deinit(std.testing.allocator);
        if (attachment.payload != .flow) continue;
        const flow = attachment.payload.flow;
        const count = Flow.nodeCount(flow.flow.nodes);
        for (0..count) |index| {
            const node = flow.flow.nodeAt(@intCast(index)) orelse continue;
            if (node.content != .leaf) continue;
            const leaf = node.content.leaf;
            if (leaf.binding != .runtime or leaf.binding.runtime.kind != .seat) continue;
            try std.testing.expect(leaf.binding.runtime.key.len > 0);
            switch (leaf.kind) {
                .toggle => {},
                .date => try std.testing.expectEqualStrings("2026-08-14", leaf.label),
                .slider => try std.testing.expectEqualStrings("0\n100\n1", leaf.detail),
                .choice => try std.testing.expectEqualStrings("sync\npro", leaf.detail),
                else => continue,
            }
            seats += 1;
        }
    }
    // Both toggle cells plus the date, slider, and choice seats.
    try std.testing.expectEqual(@as(usize, 5), seats);
}

test "scalar and prose outputs consume the same static value formats as tables" {
    const source =
        \\> percent1 = $ |> format.percent 1
        \\> usd = $ |> format.money "USD"
        \\> short-date = $ |> format.date "MMM d, yyyy"
        \\> percent1 0.625
        \\> usd 1234.5
        \\> short-date 2026-08-14
        \\Ratio: \(percent1 0.5).
        \\
    ;
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const file = try workspace.repo.createFile("formatted-output.ki", 0o100644);
    try file.insert(0, source);
    const source_file = file.asConst();
    var artifact = try workspace.update(&source_file);
    defer artifact.deinit(std.testing.allocator);
    try workspace.runToIdle();

    var percent = false;
    var money = false;
    var date = false;
    var prose = false;
    for (artifact.cells.items) |cell| {
        var attachment = (try buildCell(
            std.testing.allocator,
            &workspace,
            source,
            &source_file,
            &artifact,
            cell,
            .{},
        )) orelse continue;
        defer attachment.deinit(std.testing.allocator);
        if (attachment.scalarDisplay()) |display| {
            percent = percent or std.mem.eql(u8, display, "62.5%");
            money = money or std.mem.eql(u8, display, "$1,234.50");
            date = date or std.mem.eql(u8, display, "Aug 14, 2026");
        }
        if (attachment.metadata.scalar) |scalar| {
            prose = prose or std.mem.eql(u8, scalar.plain, "50.0%");
        }
        switch (attachment.payload) {
            .flow => |flow| {
                const count = Flow.nodeCount(flow.flow.nodes);
                for (0..count) |index| {
                    const node = flow.flow.nodeAt(@intCast(index)) orelse continue;
                    if (node.content != .leaf) continue;
                    prose = prose or std.mem.eql(u8, node.content.leaf.label, "50.0%");
                }
            },
            else => {},
        }
    }
    try std.testing.expect(percent);
    try std.testing.expect(money);
    try std.testing.expect(date);
    try std.testing.expect(prose);
}

test "a labelled control on a literal is a field over its seat" {
    const source =
        \\> subject = short-text "Closed"
        \\> field "Subject" subject |> hint "One line."
        \\
    ;
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const file = try workspace.repo.createFile("seat.ki", 0o100644);
    try file.insert(0, source);
    const source_file = file.asConst();
    var artifact = try workspace.update(&source_file);
    defer artifact.deinit(std.testing.allocator);
    try workspace.runToIdle();

    // The definition itself stays silent; the placed field renders the control over its seat.
    const face = @import("face.zig");
    try std.testing.expect(!face.attaches(source, &artifact, artifact.cells.items[0]));
    try std.testing.expect(!face.reads(&artifact, artifact.cells.items[0]));

    var attachment = (try buildCell(
        std.testing.allocator,
        &workspace,
        source,
        &source_file,
        &artifact,
        artifact.cells.items[1],
        .{},
    )) orelse return error.TestUnexpectedResult;
    defer attachment.deinit(std.testing.allocator);

    const flow = switch (attachment.payload) {
        .flow => |value| value.flow,
        else => return error.TestUnexpectedResult,
    };
    const field = switch (flow.nodes[0].content) {
        .element => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(Flow.ElementKind.field, field.kind);
    try std.testing.expectEqualStrings("Subject", field.parameter);
    const control = switch (field.children[0].content) {
        .leaf => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(Flow.Leaf.Kind.input, control.kind);
    try std.testing.expectEqualStrings("Closed", control.label);
    // The binding is the literal's seat: a submit rewrites the source.
    try std.testing.expect(control.binding == .runtime);
    try std.testing.expect(control.binding.runtime.kind == .seat);
}

test "a long-text state is a control that keeps line breaks" {
    const source =
        \\> note = state (long-text "Dear all,\n\nSee you Monday.")
        \\> field "Note" note
        \\
    ;
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const file = try workspace.repo.createFile("note.ki", 0o100644);
    try file.insert(0, source);
    const source_file = file.asConst();
    var artifact = try workspace.update(&source_file);
    defer artifact.deinit(std.testing.allocator);
    try workspace.runToIdle();

    var attachment = (try buildCell(
        std.testing.allocator,
        &workspace,
        source,
        &source_file,
        &artifact,
        artifact.cells.items[1],
        .{},
    )) orelse return error.TestUnexpectedResult;
    defer attachment.deinit(std.testing.allocator);

    const flow = switch (attachment.payload) {
        .flow => |value| value.flow,
        else => return error.TestUnexpectedResult,
    };
    const field = switch (flow.nodes[0].content) {
        .element => |value| value,
        else => return error.TestUnexpectedResult,
    };
    const control = switch (field.children[0].content) {
        .leaf => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(Flow.Leaf.Kind.area, control.kind);
    try std.testing.expectEqualStrings("Dear all,\n\nSee you Monday.", control.label);
    try std.testing.expect(control.binding == .runtime);
}

test "field metadata wraps a control in one semantic Flow element" {
    const source =
        \\> owner = state "Maya"
        \\> field "Owner" owner |> hint "Responsible person."
        \\
    ;
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const file = try workspace.repo.createFile("field.ki", 0o100644);
    try file.insert(0, source);
    const source_file = file.asConst();
    var artifact = try workspace.update(&source_file);
    defer artifact.deinit(std.testing.allocator);
    try workspace.runToIdle();

    var attachment = (try buildCell(
        std.testing.allocator,
        &workspace,
        source,
        &source_file,
        &artifact,
        artifact.cells.items[1],
        .{},
    )) orelse return error.TestUnexpectedResult;
    defer attachment.deinit(std.testing.allocator);

    const flow = switch (attachment.payload) {
        .flow => |value| value.flow,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), flow.nodes.len);
    const field = switch (flow.nodes[0].content) {
        .element => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(Flow.ElementKind.field, field.kind);
    try std.testing.expectEqualStrings("Owner", field.parameter);
    try std.testing.expectEqual(@as(usize, 2), field.children.len);
    const control = switch (field.children[0].content) {
        .leaf => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(Flow.Leaf.Kind.input, control.kind);
    try std.testing.expectEqualStrings("Maya", control.label);
    try std.testing.expect(control.binding == .runtime);
    const help = switch (field.children[1].content) {
        .element => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(Flow.ElementKind.dim, help.kind);
    try std.testing.expectEqualStrings("Responsible person.", help.children[0].content.leaf.label);
}

test "invalid parameter drafts render without replacing committed typed values" {
    const source =
        \\> age = state 10
        \\> field "Age" age |> hint "Used by the forecast."
        \\> age * 2
        \\
    ;
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const file = try workspace.repo.createFile("invalid-field.ki", 0o100644);
    try file.insert(0, source);
    const source_file = file.asConst();
    var artifact = try workspace.update(&source_file);
    defer artifact.deinit(std.testing.allocator);
    try workspace.runToIdle();
    try std.testing.expect((try workspace.setParamOverrideText(artifact.module, "age", "ten")) == .invalid);

    var attachment = (try buildCell(
        std.testing.allocator,
        &workspace,
        source,
        &source_file,
        &artifact,
        artifact.cells.items[1],
        .{},
    )) orelse return error.TestUnexpectedResult;
    defer attachment.deinit(std.testing.allocator);
    const flow = switch (attachment.payload) {
        .flow => |value| value.flow,
        else => return error.TestUnexpectedResult,
    };
    const field = flow.nodes[0].content.element;
    try std.testing.expectEqual(@as(usize, 3), field.children.len);
    try std.testing.expectEqualStrings("ten", field.children[0].content.leaf.label);
    try std.testing.expectEqual(render.Tone.invalid, field.children[0].content.leaf.tone);
    try std.testing.expectEqualStrings(
        "Enter a whole number.",
        field.children[2].content.element.children[0].content.leaf.label,
    );
    try std.testing.expectEqual(render.Tone.invalid, field.children[2].content.element.children[0].content.leaf.tone);
    try std.testing.expectEqual(@as(?u64, 20), workspace.cellValue(artifact.cells.items[2].id));
}

test "attachment metadata survives ownership transfer" {
    const allocator = std.testing.allocator;
    const nodes = try allocator.alloc(Flow.Node, 1);
    nodes[0] = .{ .content = .{ .leaf = .{
        .kind = .status,
        .label = try allocator.dupe(u8, "\"hello\""),
    } } };
    var attachment: Attachment = .{
        .cell_id = .{ .module = 3, .atom = .{ .event = 5, .offset = 0 } },
        .value_revision = 8,
        .freshness = .running,
        .payload = .{ .flow = .{ .flow = .{ .nodes = nodes } } },
        .metadata = .{ .scalar = .{ .ty = .string, .plain = try allocator.dupe(u8, "hello") } },
    };
    defer attachment.deinit(allocator);

    var copy = try attachment.clone(allocator);
    defer copy.deinit(allocator);
    try std.testing.expect(Attachment.eql(attachment, copy));
    copy.freshness = .fresh;
    try std.testing.expect(!Attachment.eql(attachment, copy));
}

test "Flow preserves nested table and chart attachments" {
    const source =
        \\> metrics = |Name Score| A 1 B 2
        \\> plot = metrics |> chart.bar x = Name y = Score
        \\> row [(~ Summary) metrics plot]
        \\
    ;
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const file = try workspace.repo.createFile("nested-output.ki", 0o100644);
    try file.insert(0, source);
    const source_file = file.asConst();
    var artifact = try workspace.update(&source_file);
    defer artifact.deinit(std.testing.allocator);
    try workspace.runToIdle();

    const cell = artifact.cells.items[artifact.cells.items.len - 1];
    var attachment = (try buildCell(
        std.testing.allocator,
        &workspace,
        source,
        &source_file,
        &artifact,
        cell,
        .{},
    )).?;
    defer attachment.deinit(std.testing.allocator);
    try std.testing.expect(attachment.payload == .flow);
    const flow = attachment.payload.flow;
    try std.testing.expectEqual(@as(usize, 2), flow.attachments.len);
    try std.testing.expect(flow.attachments[0].payload == .table);
    try std.testing.expect(flow.attachments[1].payload == .block);
    try std.testing.expectEqual(artifact.cells.items[0].id, flow.attachments[0].cell_id);
    try std.testing.expectEqual(artifact.cells.items[1].id, flow.attachments[1].cell_id);
    try std.testing.expectEqual(Block.Kind.chart, flow.attachments[1].payload.block.kind);

    var nested_nodes: usize = 0;
    const count = Flow.nodeCount(flow.flow.nodes);
    for (0..count) |index| {
        const node = flow.flow.nodeAt(@intCast(index)) orelse continue;
        if (node.content == .attachment) {
            try std.testing.expectEqual(@as(u32, @intCast(nested_nodes)), node.content.attachment.index);
            nested_nodes += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), nested_nodes);

    var copy = try attachment.clone(std.testing.allocator);
    defer copy.deinit(std.testing.allocator);
    try std.testing.expect(Attachment.eql(attachment, copy));
}
