//! Resumable per-stage compilation job (`CompileJob`), dependency compilation orchestration
//! (`CompileContext`), and page cell collection.

const std = @import("std");
const artifact_mod = @import("artifact.zig");
const module_graph = @import("module_graph.zig");
const runtime_session = @import("runtime_session.zig");
const check = @import("../compiler/check.zig");
const desugar = @import("../compiler/desugar.zig");
const diagnostic = @import("../compiler/diagnostic.zig");
const emit = @import("../compiler/emit.zig");
const lower = @import("../compiler/lower.zig");
const pipeline = @import("../compiler/pipeline.zig");
const parse = @import("../compiler/parse.zig");
const source_mod = @import("../base/source.zig");
const symbol_table = @import("../base/symbol_table.zig");
const syntax = @import("../ir/syntax.zig");
const typed = @import("../ir/typed.zig");
const cell_mod = @import("../compiler/cell.zig");
const context_mod = @import("../compiler/context.zig");
const doc_mod = @import("../compiler/doc.zig");
const module_mod = @import("../compiler/module.zig");
const std_registry = @import("../compiler/std_registry.zig");
const native = @import("../runtime/native.zig");
const type_abi = @import("../runtime/type_abi.zig");
const type_table = @import("../runtime/type_table.zig");

const Artifact = artifact_mod.Artifact;
const ImportRecord = artifact_mod.ImportRecord;
const ModuleGraph = module_graph.ModuleGraph;
const ModuleState = module_graph.ModuleState;
const RuntimeSession = runtime_session.RuntimeSession;

