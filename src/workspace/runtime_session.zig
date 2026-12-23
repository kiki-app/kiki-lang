//! Runtime execution session for a workspace: reactive scheduler, global linkage slots,
//! host environment wiring, parameter overrides, and host provider collections.

const std = @import("std");
const source_mod = @import("../base/source.zig");
const symbol_table = @import("../base/symbol_table.zig");
const cell_mod = @import("../compiler/cell.zig");
const check = @import("../compiler/check.zig");
const context_mod = @import("../compiler/context.zig");
const module_mod = @import("../compiler/module.zig");
const bytecode = @import("../runtime/bytecode.zig");
const obj_mod = @import("../runtime/object.zig");
const scheduler_mod = @import("../runtime/scheduler.zig");
const table_parse = @import("../runtime/table_parse.zig");
const table_view_mod = @import("../runtime/table_view.zig");
const temporal_mod = @import("../runtime/temporal.zig");
const type_table = @import("../runtime/type_table.zig");

pub const RunResult = enum {
    idle,
    pending,
};

pub const TaskTarget = union(enum) {
    cell: cell_mod.CellId,
    cell_at: struct { id: cell_mod.CellId, index: usize },
    table_action: struct {
        id: cell_mod.CellId,
        ty: type_table.TypeId,
        row_key: u64,
        column_key: u64,
        action_index: usize = 0,
    },
    table_view_action: struct {
        producer: cell_mod.CellId,
        table_view: table_view_mod.RuntimeTableView,
        row_key: u64,
        column_key: u64,
        action_index: usize = 0,
    },
};

/// Stable assignment of def cells to global slots; the slot survives recompiles so reader
/// bytecode stays byte-equal when only the def's body changes.
pub const Linkage = struct {
    allocator: std.mem.Allocator,
    slots: std.AutoHashMap(bytecode.CellId, u16),
    free_slots: std.ArrayList(u16) = .empty,
    next_slot: u16 = 0,

    pub fn init(allocator: std.mem.Allocator) Linkage {
        return .{
            .allocator = allocator,
            .slots = std.AutoHashMap(bytecode.CellId, u16).init(allocator),
        };
    }

    pub fn deinit(self: *Linkage) void {
        self.free_slots.deinit(self.allocator);
        self.slots.deinit();
    }

    pub fn slotFor(self: *Linkage, cell_id: bytecode.CellId) !u16 {
        const entry = try self.slots.getOrPut(cell_id);
        if (!entry.found_existing) {
            if (self.free_slots.pop()) |recycled| {
                entry.value_ptr.* = recycled;
            } else {
                if (self.next_slot == std.math.maxInt(u16)) {
                    _ = self.slots.remove(cell_id);
                    return error.OutOfMemory;
                }
                entry.value_ptr.* = self.next_slot;
                self.next_slot += 1;
            }
        }
        return entry.value_ptr.*;
    }

    pub fn release(self: *Linkage, cell_id: bytecode.CellId, scheduler: *const scheduler_mod.Scheduler) void {
        const slot = self.slots.get(cell_id) orelse return;
        if (!scheduler.canRecycleSlot(slot)) return;
        _ = self.slots.remove(cell_id);
        self.free_slots.append(self.allocator, slot) catch {};
    }
};

/// A host collection served through one host capability: `<module>.<member>` reads as a
/// typed provider table, and its declared write facts derive the accepted insert/update
/// inputs. Register before compiling documents that read the collection.
pub const HostCollectionSpec = struct {
    module: []const u8,
    member: []const u8,
    op: []const u8,
    columns: []const Column,
    insert: []const []const u8 = &.{},
    update: []const []const u8 = &.{},
    can_delete: bool = false,

    pub const Column = struct {
        name: []const u8,
        ty: type_table.TypeId = .string,
        nullable: bool = false,
    };
};

