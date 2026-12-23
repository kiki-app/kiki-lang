//! Source edit plan types, application helpers, parsed-page borrowing, and row-sequence
//! unpacking shared by table mutation, column authoring, and files provider planners.

const std = @import("std");
const artifact_mod = @import("artifact.zig");
const source_codec = @import("source_codec.zig");
const source_mod = @import("../base/source.zig");
const parse = @import("../compiler/parse.zig");
const syntax = @import("../ir/syntax.zig");
const obj_mod = @import("../runtime/object.zig");
const type_table = @import("../runtime/type_table.zig");

pub const no_table_reason = "no table here";
pub const syntax_errors_reason = "the document has syntax errors";

/// Result of an authoring command planner: a planned edit, not applicable at the cursor/target,
/// or rejected with a user-facing static reason.
pub fn Outcome(comptime T: type) type {
    return union(enum) {
        ok: T,
        not_applicable,
        rejected: []const u8,
    };
}

pub const Edit = struct {
    start: u32,
    end: u32,
    replacement: []u8,
};

pub const Plan = struct {
    file: source_mod.FileId,
    edits: []Edit,

    pub fn deinit(self: *Plan, allocator: std.mem.Allocator) void {
        for (self.edits) |edit| allocator.free(edit.replacement);
        allocator.free(self.edits);
        self.* = undefined;
    }
};

/// One cell's write: the cell's own text, and the whitespace after it when that must change
/// to keep the next cell in place. The two stay separate edits so a concurrent realign of the
/// whitespace and a concurrent write of the content compose instead of conflicting.
pub const CellEdit = struct {
    file: source_mod.FileId,
    content: Edit,
    pad: ?Edit,

    pub fn deinit(self: *CellEdit, allocator: std.mem.Allocator) void {
        allocator.free(self.content.replacement);
        if (self.pad) |pad| allocator.free(pad.replacement);
        self.* = undefined;
    }
};

pub fn applyCellEdit(repo: source_mod.FileStore, edit: *const CellEdit) !void {
    const file = try repo.openFile(edit.file);
    // The pad follows the content in the text, so it goes first and the content's offsets hold.
    if (edit.pad) |pad| try applyEdit(file, pad);
    try applyEdit(file, edit.content);
}

fn applyEdit(file: source_mod.File, edit: Edit) !void {
    if (edit.end > edit.start) try file.delete(edit.start, edit.end - edit.start);
    if (edit.replacement.len > 0) try file.insert(edit.start, edit.replacement);
}

/// A placed one-cell update as the grid applies it: the content edit and, after it in the
/// text, the pad. Takes the plan's edits.
pub fn cellEditFromPlan(allocator: std.mem.Allocator, plan_value: Plan) ?CellEdit {
    defer allocator.free(plan_value.edits);
    if (plan_value.edits.len == 0 or plan_value.edits.len > 2) {
        for (plan_value.edits) |edit| allocator.free(edit.replacement);
        return null;
    }
    return .{
        .file = plan_value.file,
        .content = plan_value.edits[0],
        .pad = if (plan_value.edits.len == 2) plan_value.edits[1] else null,
    };
}

pub fn apply(repo: source_mod.FileStore, plan_value: *const Plan) !void {
    const file = try repo.openFile(plan_value.file);
    var i = plan_value.edits.len;
    while (i > 0) {
        i -= 1;
        try applyEdit(file, plan_value.edits[i]);
    }
}