/// Borrowed workspace services required to compile modules, resolve/compile dependencies on
/// demand, and apply compiled prototypes to the runtime session.
pub const CompileContext = struct {
    allocator: std.mem.Allocator,
    symbols: *symbol_table.Table,
    types: *type_table.Table,
    modules: *ModuleGraph,
    runtime: *RuntimeSession,
    native_schemes: *const [native.entries.len]type_table.TypeId,
    record_passes: bool = false,

    pub fn compileFile(self: CompileContext, file: source_mod.FileId) !Artifact {
        const source = try self.modules.moduleSource(file);
        return self.compileSource(&source, file);
    }

    pub fn compileSource(self: CompileContext, source: *const source_mod.Source, file: source_mod.FileId) !Artifact {
        var job = try CompileJob.begin(self, source, file);
        errdefer job.deinit();
        while (try job.step()) {}
        return job.finish();
    }

    pub fn apply(self: CompileContext, artifact: *Artifact) !void {
        const state = try self.modules.moduleState(artifact.module);
        const prototypes = if (artifact.emit) |*output| output.prototypes else &.{};
        try self.runtime.applyModule(
            self.types,
            self.symbols,
            artifact.module,
            &state.cells,
            &state.param_symbols,
            prototypes,
            artifact.cells.items,
            if (artifact.check) |*output| output else null,
        );
        if (artifact.emit) |*output| {
            self.allocator.free(output.prototypes);
            output.prototypes = &.{};
        }
        try self.commitModuleInterface(state, artifact, true);
    }

    pub fn commitModuleInterface(
        self: CompileContext,
        state: *ModuleState,
        artifact: *const Artifact,
        rebuild_std_views: bool,
    ) !void {
        try self.modules.commitInterface(self.symbols, artifact.module, state, .{
            .source_version = artifact.source_version,
            .interface = &artifact.interface,
            .imports = artifact.imports.items,
            .unresolved_imports = artifact.unresolved_imports.items,
            .docs = artifact.docs.items,
            .checked = if (artifact.check) |*output| output else null,
        }, rebuild_std_views);
    }

    pub fn compileAndApply(self: CompileContext, file: module_mod.ModuleId) anyerror!void {
        var artifact = try self.compileFile(file);
        defer artifact.deinit(self.allocator);
        try self.apply(&artifact);
    }

    pub fn compileFrontend(self: CompileContext, file: module_mod.ModuleId, rebuild_std_views: bool) anyerror!void {
        const source = try self.modules.moduleSource(file);
        var job = try CompileJob.begin(self, &source, file);
        defer job.deinit();
        _ = try job.step();

        const state = try self.modules.moduleState(file);
        if (rebuild_std_views) {
            if (self.modules.std_module_files.get(file)) |module| try self.modules.noteStdModulesUsed(&.{module});
        }
        try self.commitModuleInterface(state, &job.artifact, rebuild_std_views);
    }

    pub fn loadPrelude(self: CompileContext) !void {
        const file = (try self.modules.ensurePreludeFile()) orelse return;
        try self.compileFrontend(file, false);
    }

    pub fn ensurePreludeForSyntax(self: CompileContext, tree: *const syntax.Tree) !void {
        if (!self.modules.std_load_policy.enablesPrelude() or self.modules.prelude_file != null) return;
        if (!self.modules.syntaxMentionsPrelude(tree)) return;
        try self.loadPrelude();
    }

    pub fn ensurePreludeForExport(self: CompileContext, name: []const u8) !void {
        if (!self.modules.registry.hasExport(std_registry.prelude_native_module, name)) return;
        try self.loadPrelude();
    }

    pub fn loadAllStdModules(self: CompileContext) !void {
        for (0..self.modules.stdSpecCount()) |index| {
            const spec = self.modules.stdSpecAt(index);
            const file = (try self.modules.ensureStdModuleFile(self.symbols, spec.path)) orelse continue;
            try self.compileFrontend(file, true);
        }
    }

    pub fn ensureStdModuleForExport(self: CompileContext, name: []const u8) !void {
        const spec = self.modules.stdModuleSpecByExport(name) orelse return;
        const file = (try self.modules.ensureStdModuleFile(self.symbols, spec.path)) orelse return;
        _ = try self.ensureInterface(module_mod.none, file);
    }

    pub fn ensureInterface(
        self: CompileContext,
        importer: module_mod.ModuleId,
        file: module_mod.ModuleId,
    ) anyerror!?diagnostic.Code {
        if (file == importer or self.modules.compiling.contains(file)) return .import_cycle;
        if (self.modules.modules.get(file)) |state| {
            if (try self.modules.importsReach(file, importer)) return .import_cycle;
            if (!try self.interfaceStale(file, state)) return null;
        } else if (self.modules.std_module_files.contains(file)) {
            try self.compileFrontend(file, true);
            return null;
        }
        try self.compileAndApply(file);
        return null;
    }

    pub fn interfaceStale(
        self: CompileContext,
        module: module_mod.ModuleId,
        state: *const ModuleState,
    ) anyerror!bool {
        if (try self.modules.sourceChanged(module, state)) return true;
        if (try self.modules.anyImportArrived(self.symbols, &self.runtime.scheduler, module, state)) return true;
        // Bringing an import up to date can recompile it and move the module table, so read the
        // records from a copy.
        const records = try self.allocator.dupe(ImportRecord, state.imports.items);
        defer self.allocator.free(records);
        for (records) |record| {
            if (module_mod.isSystem(record.module)) continue;
            _ = try self.ensureInterface(module, record.module);
            const current = if (self.modules.modules.get(record.module)) |dep| dep.interface.hash else 0;
            if (current != record.hash) return true;
        }
        return false;
    }

    fn resolveImports(
        self: CompileContext,
        module: module_mod.ModuleId,
        tree: *const syntax.Tree,
        source: *const source_mod.Source,
        imports_out: *std.ArrayList(check.ResolvedImport),
        artifact_imports: *std.ArrayList(ImportRecord),
        unresolved_imports: *std.ArrayList([]u8),
    ) !void {
        for (0..tree.nodes.items.len) |index| {
            const node_id: syntax.NodeId = @intCast(index);
            const node = tree.node(node_id);
            if (node.tag != .import) continue;
            const path_node = node.import();
            if (path_node == syntax.missing_node) continue;
            const span = tree.nodeSpan(path_node);
            const raw = try source.copy(self.allocator, span.start, span.end());
            defer self.allocator.free(raw);
            const name = std.mem.trim(u8, raw, "\"");

            var item: check.ResolvedImport = .{ .origin = tree.nodeAtom(node_id) };
            const lookup = try self.modules.resolveModulePath(self.symbols, &self.runtime.scheduler, module, name);
            if (lookup == .file) {
                const target = lookup.file;
                if (try (try self.modules.moduleSource(target)).contentWithheld()) {
                    item.code = .import_denied;
                } else {
                    item.module = target;
                    item.code = try self.ensureInterface(module, target);
                }
            } else {
                item.code = if (lookup == .loading) .import_loading else .unresolved_import;
                const owned = try self.allocator.dupe(u8, name);
                errdefer self.allocator.free(owned);
                try unresolved_imports.append(self.allocator, owned);
            }
            try imports_out.append(self.allocator, item);
        }

        for (imports_out.items) |*item| {
            if (item.code != null) continue;
            const state = self.modules.modules.get(item.module) orelse continue;
            item.interface = &state.interface;
            try artifact_imports.append(self.allocator, .{
                .module = item.module,
                .hash = state.interface.hash,
            });
        }
    }

    fn resolveImplicitStdModules(
        self: CompileContext,
        module: module_mod.ModuleId,
        tree: *const syntax.Tree,
        std_modules_out: *std.ArrayList(check.ResolvedStdModule),
        artifact_imports: *std.ArrayList(ImportRecord),
    ) !void {
        if (!self.modules.std_load_policy.enablesBootstrapStdModules()) return;

        const PendingStdModule = struct {
            alias: symbol_table.SymbolId,
            module: module_mod.ModuleId,
            open: bool,
            promoted: []const []const u8,
        };

        var shadowed = std.AutoHashMap(syntax.SymbolId, void).init(self.allocator);
        defer shadowed.deinit();
        try module_graph.collectTopLevelSyntaxBindings(tree, &shadowed);

        var seen = std.AutoHashMap(symbol_table.SymbolId, void).init(self.allocator);
        defer seen.deinit();
        var pending: std.ArrayList(PendingStdModule) = .empty;
        defer pending.deinit(self.allocator);

        const Loader = struct {
            fn add(
                ctx: CompileContext,
                importer: module_mod.ModuleId,
                seen_set: *std.AutoHashMap(symbol_table.SymbolId, void),
                out: *std.ArrayList(PendingStdModule),
                spec: std_registry.StdModuleSpec,
            ) !void {
                const alias = try ctx.symbols.intern(spec.alias);
                if (seen_set.contains(alias)) return;
                const target = (try ctx.modules.ensureStdModuleFile(ctx.symbols, spec.path)) orelse return;
                if (try ctx.ensureInterface(importer, target)) |_| return;
                try seen_set.put(alias, {});
                try out.append(ctx.allocator, .{
                    .alias = alias,
                    .module = target,
                    .open = spec.open,
                    .promoted = spec.promoted,
                });
            }
        };

        for (0..tree.nodes.items.len) |index| {
            const node = tree.node(@intCast(index));
            if (node.tag == .field_access) {
                const access = node.fieldAccess();
                const receiver = tree.node(access.receiver);
                if (receiver.tag != .name) continue;
                if (shadowed.contains(receiver.name())) continue;
                const spec = self.modules.stdModuleSpecByAlias(tree.symbols.name(receiver.name())) orelse continue;
                if (!spec.ambient) continue;
                try Loader.add(self, module, &seen, &pending, spec);
            } else if (node.tag == .name) {
                if (shadowed.contains(node.name())) continue;
                const spec = self.modules.unqualifiedStdModuleSpecByExport(tree.symbols.name(node.name())) orelse continue;
                try Loader.add(self, module, &seen, &pending, spec);
            }
        }

        for (pending.items) |item| {
            const state = self.modules.modules.get(item.module) orelse continue;
            try std_modules_out.append(self.allocator, .{
                .alias = item.alias,
                .module = item.module,
                .interface = &state.interface,
                .open = item.open,
                .promoted = item.promoted,
            });
            try artifact_imports.append(self.allocator, .{
                .module = item.module,
                .hash = state.interface.hash,
            });
        }
    }

    fn collectLinks(self: CompileContext, artifact: *const Artifact, links: *std.ArrayList(lower.Link)) !void {
        const checked = if (artifact.check) |*output| output else return;
        if (self.modules.isStdSourceModule(artifact.module)) return;
        for (checked.defs.items) |def| {
            const def_cell = def.cell orelse continue;
            const cell = artifact.cellById(def_cell) orelse continue;
            if (cell.status != .ok) continue;
            if (def.value == typed.missing_node) continue;
            if (checked.tree.node(def.value).tag == .native_ref) continue;
            if (!type_abi.isRuntimeRepresentable(self.types, def.ty)) continue;
            if (def.param_elem == .none and checked.tree.node(def.value).tag == .literal and type_table.Table.isScalar(def.ty)) continue;
            try links.append(self.allocator, .{
                .symbol = def.symbol,
                .slot = try self.runtime.linkage.slotFor(@bitCast(def_cell)),
            });
        }
    }
};

