//! Authoring and mutation planner for workspace tables, seats, columns, and files providers.
//!
//! When initialized with a cached `Artifact` (`Workspace.authoringFor`), every planner reuses
//! its `syntax.Tree` whenever `source_version` matches the store's current change sequence.

const std = @import("std");
const artifact_mod = @import("artifact.zig");
const column_uses = @import("column_uses.zig");
const files_provider = @import("files_provider.zig");
const source_codec = @import("source_codec.zig");
const source_edit = @import("source_edit.zig");
const table_mutation = @import("table_mutation.zig");
const table_plan = @import("table_plan.zig");
const source_mod = @import("../base/source.zig");
const obj_mod = @import("../runtime/object.zig");
const scheduler_mod = @import("../runtime/scheduler.zig");
const table_view = @import("../runtime/table_view.zig");
const type_table = @import("../runtime/type_table.zig");

const Artifact = artifact_mod.Artifact;
const ParsedPage = table_plan.ParsedPage;

/// What a rename's prompt says about a column: its name, and whether an exported binding
/// carries it, so importing pages may read it and a rename does not reach them.
pub const ColumnFacts = struct {
    /// Owned.
    name: []u8,
    exported: bool,

    pub fn deinit(self: *ColumnFacts, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        self.* = undefined;
    }
};

