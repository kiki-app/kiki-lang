//! Module graph state, std/prelude resolution, interface extraction, and doc/template caches.
//!
//! Owns the workspace's loaded module states and dependency queries without importing
//! `compile_job.zig` or `workspace.zig`.

const std = @import("std");
const artifact_mod = @import("artifact.zig");
const check = @import("../compiler/check.zig");
const cell_mod = @import("../compiler/cell.zig");
const diagnostic = @import("../compiler/diagnostic.zig");
const doc_mod = @import("../compiler/doc.zig");
const lower = @import("../compiler/lower.zig");
const module_mod = @import("../compiler/module.zig");
const std_registry = @import("../compiler/std_registry.zig");
const path_mod = @import("../base/path.zig");
const source_mod = @import("../base/source.zig");
const symbol_table = @import("../base/symbol_table.zig");
const syntax = @import("../ir/syntax.zig");
const typed = @import("../ir/typed.zig");
const bytecode = @import("../runtime/bytecode.zig");
const scheduler_mod = @import("../runtime/scheduler.zig");
const type_abi = @import("../runtime/type_abi.zig");
const type_table = @import("../runtime/type_table.zig");

pub const StdModuleSpec = std_registry.StdModuleSpec;
pub const Interface = module_mod.Interface;
pub const InterfaceEntry = module_mod.InterfaceEntry;

const prelude_path = std_registry.prelude_path;
const prelude_native_module = std_registry.prelude_native_module;
const std_prelude_source = std_registry.std_prelude_source;
const std_modules = std_registry.std_modules;
const system_module_bit = module_mod.system_bit;
const isSystemModule = module_mod.isSystem;

pub const ImportRecord = artifact_mod.ImportRecord;
pub const freeNames = artifact_mod.freeNames;

pub const ModuleTemplate = struct {
    symbol: symbol_table.SymbolId,
    value: typed.NodeId,
};

pub const ModuleState = struct {
    cells: std.ArrayList(bytecode.CellId) = .empty,
    param_symbols: std.ArrayList(symbol_table.SymbolId) = .empty,
    source_version: u64 = 0,
    interface: module_mod.Interface = .{},
    imports: std.ArrayList(ImportRecord) = .empty,
    unresolved_imports: std.ArrayList([]u8) = .empty,
    docs: std.ArrayList(doc_mod.StdDoc) = .empty,
    templates: std.ArrayList(ModuleTemplate) = .empty,
    template_tree: ?typed.Tree = null,

    pub fn adoptImportLists(
        self: *ModuleState,
        allocator: std.mem.Allocator,
        src_imports: []const ImportRecord,
        src_unresolved: []const []const u8,
    ) !void {
        var imports: std.ArrayList(ImportRecord) = .empty;
        errdefer imports.deinit(allocator);
        try imports.appendSlice(allocator, src_imports);

        var unresolved: std.ArrayList([]u8) = .empty;
        errdefer freeNames(allocator, &unresolved);
        for (src_unresolved) |name| {
            const owned = try allocator.dupe(u8, name);
            errdefer allocator.free(owned);
            try unresolved.append(allocator, owned);
        }

        self.imports.deinit(allocator);
        self.imports = imports;
        freeNames(allocator, &self.unresolved_imports);
        self.unresolved_imports = unresolved;
    }

    pub fn clearDocs(self: *ModuleState, allocator: std.mem.Allocator) void {
        for (self.docs.items) |*doc| doc.deinit(allocator);
        self.docs.clearRetainingCapacity();
    }

    pub fn clearTemplates(self: *ModuleState) void {
        self.templates.clearRetainingCapacity();
        if (self.template_tree) |*tree| tree.deinit();
        self.template_tree = null;
    }

    pub fn deinit(self: *ModuleState, allocator: std.mem.Allocator) void {
        self.cells.deinit(allocator);
        self.param_symbols.deinit(allocator);
        self.interface.deinit(allocator);
        self.imports.deinit(allocator);
        freeNames(allocator, &self.unresolved_imports);
        self.clearDocs(allocator);
        self.docs.deinit(allocator);
        self.clearTemplates();
        self.templates.deinit(allocator);
    }
};

pub const StdLoadPolicy = enum {
    none,
    prelude,
    lazy_modules,
    all_std,

    pub fn enablesPrelude(self: StdLoadPolicy) bool {
        return self == .prelude or self == .lazy_modules or self == .all_std;
    }

    pub fn enablesBootstrapStdModules(self: StdLoadPolicy) bool {
        return self == .lazy_modules or self == .all_std;
    }
};

/// Where an import's path leads: a file, a mounted page the host is still delivering, or
/// nowhere.
pub const ModuleLookup = union(enum) {
    file: source_mod.FileId,
    loading,
    missing,
};

/// A compiled module the repo changed under it since the last `takeChangedModules`.
pub const ModuleChange = struct {
    module: module_mod.ModuleId,
    /// Its own file changed (an edit, a synced patch, a new projection). When false, only a
    /// file arrived at a path one of its missing imports names.
    source: bool,
    /// Its file was deleted from the repo; hosts should evict the module and mark dependents dirty.
    deleted: bool = false,
};