/// A compilation in progress, advanced one stage per step so a main-thread host can yield
/// between stages. begin runs parse; the first step runs the rest of the frontend (desugar ->
/// check plus the link/interface/extern prep lowering consumes), after which the artifact answers
/// every IDE query; each later step runs one backend stage. links/externs are the only state
/// the frontend hands to lowering: everything else accumulates on the artifact.
pub const CompileJob = struct {
    ctx: CompileContext,
    source: *const source_mod.Source,
    file: source_mod.FileId,
    phase: Phase = .frontend,
    artifact: Artifact,
    links: std.ArrayList(lower.Link) = .empty,
    externs: std.ArrayList(lower.Extern) = .empty,
    templates: std.ArrayList(lower.Template) = .empty,

    pub const Phase = enum { frontend, lower, relational, emit, done };

    /// Parses, and reads the page's authored context from the parse, so a host can present the
    /// page in its own view before the frontend runs.
    pub fn begin(ctx: CompileContext, source: *const source_mod.Source, file: source_mod.FileId) !CompileJob {
        try ctx.modules.compiling.put(file, {});
        errdefer _ = ctx.modules.compiling.remove(file);
        var parsed = try parse.run(.{
            .allocator = ctx.allocator,
            .module = file,
            .source = source,
        });
        errdefer parsed.deinit();
        return .{
            .ctx = ctx,
            .source = source,
            .file = file,
            .artifact = .{
                .module = file,
                .source_version = source.store.changeSeq(),
                .context = try context_mod.authored(ctx.allocator, &parsed.tree, source, null),
                .parse = parsed,
            },
        };
    }

    /// Runs the next stage. Returns true while stages remain, false once emit is done.
    pub fn step(self: *CompileJob) !bool {
        const ctx = self.ctx;
        const source = self.source;
        const file = self.file;
        const a = &self.artifact;
        switch (self.phase) {
            .frontend => {
                try collectCells(ctx, a, source, file);
                try markCellStatus(a, source, a.parse.diagnostics.items, .parse_error);
                try ctx.ensurePreludeForSyntax(&a.parse.tree);

                var imports: std.ArrayList(check.ResolvedImport) = .empty;
                defer imports.deinit(ctx.allocator);
                try ctx.resolveImports(
                    a.module,
                    &a.parse.tree,
                    source,
                    &imports,
                    &a.imports,
                    &a.unresolved_imports,
                );
                var implicit_std_modules: std.ArrayList(check.ResolvedStdModule) = .empty;
                defer implicit_std_modules.deinit(ctx.allocator);
                try ctx.resolveImplicitStdModules(
                    a.module,
                    &a.parse.tree,
                    &implicit_std_modules,
                    &a.imports,
                );

                // Collect templates and externs from every reachable dependency in one pass.
                var dep_seen = std.AutoHashMap(module_mod.ModuleId, void).init(ctx.allocator);
                defer dep_seen.deinit();
                var dep_order: std.ArrayList(module_mod.ModuleId) = .empty;
                defer dep_order.deinit(ctx.allocator);
                for (imports.items) |item| {
                    if (item.interface != null) {
                        try ctx.modules.collectReachableDeps(item.module, &dep_seen, &dep_order);
                    }
                }
                for (implicit_std_modules.items) |module| {
                    try ctx.modules.collectReachableDeps(module.module, &dep_seen, &dep_order);
                }
                if (ctx.modules.preludeForCheck(file)) |prelude| {
                    try ctx.modules.collectReachableDeps(prelude.module, &dep_seen, &dep_order);
                }
                for (dep_order.items) |dep_id| {
                    const state = ctx.modules.modules.get(dep_id) orelse continue;
                    if (state.template_tree) |*tree| {
                        for (state.templates.items) |template| {
                            try self.templates.append(ctx.allocator, .{
                                .module = dep_id,
                                .symbol = template.symbol,
                                .value = template.value,
                                .tree = tree,
                            });
                        }
                    }
                    for (state.interface.entries.items) |entry| {
                        if (entry.template) continue;
                        try self.externs.append(ctx.allocator, .{
                            .module = dep_id,
                            .symbol = entry.symbol,
                            .slot = entry.slot,
                            .value_bits = entry.value_bits,
                        });
                    }
                }

                a.desugar = try desugar.run(.{
                    .allocator = ctx.allocator,
                    .module = file,
                    .source = source,
                    .syntax = &a.parse.tree,
                    .symbols = ctx.symbols,
                });
                try markCellStatus(a, source, a.desugar.?.diagnostics.items, .check_error);

                a.check = try check.run(.{
                    .allocator = ctx.allocator,
                    .module = file,
                    .types = ctx.types,
                    .symbols = ctx.symbols,
                    .desugar = &a.desugar.?,
                    .imports = imports.items,
                    .prelude = ctx.modules.preludeForCheck(file),
                    .std_modules = implicit_std_modules.items,
                    .host_collections = ctx.runtime.host_collections_check.items,
                    .templates = self.templates.items,
                    .native_schemes = ctx.native_schemes,
                    .source_native_module = try ctx.modules.sourceNativeModuleForFile(ctx.symbols, file),
                });
                try markCellStatus(a, source, a.check.?.diagnostics.items, .check_error);
                if (!ctx.record_passes) a.desugar.?.tree.clear();
                assignCellTypes(a);

                try ctx.collectLinks(a, &self.links);
                try ctx.modules.collectInterface(
                    ctx.types,
                    a.module,
                    &a.parse.tree,
                    a.cells.items,
                    if (a.check) |*c| c else null,
                    source,
                    self.links.items,
                    &a.interface,
                );
                try module_graph.collectModuleDocs(ctx.allocator, a.cells.items, source, &a.docs);

                self.phase = .lower;
                return true;
            },
            .lower => {
                a.lower = try lower.run(.{
                    .allocator = ctx.allocator,
                    .module = file,
                    .types = ctx.types,
                    .symbols = ctx.symbols,
                    .checked = &a.check.?,
                    .cells = a.cells.items,
                    .links = self.links.items,
                    .externs = self.externs.items,
                    .templates = self.templates.items,
                });
                try markCellStatus(a, source, a.lower.?.diagnostics.items, .lower_error);
                self.phase = .relational;
                return true;
            },
            .relational => {
                a.relational = try pipeline.run(&a.lower.?.program, ctx.types, ctx.allocator, ctx.record_passes);
                self.phase = .emit;
                return true;
            },
            .emit => {
                a.emit = try emit.run(.{
                    .allocator = ctx.allocator,
                    .module = file,
                    .types = ctx.types,
                    .symbols = ctx.symbols,
                    .program = &a.relational.?.program,
                });
                try markCellStatus(a, source, a.emit.?.diagnostics.items, .lower_error);
                if (!ctx.record_passes) a.relational.?.program.clear();
                self.phase = .done;
                return false;
            },
            .done => return false,
        }
    }

    /// True once the frontend has run and the artifact can answer IDE queries.
    pub fn frontendReady(self: *const CompileJob) bool {
        return self.phase != .frontend;
    }

    fn releaseCarried(self: *CompileJob) void {
        self.links.deinit(self.ctx.allocator);
        self.externs.deinit(self.ctx.allocator);
        self.templates.deinit(self.ctx.allocator);
    }

    /// Takes the finished artifact, ending the job; the job must not be used afterward.
    pub fn finish(self: *CompileJob) Artifact {
        std.debug.assert(self.phase == .done);
        self.releaseCarried();
        _ = self.ctx.modules.compiling.remove(self.file);
        const artifact = self.artifact;
        self.* = undefined;
        return artifact;
    }

    /// Marks a finished job no longer compiling while keeping its artifact available for IDE reads.
    pub fn complete(self: *CompileJob) void {
        std.debug.assert(self.phase == .done);
        self.releaseCarried();
        self.links = .empty;
        self.externs = .empty;
        self.templates = .empty;
        _ = self.ctx.modules.compiling.remove(self.file);
    }

    pub fn deinit(self: *CompileJob) void {
        self.releaseCarried();
        _ = self.ctx.modules.compiling.remove(self.file);
        self.artifact.deinit(self.ctx.allocator);
        self.* = undefined;
    }
};