/// Holds a document's rendered bytes and `syntax.Tree` for authoring planners. Reuses an
/// already-parsed `Artifact` whenever its `source_version` matches the store's current change
/// sequence, avoiding redundant parses on interactive commands.
pub const ParsedPage = struct {
    allocator: std.mem.Allocator,
    source: source_mod.Source,
    bytes: []u8,
    borrowed_tree: ?*const syntax.Tree = null,
    owned_parse: ?parse.Output = null,
    has_errors: bool = false,

    pub fn open(
        allocator: std.mem.Allocator,
        repo: source_mod.FileStore,
        file: source_mod.FileId,
        cached: ?*const artifact_mod.Artifact,
    ) !ParsedPage {
        const source = try repo.openFileConst(file);
        return openSource(allocator, source, cached);
    }

    pub fn openSource(
        allocator: std.mem.Allocator,
        source: source_mod.Source,
        cached: ?*const artifact_mod.Artifact,
    ) !ParsedPage {
        const bytes = try source.render(allocator);
        errdefer allocator.free(bytes);
        if (cached) |art| {
            if (art.module == source.id and try source.store.fileUnchangedSince(source.id, art.source_version, allocator)) {
                return .{
                    .allocator = allocator,
                    .source = source,
                    .bytes = bytes,
                    .borrowed_tree = &art.parse.tree,
                    .has_errors = art.parse.diagnostics.items.len != 0,
                };
            }
        }
        const parsed = try parse.run(.{ .allocator = allocator, .module = source.id, .source = &source });
        return .{
            .allocator = allocator,
            .source = source,
            .bytes = bytes,
            .owned_parse = parsed,
            .has_errors = parsed.diagnostics.items.len != 0,
        };
    }

    pub fn tree(self: *const ParsedPage) *const syntax.Tree {
        if (self.borrowed_tree) |t| return t;
        return &self.owned_parse.?.tree;
    }

    pub fn deinit(self: *ParsedPage) void {
        if (self.owned_parse) |*p| p.deinit();
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
};

/// Read-only view over runtime insert rows, which arrive as either a `*obj.Table` or a sequence
/// (`.vector`/`.column`) of `*obj.Record`.
pub const RowSequence = union(enum) {
    table: *obj_mod.Table,
    records: struct { seq: *anyopaque, count: usize },

    pub fn init(rows: *obj_mod.ObjectHeader) ?RowSequence {
        return switch (rows.type_tag) {
            .table => .{ .table = @ptrCast(@alignCast(rows)) },
            .vector, .column => blk: {
                const seq: *anyopaque = @ptrCast(rows);
                const info = obj_mod.seqInfo(seq);
                if (info.data_type != .record) break :blk null;
                break :blk .{ .records = .{ .seq = seq, .count = info.len } };
            },
            else => null,
        };
    }

    pub fn len(self: RowSequence) usize {
        return switch (self) {
            .table => |t| t.row_count,
            .records => |r| r.count,
        };
    }

    pub const FieldResult = enum { present, absent, invalid_row };

    /// Formats field `name` of `row` into `writer`.
    pub fn formatField(
        self: RowSequence,
        types: *const type_table.Table,
        ty: type_table.TypeId,
        row: usize,
        name: []const u8,
        quoting: source_codec.CellQuoting,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!FieldResult {
        switch (self) {
            .table => |t| {
                for (0..t.schema.fields_len) |slot| {
                    if (!std.mem.eql(u8, t.schema.fieldName(slot), name)) continue;
                    try source_codec.formatColumnSlot(types, ty, t.col(slot).data, row, quoting, writer);
                    return .present;
                }
                return .absent;
            },
            .records => |r| {
                const record = obj_mod.seqElement(*obj_mod.Record, obj_mod.seqResolve(r.seq, row));
                if (@intFromPtr(record) == 0) return .invalid_row;
                for (0..record.schema.fields_len) |slot| {
                    if (!std.mem.eql(u8, record.schema.fieldName(slot), name)) continue;
                    try source_codec.formatSourceCell(types, ty, record.valuesPtr()[slot].bits, quoting, writer);
                    return .present;
                }
                return .absent;
            },
        }
    }

    /// Reads a required string field `name` from `row`, returning null if missing or invalid.
    pub fn stringField(self: RowSequence, row: usize, name: []const u8) ?[]const u8 {
        switch (self) {
            .table => |t| {
                const slot = for (0..t.schema.fields_len) |s| {
                    if (std.mem.eql(u8, t.schema.fieldName(s), name)) break s;
                } else return null;
                return obj_mod.seqString(obj_mod.seqResolve(t.col(slot).data, row));
            },
            .records => |r| {
                const record = obj_mod.seqElement(*obj_mod.Record, obj_mod.seqResolve(r.seq, row));
                if (@intFromPtr(record) == 0) return null;
                const slot = for (0..record.schema.fields_len) |s| {
                    if (std.mem.eql(u8, record.schema.fieldName(s), name)) break s;
                } else return null;
                const value = record.valuesPtr()[slot];
                if (value.bits == 0) return null;
                return obj_mod.ptrFromInt(*obj_mod.StringObject, value.bits).asSlice();
            },
        }
    }
};

pub fn lineStart(bytes: []const u8, offset: u32) u32 {
    var start = offset;
    while (start > 0 and bytes[start - 1] != '\n') start -= 1;
    return start;
}

pub fn lineEnd(bytes: []const u8, offset: u32) u32 {
    var end = offset;
    while (end < bytes.len and bytes[end] != '\n') end += 1;
    return end;
}

/// Whether `node_id` is a constant literal cell value (literal, bareword name when allowed,
/// nullary variant, or negated numeric literal).
pub fn isLiteralCellNode(tree: *const syntax.Tree, node_id: syntax.NodeId, allow_bareword: bool) bool {
    const node = tree.node(node_id);
    return switch (node.tag) {
        .literal, .variant => true,
        .name => allow_bareword,
        .unary => node.unary().op == .neg and tree.node(node.unary().operand).tag == .literal,
        else => false,
    };
}

/// Finds a constant literal value node addressed by `atom`.
pub fn literalCellNodeByAtom(tree: *const syntax.Tree, atom: source_mod.Atom, allow_bareword: bool) ?syntax.NodeId {
    const candidate = tree.nodeByAtom(atom, .literal) orelse
        (if (allow_bareword) tree.nodeByAtom(atom, .name) else null) orelse
        tree.nodeByAtom(atom, .variant) orelse
        tree.nodeByAtom(atom, .unary) orelse
        return null;
    return if (isLiteralCellNode(tree, candidate, allow_bareword)) candidate else null;
}

/// The name a table literal is bound to, exported or not; empty when it is not bound to one.
pub fn bindingName(tree: *const syntax.Tree, table: syntax.NodeId) []const u8 {
    for (tree.nodes.items) |node| {
        if (node.tag != .binding or node.binding().value != table) continue;
        const name_node = tree.node(node.binding().name);
        if (name_node.tag == .name or name_node.tag == .bind_pattern) return tree.symbols.name(name_node.a);
        return "";
    }
    return "";
}