pub const TableNotes = struct { set_aside_rows: u32 = 0, duplicate_keys: u32 = 0 };

/// Snapshot of an artifact's interface outputs passed to `ModuleGraph.commitInterface`.
pub const InterfaceCommit = struct {
    source_version: u64,
    interface: *const Interface,
    imports: []const ImportRecord,
    unresolved_imports: []const []const u8,
    docs: []const doc_mod.StdDoc,
    checked: ?*const check.Output,
};

pub const ModuleGraph = struct {
    allocator: std.mem.Allocator,
    repo: source_mod.FileStore,
    /// Module states live at stable heap addresses: a compile borrows an imported module's
    /// interface and docs while it may still load further modules into this map.
    modules: std.AutoHashMap(module_mod.ModuleId, *ModuleState),
    /// How far `takeChangedModules` has read the repo's change feed.
    modules_seq: u64 = 0,
    compiling: std.AutoHashMap(module_mod.ModuleId, void),
    std_load_policy: StdLoadPolicy = .lazy_modules,
    host_modules: []const StdModuleSpec = &.{},
    /// Export facts for the prelude, std, and host modules, parsed once from their sources.
    registry: std_registry.Registry,
    prelude_file: ?module_mod.ModuleId = null,
    /// Private repo seeded from embedded prelude and std sources, never synced.
    system: ?*source_mod.MemStore = null,
    std_modules_loaded: std.AutoHashMap(symbol_table.SymbolId, void),
    std_module_files: std.AutoHashMap(module_mod.ModuleId, symbol_table.SymbolId),
    pending_module_paths: std.ArrayList([]u8) = .empty,
    std_module_views: std.ArrayList(doc_mod.StdModule) = .empty,
    std_alias_views: std.ArrayList(doc_mod.StdAlias) = .empty,
    unqualified_std_completion_views: std.ArrayList(doc_mod.SourceCompletion) = .empty,
    loaded_doc_views: std.ArrayList(doc_mod.LoadedDoc) = .empty,

    pub fn init(
        allocator: std.mem.Allocator,
        repo: source_mod.FileStore,
        std_load_policy: StdLoadPolicy,
        host_modules: []const StdModuleSpec,
    ) !ModuleGraph {
        return .{
            .allocator = allocator,
            .repo = repo,
            .modules = std.AutoHashMap(module_mod.ModuleId, *ModuleState).init(allocator),
            .modules_seq = repo.changeSeq(),
            .compiling = std.AutoHashMap(module_mod.ModuleId, void).init(allocator),
            .std_load_policy = std_load_policy,
            .host_modules = host_modules,
            .registry = try std_registry.Registry.init(allocator, host_modules),
            .std_modules_loaded = std.AutoHashMap(symbol_table.SymbolId, void).init(allocator),
            .std_module_files = std.AutoHashMap(module_mod.ModuleId, symbol_table.SymbolId).init(allocator),
        };
    }

    pub fn deinit(self: *ModuleGraph) void {
        var it = self.modules.valueIterator();
        while (it.next()) |state| {
            state.*.deinit(self.allocator);
            self.allocator.destroy(state.*);
        }
        for (self.pending_module_paths.items) |path| self.allocator.free(path);
        self.pending_module_paths.deinit(self.allocator);
        self.std_modules_loaded.deinit();
        self.std_module_files.deinit();
        if (self.system) |system| {
            system.deinit();
            self.allocator.destroy(system);
        }
        self.std_module_views.deinit(self.allocator);
        self.std_alias_views.deinit(self.allocator);
        self.unqualified_std_completion_views.deinit(self.allocator);
        self.loaded_doc_views.deinit(self.allocator);
        self.modules.deinit();
        self.compiling.deinit();
        self.registry.deinit();
        self.* = undefined;
    }

    pub fn initStdAliases(self: *ModuleGraph, symbols: *symbol_table.Table) !void {
        if (!self.std_load_policy.enablesBootstrapStdModules()) return;
        for (0..self.stdSpecCount()) |index| {
            const module = self.stdSpecAt(index);
            if (!module.ambient) continue;
            try self.std_alias_views.append(self.allocator, .{
                .alias = try symbols.intern(module.alias),
                .path = module.path,
            });
        }
    }

    pub fn initUnqualifiedStdCompletions(self: *ModuleGraph) !void {
        if (!self.std_load_policy.enablesBootstrapStdModules()) return;
        for (0..self.stdSpecCount()) |spec_index| {
            const module = self.stdSpecAt(spec_index);
            const exports = self.registry.module(module.alias) orelse continue;
            for (exports.exports) |item| {
                if (!module.exposesUnqualified(item.name)) continue;
                try self.unqualified_std_completion_views.append(self.allocator, .{
                    .name = item.name,
                    .type_text = item.signature,
                    .summary = item.summary,
                });
            }
        }
    }

    pub fn stdSpecCount(self: *const ModuleGraph) usize {
        return std_modules.len + self.host_modules.len;
    }

    // Host modules first, matching alias resolution: a host override wins every lookup the same way.
    pub fn stdSpecAt(self: *const ModuleGraph, index: usize) StdModuleSpec {
        if (index < self.host_modules.len) return self.host_modules[index];
        return std_modules[index - self.host_modules.len];
    }

    pub fn stdModuleLoadCount(self: *const ModuleGraph) usize {
        return self.std_modules_loaded.count();
    }

    pub fn stdModuleLoaded(self: *const ModuleGraph, symbols: *const symbol_table.Table, alias: []const u8) bool {
        const symbol = symbols.get(alias) orelse return false;
        return self.std_modules_loaded.contains(symbol);
    }

    pub fn noteStdModulesUsed(self: *ModuleGraph, modules: []const symbol_table.SymbolId) !void {
        for (modules) |module| {
            try self.std_modules_loaded.put(module, {});
        }
    }

    pub fn specIn(specs: []const StdModuleSpec, name: []const u8) ?StdModuleSpec {
        for (specs) |module| {
            if (std.mem.eql(u8, module.path, name)) return module;
        }
        return null;
    }

    pub fn specByAliasIn(specs: []const StdModuleSpec, alias: []const u8) ?StdModuleSpec {
        for (specs) |module| {
            if (std.mem.eql(u8, module.alias, alias)) return module;
        }
        return null;
    }

    pub fn stdModuleSpec(self: *const ModuleGraph, name: []const u8) ?StdModuleSpec {
        return specIn(self.host_modules, name) orelse specIn(&std_modules, name);
    }

    pub fn stdModuleSpecByAlias(self: *const ModuleGraph, alias: []const u8) ?StdModuleSpec {
        return specByAliasIn(self.host_modules, alias) orelse specByAliasIn(&std_modules, alias);
    }

    pub fn stdModuleSpecByExport(self: *const ModuleGraph, name: []const u8) ?StdModuleSpec {
        for (0..self.stdSpecCount()) |index| {
            const module = self.stdSpecAt(index);
            if (self.registry.hasExport(module.alias, name)) return module;
        }
        return null;
    }

    pub fn unqualifiedStdModuleSpecByExport(self: *const ModuleGraph, name: []const u8) ?StdModuleSpec {
        for (0..self.stdSpecCount()) |index| {
            const module = self.stdSpecAt(index);
            if (!module.exposesUnqualified(name)) continue;
            if (self.registry.hasExport(module.alias, name)) return module;
        }
        return null;
    }

    pub fn moduleState(self: *ModuleGraph, module: module_mod.ModuleId) !*ModuleState {
        const entry = try self.modules.getOrPut(module);
        if (!entry.found_existing) {
            errdefer _ = self.modules.remove(module);
            const state = try self.allocator.create(ModuleState);
            state.* = .{};
            entry.value_ptr.* = state;
        }
        return entry.value_ptr.*;
    }

    pub fn evictModule(self: *ModuleGraph, module: module_mod.ModuleId) !bool {
        const removed = self.modules.fetchRemove(module) orelse return false;
        const had_docs = removed.value.docs.items.len > 0;
        removed.value.deinit(self.allocator);
        self.allocator.destroy(removed.value);
        if (had_docs) try self.rebuildLoadedDocViews();
        return true;
    }

    pub fn interfaceHash(self: *const ModuleGraph, module: module_mod.ModuleId) ?u64 {
        const state = self.modules.get(module) orelse return null;
        return state.interface.hash;
    }

    pub fn pendingModulePaths(self: *const ModuleGraph) []const []const u8 {
        return self.pending_module_paths.items;
    }

    pub fn preludeView(self: *const ModuleGraph) ?doc_mod.Prelude {
        const file = self.prelude_file orelse return null;
        const state = self.modules.get(file) orelse return null;
        return .{ .interface = &state.interface, .docs = state.docs.items };
    }

    pub fn preludeForCheck(self: *const ModuleGraph, file: module_mod.ModuleId) ?check.ResolvedPrelude {
        const prelude_file = self.prelude_file orelse return null;
        if (file == prelude_file) return null;
        const state = self.modules.get(prelude_file) orelse return null;
        return .{ .module = prelude_file, .interface = &state.interface };
    }

    pub fn isStdSourceModule(self: *const ModuleGraph, module: module_mod.ModuleId) bool {
        if (self.std_module_files.contains(module)) return true;
        return if (self.prelude_file) |file| file == module else false;
    }

    pub fn moduleSource(self: *ModuleGraph, module: module_mod.ModuleId) !source_mod.Source {
        if (isSystemModule(module)) return (try self.systemRepo()).openFileConst(module & ~system_module_bit);
        return self.repo.openFileConst(module);
    }

    pub fn systemRepo(self: *ModuleGraph) !*source_mod.MemStore {
        if (self.system) |system| return system;
        const system = try self.allocator.create(source_mod.MemStore);
        errdefer self.allocator.destroy(system);
        system.* = source_mod.MemStore.init(self.allocator);
        self.system = system;
        return system;
    }

    pub fn systemModule(self: *ModuleGraph, path: []const u8, source: []const u8) !module_mod.ModuleId {
        const system = try self.systemRepo();
        const infos = try system.listFiles(self.allocator);
        defer self.allocator.free(infos);
        for (infos) |info| {
            if (std.mem.eql(u8, info.path, path)) return info.id | system_module_bit;
        }
        const file = try system.createFile(path, 0o100644);
        try file.insert(0, source);
        return file.id | system_module_bit;
    }

    pub fn ensurePreludeFile(self: *ModuleGraph) !?source_mod.FileId {
        if (!self.std_load_policy.enablesPrelude()) return null;
        if (self.prelude_file) |file| return file;
        const path = try self.allocator.print("{s}.ki", .{prelude_path});
        defer self.allocator.free(path);
        const module = try self.systemModule(path, std_prelude_source);
        self.prelude_file = module;
        return module;
    }

    pub fn ensureStdModuleFile(
        self: *ModuleGraph,
        symbols: *symbol_table.Table,
        name: []const u8,
    ) !?source_mod.FileId {
        if (!self.std_load_policy.enablesBootstrapStdModules()) return null;
        const spec = self.stdModuleSpec(name) orelse return null;
        const path = try self.allocator.print("{s}.ki", .{spec.path});
        defer self.allocator.free(path);
        const module = try self.systemModule(path, spec.source);
        try self.std_module_files.put(module, try symbols.intern(spec.alias));
        return module;
    }

    pub fn syntaxMentionsPrelude(self: *const ModuleGraph, tree: *const syntax.Tree) bool {
        for (tree.nodes.items) |node| {
            if (node.tag != .name) continue;
            const name = tree.symbols.name(node.name());
            if (self.registry.hasExportWithPrefix(prelude_native_module, name)) return true;
        }
        return false;
    }

    pub fn sourceNativeModuleForFile(
        self: *ModuleGraph,
        symbols: *symbol_table.Table,
        file: module_mod.ModuleId,
    ) !symbol_table.SymbolId {
        if (self.std_module_files.get(file)) |module| return module;
        if (self.prelude_file) |prelude_file| {
            if (file == prelude_file) return try symbols.intern(prelude_native_module);
        }
        if (!self.std_load_policy.enablesBootstrapStdModules()) return 0;

        // A std source can be opened as a document before anything imports it. Recover its
        // module identity from the exact registered path so declarations resolve by canonical key.
        const file_source = self.repo.openFileConst(file) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        const file_path = try file_source.path(self.allocator);
        defer self.allocator.free(file_path);
        if (!std.mem.endsWith(u8, file_path, ".ki")) return 0;
        const module_path = file_path[0 .. file_path.len - ".ki".len];
        if (std.mem.eql(u8, module_path, prelude_path)) {
            self.prelude_file = file;
            return try symbols.intern(prelude_native_module);
        }
        const spec = self.stdModuleSpec(module_path) orelse return 0;
        const module = try symbols.intern(spec.alias);
        try self.std_module_files.put(file, module);
        return module;
    }

    pub fn mountedModuleFile(
        self: *ModuleGraph,
        scheduler: *scheduler_mod.Scheduler,
        path: []const u8,
    ) !ModuleLookup {
        const read = (try scheduler.env.readMountedFile(scheduler.allocator, path)) orelse return .missing;
        const waiting = for (self.pending_module_paths.items, 0..) |pending, index| {
            if (std.mem.eql(u8, pending, path)) break index;
        } else null;
        if (read == .pending) {
            if (waiting == null) {
                const owned = try self.allocator.dupe(u8, path);
                errdefer self.allocator.free(owned);
                try self.pending_module_paths.append(self.allocator, owned);
            }
            return .loading;
        }
        if (waiting) |index| self.allocator.free(self.pending_module_paths.swapRemove(index));
        const bytes = switch (read) {
            .ready => |bytes| bytes,
            .pending, .failed => return .missing,
        };
        const file = try self.repo.createFile(path, 0o100644);
        try file.insert(0, bytes);
        return .{ .file = file.id };
    }

    pub fn resolveModulePath(
        self: *ModuleGraph,
        symbols: *symbol_table.Table,
        scheduler: *scheduler_mod.Scheduler,
        importer: module_mod.ModuleId,
        name: []const u8,
    ) !ModuleLookup {
        // A std path is the build's std, whatever a workspace may hold at the same path.
        if (try self.ensureStdModuleFile(symbols, name)) |id| return .{ .file = id };
        const infos = try self.repo.listFiles(self.allocator);
        defer self.allocator.free(infos);
        const importer_path = for (infos) |info| {
            if (info.id == importer) break info.path;
        } else null;
        // `./records` resolves against the importing file's folder; system modules have no workspace
        // folder so they may only import by workspace path.
        const base_path = if (path_mod.isRelative(name))
            importer_path orelse return .missing
        else
            "";
        const resolved = path_mod.resolve(self.allocator, base_path, name) catch |err| switch (err) {
            error.EscapesWorkspace => return .missing,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer self.allocator.free(resolved);
        const path = try self.allocator.print("{s}.ki", .{resolved});
        defer self.allocator.free(path);
        for (infos) |info| {
            if (std.mem.eql(u8, info.path, path)) return .{ .file = info.id };
        }
        if (importer_path != null and scheduler.env.isMountedPath(importer_path.?)) {
            const mounted = try self.mountedModuleFile(scheduler, path);
            if (mounted != .missing) return mounted;
        }
        return if (try scheduler.env.bridgeFile(scheduler.allocator, self.repo, path)) |id| .{ .file = id } else .missing;
    }

    pub fn anyImportArrived(
        self: *ModuleGraph,
        symbols: *symbol_table.Table,
        scheduler: *scheduler_mod.Scheduler,
        module: module_mod.ModuleId,
        state: *const ModuleState,
    ) !bool {
        for (state.unresolved_imports.items) |name| {
            if (try self.resolveModulePath(symbols, scheduler, module, name) == .file) return true;
        }
        return false;
    }

    pub fn importsReach(self: *const ModuleGraph, from: module_mod.ModuleId, target: module_mod.ModuleId) !bool {
        var visited = std.AutoHashMap(module_mod.ModuleId, void).init(self.allocator);
        defer visited.deinit();
        var stack: std.ArrayList(module_mod.ModuleId) = .empty;
        defer stack.deinit(self.allocator);

        try stack.append(self.allocator, from);
        while (stack.pop()) |id| {
            if (id == target) return true;
            if (visited.contains(id)) continue;
            try visited.put(id, {});
            const state = self.modules.get(id) orelse continue;
            for (state.imports.items) |record| try stack.append(self.allocator, record.module);
        }
        return false;
    }

    pub fn sourceChanged(self: *const ModuleGraph, module: module_mod.ModuleId, state: *const ModuleState) !bool {
        if (isSystemModule(module)) return false;
        return !(try self.repo.fileUnchangedSince(module, state.source_version, self.allocator));
    }

    pub fn commitInterface(
        self: *ModuleGraph,
        symbols: *const symbol_table.Table,
        module: module_mod.ModuleId,
        state: *ModuleState,
        commit: InterfaceCommit,
        rebuild_std_views: bool,
    ) !void {
        const had_docs = state.docs.items.len > 0;
        state.source_version = commit.source_version;
        state.interface.deinit(self.allocator);
        var entries_copy = try commit.interface.entries.clone(self.allocator);
        errdefer entries_copy.deinit(self.allocator);
        const format_table_copy = try commit.interface.format_table.clone(self.allocator);
        state.interface = .{
            .entries = entries_copy,
            .format_table = format_table_copy,
            .hash = commit.interface.hash,
        };
        try state.adoptImportLists(self.allocator, commit.imports, commit.unresolved_imports);
        state.clearDocs(self.allocator);
        try self.cloneModuleDocs(commit.docs, &state.docs);
        try self.captureModuleTemplates(commit.interface, commit.checked, state);
        if (had_docs or commit.docs.len > 0) try self.rebuildLoadedDocViews();
        if (rebuild_std_views and self.std_module_files.contains(module)) try self.rebuildStdModuleViews(symbols);
    }

    pub fn cloneModuleDocs(
        self: *ModuleGraph,
        source: []const doc_mod.StdDoc,
        dest: *std.ArrayList(doc_mod.StdDoc),
    ) !void {
        for (source) |doc| {
            const summary = try self.allocator.dupe(u8, doc.summary);
            errdefer self.allocator.free(summary);
            const body = try self.allocator.dupe(u8, doc.body);
            errdefer self.allocator.free(body);
            try dest.append(self.allocator, .{
                .symbol = doc.symbol,
                .summary = summary,
                .body = body,
                .location = doc.location,
            });
        }
    }

    pub fn captureModuleTemplates(
        self: *ModuleGraph,
        interface: *const Interface,
        checked_opt: ?*const check.Output,
        state: *ModuleState,
    ) !void {
        state.clearTemplates();
        const checked = checked_opt orelse return;
        const Pending = struct {
            symbol: symbol_table.SymbolId,
            ty: type_table.TypeId,
            thunk: bool,
        };
        var pending: std.ArrayList(Pending) = .empty;
        defer pending.deinit(self.allocator);
        var roots: std.ArrayList(typed.NodeId) = .empty;
        defer roots.deinit(self.allocator);

        for (interface.entries.items) |entry| {
            if (!entry.template) continue;
            const body = for (checked.defs.items) |def| {
                if (def.symbol == entry.symbol) break def.value;
            } else typed.missing_node;
            if (body == typed.missing_node) continue;
            try pending.append(self.allocator, .{
                .symbol = entry.symbol,
                .ty = entry.ty,
                .thunk = entry.thunk,
            });
            try roots.append(self.allocator, body);
        }
        if (pending.items.len == 0) return;

        var compacted = try checked.tree.compactSubtrees(self.allocator, roots.items);
        errdefer compacted.tree.deinit();
        defer self.allocator.free(compacted.roots);

        for (pending.items, compacted.roots) |item, body| {
            const value = if (item.thunk)
                try compacted.tree.addNode(.{ .tag = .@"fn", .a = body, .ty = item.ty }, compacted.tree.nodeOrigin(body))
            else
                body;
            try state.templates.append(self.allocator, .{
                .symbol = item.symbol,
                .value = value,
            });
        }
        state.template_tree = compacted.tree;
    }

    /// Collects `module` and every module transitively reachable through its resolved imports,
    /// preserving first-seen order without duplicates.
    pub fn collectReachableDeps(
        self: *const ModuleGraph,
        module: module_mod.ModuleId,
        seen: *std.AutoHashMap(module_mod.ModuleId, void),
        order: *std.ArrayList(module_mod.ModuleId),
    ) !void {
        if ((try seen.getOrPut(module)).found_existing) return;
        try order.append(self.allocator, module);
        const state = self.modules.get(module) orelse return;
        for (state.imports.items) |import| {
            try self.collectReachableDeps(import.module, seen, order);
        }
    }

    pub fn rebuildStdModuleViews(self: *ModuleGraph, symbols: *const symbol_table.Table) !void {
        self.std_module_views.clearRetainingCapacity();
        var it = self.std_module_files.iterator();
        while (it.next()) |entry| {
            const state = self.modules.get(entry.key_ptr.*) orelse continue;
            const alias = entry.value_ptr.*;
            const spec = self.stdModuleSpecByAlias(symbols.name(alias));
            try self.std_module_views.append(self.allocator, .{
                .alias = alias,
                .interface = &state.interface,
                .docs = state.docs.items,
                .open = if (spec) |s| s.open else false,
            });
        }
    }

    pub fn rebuildLoadedDocViews(self: *ModuleGraph) !void {
        self.loaded_doc_views.clearRetainingCapacity();
        var it = self.modules.iterator();
        while (it.next()) |entry| {
            for (entry.value_ptr.*.docs.items) |doc| {
                try self.loaded_doc_views.append(self.allocator, .{
                    .module = entry.key_ptr.*,
                    .symbol = doc.symbol,
                    .summary = doc.summary,
                    .body = doc.body,
                    .location = doc.location,
                });
            }
        }
        std.mem.sort(doc_mod.LoadedDoc, self.loaded_doc_views.items, {}, loadedDocLessThan);
    }

    /// Modules whose imported interfaces changed since they were last compiled; the host
    /// should recompile and re-apply them.
    pub fn staleModules(self: *const ModuleGraph, allocator: std.mem.Allocator) ![]module_mod.ModuleId {
        var out: std.ArrayList(module_mod.ModuleId) = .empty;
        errdefer out.deinit(allocator);
        var it = self.modules.iterator();
        while (it.next()) |entry| {
            for (entry.value_ptr.*.imports.items) |record| {
                const current = if (self.modules.get(record.module)) |dep| dep.interface.hash else 0;
                if (current != record.hash) {
                    try out.append(allocator, entry.key_ptr.*);
                    break;
                }
            }
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn takeChangedModules(self: *ModuleGraph, allocator: std.mem.Allocator) ![]ModuleChange {
        const current = self.repo.changeSeq();
        if (current == self.modules_seq) return &.{};
        const changes = try self.repo.changesSince(self.modules_seq, allocator);
        defer self.repo.freeChanges(allocator, changes);
        self.modules_seq = current;
        var out: std.ArrayList(ModuleChange) = .empty;
        errdefer out.deinit(allocator);
        for (changes) |change| {
            switch (change.kind) {
                .create_file, .rename_file => try self.appendModulesNaming(allocator, &out, change.new_path),
                else => {},
            }
            if (!self.modules.contains(change.file)) continue;
            const is_deleted = change.kind == .delete_file;
            if (changeIndex(out.items, change.file)) |index| {
                out.items[index].source = true;
                if (is_deleted) out.items[index].deleted = true;
            } else {
                try out.append(allocator, .{ .module = change.file, .source = true, .deleted = is_deleted });
            }
        }
        return out.toOwnedSlice(allocator);
    }

    fn changeIndex(changes: []const ModuleChange, module: module_mod.ModuleId) ?usize {
        for (changes, 0..) |change, index| {
            if (change.module == module) return index;
        }
        return null;
    }

    fn appendModulesNaming(
        self: *const ModuleGraph,
        allocator: std.mem.Allocator,
        out: *std.ArrayList(ModuleChange),
        path: []const u8,
    ) !void {
        if (!std.mem.endsWith(u8, path, ".ki")) return;
        const name = path[0 .. path.len - ".ki".len];
        var it = self.modules.iterator();
        while (it.next()) |entry| {
            const names = for (entry.value_ptr.*.unresolved_imports.items) |missing| {
                if (std.mem.eql(u8, missing, name)) break true;
            } else false;
            if (!names or changeIndex(out.items, entry.key_ptr.*) != null) continue;
            try out.append(allocator, .{ .module = entry.key_ptr.*, .source = false });
        }
    }

    pub fn modulesImporting(self: *const ModuleGraph, allocator: std.mem.Allocator, module: module_mod.ModuleId) ![]module_mod.ModuleId {
        var out: std.ArrayList(module_mod.ModuleId) = .empty;
        errdefer out.deinit(allocator);
        var it = self.modules.iterator();
        while (it.next()) |entry| {
            for (entry.value_ptr.*.imports.items) |record| {
                if (record.module == module) {
                    try out.append(allocator, entry.key_ptr.*);
                    break;
                }
            }
        }
        return out.toOwnedSlice(allocator);
    }

    /// Collects transitive non-system workspace module ids reachable from `module`.
    pub fn collectReachableUserModules(
        self: *const ModuleGraph,
        allocator: std.mem.Allocator,
        module: module_mod.ModuleId,
        out: *std.ArrayList(module_mod.ModuleId),
    ) !void {
        try out.append(allocator, module);
        var next: usize = 0;
        while (next < out.items.len) : (next += 1) {
            const state = self.modules.get(out.items[next]) orelse continue;
            for (state.imports.items) |record| {
                if (isSystemModule(record.module)) continue;
                if (std.mem.findScalar(module_mod.ModuleId, out.items, record.module) != null) continue;
                try out.append(allocator, record.module);
            }
        }
    }

    pub fn isTemplateExport(
        self: *const ModuleGraph,
        types: *const type_table.Table,
        module: module_mod.ModuleId,
        def: check.CheckedDef,
        checked: *const check.Output,
    ) bool {
        if (def.value == typed.missing_node) return false;
        return switch (checked.tree.node(def.value).tag) {
            .@"fn", .multi_fn => types.hasTypeVar(def.ty) or self.isStdSourceModule(module),
            else => self.valueThunkExport(types, module, def, checked),
        };
    }

    pub fn valueThunkExport(
        self: *const ModuleGraph,
        types: *const type_table.Table,
        module: module_mod.ModuleId,
        def: check.CheckedDef,
        checked: *const check.Output,
    ) bool {
        if (def.value == typed.missing_node or def.thunk_ty == .none) return false;
        if (checked.tree.node(def.value).tag == .literal and type_table.Table.isScalar(def.ty)) return false;
        if (self.isStdSourceModule(module)) return true;
        return switch (types.get(def.thunk_ty)) {
            .func => |func| !types.isPureEffectRow(func.effects),
            else => false,
        };
    }

    pub fn collectInterface(
        self: *const ModuleGraph,
        types: *const type_table.Table,
        module: module_mod.ModuleId,
        parse_tree: *const syntax.Tree,
        cells: []const cell_mod.Cell,
        checked_opt: ?*const check.Output,
        source: *const source_mod.Source,
        links: []const lower.Link,
        interface_out: *Interface,
    ) !void {
        const checked = checked_opt orelse return;
        for (checked.defs.items) |def| {
            const def_cell = def.cell orelse continue;
            const cell = for (cells) |c| {
                if (std.meta.eql(c.id, def_cell)) break c;
            } else continue;
            if (cell.visibility != .public) continue;
            if (cell.status != .ok) continue;
            const notes = try tableNotesInCell(parse_tree, source, checked.diagnostics.items, cell);
            const native_id: ?u16 = if (def.value != typed.missing_node and checked.tree.node(def.value).tag == .native_ref)
                checked.tree.node(def.value).nativeId()
            else
                null;
            const template = native_id == null and self.isTemplateExport(types, module, def, checked);
            if (!template and native_id == null and !type_abi.isRuntimeRepresentable(types, def.ty)) continue;

            const thunk = template and switch (checked.tree.node(def.value).tag) {
                .@"fn", .multi_fn => false,
                else => true,
            };

            const slot = if (thunk) null else for (links) |link| {
                if (link.symbol == def.symbol) break link.slot;
            } else null;

            var value_bits: u64 = 0;
            var type_value: typed.TypeId = .none;
            var face_symbol: symbol_table.SymbolId = 0;
            var face_spec: u64 = 0;
            if (def.value != typed.missing_node) {
                const value_node = checked.tree.node(def.value);
                if (value_node.tag == .literal) {
                    if (slot == null) value_bits = value_node.literalValue();
                    if (def.ty == .type) type_value = @fromBackingInt(@as(u32, @truncate(value_node.literalValue())));
                }
                face_symbol = check.staticFaceSymbol(&checked.tree, def.value);
                face_spec = check.staticFaceSpec(&checked.tree, def.value).bits();
            }

            const format_shape = try interface_out.format_table.importFrom(
                self.allocator,
                &checked.formats.table,
                checked.formats.defShape(def.symbol),
            );

            try interface_out.entries.append(self.allocator, .{
                .symbol = def.symbol,
                .ty = if (thunk) def.thunk_ty else def.ty,
                .slot = slot,
                .value_bits = value_bits,
                .type_value = type_value,
                .native_id = native_id,
                .face_symbol = face_symbol,
                .face_spec = face_spec,
                .format_shape = format_shape,
                .template = template,
                .thunk = thunk,
                .body_hash = if (template) def.body_hash else 0,
                .set_aside_rows = notes.set_aside_rows,
                .duplicate_keys = notes.duplicate_keys,
            });
        }

        const entries = interface_out.entries.items;
        std.mem.sort(InterfaceEntry, entries, {}, interfaceEntryLessThan);
        var hasher = std.hash.Wyhash.init(0);
        for (entries) |entry| {
            hasher.update(std.mem.asBytes(&entry.symbol));
            types.hashInto(entry.ty, &hasher);
            const slot: u16 = entry.slot orelse std.math.maxInt(u16);
            hasher.update(std.mem.asBytes(&slot));
            hasher.update(&.{@intFromBool(entry.slot == null)});
            hasher.update(std.mem.asBytes(&entry.value_bits));
            if (entry.type_value != .none) {
                types.hashInto(entry.type_value, &hasher);
                if (types.namedBody(entry.type_value) != .none) {
                    types.hashInto(types.namedBody(entry.type_value), &hasher);
                }
            }
            const native_id: u16 = entry.native_id orelse std.math.maxInt(u16);
            hasher.update(std.mem.asBytes(&native_id));
            hasher.update(std.mem.asBytes(&entry.face_symbol));
            hasher.update(std.mem.asBytes(&entry.face_spec));
            interface_out.format_table.hashShape(&hasher, entry.format_shape);
            hasher.update(&.{@intFromBool(entry.template)});
            hasher.update(&.{@intFromBool(entry.thunk)});
            hasher.update(std.mem.asBytes(&entry.body_hash));
            hasher.update(std.mem.asBytes(&entry.set_aside_rows));
            hasher.update(std.mem.asBytes(&entry.duplicate_keys));
        }
        interface_out.hash = hasher.final();
    }
};

pub fn collectTopLevelSyntaxBindings(
    tree: *const syntax.Tree,
    bindings: *std.AutoHashMap(syntax.SymbolId, void),
) !void {
    for (0..tree.nodes.items.len) |index| {
        const node = tree.node(@intCast(index));
        if (node.tag != .binding) continue;
        const name_node = tree.node(node.binding().name);
        if (name_node.tag != .name) continue;
        try bindings.put(name_node.name(), {});
    }
}

pub fn tableNotesInCell(
    parse_tree: *const syntax.Tree,
    source: *const source_mod.Source,
    diagnostics: []const diagnostic.Diagnostic,
    cell: cell_mod.Cell,
) !TableNotes {
    var notes: TableNotes = .{};
    for (diagnostics) |item| {
        if (item.severity != .warning) continue;
        const counter: *u32 = switch (item.code) {
            .table_row_arity_mismatch, .table_row_type_mismatch => &notes.set_aside_rows,
            .table_duplicate_key => &notes.duplicate_keys,
            else => continue,
        };
        const range = (try diagnostic.resolveRange(item.location, source, parse_tree)) orelse continue;
        if (!cell.containsPos(range.start)) continue;
        counter.* += 1;
    }
    return notes;
}

pub fn collectModuleDocs(
    allocator: std.mem.Allocator,
    cells: []const cell_mod.Cell,
    source: *const source_mod.Source,
    docs: *std.ArrayList(doc_mod.StdDoc),
) !void {
    for (cells) |cell| {
        if (cell.name == 0 or cell.doc_len == 0) continue;
        const text = try source.copy(allocator, cell.doc_start, cell.doc_start + cell.doc_len);
        defer allocator.free(text);
        const parts = doc_mod.split(text);
        const summary = try allocator.dupe(u8, parts.summary);
        errdefer allocator.free(summary);
        const body = try allocator.dupe(u8, parts.body);
        errdefer allocator.free(body);
        try docs.append(allocator, .{
            .symbol = cell.name,
            .summary = summary,
            .body = body,
            .location = cell.id,
        });
    }
}

pub fn bindingName(symbols: *symbol_table.Table, tree: *const syntax.Tree, binding: syntax.Node) !?symbol_table.SymbolId {
    const name = tree.node(binding.binding().name);
    if (name.tag != .name or name.a == 0) return null;
    return try symbols.intern(tree.symbols.name(name.a));
}

fn interfaceEntryLessThan(_: void, a: InterfaceEntry, b: InterfaceEntry) bool {
    return a.symbol < b.symbol;
}

fn loadedDocLessThan(_: void, lhs: doc_mod.LoadedDoc, rhs: doc_mod.LoadedDoc) bool {
    if (lhs.symbol != rhs.symbol) return lhs.symbol < rhs.symbol;
    if (lhs.module != rhs.module) return lhs.module < rhs.module;
    return @as(u128, @bitCast(lhs.location)) < @as(u128, @bitCast(rhs.location));
}