pub const RuntimeSession = struct {
    allocator: std.mem.Allocator,
    repo: source_mod.FileStore,
    scheduler: scheduler_mod.Scheduler,
    linkage: Linkage,
    /// Host-registered provider collections: checker facts and runtime dispatch descriptors.
    host_collections_check: std.ArrayList(check.HostCollection) = .empty,
    host_collections_runtime: std.ArrayList(scheduler_mod.HostCollection) = .empty,
    host_collection_strings: std.ArrayList([]u8) = .empty,

    pub fn init(
        allocator: std.mem.Allocator,
        repo: source_mod.FileStore,
        columnar_decoder: ?table_parse.ColumnarDecoder,
    ) RuntimeSession {
        var session: RuntimeSession = .{
            .allocator = allocator,
            .repo = repo,
            .scheduler = scheduler_mod.Scheduler.init(allocator),
            .linkage = Linkage.init(allocator),
        };
        session.scheduler.setRepo(repo);
        session.scheduler.env.module_repo = repo;
        session.scheduler.vm.columnar_decoder = columnar_decoder;
        return session;
    }

    pub fn deinit(self: *RuntimeSession) void {
        self.linkage.deinit();
        self.host_collections_check.deinit(self.allocator);
        self.host_collections_runtime.deinit(self.allocator);
        for (self.host_collection_strings.items) |bytes| self.allocator.free(bytes);
        self.host_collection_strings.deinit(self.allocator);
        self.scheduler.deinit();
        self.* = undefined;
    }

    pub fn prepareTaskRuntime(
        self: *RuntimeSession,
        types: *type_table.Table,
        table_executor: scheduler_mod.TableMutationCallback,
        table_executor_context: ?*anyopaque,
    ) void {
        self.scheduler.setTypes(types);
        self.scheduler.env.setTableExecutor(table_executor, table_executor_context);
    }

    pub fn ioRepo(self: *const RuntimeSession) source_mod.FileStore {
        return self.scheduler.env.repo orelse self.repo;
    }

    pub fn setIoRepo(self: *RuntimeSession, repo: source_mod.FileStore) void {
        if (self.scheduler.env.repo) |existing| if (existing.eql(repo)) return;
        self.scheduler.setRepo(repo);
    }

    pub fn setHostIo(self: *RuntimeSession, io: *const std.Io) void {
        self.scheduler.env.io = io.*;
        self.scheduler.env.setClockCallback(hostClockCallback, @constCast(io));
    }

    fn hostClockCallback(context: ?*anyopaque) i64 {
        const io: *const std.Io = @ptrCast(@alignCast(context.?));
        return std.Io.Timestamp.now(io.*, .real).toMicroseconds();
    }

    pub fn setSearchFilesCallback(
        self: *RuntimeSession,
        callback: ?scheduler_mod.SearchFilesCallback,
        context: ?*anyopaque,
    ) void {
        self.scheduler.files.search_callback = callback;
        self.scheduler.files.search_context = context;
    }

    pub fn registerHostCollection(
        self: *RuntimeSession,
        types: *type_table.Table,
        spec: HostCollectionSpec,
    ) !void {
        for (spec.columns) |column| {
            if (std.mem.eql(u8, column.name, "key")) return error.ReservedColumnName;
        }
        const row_ty = try collectionRecordType(types, spec.columns);
        if (spec.insert.len > 0 or spec.update.len > 0 or spec.can_delete) {
            try types.setTableFacts(row_ty, .{
                .insert_row = if (spec.insert.len > 0) try stringRecordType(types, spec.insert) else null,
                .update_row = if (spec.update.len > 0) try stringRecordType(types, spec.update) else null,
                .can_delete = spec.can_delete,
            });
        }
        const alias = try self.allocator.dupe(u8, spec.module);
        try self.host_collection_strings.append(self.allocator, alias);
        const member = try self.allocator.dupe(u8, spec.member);
        try self.host_collection_strings.append(self.allocator, member);
        const op = try self.allocator.dupe(u8, spec.op);
        try self.host_collection_strings.append(self.allocator, op);
        const id: u32 = @intCast(self.host_collections_check.items.len);
        const effect_label = try self.allocator.print("host-table:{s}.{s}", .{ spec.module, spec.member });
        try self.host_collection_strings.append(self.allocator, effect_label);
        const effect_name = try types.internName(effect_label);
        try self.host_collections_check.append(self.allocator, .{
            .alias = alias,
            .member = member,
            .id = id,
            .effect_name = effect_name,
            .row_ty = row_ty,
        });
        try self.host_collections_runtime.append(self.allocator, .{ .op = op, .row_ty = row_ty });
        self.scheduler.host_tables.collections = self.host_collections_runtime.items;
    }

    pub fn displayZoneFor(self: *const RuntimeSession, ctx: context_mod.Context) temporal_mod.Zone {
        return switch (ctx.timezone) {
            .local => self.scheduler.env.host_zone,
            .utc => .utc,
            .offset => |minutes| .fixed(@as(i64, minutes) * temporal_mod.us_per_min),
            .named => |name| self.scheduler.env.zoneForName(name.slice()) orelse .utc,
        };
    }

    pub fn run(self: *RuntimeSession, budget: usize) !RunResult {
        _ = try self.scheduler.run(budget);
        return if (self.scheduler.pending() > 0) .pending else .idle;
    }

    pub fn runToIdle(self: *RuntimeSession) !void {
        while (try self.run(100_000) == .pending) {}
    }

    pub fn runAction(
        self: *RuntimeSession,
        types: *type_table.Table,
        target: TaskTarget,
        context: scheduler_mod.TaskContext,
    ) !scheduler_mod.RunTaskResult {
        return switch (target) {
            .cell => |id| self.scheduler.runTaskWithContext(@bitCast(id), context),
            .cell_at => |at| self.scheduler.runTaskAtWithContext(@bitCast(at.id), at.index, context),
            .table_action => |a| {
                const view = self.scheduler.cellView(@bitCast(a.id)) orelse return .not_task;
                const bits = view.value orelse return .not_task;
                const table_view = table_view_mod.RuntimeTableView.init(types, a.ty, bits) orelse return .not_task;
                return self.runTableViewAction(types, a.id, table_view, a.row_key, a.column_key, a.action_index, context);
            },
            .table_view_action => |a| self.runTableViewAction(
                types,
                a.producer,
                a.table_view,
                a.row_key,
                a.column_key,
                a.action_index,
                context,
            ),
        };
    }

    fn runTableViewAction(
        self: *RuntimeSession,
        types: *type_table.Table,
        producer: cell_mod.CellId,
        table_view: table_view_mod.RuntimeTableView,
        row_key: u64,
        column_key: u64,
        action_index: usize,
        context: scheduler_mod.TaskContext,
    ) !scheduler_mod.RunTaskResult {
        const row = table_view.rowOfKey(row_key) orelse return .not_task;
        const column = table_view.columnOfKey(types, column_key) orelse return .not_task;
        if (table_view.cellView(column, row)) |cell_view| {
            return self.scheduler.runViewTaskWithContext(
                @bitCast(producer),
                obj_mod.intFromPtr(cell_view),
                action_index,
                context,
            );
        }
        return .not_task;
    }

    /// Applies one compiled module's prototypes, clock pins, and params to the scheduler,
    /// replacing `state_cells` and `state_param_symbols` in place and reclaiming removed slots.
    pub fn applyModule(
        self: *RuntimeSession,
        types: *type_table.Table,
        symbols: *const symbol_table.Table,
        module: module_mod.ModuleId,
        state_cells: *std.ArrayList(bytecode.CellId),
        state_param_symbols: *std.ArrayList(symbol_table.SymbolId),
        prototypes: []const *bytecode.Prototype,
        cells: []const cell_mod.Cell,
        checked_opt: ?*const check.Output,
    ) !void {
        // The show op renders values through the type table during ordinary cell evaluation, so
        // the scheduler/VM need it wired before runToIdle, not just at task-run time.
        self.scheduler.setTypes(types);

        var next_cells: std.ArrayList(bytecode.CellId) = .empty;
        errdefer next_cells.deinit(self.allocator);
        for (prototypes) |proto| {
            if (proto.cell_id) |id| try next_cells.append(self.allocator, id);
        }

        for (state_cells.items) |old_id| {
            const kept = for (next_cells.items) |new_id| {
                if (new_id == old_id) break true;
            } else false;
            if (!kept) self.scheduler.removeCell(old_id);
        }

        for (prototypes) |proto| {
            if (proto.cell_id) |id| {
                try self.scheduler.setCell(id, proto);
            } else {
                proto.release(self.allocator);
            }
        }
        for (cells) |cell| {
            try self.scheduler.pinCellClock(@bitCast(cell.id), cell.today);
        }

        var next_params: std.ArrayList(symbol_table.SymbolId) = .empty;
        errdefer next_params.deinit(self.allocator);
        if (checked_opt) |output| {
            for (output.defs.items) |def| {
                if (def.param_elem == .none) continue;
                const def_cell = def.cell orelse continue;
                var decoration: scheduler_mod.ParamDecoration = .{};
                if (check.decoratedControl(&output.tree, symbols, def_cell.atom)) |control| {
                    decoration = .{
                        .control = control.spec.control,
                        .min_bits = control.slider[0],
                        .max_bits = control.slider[1],
                        .options = control.options(symbols),
                    };
                }
                try self.scheduler.registerParam(
                    .{ .module = def_cell.module, .symbol = def.symbol },
                    try self.linkage.slotFor(@bitCast(def_cell)),
                    def.param_elem,
                    decoration,
                );
                try next_params.append(self.allocator, def.symbol);
            }
        }
        for (state_param_symbols.items) |old_sym| {
            if (std.mem.indexOfScalar(symbol_table.SymbolId, next_params.items, old_sym) == null) {
                self.scheduler.unregisterParam(.{ .module = module, .symbol = old_sym });
            }
        }
        state_param_symbols.deinit(self.allocator);
        state_param_symbols.* = next_params;

        // Reclaim slots of removed cells after old params are unregistered and new cells installed.
        for (state_cells.items) |old_id| {
            const kept = for (next_cells.items) |new_id| {
                if (new_id == old_id) break true;
            } else false;
            if (!kept) self.linkage.release(old_id, &self.scheduler);
        }

        state_cells.deinit(self.allocator);
        state_cells.* = next_cells;
    }

    /// Removes all cells and parameter registrations owned by `module` and recycles any linkage
    /// slots no longer referenced by other modules.
    pub fn removeModule(
        self: *RuntimeSession,
        module: module_mod.ModuleId,
        state_cells: *std.ArrayList(bytecode.CellId),
        state_param_symbols: *std.ArrayList(symbol_table.SymbolId),
    ) void {
        for (state_cells.items) |cell_id| {
            self.scheduler.removeCell(cell_id);
        }
        for (state_param_symbols.items) |sym| {
            self.scheduler.unregisterParam(.{ .module = module, .symbol = sym });
        }
        state_param_symbols.clearRetainingCapacity();
        for (state_cells.items) |cell_id| {
            self.linkage.release(cell_id, &self.scheduler);
        }
        state_cells.clearRetainingCapacity();
    }
};

fn stringRecordType(types: *type_table.Table, names: []const []const u8) !type_table.TypeId {
    var fields: [obj_mod.max_table_columns]type_table.Field = undefined;
    if (names.len > fields.len) return error.TooManyColumns;
    for (names, 0..) |name, index| {
        fields[index] = .{ .name = try types.internName(name), .ty = .string };
    }
    return types.intern(.{ .record = .{ .fields = fields[0..names.len], .ordered = true } });
}

fn collectionRecordType(types: *type_table.Table, columns: []const HostCollectionSpec.Column) !type_table.TypeId {
    var fields: [obj_mod.max_table_columns]type_table.Field = undefined;
    if (columns.len > fields.len) return error.TooManyColumns;
    for (columns, 0..) |column, index| {
        const ty = if (column.nullable) try types.intern(.{ .optional = column.ty }) else column.ty;
        fields[index] = .{ .name = try types.internName(column.name), .ty = ty };
    }
    return types.intern(.{ .record = .{ .fields = fields[0..columns.len], .ordered = true } });
}