fn collectCells(
    ctx: CompileContext,
    artifact: *Artifact,
    source: *const source_mod.Source,
    module_id: module_mod.ModuleId,
) !void {
    const parse_tree = &artifact.parse.tree;
    const root_node = parse_tree.node(parse_tree.root);
    if (root_node.tag != .document) return;
    const syntax_children = parse_tree.extras(parse_tree.root);

    var seen_defs = std.AutoHashMap(symbol_table.SymbolId, void).init(ctx.allocator);
    defer seen_defs.deinit();

    var preceding_prose: ?syntax.NodeId = null;
    var authored_context: context_mod.Context = .{};
    for (syntax_children) |syntax_child| {
        const block_node = parse_tree.node(syntax_child);
        if (block_node.tag == .context_set) {
            const span = parse_tree.nodeSpan(syntax_child);
            try artifact.context_directives.append(ctx.allocator, .{
                .span_start = span.start,
                .span_end = span.end(),
            });
            if (context_mod.patch(ctx.allocator, parse_tree, source, block_node.contextSet())) |patch| {
                authored_context.apply(patch);
                switch (authored_context.timezone) {
                    .named => |name| try ctx.runtime.scheduler.env.ensureZoneResolved(ctx.runtime.scheduler.allocator, name.slice()),
                    else => {},
                }
            } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
            preceding_prose = null;
            continue;
        }
        if (block_node.tag == .paragraph) {
            for (parse_tree.extras(syntax_child)) |expr_child| {
                const expr_span = parse_tree.nodeSpan(expr_child);
                const expr_atom = parse_tree.nodeAtom(expr_child);
                const cell_context = try contextForNode(ctx.allocator, parse_tree, source, expr_child, authored_context);
                try artifact.cells.append(ctx.allocator, .{
                    .id = .{ .module = module_id, .atom = expr_atom },
                    .kind = .splice,
                    .origin = expr_atom,
                    .span_start = expr_span.start,
                    .span_end = expr_span.end(),
                    .context_cell = cell_context.cell,
                    .today = cell_context.today,
                });
            }
            preceding_prose = syntax_child;
            continue;
        }
        const doc_prose = preceding_prose;
        preceding_prose = null;
        if (block_node.tag != .block) continue;
        const span = parse_tree.nodeSpan(syntax_child);
        const block_children = parse_tree.extras(syntax_child);
        const block_atom = parse_tree.nodeAtom(syntax_child);
        const cell_context = if (block_children.len == 0)
            authored_context
        else
            try contextForNode(ctx.allocator, parse_tree, source, block_children[0], authored_context);

        const block_body = if (block_children.len == 0) syntax.missing_node else desugar.unwrapBlockBody(parse_tree, block_children[0]);
        if (block_body != syntax.missing_node and parse_tree.nodeTag(block_body) == .expect_value) {
            try collectExpectCells(ctx.allocator, artifact, module_id, parse_tree, block_body, cell_context);
            continue;
        }

        if (desugar.blockExpectTail(parse_tree, syntax_child)) |tail| {
            const exp = parse_tree.node(tail.expect).expectValue();
            const atom = parse_tree.nodeAtom(tail.got_origin);
            try artifact.cells.append(ctx.allocator, .{
                .id = .{ .module = module_id, .atom = atom },
                .kind = .expect,
                .origin = atom,
                .span_start = span.start,
                .span_end = parse_tree.nodeEnd(exp.expected),
                .expect_origin = parse_tree.nodeAtom(tail.expect),
                .context_cell = cell_context.cell,
                .today = cell_context.today,
            });
            continue;
        }

        if (block_body != syntax.missing_node) {
            const first = parse_tree.node(block_body);
            const expect_kind: ?cell_mod.CellKind = switch (first.tag) {
                .expect_error => .expect_error,
                .expect_effect => .expect_effect,
                else => null,
            };
            if (expect_kind) |kind| {
                try artifact.cells.append(ctx.allocator, .{
                    .id = .{ .module = module_id, .atom = block_atom },
                    .kind = kind,
                    .origin = block_atom,
                    .span_start = span.start,
                    .span_end = span.end(),
                    .expect_origin = parse_tree.nodeAtom(block_body),
                    .expect_symbol = first.b,
                    .context_cell = cell_context.cell,
                    .today = cell_context.today,
                });
                continue;
            }
        }

        var cell: cell_mod.Cell = .{
            .id = .{
                .module = module_id,
                .atom = block_atom,
            },
            .origin = block_atom,
            .span_start = span.start,
            .span_end = span.end(),
            .context_cell = cell_context.cell,
            .today = cell_context.today,
        };

        if (block_children.len > 0) {
            const first_child_id = block_children[0];
            const first_child = parse_tree.node(first_child_id);
            switch (first_child.tag) {
                .binding => {
                    if (try module_graph.bindingName(ctx.symbols, parse_tree, first_child)) |symbol| {
                        if (!seen_defs.contains(symbol)) {
                            try seen_defs.put(symbol, {});
                            cell.name = symbol;
                        }
                    }
                },
                .@"export" => {
                    const inner = parse_tree.node(first_child.@"export"());
                    if (inner.tag == .binding) {
                        if (try module_graph.bindingName(ctx.symbols, parse_tree, inner)) |symbol| {
                            if (!seen_defs.contains(symbol)) {
                                try seen_defs.put(symbol, {});
                                cell.name = symbol;
                                cell.visibility = .public;
                            }
                        }
                    }
                },
                else => {},
            }
        }

        if (cell.name != 0) {
            if (doc_prose) |prose_id| {
                if (try docSpanFor(ctx.allocator, source, parse_tree, prose_id, syntax_child)) |doc_span| {
                    cell.doc_start = doc_span.start;
                    cell.doc_len = doc_span.len;
                }
            }
        }

        try artifact.cells.append(ctx.allocator, cell);
    }
}

