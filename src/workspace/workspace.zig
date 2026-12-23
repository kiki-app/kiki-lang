//! Workspace: coordinates module graph resolution, compilation, reactive execution, and
//! authoring planners over a `source.FileStore`.
//!
//! `update` runs the full pipeline (parse -> desugar -> check -> lower -> relational/optimize -> emit);
//! `beginCompile` steps through stages cooperatively for interactive hosts.

const std = @import("std");
const check = @import("../compiler/check.zig");
const desugar = @import("../compiler/desugar.zig");
const diagnostic = @import("../compiler/diagnostic.zig");
const parse = @import("../compiler/parse.zig");
const source_mod = @import("../base/source.zig");
const symbol_table = @import("../base/symbol_table.zig");
const type_abi = @import("../runtime/type_abi.zig");
const type_table = @import("../runtime/type_table.zig");
const source_codec = @import("source_codec.zig");
const cell_mod = @import("../compiler/cell.zig");
const context_mod = @import("../compiler/context.zig");
const doc_mod = @import("../compiler/doc.zig");
const module_mod = @import("../compiler/module.zig");
const native = @import("../runtime/native.zig");
const scheduler_mod = @import("../runtime/scheduler.zig");
const temporal_mod = @import("../runtime/temporal.zig");
const artifact_mod = @import("artifact.zig");
const table_mutation = @import("table_mutation.zig");
const debug_report = @import("debug_report.zig");
const compile_job = @import("compile_job.zig");
const module_graph = @import("module_graph.zig");
const runtime_session = @import("runtime_session.zig");
const authoring_planner = @import("authoring_planner.zig");
const std_registry = @import("../compiler/std_registry.zig");
const table_parse = @import("../runtime/table_parse.zig");

pub const CellStatus = scheduler_mod.CellStatus;
pub const CellView = scheduler_mod.CellView;
pub const ExternalHostRead = scheduler_mod.ExternalHostRead;
pub const StatusCallback = scheduler_mod.StatusCallback;
pub const ReadUrlCallback = scheduler_mod.ReadUrlCallback;
pub const Host = scheduler_mod.Host;
pub const EnvCallback = scheduler_mod.EnvCallback;
pub const EnvResult = scheduler_mod.EnvResult;
pub const ReadFailure = scheduler_mod.ReadFailure;
pub const ReadUrlResult = scheduler_mod.ReadUrlResult;
pub const TableMutation = scheduler_mod.TableMutation;
pub const TableMutationPlan = table_mutation.Plan;
pub const TableCellEdit = table_mutation.CellEdit;
pub const TableMutationResult = scheduler_mod.TableMutationResult;
pub const TableMutationOutcome = scheduler_mod.TableMutationOutcome;
pub const RecordWrite = table_mutation.RecordWrite;
pub const TableMutationCallback = scheduler_mod.TableMutationCallback;
pub const TableSelection = scheduler_mod.TableSelection;
pub const TaskContext = scheduler_mod.TaskContext;
pub const LiteralCellValue = source_codec.LiteralCellValue;
pub const Interface = module_mod.Interface;
pub const InterfaceEntry = module_mod.InterfaceEntry;

const ModuleGraph = module_graph.ModuleGraph;
const RuntimeSession = runtime_session.RuntimeSession;
pub const AuthoringPlanner = authoring_planner.AuthoringPlanner;
pub const ImportRecord = module_graph.ImportRecord;
pub const StdLoadPolicy = module_graph.StdLoadPolicy;

pub const Stage = debug_report.Stage;
pub const StageSet = debug_report.StageSet;
pub const parseStages = debug_report.parseStages;
pub const CompileJob = compile_job.CompileJob;

pub const std_prelude_source = std_registry.std_prelude_source;
pub const StdModuleSpec = std_registry.StdModuleSpec;
pub const std_modules = std_registry.std_modules;
pub const stdModuleSource = std_registry.stdModuleSource;

pub const Doc = struct {
    summary: []const u8 = "",
    body: []const u8 = "",
    location: ?cell_mod.CellId = null,
    origin: enum { def, native },

    pub fn deinit(self: *Doc, allocator: std.mem.Allocator) void {
        allocator.free(self.summary);
        allocator.free(self.body);
        self.* = undefined;
    }
};

pub const ContextDirective = artifact_mod.ContextDirective;
pub const Artifact = artifact_mod.Artifact;