pub const AuthoringPlanner = struct {
    allocator: std.mem.Allocator,
    repo: source_mod.FileStore,
    io_repo: source_mod.FileStore,
    types: *type_table.Table,
    scheduler: *scheduler_mod.Scheduler,
    cached: ?*const Artifact = null,

    fn schedulerNewKey(context: *anyopaque) anyerror![table_mutation.key_len]u8 {
        const sched: *scheduler_mod.Scheduler = @ptrCast(@alignCast(context));
        return sched.env.newKey();
    }

    fn openPage(self: AuthoringPlanner, file: source_mod.FileId) !ParsedPage {
        return ParsedPage.open(self.allocator, self.repo, file, self.cached);
    }

    // Literal table data mutations.

    pub fn formatTableMutation(
        self: AuthoringPlanner,
        mutation: scheduler_mod.TableMutation,
        reason: *[]const u8,
    ) !?table_mutation.RecordWrite {
        const keys: table_mutation.KeySource = .{ .context = @ptrCast(self.scheduler), .next = schedulerNewKey };
        return table_mutation.formatMutation(self.allocator, self.types, mutation, keys, reason);
    }

    pub fn planTableMutation(
        self: AuthoringPlanner,
        mutation: scheduler_mod.TableMutation,
        reason: *[]const u8,
    ) !?table_plan.Plan {
        var write = (try self.formatTableMutation(mutation, reason)) orelse return null;
        defer write.deinit();
        var page = try self.openPage(write.file);
        defer page.deinit();
        return table_mutation.placeIn(self.allocator, &page, &write, reason);
    }

    pub fn formatTableDeleteKeys(
        self: AuthoringPlanner,
        view: table_view.RuntimeTableView,
        keys: []const u64,
        reason: *[]const u8,
    ) !?table_mutation.RecordWrite {
        const source = view.source();
        return table_mutation.formatDeleteKeys(
            self.allocator,
            self.types,
            source,
            keys,
            if (source.isBase()) view.row_type else null,
            view.value.schema.fields_len,
            reason,
        );
    }

    pub fn planTableDeleteKeys(
        self: AuthoringPlanner,
        view: table_view.RuntimeTableView,
        keys: []const u64,
        reason: *[]const u8,
    ) !?table_plan.Plan {
        var write = (try self.formatTableDeleteKeys(view, keys, reason)) orelse return null;
        defer write.deinit();
        var page = try self.openPage(write.file);
        defer page.deinit();
        return table_mutation.placeIn(self.allocator, &page, &write, reason);
    }

    fn isWidenableIntColumn(
        self: AuthoringPlanner,
        view: table_view.RuntimeTableView,
        display_column: usize,
    ) ?struct { source: obj_mod.TableSource, lineage: u64 } {
        const source = view.source();
        if (source.executor != .literal or !source.isSelector()) return null;
        const lineage = view.columnLineage(display_column);
        if (lineage == 0) return null;
        const raw_ty = view.columnType(display_column);
        const inner_ty = switch (self.types.get(raw_ty)) {
            .optional => |inner| inner,
            else => raw_ty,
        };
        if (inner_ty != .int) return null;
        if (view.columnPresentation(display_column).format == .size) return null;
        return .{ .source = source, .lineage = lineage };
    }

    pub fn canWidenTableColumnToDecimal(
        self: AuthoringPlanner,
        view: table_view.RuntimeTableView,
        display_column: usize,
    ) bool {
        const info = self.isWidenableIntColumn(view, display_column) orelse return false;
        var page = self.openPage(info.source.module) catch return false;
        defer page.deinit();
        if (page.has_errors) return false;
        return table_mutation.literalColumnUnannotated(page.tree(), @bitCast(info.source.target), info.lineage);
    }

    fn formatTableCellEditWithPage(
        self: AuthoringPlanner,
        page: ?*const ParsedPage,
        view: table_view.RuntimeTableView,
        row_key: u64,
        display_column: usize,
        value: source_codec.LiteralCellValue,
    ) !?table_mutation.RecordWrite {
        var col_ty = view.columnType(display_column);
        const can_widen = if (value == .decimal) blk: {
            if (page) |parsed| {
                const info = self.isWidenableIntColumn(view, display_column) orelse break :blk false;
                break :blk table_mutation.literalColumnUnannotated(parsed.tree(), @bitCast(info.source.target), info.lineage);
            }
            break :blk self.canWidenTableColumnToDecimal(view, display_column);
        } else false;
        if (can_widen) {
            col_ty = if (self.types.typeIsNullable(col_ty))
                try self.types.intern(.{ .optional = .decimal })
            else
                .decimal;
        }
        return table_mutation.formatCellEdit(
            self.allocator,
            self.types,
            view.source(),
            row_key,
            view.columnLineage(display_column),
            view.columnName(self.types, display_column),
            col_ty,
            value,
        );
    }

    pub fn formatTableCellEdit(
        self: AuthoringPlanner,
        view: table_view.RuntimeTableView,
        row_key: u64,
        display_column: usize,
        value: source_codec.LiteralCellValue,
    ) !?table_mutation.RecordWrite {
        return self.formatTableCellEditWithPage(null, view, row_key, display_column, value);
    }

    pub fn planTableCellEdit(
        self: AuthoringPlanner,
        view: table_view.RuntimeTableView,
        row_key: u64,
        display_column: usize,
        value: source_codec.LiteralCellValue,
    ) !?table_plan.CellEdit {
        const source = view.source();
        if (source.executor != .literal or !source.isSelector()) return null;
        var page = try self.openPage(source.module);
        defer page.deinit();
        if (page.has_errors) return null;
        var write = (try self.formatTableCellEditWithPage(&page, view, row_key, display_column, value)) orelse return null;
        defer write.deinit();
        var reason: []const u8 = "";
        const plan = (try table_mutation.placeIn(self.allocator, &page, &write, &reason)) orelse return null;
        return table_plan.cellEditFromPlan(self.allocator, plan);
    }

    // Structural source edits & seat writebacks.

    pub fn planSeatEditText(
        self: AuthoringPlanner,
        module: source_mod.FileId,
        atom: source_mod.Atom,
        elem: type_table.TypeId,
        text: []const u8,
    ) !?table_plan.Plan {
        const value = source_codec.LiteralCellValue.fromText(self.types, elem, text) orelse return null;
        var page = try self.openPage(module);
        defer page.deinit();
        return source_edit.planSeatEdit(self.allocator, &page, self.types, atom, elem, value);
    }

    pub fn planTableCellEditAt(
        self: AuthoringPlanner,
        module: source_mod.FileId,
        atom: source_mod.Atom,
        elem: type_table.TypeId,
        text: []const u8,
    ) !?table_plan.Plan {
        const value = source_codec.LiteralCellValue.fromText(self.types, elem, text) orelse return null;
        var page = try self.openPage(module);
        defer page.deinit();
        return table_mutation.placeCellAt(self.allocator, &page, self.types, atom, elem, value);
    }

    pub fn planTableRealign(
        self: AuthoringPlanner,
        module: source_mod.FileId,
        pos: u32,
    ) !table_plan.Outcome(table_plan.Plan) {
        var page = try self.openPage(module);
        defer page.deinit();
        return source_edit.planRealign(self.allocator, &page, pos);
    }

    pub fn hasTableColumn(
        self: AuthoringPlanner,
        module: source_mod.FileId,
        target: source_edit.ColumnTarget,
    ) !bool {
        var page = try self.openPage(module);
        defer page.deinit();
        return source_edit.hasColumn(&page, target);
    }

    pub fn planTableColumnInsert(
        self: AuthoringPlanner,
        module: source_mod.FileId,
        target: source_edit.ColumnTarget,
        side: source_edit.ColumnSide,
        name: []const u8,
    ) !table_plan.Outcome(table_plan.Plan) {
        var page = try self.openPage(module);
        defer page.deinit();
        return source_edit.planColumnInsert(self.allocator, &page, target, side, name);
    }

    pub fn planTableColumnDelete(
        self: AuthoringPlanner,
        module: source_mod.FileId,
        target: source_edit.ColumnTarget,
    ) !table_plan.Outcome(source_edit.ColumnDelete) {
        var page = try self.openPage(module);
        defer page.deinit();
        return source_edit.planColumnDelete(self.allocator, &page, target);
    }

    pub fn tableColumnFacts(
        self: AuthoringPlanner,
        artifact: *const Artifact,
        source: *const source_mod.Source,
        target: source_edit.ColumnTarget,
    ) !?ColumnFacts {
        const view = self.columnUseInput(artifact, source) orelse return null;
        var page = try ParsedPage.openSource(self.allocator, source.*, artifact);
        defer page.deinit();
        const column = (try source_edit.columnName(self.allocator, &page, target)) orelse return null;
        errdefer self.allocator.free(column.name);
        var uses = try column_uses.find(self.allocator, view, column.table, column.name);
        defer uses.deinit(self.allocator);
        return .{ .name = column.name, .exported = uses.exported };
    }

    pub fn planTableColumnRename(
        self: AuthoringPlanner,
        artifact: *const Artifact,
        source: *const source_mod.Source,
        target: source_edit.ColumnTarget,
        name: []const u8,
    ) !table_plan.Outcome(table_plan.Plan) {
        var page = try ParsedPage.openSource(self.allocator, source.*, artifact);
        defer page.deinit();
        if (page.has_errors) return .{ .rejected = table_plan.syntax_errors_reason };
        const column = (try source_edit.columnName(self.allocator, &page, target)) orelse return .not_applicable;
        defer self.allocator.free(column.name);
        const view = self.columnUseInput(artifact, source) orelse return .{ .rejected = "the page is still being checked" };
        var uses = try column_uses.find(self.allocator, view, column.table, column.name);
        defer uses.deinit(self.allocator);
        return source_edit.planColumnRename(self.allocator, &page, target, name, uses.atoms);
    }

    fn columnUseInput(
        self: AuthoringPlanner,
        artifact: *const Artifact,
        source: *const source_mod.Source,
    ) ?column_uses.Input {
        const checked = if (artifact.check) |*c| c else return null;
        return .{
            .source = source,
            .parse_tree = &artifact.parse.tree,
            .typed_tree = &checked.tree,
            .types = self.types,
            .defs = checked.defs.items,
            .cells = artifact.cells.items,
            .scopes = checked.scopes.items,
        };
    }

    // Files provider mutations.

    pub fn planFilesMutation(
        self: AuthoringPlanner,
        mutation: scheduler_mod.TableMutation,
        reason: *[]const u8,
    ) !?files_provider.Plan {
        return files_provider.plan(self.allocator, self.io_repo, &self.scheduler.files, mutation, reason);
    }

    pub fn planFilesInsertNames(
        self: AuthoringPlanner,
        source: obj_mod.TableSource,
        names: []const []const u8,
        reason: *[]const u8,
    ) !?files_provider.Plan {
        return files_provider.planInsertNames(self.allocator, self.io_repo, &self.scheduler.files, source, names, reason);
    }

    pub fn planFilesDeleteKeys(
        self: AuthoringPlanner,
        source: obj_mod.TableSource,
        keys: []const u64,
        reason: *[]const u8,
    ) !?files_provider.Plan {
        return files_provider.planDeleteKeys(self.allocator, self.io_repo, &self.scheduler.files, source, keys, reason);
    }

    pub fn applyTableMutation(
        self: AuthoringPlanner,
        mutation: scheduler_mod.TableMutation,
    ) anyerror!scheduler_mod.TableMutationResult {
        switch (mutation.target.source.executor) {
            .literal => {
                var reason: []const u8 = "";
                var mutation_plan = (try self.planTableMutation(mutation, &reason)) orelse
                    return .{ .rejected = reason };
                defer mutation_plan.deinit(self.allocator);
                try table_plan.apply(self.repo, &mutation_plan);
                return .applied;
            },
            .files => {
                var reason: []const u8 = "";
                var files_plan = (try self.planFilesMutation(mutation, &reason)) orelse
                    return .{ .rejected = reason };
                defer files_plan.deinit(self.allocator);
                try files_provider.apply(self.allocator, self.io_repo, &files_plan);
                return .applied;
            },
            .none, .csv, .database, .host => return .{ .rejected = null },
        }
    }
};