fn docSpanFor(
    allocator: std.mem.Allocator,
    source: *const source_mod.Source,
    parse_tree: *const syntax.Tree,
    prose_id: syntax.NodeId,
    block_id: syntax.NodeId,
) !?doc_mod.Span {
    const prose_span = parse_tree.nodeSpan(prose_id);
    const block_span = parse_tree.nodeSpan(block_id);
    if (prose_span.len == 0) return null;
    if (prose_span.end() > block_span.start) return null;
    const text = try source.copy(allocator, prose_span.start, prose_span.end());
    defer allocator.free(text);
    const span = doc_mod.docstring(text);
    if (span.isEmpty()) return null;
    const absolute: doc_mod.Span = .{ .start = prose_span.start + span.start, .len = span.len };
    const gap = try source.copy(allocator, absolute.end(), block_span.start);
    defer allocator.free(gap);
    if (std.mem.count(u8, gap, "\n") > 1) return null;
    return absolute;
}

/// Every expr/expect pair is its own cell, identified by the pair expression's atom, so
/// pairs re-evaluate and report independently.
fn collectExpectCells(
    allocator: std.mem.Allocator,
    artifact: *Artifact,
    module_id: module_mod.ModuleId,
    parse_tree: *const syntax.Tree,
    assert_id: syntax.NodeId,
    cell_context: context_mod.Context,
) !void {
    const node = parse_tree.node(assert_id);
    const exp = node.expectValue();
    const atom = parse_tree.nodeAtom(effectiveNode(parse_tree, exp.got));
    try artifact.cells.append(allocator, .{
        .id = .{ .module = module_id, .atom = atom },
        .kind = .expect,
        .origin = atom,
        .span_start = parse_tree.nodeStart(exp.got),
        .span_end = parse_tree.nodeEnd(exp.expected),
        .expect_origin = parse_tree.nodeAtom(assert_id),
        .context_cell = cell_context.cell,
        .today = cell_context.today,
    });
}