/// Infers spelled Kiki data-type annotations (without leading `:`, e.g. `"int"`, `"date?"`, or
/// null when non-data / uninferable) for the columns of a standalone scratch table literal source.
pub fn inferTableColumnTypes(allocator: std.mem.Allocator, table_source: []const u8, expected_cols: usize) ![]?[]const u8 {
    const out = try allocator.alloc(?[]const u8, expected_cols);
    @memset(out, null);
    errdefer {
        for (out) |item| if (item) |text| allocator.free(text);
        allocator.free(out);
    }

    var scratch = source_mod.MemStore.init(allocator);
    defer scratch.deinit();
    const file = try scratch.createFile("columns.ki", 0o100644);
    try file.insert(0, table_source);
    const source = file.asConst();
    var symbols = try symbol_table.Table.init(allocator);
    defer symbols.deinit();
    var types = try type_table.Table.init(allocator);
    defer types.deinit();
    var parsed = try parse.run(.{ .allocator = allocator, .module = file.id, .source = &source });
    defer parsed.deinit();
    var desugared = try desugar.run(.{ .allocator = allocator, .module = file.id, .source = &source, .syntax = &parsed.tree, .symbols = &symbols });
    defer desugared.deinit(allocator);
    var checked = try check.run(.{ .allocator = allocator, .module = file.id, .types = &types, .symbols = &symbols, .desugar = &desugared });
    defer checked.deinit(allocator);

    const table_type = for (checked.defs.items) |def| {
        if (def.ty != .none and types.get(def.ty) == .table) break def.ty;
    } else return out;
    const fields = types.get(types.get(table_type).table).record.fields;
    if (fields.len != expected_cols) return out;
    for (fields, 0..) |field, index| {
        if (type_abi.dataTypeFor(&types, field.ty) == null) continue;
        var spelled: std.Io.Writer.Allocating = .init(allocator);
        defer spelled.deinit();
        try types.format(field.ty, &spelled.writer);
        out[index] = try allocator.dupe(u8, spelled.written()[1..]); // past the leading `:`
    }
    return out;
}

pub const InitOptions = struct {
    std_load_policy: StdLoadPolicy = .lazy_modules,
    /// Additional std modules supplied by the embedding host, resolved through the same
    /// qualified lookup, lazy loading, and doc machinery as the built-in modules.
    /// The specs and their sources must outlive the workspace.
    host_modules: []const StdModuleSpec = &.{},
    /// Optional binary columnar table decoder (`.kcl`) supplied by the embedding host.
    columnar_decoder: ?table_parse.ColumnarDecoder = null,
};