fn contextForNode(
    allocator: std.mem.Allocator,
    tree: *const syntax.Tree,
    source: *const source_mod.Source,
    node_id: syntax.NodeId,
    outer: context_mod.Context,
) error{OutOfMemory}!context_mod.Context {
    var current = outer;
    var id = node_id;
    while (tree.nodeTag(id) == .context_with) {
        const parts = tree.node(id).contextWith();
        const patch = context_mod.patch(allocator, tree, source, parts.patch) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            id = parts.body;
            continue;
        };
        current.apply(patch);
        id = parts.body;
    }
    return current;
}

/// Mirrors desugar's paren-group passthrough: (expr) lowers to expr, so the pair cell must
/// pin the inner node's atom.
fn effectiveNode(parse_tree: *const syntax.Tree, node_id: syntax.NodeId) syntax.NodeId {
    var current = node_id;
    while (parse_tree.nodeTag(current) == .group) {
        const children = parse_tree.extras(current);
        if (children.len != 1) break;
        current = children[0];
    }
    return current;
}

fn assignCellTypes(artifact: *Artifact) void {
    const checked = if (artifact.check) |*output| output else return;
    const tree = &checked.tree;
    const typed_children = switch (tree.node(tree.root).tag) {
        .document => tree.extras(tree.root),
        else => return,
    };

    for (typed_children) |typed_child| {
        const block_node = tree.node(typed_child);
        if (block_node.tag == .paragraph) {
            for (tree.extras(typed_child)) |expr_id| {
                const cell = cellPtrByAtom(artifact, tree.nodeOrigin(expr_id)) orelse continue;
                cell.ty = tree.nodeType(expr_id);
            }
            continue;
        }
        if (block_node.tag != .block) continue;
        const child = block_node.unary();
        if (child != typed.missing_node and tree.node(child).tag == .expect_value) {
            for (tree.extras(child)) |pair_id| {
                const cell = cellPtrByAtom(artifact, tree.nodeOrigin(pair_id)) orelse continue;
                cell.ty = tree.node(pair_id).ty;
            }
            continue;
        }
        const atom = tree.nodeOrigin(typed_child);
        if (atom == source_mod.Atom.root) continue;
        const cell = cellPtrByAtom(artifact, atom) orelse continue;
        cell.ty = tree.nodeType(typed_child);
    }
}

fn cellPtrByAtom(artifact: *Artifact, atom: source_mod.Atom) ?*cell_mod.Cell {
    for (artifact.cells.items) |*cell| {
        if (cell.id.atom == atom) return cell;
    }
    return null;
}

fn markCellStatus(
    artifact: *Artifact,
    source: *const source_mod.Source,
    diagnostics: []const diagnostic.Diagnostic,
    status: cell_mod.CellStatus,
) !void {
    for (diagnostics) |diagnostic_item| {
        if (diagnostic_item.severity != .@"error") continue;
        const range = (try diagnostic.resolveRange(diagnostic_item.location, source, &artifact.parse.tree)) orelse continue;
        const doc = if (range.module != module_mod.none) range.module else diagnostic_item.owner.module;
        if (doc != artifact.module) continue;
        for (artifact.cells.items) |*cell| {
            if (cell.containsPos(range.start)) {
                cell.status = status;
                break;
            }
        }
    }
}