pub const Workspace = struct {
    allocator: std.mem.Allocator,
    repo: source_mod.FileStore,
    owned_repo: ?*source_mod.MemStore = null,
    symbols: symbol_table.Table,
    types: type_table.Table,
    modules: ModuleGraph,
    runtime: RuntimeSession,
    /// Each native's parsed signature scheme, keyed by native id; filled once at init and read by
    /// the checker (check.Input.native_schemes).
    native_schemes: [native.entries.len]type_table.TypeId = undefined,
    /// When set, the SSA pipeline records a per-pass snapshot for kiki debug --stage. Off in
    /// production (no snapshots, passes run in place); the debug command turns it on.
    record_passes: bool = false,

    pub const RunResult = runtime_session.RunResult;
    pub const TaskTarget = runtime_session.TaskTarget;
    pub const HostCollectionSpec = runtime_session.HostCollectionSpec;
    pub const ColumnFacts = authoring_planner.ColumnFacts;
    pub const ModuleChange = module_graph.ModuleChange;
    pub const ModuleLookup = module_graph.ModuleLookup;
    pub const system_module_bit = module_mod.system_bit;
    pub const isSystemModule = module_mod.isSystem;

    pub fn formatDebug(
        self: *const Workspace,
        artifact: *const Artifact,
        source: *const source_mod.Source,
        stages: StageSet,
        writer: *std.Io.Writer,
    ) !void {
        try debug_report.formatDebug(.{
            .allocator = self.allocator,
            .symbols = &self.symbols,
            .types = &self.types,
            .scheduler = &self.runtime.scheduler,
        }, artifact, source, stages, writer);
    }

    pub fn init(allocator: std.mem.Allocator, repo: source_mod.FileStore) !Workspace {
        return Workspace.initWithOptions(allocator, repo, .{});
    }

    pub fn initWithOptions(allocator: std.mem.Allocator, repo: source_mod.FileStore, options: InitOptions) !Workspace {
        var symbols = try symbol_table.Table.init(allocator);
        errdefer symbols.deinit();
        var types = try type_table.Table.init(allocator);
        errdefer types.deinit();
        var modules = try ModuleGraph.init(allocator, repo, options.std_load_policy, options.host_modules);
        errdefer modules.deinit();
        var workspace: Workspace = .{
            .allocator = allocator,
            .repo = repo,
            .symbols = symbols,
            .types = types,
            .modules = modules,
            .runtime = RuntimeSession.init(allocator, repo, options.columnar_decoder),
        };
        errdefer workspace.deinit();
        try workspace.internNativeSignatures();
        if (options.std_load_policy == .prelude or options.std_load_policy == .all_std) try workspace.loadPrelude();
        try workspace.modules.initStdAliases(&workspace.symbols);
        try workspace.modules.initUnqualifiedStdCompletions();
        if (options.std_load_policy == .all_std) try workspace.loadAllStdModules();
        return workspace;
    }

    pub fn initOwned(allocator: std.mem.Allocator) !Workspace {
        return Workspace.initOwnedWithOptions(allocator, .{});
    }

    pub fn initOwnedWithOptions(allocator: std.mem.Allocator, options: InitOptions) !Workspace {
        const repo = try allocator.create(source_mod.MemStore);
        errdefer allocator.destroy(repo);
        repo.* = source_mod.MemStore.init(allocator);
        errdefer repo.deinit();

        var workspace = try Workspace.initWithOptions(allocator, repo.store(), options);
        workspace.owned_repo = repo;
        return workspace;
    }

    pub fn deinit(self: *Workspace) void {
        self.modules.deinit();
        self.runtime.deinit();
        self.types.deinit();
        self.symbols.deinit();
        if (self.owned_repo) |repo| {
            repo.deinit();
            self.allocator.destroy(repo);
        }
        self.* = undefined;
    }

    fn internNativeSignatures(self: *Workspace) !void {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        inline for (native.entries) |entry| {
            const signature = stdNativeSignatureForEntry(&self.modules.registry, entry) orelse entry.signature;
            if (signature.len == 0) std.debug.panic("native signature missing: {s}", .{entry.key});
            try text.appendSlice(self.allocator, "> :");
            try text.appendSlice(self.allocator, signature);
            try text.append(self.allocator, '\n');
        }

        var scratch = source_mod.MemStore.init(self.allocator);
        defer scratch.deinit();
        const file = try scratch.createFile("natives.ki", 0o100644);
        try file.insert(0, text.items);
        const source = file.asConst();

        var parsed = try parse.run(.{ .allocator = self.allocator, .module = file.id, .source = &source });
        defer parsed.deinit();
        var desugared = try desugar.run(.{
            .allocator = self.allocator,
            .module = file.id,
            .source = &source,
            .syntax = &parsed.tree,
            .symbols = &self.symbols,
        });
        defer desugared.deinit(self.allocator);
        var checked = try check.run(.{
            .allocator = self.allocator,
            .module = file.id,
            .types = &self.types,
            .symbols = &self.symbols,
            .desugar = &desugared,
        });
        defer checked.deinit(self.allocator);
        if (parsed.diagnostics.items.len != 0 or desugared.diagnostics.items.len != 0 or
            checked.diagnostics.items.len != 0)
        {
            @panic("native signature failed to parse");
        }

        var next: usize = 0;
        for (checked.tree.nodes.items) |node| {
            if (node.tag != .literal or node.ty != .type) continue;
            self.native_schemes[next] = @fromBackingInt(@as(u32, @intCast(node.literalValue())));
            next += 1;
        }
        if (next != native.entries.len) @panic("native signature scheme count mismatch");
    }

    pub fn authoring(self: *Workspace) AuthoringPlanner {
        return self.authoringFor(null);
    }

    pub fn authoringFor(self: *Workspace, cached: ?*const Artifact) AuthoringPlanner {
        return .{
            .allocator = self.allocator,
            .repo = self.repo,
            .io_repo = self.runtime.ioRepo(),
            .types = &self.types,
            .scheduler = &self.runtime.scheduler,
            .cached = cached,
        };
    }

    fn compileContext(self: *Workspace) compile_job.CompileContext {
        return .{
            .allocator = self.allocator,
            .symbols = &self.symbols,
            .types = &self.types,
            .modules = &self.modules,
            .runtime = &self.runtime,
            .native_schemes = &self.native_schemes,
            .record_passes = self.record_passes,
        };
    }

    // Std/prelude loading & workspace queries.

    pub fn stdModuleLoaded(self: *const Workspace, alias: []const u8) bool {
        return self.modules.stdModuleLoaded(&self.symbols, alias);
    }

    pub fn loadPrelude(self: *Workspace) !void {
        try self.compileContext().loadPrelude();
    }

    pub fn loadAllStdModules(self: *Workspace) !void {
        try self.compileContext().loadAllStdModules();
    }

    pub fn filesUsed(self: *const Workspace, allocator: std.mem.Allocator, module: module_mod.ModuleId) ![][]u8 {
        var reachable: std.ArrayList(module_mod.ModuleId) = .empty;
        defer reachable.deinit(allocator);
        try self.modules.collectReachableUserModules(allocator, module, &reachable);

        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |path| allocator.free(path);
            out.deinit(allocator);
        }
        for (reachable.items) |id| {
            const file_source = self.repo.openFileConst(id) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            const path = try file_source.path(allocator);
            errdefer allocator.free(path);
            try out.append(allocator, path);
        }
        try self.runtime.scheduler.filesReadBy(allocator, reachable.items, &out);
        return out.toOwnedSlice(allocator);
    }

    // Compilation & apply pipeline.

    pub fn compileSource(self: *Workspace, source: *const source_mod.Source) !Artifact {
        return self.compileContext().compileSource(source, source.id);
    }

    pub fn beginCompile(self: *Workspace, source: *const source_mod.Source) !CompileJob {
        return CompileJob.begin(self.compileContext(), source, source.id);
    }

    pub fn compileFile(self: *Workspace, file: source_mod.FileId) !Artifact {
        return self.compileContext().compileFile(file);
    }

    pub fn apply(self: *Workspace, artifact: *Artifact) !void {
        try self.compileContext().apply(artifact);
    }

    pub fn recompileModule(self: *Workspace, module: module_mod.ModuleId) !void {
        try self.compileContext().compileAndApply(module);
    }

    /// Evicts a non-system user module from the workspace: removes its cells and params from the
    /// scheduler, recycles unreferenced linkage slots, and frees its retained interface, docs, and
    /// generic template tree. Returns false if the module is absent, system/std, or compiling.
    pub fn evictModule(self: *Workspace, module: module_mod.ModuleId) !bool {
        if (module_mod.isSystem(module) or self.modules.compiling.contains(module) or self.modules.isStdSourceModule(module)) {
            return false;
        }
        const state = self.modules.modules.get(module) orelse return false;
        self.runtime.removeModule(module, &state.cells, &state.param_symbols);
        return self.modules.evictModule(module);
    }

    /// Evicts every loaded user module not transitively imported by `roots`, reclaiming cells,
    /// slots, docs, interfaces, and template trees for closed pages. Returns the count evicted.
    pub fn evictUnreachableModules(self: *Workspace, roots: []const module_mod.ModuleId) !usize {
        var keep = std.AutoHashMap(module_mod.ModuleId, void).init(self.allocator);
        defer keep.deinit();
        var order: std.ArrayList(module_mod.ModuleId) = .empty;
        defer order.deinit(self.allocator);
        for (roots) |root| {
            try self.modules.collectReachableDeps(root, &keep, &order);
        }

        var victims: std.ArrayList(module_mod.ModuleId) = .empty;
        defer victims.deinit(self.allocator);
        var it = self.modules.modules.keyIterator();
        while (it.next()) |key| {
            const mod = key.*;
            if (keep.contains(mod)) continue;
            if (module_mod.isSystem(mod) or self.modules.compiling.contains(mod) or self.modules.isStdSourceModule(mod)) continue;
            try victims.append(self.allocator, mod);
        }

        var evicted: usize = 0;
        for (victims.items) |mod| {
            if (try self.evictModule(mod)) evicted += 1;
        }
        return evicted;
    }

    pub fn update(self: *Workspace, source: *const source_mod.Source) !Artifact {
        var artifact = try self.compileSource(source);
        errdefer artifact.deinit(self.allocator);
        try self.apply(&artifact);
        return artifact;
    }

    // Runtime execution & host environment.

    pub fn env(self: *Workspace) *scheduler_mod.HostEnv {
        return &self.runtime.scheduler.env;
    }

    fn prepareTaskRuntime(self: *Workspace) void {
        self.runtime.prepareTaskRuntime(&self.types, applyTableMutation, self);
    }

    fn applyTableMutation(context: ?*anyopaque, mutation: TableMutation) anyerror!TableMutationResult {
        const self: *Workspace = @ptrCast(@alignCast(context orelse return .{ .rejected = null }));
        return self.authoring().applyTableMutation(mutation);
    }

    pub fn setHostIo(self: *Workspace, io: *const std.Io) void {
        self.runtime.setHostIo(io);
    }

    pub fn setIoRepo(self: *Workspace, repo: source_mod.FileStore) void {
        self.runtime.setIoRepo(repo);
    }

    pub fn refreshReads(self: *Workspace) !void {
        try self.runtime.scheduler.refreshReads();
    }

    pub fn readsStale(self: *const Workspace) bool {
        return self.runtime.scheduler.readsStale();
    }

    pub fn cellsQueued(self: *const Workspace) bool {
        return self.runtime.scheduler.pending() > 0;
    }

    pub fn workInFlight(self: *const Workspace) bool {
        return self.cellsQueued() or
            self.runtime.scheduler.externalReadCount() != 0 or
            self.modules.pendingModulePaths().len != 0;
    }

    pub fn run(self: *Workspace, budget: usize) !RunResult {
        return self.runtime.run(budget);
    }

    pub fn runToIdle(self: *Workspace) !void {
        try self.runtime.runToIdle();
    }

    pub fn runTask(self: *Workspace, id: cell_mod.CellId) !scheduler_mod.RunTaskResult {
        return self.runAction(.{ .cell = id }, .{});
    }

    pub fn runAction(self: *Workspace, target: TaskTarget, context: TaskContext) !scheduler_mod.RunTaskResult {
        self.prepareTaskRuntime();
        return self.runtime.runAction(&self.types, target, context);
    }

    pub fn refreshHostReads(self: *Workspace) !void {
        try self.runtime.scheduler.refreshHostReads();
    }

    pub fn bumpHostReads(self: *Workspace, ops: []const []const u8) !void {
        try self.runtime.scheduler.bumpHostReads(ops);
    }

    pub fn bumpClockReads(self: *Workspace) !void {
        try self.runtime.scheduler.bumpClockReads();
    }

    pub fn runMain(self: *Workspace, id: cell_mod.CellId) !scheduler_mod.RunTaskResult {
        self.prepareTaskRuntime();
        return self.runtime.scheduler.runMain(@bitCast(id));
    }

    pub fn registerHostCollection(self: *Workspace, spec: HostCollectionSpec) !void {
        try self.runtime.registerHostCollection(&self.types, spec);
    }

    pub fn submitTableMutation(self: *Workspace, id: cell_mod.CellId, outcome: TableMutationOutcome) !scheduler_mod.RunTaskResult {
        self.prepareTaskRuntime();
        return self.runtime.scheduler.submitTableMutation(@bitCast(id), outcome);
    }

    pub fn submitInput(self: *Workspace, id: cell_mod.CellId, line: []const u8) !bool {
        return self.runtime.scheduler.submitInput(@bitCast(id), line);
    }

    pub fn cancelInput(self: *Workspace, id: cell_mod.CellId) bool {
        return self.runtime.scheduler.cancelInput(@bitCast(id));
    }

    pub fn awaitingInput(self: *const Workspace, id: cell_mod.CellId) bool {
        return self.runtime.scheduler.awaitingInput(@bitCast(id));
    }

    pub fn taskOutput(self: *const Workspace, id: cell_mod.CellId) []const u8 {
        return self.runtime.scheduler.taskOutput(@bitCast(id));
    }

    pub fn taskFailure(self: *const Workspace, id: cell_mod.CellId) ?scheduler_mod.Failure {
        return self.runtime.scheduler.taskFailure(@bitCast(id));
    }

    fn paramKey(self: *Workspace, module: module_mod.ModuleId, name: []const u8) !scheduler_mod.ParamKey {
        return .{ .module = module, .symbol = try self.symbols.intern(name) };
    }

    pub fn setParamOverride(self: *Workspace, module: module_mod.ModuleId, name: []const u8, bits: u64) !void {
        try self.runtime.scheduler.setParamOverride(try self.paramKey(module, name), bits);
    }

    pub fn clearParamOverride(self: *Workspace, module: module_mod.ModuleId, name: []const u8) !void {
        try self.runtime.scheduler.clearParamOverride(try self.paramKey(module, name));
    }

    pub fn setParamOverrideText(self: *Workspace, module: module_mod.ModuleId, name: []const u8, text: []const u8) !scheduler_mod.ParamSubmitResult {
        return self.runtime.scheduler.setParamOverrideText(try self.paramKey(module, name), text);
    }

    pub fn paramOverride(self: *Workspace, module: module_mod.ModuleId, name: []const u8) !?u64 {
        return self.runtime.scheduler.paramOverride(try self.paramKey(module, name));
    }

    pub fn paramDraft(self: *Workspace, module: module_mod.ModuleId, name: []const u8) !?scheduler_mod.ParamDraft {
        return self.runtime.scheduler.paramDraft(try self.paramKey(module, name));
    }

    pub fn paramOverrideSymbol(self: *const Workspace, module: module_mod.ModuleId, symbol: u32) ?u64 {
        return self.runtime.scheduler.paramOverride(.{ .module = module, .symbol = symbol });
    }

    pub fn paramDraftSymbol(self: *const Workspace, module: module_mod.ModuleId, symbol: u32) ?scheduler_mod.ParamDraft {
        return self.runtime.scheduler.paramDraft(.{ .module = module, .symbol = symbol });
    }

    pub fn displayZoneFor(self: *const Workspace, ctx: context_mod.Context) temporal_mod.Zone {
        return self.runtime.displayZoneFor(ctx);
    }

    pub fn setHost(self: *Workspace, host: Host) Host {
        return self.runtime.scheduler.env.setHost(host);
    }

    pub fn refreshExternalReads(self: *Workspace) !void {
        self.prepareTaskRuntime();
        try self.runtime.scheduler.refreshExternalReads();
    }

    pub fn cellValue(self: *const Workspace, id: cell_mod.CellId) ?u64 {
        return self.runtime.scheduler.value(@bitCast(id));
    }

    pub fn cellView(self: *const Workspace, id: cell_mod.CellId) ?CellView {
        return self.runtime.scheduler.cellView(@bitCast(id));
    }

    pub fn cellFailure(self: *const Workspace, id: cell_mod.CellId) ?scheduler_mod.Failure {
        return self.runtime.scheduler.cellFailure(@bitCast(id));
    }

    pub fn cellExternalHostRead(self: *const Workspace, id: cell_mod.CellId) ?ExternalHostRead {
        return self.runtime.scheduler.cellExternalHostRead(@bitCast(id));
    }

    pub fn diagnosticContext(self: *const Workspace) diagnostic.Context {
        return .{ .symbols = &self.symbols, .types = &self.types };
    }

    // Documentation & runtime diagnostics.

    fn docFromLoadedDocs(
        self: *Workspace,
        allocator: std.mem.Allocator,
        symbol: symbol_table.SymbolId,
    ) !?Doc {
        for (self.modules.loaded_doc_views.items) |doc| {
            if (doc.symbol != symbol) continue;
            return .{
                .summary = try allocator.dupe(u8, doc.summary),
                .body = try allocator.dupe(u8, doc.body),
                .location = doc.location,
                .origin = .def,
            };
        }
        return null;
    }

    pub fn docFor(
        self: *Workspace,
        artifact: *const Artifact,
        source: *const source_mod.Source,
        allocator: std.mem.Allocator,
        name: []const u8,
    ) !?Doc {
        const symbol = try self.symbols.intern(name);
        for (artifact.cells.items) |cell| {
            if (cell.name != symbol or cell.doc_len == 0) continue;
            const text = try source.copy(allocator, cell.doc_start, cell.doc_start + cell.doc_len);
            defer allocator.free(text);
            const parts = doc_mod.split(text);
            return .{
                .summary = try allocator.dupe(u8, parts.summary),
                .body = try allocator.dupe(u8, parts.body),
                .location = cell.id,
                .origin = .def,
            };
        }
        if (try self.docFromLoadedDocs(allocator, symbol)) |doc| return doc;
        try self.compileContext().ensurePreludeForExport(name);
        if (try self.docFromLoadedDocs(allocator, symbol)) |doc| return doc;
        try self.compileContext().ensureStdModuleForExport(name);
        if (try self.docFromLoadedDocs(allocator, symbol)) |doc| return doc;
        return null;
    }

    pub fn collectRuntimeDiagnostics(self: *const Workspace, artifact: *const Artifact, list: *diagnostic.List) !void {
        try artifact.collectRuntimeDiagnostics(self.allocator, &self.runtime.scheduler, list);
    }
};

pub fn stdNativeSignatureForEntry(registry: *const std_registry.Registry, entry: native.Native) ?[]const u8 {
    if (registry.signatureForNativeKey(entry.key)) |signature| return signature;
    for (entry.aliases) |alias| {
        if (registry.signatureForNativeKey(alias)) |signature| return signature;
    }
    return null;
}
