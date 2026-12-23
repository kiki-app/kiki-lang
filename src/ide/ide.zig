const std = @import("std");

const source_mod = @import("../base/source.zig");
const syntax = @import("../ir/syntax.zig");
const typed = @import("../ir/typed.zig");
const check = @import("../compiler/check.zig");
const cell_mod = @import("../compiler/cell.zig");
const doc_mod = @import("../compiler/doc.zig");
pub const form_doc = @import("form_doc.zig");
pub const reference = @import("reference.zig");
const language_item = @import("../compiler/language_item.zig");
const sym = @import("../base/symbol.zig");
const module_mod = @import("../compiler/module.zig");
const type_table = @import("../runtime/type_table.zig");
const symbol_table = @import("../base/symbol_table.zig");
const native = @import("../runtime/native.zig");
const format = @import("../compiler/format.zig");
const workspace_mod = @import("../workspace/workspace.zig");

pub const Atom = source_mod.Atom;

pub const Affinity = enum(u8) {
    before,
    after,
};

pub const Position = struct {
    anchor: Atom,
    affinity: Affinity = .after,

    pub fn at(anchor: Atom, affinity: Affinity) Position {
        return .{ .anchor = anchor, .affinity = affinity };
    }
};

pub const Range = struct {
    start: Position,
    end: Position,
};

pub const NavigationTarget = union(enum) {
    definition: Range,
    documentation: []const u8,

    pub fn deinit(self: *NavigationTarget, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .definition => {},
            .documentation => |target| allocator.free(target),
        }
        self.* = undefined;
    }
};

pub const Hover = struct {
    type_text: []const u8 = "",
    summary: []const u8 = "",
    body: []const u8 = "",
    doc_link: []const u8 = "",
    definition: ?Range = null,

    pub fn deinit(self: *Hover, allocator: std.mem.Allocator) void {
        allocator.free(self.type_text);
        allocator.free(self.summary);
        allocator.free(self.body);
        allocator.free(self.doc_link);
        self.* = undefined;
    }
};

pub const Symbol = struct {
    name: []const u8,
    visibility: cell_mod.Visibility,
    range: Range,
};

pub const DocEntry = struct {
    name: []const u8,
    visibility: cell_mod.Visibility,
    range: Range,
    doc_range: ?Range = null,
    type_text: []const u8 = "",
    summary: []const u8 = "",
    body: []const u8 = "",

    pub fn deinit(self: *DocEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.type_text);
        allocator.free(self.summary);
        allocator.free(self.body);
        self.* = undefined;
    }
};

pub fn freeDocEntries(allocator: std.mem.Allocator, items: []DocEntry) void {
    for (items) |*item| item.deinit(allocator);
    allocator.free(items);
}

pub const CompletionKind = doc_mod.CompletionKind;

pub const Completion = struct {
    name: []const u8,
    type_text: []const u8 = "",
    summary: []const u8 = "",
    body: []const u8 = "",
    doc_link: []const u8 = "",
    kind: CompletionKind,

    pub fn deinit(self: *Completion, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.type_text);
        allocator.free(self.summary);
        allocator.free(self.body);
        allocator.free(self.doc_link);
        self.* = undefined;
    }
};

pub const CompletionOptions = struct {
    allow_empty_prefix: bool = false,
};

pub fn freeCompletions(allocator: std.mem.Allocator, items: []Completion) void {
    for (items) |*item| item.deinit(allocator);
    allocator.free(items);
}

pub const TextEdit = struct {
    range: Range,
    new_text: []const u8,

    pub fn deinit(self: *TextEdit, allocator: std.mem.Allocator) void {
        allocator.free(self.new_text);
        self.* = undefined;
    }
};

pub fn freeEdits(allocator: std.mem.Allocator, items: []TextEdit) void {
    for (items) |*item| item.deinit(allocator);
    allocator.free(items);
}

pub const Analysis = struct {
    source: *const source_mod.Source,
    parse_tree: *const syntax.Tree,
    typed_tree: *const typed.Tree,
    types: *const type_table.Table,
    symbols: *const symbol_table.Table,
    defs: []const check.CheckedDef,
    cells: []const cell_mod.Cell,
    scopes: []const check.ScopeRegion,
    binders: []const check.Binder,
    prelude: ?Prelude = null,
    std_modules: []const StdModule = &.{},
    std_aliases: []const StdAlias = &.{},
    unqualified_std_completions: []const SourceCompletion = &.{},
    loaded_docs: []const LoadedDoc = &.{},

    pub fn index(self: Analysis, allocator: std.mem.Allocator) !Index {
        return Index.build(allocator, self);
    }
};

pub fn analyze(
    workspace: *const workspace_mod.Workspace,
    artifact: *const workspace_mod.Artifact,
    source: *const source_mod.Source,
) ?Analysis {
    const checked = if (artifact.check) |*value| value else return null;
    return .{
        .source = source,
        .parse_tree = &artifact.parse.tree,
        .typed_tree = &checked.tree,
        .types = &workspace.types,
        .symbols = &workspace.symbols,
        .defs = checked.defs.items,
        .cells = artifact.cells.items,
        .scopes = checked.scopes.items,
        .binders = checked.binders.items,
        .prelude = workspace.modules.preludeView(),
        .std_modules = workspace.modules.std_module_views.items,
        .std_aliases = workspace.modules.std_alias_views.items,
        .unqualified_std_completions = workspace.modules.unqualified_std_completion_views.items,
        .loaded_docs = workspace.modules.loaded_doc_views.items,
    };
}

pub const StdDoc = doc_mod.StdDoc;
pub const StdModule = doc_mod.StdModule;
pub const Prelude = doc_mod.Prelude;
pub const StdAlias = doc_mod.StdAlias;
pub const SourceCompletion = doc_mod.SourceCompletion;
pub const LoadedDoc = doc_mod.LoadedDoc;

fn atomKey(atom: Atom) u64 {
    return @bitCast(atom);
}

pub const Index = struct {
    allocator: std.mem.Allocator,
    analysis: Analysis,
    names: []NameEntry,
    ref_by_atom: std.AutoHashMap(u64, RefEntry),
    atoms_by_value: std.AutoHashMap(typed.NodeId, std.ArrayList(u64)),
    span_by_atom: std.AutoHashMap(u64, Bytes),
    cell_by_value: std.AutoHashMap(typed.NodeId, cell_mod.Cell),
    decl_value_by_atom: std.AutoHashMap(u64, typed.NodeId),
    decl_atom_by_value: std.AutoHashMap(typed.NodeId, u64),
    enclosing_by_atom: std.AutoHashMap(u64, Bytes),
    regions: []Region,

    const Bytes = struct { start: u32, end: u32 };
    const NameEntry = struct { start: u32, end: u32, atom: Atom };
    const RefEntry = struct { node: typed.NodeId, value: typed.NodeId };
    const Region = struct {
        start: u32,
        end: u32,
        is_row: bool,
        row_value: typed.NodeId,
        binder_start: u32,
        binder_len: u32,
    };

    fn lessByStart(_: void, a: NameEntry, b: NameEntry) bool {
        return a.start < b.start;
    }

    /// Refreshes borrowed workspace view slices (std/loaded docs) on a cached index whose
    /// parse/typed trees are unchanged.
    pub fn refreshAnalysis(self: *Index, analysis: Analysis) void {
        self.analysis = analysis;
    }

    pub fn build(allocator: std.mem.Allocator, analysis: Analysis) !Index {
        var self: Index = .{
            .allocator = allocator,
            .analysis = analysis,
            .names = &.{},
            .ref_by_atom = .init(allocator),
            .atoms_by_value = .init(allocator),
            .span_by_atom = .init(allocator),
            .cell_by_value = .init(allocator),
            .decl_value_by_atom = .init(allocator),
            .decl_atom_by_value = .init(allocator),
            .enclosing_by_atom = .init(allocator),
            .regions = &.{},
        };
        errdefer self.deinit();

        var names: std.ArrayList(NameEntry) = .empty;
        errdefer names.deinit(allocator);
        const parse_tree = analysis.parse_tree;
        var pid: syntax.NodeId = 0;
        while (pid < parse_tree.nodes.items.len) : (pid += 1) {
            switch (parse_tree.nodeTag(pid)) {
                .name => {
                    const span = parse_tree.nodeSpan(pid);
                    const atom = parse_tree.nodeAtom(pid);
                    try names.append(allocator, .{ .start = span.start, .end = span.end(), .atom = atom });
                    try self.span_by_atom.put(atomKey(atom), .{ .start = span.start, .end = span.end() });
                },
                .field_access => {
                    const access = parse_tree.node(pid).fieldAccess();
                    if (access.member == 0) continue;
                    const receiver_span = parse_tree.nodeSpan(access.receiver);
                    const access_span = parse_tree.nodeSpan(pid);
                    const start = receiver_span.end() + 1;
                    const end = access_span.end();
                    if (start >= end) continue;
                    const atom = (try analysis.source.posToAtom(start)) orelse parse_tree.nodeAtom(pid);
                    try names.append(allocator, .{ .start = start, .end = end, .atom = atom });
                    try self.span_by_atom.put(atomKey(atom), .{ .start = start, .end = end });
                },
                else => {},
            }
        }
        std.mem.sort(NameEntry, names.items, {}, lessByStart);
        self.names = try names.toOwnedSlice(allocator);

        var enc: syntax.NodeId = 0;
        while (enc < parse_tree.nodes.items.len) : (enc += 1) {
            const span = parse_tree.nodeSpan(enc);
            const key = atomKey(parse_tree.nodeAtom(enc));
            const gop = try self.enclosing_by_atom.getOrPut(key);
            if (!gop.found_existing or span.len > gop.value_ptr.end - gop.value_ptr.start) {
                gop.value_ptr.* = .{ .start = span.start, .end = span.end() };
            }
        }

        const typed_tree = analysis.typed_tree;
        var tid: typed.NodeId = 0;
        while (tid < typed_tree.nodes.items.len) : (tid += 1) {
            const node = typed_tree.node(tid);
            const key = atomKey(typed_tree.nodeOrigin(tid));
            switch (node.tag) {
                .name_ref => {
                    const value = node.nameRef().value;
                    try self.ref_by_atom.put(key, .{ .node = tid, .value = value });
                    const gop = try self.atoms_by_value.getOrPut(value);
                    if (!gop.found_existing) gop.value_ptr.* = .empty;
                    try gop.value_ptr.append(allocator, key);
                },
                .external_ref => try self.ref_by_atom.put(key, .{ .node = tid, .value = typed.missing_node }),
                else => {},
            }
        }

        var cells_by_id: std.AutoHashMap(u128, cell_mod.Cell) = .init(allocator);
        defer cells_by_id.deinit();
        for (analysis.cells) |cell| try cells_by_id.put(@bitCast(cell.id), cell);
        for (analysis.defs) |def| {
            const target = def.cell orelse continue;
            const cell = cells_by_id.get(@bitCast(target)) orelse continue;
            try self.cell_by_value.put(def.value, cell);
            const decl_atom = if (def.name_atom != source_mod.Atom.root)
                def.name_atom
            else if (self.firstNameInSpan(cell.span_start, cell.span_end)) |decl|
                decl.atom
            else
                continue;
            const key = atomKey(decl_atom);
            try self.decl_value_by_atom.put(key, def.value);
            try self.decl_atom_by_value.put(def.value, key);
        }

        var regions: std.ArrayList(Region) = .empty;
        errdefer regions.deinit(allocator);
        for (analysis.scopes) |scope| {
            const bounds = self.enclosing_by_atom.get(atomKey(scope.origin)) orelse continue;
            try regions.append(allocator, .{
                .start = bounds.start,
                .end = bounds.end,
                .is_row = scope.kind == .row,
                .row_value = scope.row_value,
                .binder_start = scope.binder_start,
                .binder_len = scope.binder_len,
            });
        }
        self.regions = try regions.toOwnedSlice(allocator);

        return self;
    }

    pub fn deinit(self: *Index) void {
        self.allocator.free(self.names);
        self.ref_by_atom.deinit();
        var values = self.atoms_by_value.valueIterator();
        while (values.next()) |list| list.deinit(self.allocator);
        self.atoms_by_value.deinit();
        self.span_by_atom.deinit();
        self.cell_by_value.deinit();
        self.decl_value_by_atom.deinit();
        self.decl_atom_by_value.deinit();
        self.enclosing_by_atom.deinit();
        self.allocator.free(self.regions);
        self.* = undefined;
    }

    pub fn definition(self: *const Index, position: Position) !?Range {
        const ref = (try self.refAt(position)) orelse return null;
        if (ref.value == typed.missing_node) return null;

        if (self.decl_atom_by_value.get(ref.value)) |decl_key| {
            if (try self.rangeForAtomKey(decl_key)) |range| return range;
        }

        if (self.cell_by_value.get(ref.value)) |cell| {
            return try self.rangeFromBytes(cell.span_start, cell.span_end);
        }

        const def_origin = self.analysis.typed_tree.nodeOrigin(ref.value);
        const def_pos = (try self.analysis.source.atomToPos(def_origin)) orelse return null;
        return try self.rangeFromBytes(def_pos, def_pos);
    }

    /// One syntax-aware navigation result. Bindings resolve to source ranges; compiler-owned
    /// language items resolve to their explicit documentation location.
    pub fn navigationTarget(
        self: *const Index,
        allocator: std.mem.Allocator,
        position: Position,
    ) !?NavigationTarget {
        if (try self.definition(position)) |range| return .{ .definition = range };
        const item = (try self.languageItemAt(position)) orelse return null;
        return .{ .documentation = try self.itemDocLink(allocator, item) };
    }

    pub fn documentationTarget(
        self: *const Index,
        allocator: std.mem.Allocator,
        position: Position,
    ) !?[]const u8 {
        const item = (try self.languageItemAt(position)) orelse return null;
        return try self.itemDocLink(allocator, item);
    }

    pub fn hover(self: *const Index, allocator: std.mem.Allocator, position: Position) !?Hover {
        const ref = (try self.refAt(position)) orelse (try self.externalRefAt(position));
        if (ref == null) {
            const name = (try self.nameAtPosition(position)) orelse return self.languageItemHover(allocator, position);
            const value = self.decl_value_by_atom.get(atomKey(name.atom)) orelse
                return self.languageItemHover(allocator, position);
            const cell = self.cell_by_value.get(value) orelse return null;
            return @as(?Hover, try self.hoverForLocalValue(allocator, self.displayTypeForCell(cell), value));
        }

        var buf: std.Io.Writer.Allocating = .init(allocator);
        defer buf.deinit();
        try self.analysis.types.format(self.analysis.typed_tree.node(ref.?.node).ty, &buf.writer);
        const type_text = try allocator.dupe(u8, buf.written());
        errdefer allocator.free(type_text);

        var result: Hover = .{ .type_text = type_text };
        const node = self.analysis.typed_tree.node(ref.?.node);
        if (node.tag == .external_ref) {
            const ext = node.externalRef();
            if (self.docForExternal(ext.module, ext.symbol)) |doc| {
                result.summary = try allocator.dupe(u8, doc.summary);
                errdefer allocator.free(result.summary);
                result.body = try allocator.dupe(u8, doc.body);
            }
        }
        if (ref.?.value != typed.missing_node) {
            if (self.cell_by_value.get(ref.?.value)) |cell| try self.attachCellHover(allocator, &result, cell);
        }
        return result;
    }

    fn hoverForLocalValue(
        self: *const Index,
        allocator: std.mem.Allocator,
        ty: typed.TypeId,
        value: typed.NodeId,
    ) !Hover {
        var buf: std.Io.Writer.Allocating = .init(allocator);
        defer buf.deinit();
        try self.analysis.types.format(ty, &buf.writer);
        var result: Hover = .{ .type_text = try allocator.dupe(u8, buf.written()) };
        errdefer result.deinit(allocator);
        if (self.cell_by_value.get(value)) |cell| try self.attachCellHover(allocator, &result, cell);
        return result;
    }

    fn attachCellHover(
        self: *const Index,
        allocator: std.mem.Allocator,
        result: *Hover,
        cell: cell_mod.Cell,
    ) !void {
        result.definition = try self.rangeFromBytes(cell.span_start, cell.span_end);
        if (cell.doc_len == 0) return;
        const text = try self.analysis.source.copy(allocator, cell.doc_start, cell.doc_start + cell.doc_len);
        defer allocator.free(text);
        const parts = doc_mod.split(text);
        const summary = try allocator.dupe(u8, parts.summary);
        errdefer allocator.free(summary);
        const body = try allocator.dupe(u8, parts.body);
        result.summary = summary;
        result.body = body;
    }

    // Compiler-owned syntax is not a semantic name reference. Resolve the concrete token and its
    // grammar role before consulting the catalog, so an unrelated user name such as `bar` never
    // inherits chart documentation merely because its text happens to match.
    fn languageItemHover(self: *const Index, allocator: std.mem.Allocator, position: Position) !?Hover {
        const item = (try self.languageItemAt(position)) orelse return null;
        const doc = form_doc.findItem(item) orelse return null;

        const type_text = try allocator.dupe(u8, doc.signature);
        errdefer allocator.free(type_text);
        const summary = try allocator.dupe(u8, doc.summary);
        errdefer allocator.free(summary);
        const body = try allocator.dupe(u8, doc.body);
        errdefer allocator.free(body);
        const doc_link = try self.itemDocLink(allocator, item);
        return .{ .type_text = type_text, .summary = summary, .body = body, .doc_link = doc_link };
    }

    fn itemDocLink(
        self: *const Index,
        allocator: std.mem.Allocator,
        item: *const language_item.Item,
    ) ![]const u8 {
        _ = self;
        return allocator.print("{s}#{s}", .{ item.doc.path, item.doc.anchor });
    }

    fn languageItemAt(self: *const Index, position: Position) !?*const language_item.Item {
        const offset = (try self.probeOffset(position)) orelse return null;
        if (!self.isCompletionSite(offset)) return null;
        const token_id = self.identifierTokenAt(offset) orelse return null;
        const tree = self.analysis.parse_tree;
        const token = tree.token(token_id);
        const name = tree.symbols.name(token.symbol);

        if (self.typePosition(token.start, 0)) {
            if (language_item.find(name, .type_form)) |item| return item;
            if (language_item.find(name, .builtin_type)) |item| return item;
        }
        if (self.queryHeadItem(token_id)) |item| return item;
        if (self.chartBodyItem(token_id)) |item| return item;
        if (self.expressionFormItem(token_id)) |item| return item;
        if (self.namespaceReceiver(token_id, @tagName(sym.chart_namespace))) {
            return language_item.find(name, .chart_namespace);
        }
        if (self.namespaceReceiver(token_id, @tagName(sym.view_namespace))) {
            return language_item.find(name, .view_namespace);
        }
        return null;
    }

    fn identifierTokenAt(self: *const Index, offset: u32) ?syntax.TokenId {
        const tokens = self.analysis.parse_tree.tokens.items;
        if (findIdentifierTokenCovering(tokens, offset)) |id| return id;
        if (offset == 0) return null;
        return findIdentifierTokenCovering(tokens, offset - 1);
    }

    fn findIdentifierTokenCovering(tokens: []const syntax.Token, pos: u32) ?syntax.TokenId {
        // Tokens are emitted in ascending `start` order; binary search for the last token
        // with `token.start <= pos`.
        var lo: usize = 0;
        var hi: usize = tokens.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (tokens[mid].start <= pos) lo = mid + 1 else hi = mid;
        }
        var index = lo;
        while (index > 0) {
            index -= 1;
            const token = tokens[index];
            if (token.start + token.len <= pos) break;
            if (token.tag == .identifier or token.tag == .quoted_identifier) return @intCast(index);
        }
        return null;
    }

    fn queryHeadItem(self: *const Index, token_id: syntax.TokenId) ?*const language_item.Item {
        const tree = self.analysis.parse_tree;
        const token = tree.token(token_id);
        const name = tree.symbols.name(token.symbol);
        var node_id: syntax.NodeId = 0;
        while (node_id < tree.nodes.items.len) : (node_id += 1) {
            const node = tree.node(node_id);
            if (node.tag != .query) continue;
            const verb: sym.Symbol = @fromBackingInt(node.query(tree).verb);
            const start = tree.nodeStart(node_id);
            if (start == token.start) {
                if (language_item.findSymbol(verb, .query_verb)) |item| {
                    if (std.mem.eql(u8, item.name, name)) return item;
                }
            }
            const is_chart = sym.isChartMark(verb);
            if (!is_chart and !sym.isViewMark(verb)) continue;
            const namespace_name = if (is_chart) @tagName(sym.chart_namespace) else @tagName(sym.view_namespace);
            if (start == token.start and std.mem.eql(u8, name, namespace_name)) {
                return language_item.find(namespace_name, if (is_chart) .chart_namespace else .view_namespace);
            }
            if (token_id < 2) continue;
            const namespace = tree.token(token_id - 2);
            const dot = tree.token(token_id - 1);
            if (namespace.start != start or dot.tag != .dot) continue;
            if (!std.mem.eql(u8, tree.symbols.name(namespace.symbol), namespace_name)) continue;
            const item = language_item.findSymbol(verb, if (is_chart) .chart_mark else .view_mark) orelse continue;
            if (std.mem.eql(u8, item.name, name)) return item;
        }
        return null;
    }

    fn chartBodyItem(self: *const Index, token_id: syntax.TokenId) ?*const language_item.Item {
        const tree = self.analysis.parse_tree;
        const token = tree.token(token_id);
        const name = tree.symbols.name(token.symbol);
        var node_id: syntax.NodeId = 0;
        while (node_id < tree.nodes.items.len) : (node_id += 1) {
            const node = tree.node(node_id);
            if (node.tag != .query or node.query(tree).verb != sym.Symbol.compose.value()) continue;
            for (node.query(tree).specs) |spec_id| {
                const spec = tree.node(spec_id);
                if (spec.tag != .field or tree.nodeStart(spec_id) != token.start) continue;
                if (spec.field().name != token.symbol) continue;
                return language_item.find(name, .chart_entry);
            }
        }
        return null;
    }

    fn expressionFormItem(self: *const Index, token_id: syntax.TokenId) ?*const language_item.Item {
        const tree = self.analysis.parse_tree;
        const token = tree.token(token_id);
        const name = tree.symbols.name(token.symbol);
        const item = language_item.find(name, .expression_form) orelse return null;
        var node_id: syntax.NodeId = 0;
        while (node_id < tree.nodes.items.len) : (node_id += 1) {
            if (tree.nodeStart(node_id) != token.start) continue;
            const tag = tree.nodeTag(node_id);
            const matches = switch (item.symbol) {
                .@"fn" => tag == .@"fn",
                .@"type-of" => tag == .type_of,
                .@"if" => tag == .@"if",
                .@"return" => tag == .@"return",
                .handle => tag == .handle,
                .import => tag == .import,
                else => false,
            };
            if (matches) return item;
        }
        return null;
    }

    fn namespaceReceiver(self: *const Index, token_id: syntax.TokenId, namespace_name: []const u8) bool {
        const tree = self.analysis.parse_tree;
        const token = tree.token(token_id);
        if (!std.mem.eql(u8, tree.symbols.name(token.symbol), namespace_name)) return false;
        var node_id: syntax.NodeId = 0;
        while (node_id < tree.nodes.items.len) : (node_id += 1) {
            const node = tree.node(node_id);
            if (node.tag != .field_access) continue;
            const receiver = node.fieldAccess().receiver;
            if (tree.nodeTag(receiver) == .name and tree.nodeStart(receiver) == token.start) return true;
        }
        return false;
    }

    fn docForExternal(self: *const Index, module: module_mod.ModuleId, symbol: symbol_table.SymbolId) ?StdDoc {
        for (self.analysis.loaded_docs) |doc| {
            if (doc.module != module or doc.symbol != symbol) continue;
            return .{
                .symbol = doc.symbol,
                .summary = doc.summary,
                .body = doc.body,
                .location = doc.location,
            };
        }
        return null;
    }

    fn externalRefAt(self: *const Index, position: Position) !?RefEntry {
        const offset = (try self.probeOffset(position)) orelse return null;
        const tree = self.analysis.parse_tree;
        var node_id: syntax.NodeId = 0;
        while (node_id < tree.nodes.items.len) : (node_id += 1) {
            const node = tree.node(node_id);
            if (node.tag != .field_access) continue;
            const access = node.fieldAccess();
            const receiver_span = tree.nodeSpan(access.receiver);
            const access_span = tree.nodeSpan(node_id);
            const member_start = receiver_span.end() + 1;
            if (offset < member_start or offset >= access_span.end()) continue;
            var tid: typed.NodeId = 0;
            var fallback: ?RefEntry = null;
            while (tid < self.analysis.typed_tree.nodes.items.len) : (tid += 1) {
                const typed_node = self.analysis.typed_tree.node(tid);
                if (typed_node.tag != .external_ref) continue;
                const ext = typed_node.externalRef();
                if (ext.symbol != access.member) continue;
                const origin = self.analysis.typed_tree.nodeOrigin(tid);
                if (try self.analysis.source.atomToPos(origin)) |pos| {
                    if (pos >= access_span.start and pos < access_span.end()) {
                        return .{ .node = tid, .value = typed.missing_node };
                    }
                }
                fallback = .{ .node = tid, .value = typed.missing_node };
            }
            return fallback;
        }
        return null;
    }

    pub fn references(self: *const Index, allocator: std.mem.Allocator, position: Position) ![]Range {
        const ref = (try self.refAt(position)) orelse return &.{};
        if (ref.value == typed.missing_node) return &.{};
        const atoms = self.atoms_by_value.get(ref.value) orelse return &.{};

        var out: std.ArrayList(Range) = .empty;
        errdefer out.deinit(allocator);
        for (atoms.items) |key| {
            if (try self.rangeForAtomKey(key)) |range| try out.append(allocator, range);
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn documentSymbols(self: *const Index, allocator: std.mem.Allocator) ![]Symbol {
        var out: std.ArrayList(Symbol) = .empty;
        errdefer out.deinit(allocator);
        for (self.analysis.cells) |cell| {
            if (cell.name == 0) continue;
            const range = (try self.rangeFromBytes(cell.span_start, cell.span_end)) orelse continue;
            try out.append(allocator, .{
                .name = self.analysis.symbols.name(cell.name),
                .visibility = cell.visibility,
                .range = range,
            });
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn documentation(self: *const Index, allocator: std.mem.Allocator, public_only: bool) ![]DocEntry {
        var out: std.ArrayList(DocEntry) = .empty;
        errdefer {
            for (out.items) |*item| item.deinit(allocator);
            out.deinit(allocator);
        }
        for (self.analysis.cells) |cell| {
            if (cell.name == 0) continue;
            if (public_only and cell.visibility != .public) continue;
            const range = (try self.rangeFromBytes(cell.span_start, cell.span_end)) orelse continue;
            try out.append(allocator, try self.docEntryForCell(allocator, cell, range));
        }
        return out.toOwnedSlice(allocator);
    }

    fn docEntryForCell(self: *const Index, allocator: std.mem.Allocator, cell: cell_mod.Cell, range: Range) !DocEntry {
        var entry: DocEntry = .{
            .name = try allocator.dupe(u8, self.analysis.symbols.name(cell.name)),
            .visibility = cell.visibility,
            .range = range,
        };
        errdefer entry.deinit(allocator);

        var type_buf: std.Io.Writer.Allocating = .init(allocator);
        defer type_buf.deinit();
        try self.analysis.types.format(self.displayTypeForCell(cell), &type_buf.writer);
        entry.type_text = try allocator.dupe(u8, type_buf.written());

        if (cell.doc_len != 0) {
            const text = try self.analysis.source.copy(allocator, cell.doc_start, cell.doc_start + cell.doc_len);
            defer allocator.free(text);
            const parts = doc_mod.split(text);
            entry.doc_range = try self.rangeFromBytes(cell.doc_start, cell.doc_start + cell.doc_len);
            entry.summary = try allocator.dupe(u8, parts.summary);
            entry.body = try allocator.dupe(u8, parts.body);
        }
        return entry;
    }

    fn displayTypeForCell(self: *const Index, cell: cell_mod.Cell) typed.TypeId {
        return cellDisplayType(self.analysis.defs, cell);
    }

    pub fn completions(
        self: *const Index,
        allocator: std.mem.Allocator,
        position: Position,
        prefix: []const u8,
    ) ![]Completion {
        return self.completionsWithOptions(allocator, position, prefix, .{});
    }

    pub fn completionsWithOptions(
        self: *const Index,
        allocator: std.mem.Allocator,
        position: Position,
        prefix: []const u8,
        options: CompletionOptions,
    ) ![]Completion {
        var out: std.ArrayList(Completion) = .empty;
        var seen: std.StringHashMap(void) = .init(allocator);
        defer seen.deinit();
        errdefer {
            for (out.items) |*item| item.deinit(allocator);
            out.deinit(allocator);
        }

        const offset = try self.cursorOffset(position);
        const off = offset orelse return out.toOwnedSlice(allocator);
        if (!self.isCompletionSite(off)) return out.toOwnedSlice(allocator);
        if (self.tableDataPosition(off)) return out.toOwnedSlice(allocator);
        if (self.stdMemberReceiver(off, prefix)) |module| {
            try self.appendStdMembers(allocator, &out, &seen, prefix, module);
            return out.toOwnedSlice(allocator);
        }
        if (self.chartMarkReceiver(off, prefix)) {
            try appendLanguageItems(allocator, &out, &seen, prefix, &.{.chart_mark});
            return out.toOwnedSlice(allocator);
        }
        if (self.viewMarkReceiver(off, prefix)) {
            try appendLanguageItems(allocator, &out, &seen, prefix, &.{.view_mark});
            return out.toOwnedSlice(allocator);
        }
        if (self.chartBodyCompletionSite(off)) {
            try appendLanguageItems(allocator, &out, &seen, prefix, &.{.chart_entry});
            return out.toOwnedSlice(allocator);
        }
        if (prefix.len == 0 and self.pipeCompletionSite(off)) {
            try appendLanguageItems(allocator, &out, &seen, prefix, &.{ .query_verb, .chart_namespace, .view_namespace });
            return out.toOwnedSlice(allocator);
        }

        if (prefix.len == 0 and !options.allow_empty_prefix) return out.toOwnedSlice(allocator);

        if (self.typePosition(off, prefix.len)) {
            try self.appendTypeBindings(allocator, &out, &seen, prefix);
            try appendLanguageItems(allocator, &out, &seen, prefix, &.{ .type_form, .builtin_type });
            return out.toOwnedSlice(allocator);
        }

        for (self.regions) |region| {
            if (region.is_row or off < region.start or off >= region.end) continue;
            for (self.analysis.binders[region.binder_start..][0..region.binder_len]) |binder| {
                const name = self.analysis.symbols.name(binder.symbol);
                if (!matchPrefix(name, prefix, &seen)) continue;
                try seen.put(name, {});
                try out.append(allocator, try self.makeCompletion(allocator, name, binder.ty, "", "", .local));
            }
        }

        for (self.analysis.cells) |cell| {
            if (cell.name == 0) continue;
            const name = self.analysis.symbols.name(cell.name);
            if (!matchPrefix(name, prefix, &seen)) continue;
            try seen.put(name, {});
            var doc_text: []u8 = &.{};
            defer if (doc_text.len != 0) allocator.free(doc_text);
            var body: []const u8 = "";
            const summary = if (cell.doc_len != 0) blk: {
                doc_text = try self.analysis.source.copy(allocator, cell.doc_start, cell.doc_start + cell.doc_len);
                const parts = doc_mod.split(doc_text);
                body = parts.body;
                break :blk parts.summary;
            } else "";
            try out.append(allocator, try self.makeCompletion(allocator, name, self.displayTypeForCell(cell), summary, body, .def));
        }

        try appendLanguageItems(allocator, &out, &seen, prefix, &.{ .expression_form, .query_verb, .chart_namespace, .view_namespace });
        try self.appendPrelude(allocator, &out, &seen, prefix);
        try self.appendOpenStdModules(allocator, &out, &seen, prefix);
        try appendSourceCompletions(
            allocator,
            &out,
            &seen,
            self.analysis.unqualified_std_completions,
            prefix,
        );
        try self.appendStdAliases(allocator, &out, &seen, offset, prefix);

        if (self.innermostRow(off)) |row_value| {
            try self.appendColumns(allocator, &out, &seen, prefix, row_value);
        }

        return out.toOwnedSlice(allocator);
    }

    /// Whether the cursor sits in a table literal's data space: a bare header item, a bare
    /// cell (a bareword lowers to a string), or the separator whitespace between them. These
    /// positions author fresh column names and data, not references, so they offer no
    /// completions. Parenthesized space stays expression space: a decorated header item's
    /// pipeline and a computed cell keep their candidates.
    fn tableDataPosition(self: *const Index, offset: u32) bool {
        const tree = self.analysis.parse_tree;
        // The innermost table containing the offset owns the decision: a nested sub-table's
        // cells are data in their own right.
        var table_id: syntax.NodeId = 0;
        var table_len: u32 = std.math.maxInt(u32);
        var node_id: syntax.NodeId = 1;
        while (node_id < tree.nodes.items.len) : (node_id += 1) {
            if (tree.nodeTag(node_id) != .table) continue;
            const span = tree.nodeSpan(node_id);
            if (offset < span.start or offset > span.end()) continue;
            if (span.len < table_len) {
                table_id = node_id;
                table_len = span.len;
            }
        }
        if (table_id == 0) return false;
        const table = tree.node(table_id).table(tree);
        for (table.columns) |column_id| {
            const span = tree.nodeSpan(column_id);
            if (offset < span.start or offset > span.end()) continue;
            return tree.node(column_id).column().presentation == syntax.missing_node;
        }
        for (table.cells) |cell_id| {
            const span = tree.nodeSpan(cell_id);
            if (offset < span.start or offset > span.end()) continue;
            return switch (tree.nodeTag(cell_id)) {
                .name, .literal => true,
                else => false,
            };
        }
        return true;
    }

    fn isCompletionSite(self: *const Index, offset: u32) bool {
        const in_cell = for (self.analysis.cells) |cell| {
            if (offset >= cell.span_start and offset <= cell.span_end) break true;
        } else false;
        if (!in_cell) {
            if (!self.pipeCompletionSite(offset)) return false;
            const pipe_end = self.trimHorizontalSpaceLeft(offset);
            const pipe_in_cell = for (self.analysis.cells) |cell| {
                if (pipe_end >= cell.span_start and pipe_end <= cell.span_end) break true;
            } else false;
            if (!pipe_in_cell) return false;
        }

        // A cell can contain prose as well as code. Use the innermost authored syntax so
        // prose bodies stay quiet while expressions inside their \(...) escapes still complete.
        const tree = self.analysis.parse_tree;
        var best: ?syntax.NodeId = null;
        var best_len: u32 = std.math.maxInt(u32);
        var node_id: syntax.NodeId = 1;
        while (node_id < tree.nodes.items.len) : (node_id += 1) {
            const start = tree.nodeStart(node_id);
            const end = tree.nodeEnd(node_id);
            if (start > offset or offset > end or end - start >= best_len) continue;
            best = node_id;
            best_len = end - start;
        }
        return if (best) |id| switch (tree.nodeTag(id)) {
            .paragraph, .prose, .span, .example => false,
            else => true,
        } else true;
    }

    /// Whether the cursor/token is inside authored type syntax. The CST owns the primary answer;
    /// the one-byte colon check covers the useful incomplete state immediately after `:`.
    fn typePosition(self: *const Index, offset: u32, prefix_len: usize) bool {
        const tree = self.analysis.parse_tree;
        var node_id: syntax.NodeId = 0;
        while (node_id < tree.nodes.items.len) : (node_id += 1) {
            const node = tree.node(node_id);
            switch (node.tag) {
                .type_expr => {
                    const span = tree.nodeSpan(node_id);
                    if (offset >= span.start and offset <= span.end()) return true;
                },
                .bind_pattern => {
                    const ty = node.bindPattern().ty;
                    if (ty == syntax.missing_node) continue;
                    const span = tree.nodeSpan(ty);
                    if (offset >= span.start and offset <= span.end()) return true;
                },
                .typed_pattern => {
                    const ty = node.typedPattern().ty;
                    if (ty == syntax.missing_node) continue;
                    const span = tree.nodeSpan(ty);
                    if (offset >= span.start and offset <= span.end()) return true;
                },
                else => {},
            }
        }
        const start = offset -| @as(u32, @intCast(prefix_len));
        if (start == 0) return false;
        const before = self.analysis.source.copy(self.allocator, start - 1, start) catch return false;
        defer self.allocator.free(before);
        return before.len == 1 and before[0] == ':';
    }

    /// Whether the cursor sits right after `|> ` (pipe followed by horizontal space on the same line),
    /// where offering query verbs and chart/view namespaces immediately makes pipelines discoverable.
    fn pipeCompletionSite(self: *const Index, offset: u32) bool {
        if (offset < 3) return false;
        const pipe_end = self.trimHorizontalSpaceLeft(offset);
        if (pipe_end == offset or pipe_end < 2) return false;
        const pair = self.analysis.source.copy(self.allocator, pipe_end - 2, pipe_end) catch return false;
        defer self.allocator.free(pair);
        return pair.len == 2 and pair[0] == '|' and pair[1] == '>';
    }

    fn trimHorizontalSpaceLeft(self: *const Index, offset: u32) u32 {
        const window_start = offset -| 32;
        const slice = self.analysis.source.copy(self.allocator, window_start, offset) catch return offset;
        defer self.allocator.free(slice);
        var i = slice.len;
        while (i > 0 and (slice[i - 1] == ' ' or slice[i - 1] == '\t')) : (i -= 1) {}
        return window_start + @as(u32, @intCast(i));
    }

    fn appendLanguageItems(
        allocator: std.mem.Allocator,
        out: *std.ArrayList(Completion),
        seen: *std.StringHashMap(void),
        prefix: []const u8,
        roles: []const language_item.Role,
    ) !void {
        for (&language_item.items) |*item| {
            if (!item.completion) continue;
            const eligible = for (roles) |role| {
                if (item.roles.has(role)) break true;
            } else false;
            if (!eligible or !matchPrefix(item.name, prefix, seen)) continue;
            try seen.put(item.name, {});
            const doc = form_doc.findItem(item) orelse continue;
            try out.append(allocator, .{
                .name = try allocator.dupe(u8, item.name),
                .type_text = try allocator.dupe(u8, item.signature),
                .summary = try allocator.dupe(u8, doc.summary),
                .body = try allocator.dupe(u8, doc.body),
                .doc_link = try allocator.print("{s}#{s}", .{ item.doc.path, item.doc.anchor }),
                .kind = .native,
            });
        }
    }

    fn appendTypeBindings(
        self: *const Index,
        allocator: std.mem.Allocator,
        out: *std.ArrayList(Completion),
        seen: *std.StringHashMap(void),
        prefix: []const u8,
    ) !void {
        for (self.analysis.cells) |cell| {
            if (cell.name == 0 or self.displayTypeForCell(cell) != .type) continue;
            const name = self.analysis.symbols.name(cell.name);
            if (!matchPrefix(name, prefix, seen)) continue;
            try seen.put(name, {});
            try out.append(allocator, try self.makeCompletion(allocator, name, .type, "", "", .def));
        }
    }

    fn appendPrelude(
        self: *const Index,
        allocator: std.mem.Allocator,
        out: *std.ArrayList(Completion),
        seen: *std.StringHashMap(void),
        prefix: []const u8,
    ) !void {
        const prelude = self.analysis.prelude orelse return;
        for (prelude.interface.entries.items) |entry| {
            const name = self.analysis.symbols.name(entry.symbol);
            if (!matchPrefix(name, prefix, seen)) continue;
            try seen.put(name, {});
            var summary: []const u8 = "";
            var body: []const u8 = "";
            for (prelude.docs) |doc| {
                if (doc.symbol != entry.symbol) continue;
                summary = doc.summary;
                body = doc.body;
                break;
            }
            try out.append(allocator, try self.makeCompletion(allocator, name, entry.ty, summary, body, .std));
        }
    }

    fn appendSourceCompletions(
        allocator: std.mem.Allocator,
        out: *std.ArrayList(Completion),
        seen: *std.StringHashMap(void),
        items: []const SourceCompletion,
        prefix: []const u8,
    ) !void {
        for (items) |item| {
            if (!matchPrefix(item.name, prefix, seen)) continue;
            try seen.put(item.name, {});
            try out.append(allocator, .{
                .name = try allocator.dupe(u8, item.name),
                .type_text = try allocator.dupe(u8, item.type_text),
                .summary = try allocator.dupe(u8, item.summary),
                .body = try allocator.dupe(u8, item.body),
                .kind = item.kind,
            });
        }
    }

    fn appendOpenStdModules(
        self: *const Index,
        allocator: std.mem.Allocator,
        out: *std.ArrayList(Completion),
        seen: *std.StringHashMap(void),
        prefix: []const u8,
    ) !void {
        for (self.analysis.std_modules) |module| {
            if (!module.open) continue;
            try self.appendStdMembers(allocator, out, seen, prefix, module);
        }
    }

    fn appendStdAliases(
        self: *const Index,
        allocator: std.mem.Allocator,
        out: *std.ArrayList(Completion),
        seen: *std.StringHashMap(void),
        offset: ?u32,
        prefix: []const u8,
    ) !void {
        for (self.analysis.std_aliases) |alias| {
            if (offset) |off| {
                if (self.stdAliasShadowed(alias.alias, off)) continue;
            }
            const name = self.analysis.symbols.name(alias.alias);
            if (!matchPrefix(name, prefix, seen)) continue;
            try seen.put(name, {});
            try out.append(allocator, .{
                .name = try allocator.dupe(u8, name),
                .type_text = try allocator.dupe(u8, ""),
                .summary = try allocator.dupe(u8, alias.path),
                .body = try allocator.dupe(u8, ""),
                .kind = .namespace,
            });
        }
    }

    /// Whether the cursor sits on the member side of `chart....`. A finished `chart.bar` parses
    /// as a query head rather than a field access, but a mark still being typed does not match
    /// any mark, so `chart` falls back to an ordinary name and the partial spelling reads as a
    /// field access: the same shape stdMemberReceiver keys off, and the only shape that needs
    /// completing.
    fn chartMarkReceiver(self: *const Index, offset: u32, prefix: []const u8) bool {
        return self.namespaceMarkReceiver(offset, prefix, @tagName(sym.chart_namespace));
    }

    fn viewMarkReceiver(self: *const Index, offset: u32, prefix: []const u8) bool {
        return self.namespaceMarkReceiver(offset, prefix, @tagName(sym.view_namespace));
    }

    fn fieldAccessReceiverAt(self: *const Index, offset: u32, prefix: []const u8) ?[]const u8 {
        const tree = self.analysis.parse_tree;
        var node_id: syntax.NodeId = 0;
        while (node_id < tree.nodes.items.len) : (node_id += 1) {
            const node = tree.node(node_id);
            if (node.tag != .field_access) continue;
            const access = node.fieldAccess();
            const receiver = tree.node(access.receiver);
            if (receiver.tag != .name) continue;

            const access_span = tree.nodeSpan(node_id);
            const member_start = tree.nodeSpan(access.receiver).end() + 1;
            const member_name = tree.symbols.name(access.member);
            const in_member = offset >= member_start and offset <= access_span.end();
            const in_access = prefix.len != 0 and offset >= access_span.start and
                offset <= access_span.end() and std.mem.startsWith(u8, member_name, prefix);
            if (in_member or in_access) return tree.symbols.name(receiver.name());
        }
        return null;
    }

    fn namespaceMarkReceiver(self: *const Index, offset: u32, prefix: []const u8, namespace_name: []const u8) bool {
        const receiver_name = self.fieldAccessReceiverAt(offset, prefix) orelse return false;
        return std.mem.eql(u8, receiver_name, namespace_name);
    }

    /// The body of `chart.compose` is a closed grammar: only catalogued marks and chart options
    /// are valid entry heads, so completion can be both exhaustive and free of ordinary names.
    fn chartBodyCompletionSite(self: *const Index, offset: u32) bool {
        const tree = self.analysis.parse_tree;
        var node_id: syntax.NodeId = 0;
        while (node_id < tree.nodes.items.len) : (node_id += 1) {
            const node = tree.node(node_id);
            if (node.tag != .query or node.query(tree).verb != sym.Symbol.compose.value()) continue;
            const span = tree.nodeSpan(node_id);
            if (offset < span.start or offset > span.end()) continue;
            for (tree.tokens.items, 0..) |token, index| {
                if (token.start != span.start or index + 2 >= tree.tokens.items.len) continue;
                const mark = tree.tokens.items[index + 2];
                return offset > mark.start + mark.len;
            }
        }
        return false;
    }

    fn stdMemberReceiver(self: *const Index, offset: u32, prefix: []const u8) ?StdModule {
        const receiver_name = self.fieldAccessReceiverAt(offset, prefix) orelse return null;
        for (self.analysis.std_modules) |module| {
            if (!std.mem.eql(u8, receiver_name, self.analysis.symbols.name(module.alias))) continue;
            if (self.stdAliasShadowed(module.alias, offset)) return null;
            return module;
        }
        return null;
    }

    fn stdAliasShadowed(self: *const Index, alias: symbol_table.SymbolId, offset: u32) bool {
        for (self.analysis.cells) |cell| {
            if (cell.name == alias) return true;
        }
        for (self.regions) |region| {
            if (region.is_row or offset < region.start or offset >= region.end) continue;
            for (self.analysis.binders[region.binder_start..][0..region.binder_len]) |binder| {
                if (binder.symbol == alias) return true;
            }
        }
        return false;
    }

    fn appendStdMembers(
        self: *const Index,
        allocator: std.mem.Allocator,
        out: *std.ArrayList(Completion),
        seen: *std.StringHashMap(void),
        prefix: []const u8,
        module: StdModule,
    ) !void {
        for (module.interface.entries.items) |entry| {
            const name = self.analysis.symbols.name(entry.symbol);
            if (!matchPrefix(name, prefix, seen)) continue;
            try seen.put(name, {});
            var summary: []const u8 = "";
            var body: []const u8 = "";
            for (module.docs) |doc| {
                if (doc.symbol != entry.symbol) continue;
                summary = doc.summary;
                body = doc.body;
                break;
            }
            try out.append(allocator, try self.makeCompletion(allocator, name, entry.ty, summary, body, .std));
        }
    }

    fn matchPrefix(name: []const u8, prefix: []const u8, seen: *std.StringHashMap(void)) bool {
        return std.mem.startsWith(u8, name, prefix) and !seen.contains(name);
    }

    fn makeCompletion(
        self: *const Index,
        allocator: std.mem.Allocator,
        name: []const u8,
        ty: typed.TypeId,
        summary: []const u8,
        body: []const u8,
        kind: CompletionKind,
    ) !Completion {
        var buf: std.Io.Writer.Allocating = .init(allocator);
        defer buf.deinit();
        try self.analysis.types.format(ty, &buf.writer);
        return .{
            .name = try allocator.dupe(u8, name),
            .type_text = try allocator.dupe(u8, buf.written()),
            .summary = try allocator.dupe(u8, summary),
            .body = try allocator.dupe(u8, body),
            .kind = kind,
        };
    }

    fn innermostRow(self: *const Index, offset: u32) ?typed.NodeId {
        var best: ?Region = null;
        for (self.regions) |region| {
            if (!region.is_row or offset < region.start or offset >= region.end) continue;
            if (best == null or region.start > best.?.start) best = region;
        }
        return if (best) |region| region.row_value else null;
    }

    fn appendColumns(
        self: *const Index,
        allocator: std.mem.Allocator,
        out: *std.ArrayList(Completion),
        seen: *std.StringHashMap(void),
        prefix: []const u8,
        row_value: typed.NodeId,
    ) !void {
        var row_ty = self.analysis.typed_tree.nodeType(row_value);
        if (self.analysis.types.get(row_ty) == .table) row_ty = self.analysis.types.get(row_ty).table;
        const fields = switch (self.analysis.types.get(row_ty)) {
            .record => |record| record.fields,
            else => return,
        };
        for (fields) |field| {
            if (field.name == 0) continue;
            const name = self.analysis.types.name(field.name);
            if (!matchPrefix(name, prefix, seen)) continue;
            try seen.put(name, {});
            try out.append(allocator, try self.makeCompletion(allocator, name, field.ty, "", "", .column));
        }
    }

    pub fn rename(self: *const Index, allocator: std.mem.Allocator, position: Position) ![]Range {
        const name = (try self.nameAtPosition(position)) orelse return &.{};
        const key = atomKey(name.atom);
        const value = if (self.ref_by_atom.get(key)) |ref|
            ref.value
        else
            self.decl_value_by_atom.get(key) orelse return &.{};
        if (value == typed.missing_node) return &.{};

        var out: std.ArrayList(Range) = .empty;
        errdefer out.deinit(allocator);
        if (self.decl_atom_by_value.get(value)) |decl_key| {
            if (try self.rangeForAtomKey(decl_key)) |range| try out.append(allocator, range);
        }
        if (self.atoms_by_value.get(value)) |atoms| {
            for (atoms.items) |use_key| {
                if (try self.rangeForAtomKey(use_key)) |range| try out.append(allocator, range);
            }
        }
        return out.toOwnedSlice(allocator);
    }

    /// Format the whole document, as a minimal edit set: one TextEdit per segment (a prose/example
    /// node, one code cell, or a whole => alignment run) that the formatter changes. A clean file
    /// yields zero edits.
    pub fn formatAll(self: *const Index, allocator: std.mem.Allocator) ![]TextEdit {
        return self.collectEdits(allocator, null);
    }

    /// Format the selection: the changed segments that overlap the range's byte span. Alignment runs
    /// are single segments, so touching one cell of a run reformats the whole run (keeps => aligned).
    pub fn formatRange(self: *const Index, allocator: std.mem.Allocator, range: Range) ![]TextEdit {
        const lo = (try self.cursorOffset(range.start)) orelse return &.{};
        const hi = (try self.cursorOffset(range.end)) orelse return &.{};
        return self.collectEdits(allocator, .{ .lo = @min(lo, hi), .hi = @max(lo, hi) });
    }

    const Interval = struct { lo: u32, hi: u32 };

    fn collectEdits(self: *const Index, allocator: std.mem.Allocator, sel: ?Interval) ![]TextEdit {
        const tree = self.analysis.parse_tree;
        const bytes = try self.analysis.source.copy(allocator, 0, tree.source_len);
        defer allocator.free(bytes);

        var segs: std.ArrayList(format.Segment) = .empty;
        defer format.freeSegments(allocator, &segs);
        try format.formatSegments(allocator, tree, bytes, &segs);

        var out: std.ArrayList(TextEdit) = .empty;
        errdefer {
            for (out.items) |*edit| edit.deinit(allocator);
            out.deinit(allocator);
        }
        for (segs.items) |seg| {
            if (sel) |s| if (!segOverlaps(seg, s.lo, s.hi)) continue;
            if (std.mem.eql(u8, seg.formatted, bytes[seg.start..seg.end])) continue;
            const range = (try self.rangeFromBytes(seg.start, seg.end)) orelse continue;
            try out.append(allocator, .{ .range = range, .new_text = try allocator.dupe(u8, seg.formatted) });
        }
        return out.toOwnedSlice(allocator);
    }

    /// Format the single code cell at position, but only when it parses cleanly (no missing nodes)
    /// and is fully supported: so a half-typed line is never disturbed. Returns the edit for that
    /// cell's segment (its whole run if it joins one), or null when nothing applies or nothing changes.
    pub fn formatOnType(self: *const Index, allocator: std.mem.Allocator, position: Position) !?TextEdit {
        const offset = (try self.cursorOffset(position)) orelse return null;
        const tree = self.analysis.parse_tree;
        const block = self.blockAt(offset) orelse return null;
        const expr = tree.extras(block)[0];
        if (!format.supportedNode(tree, expr)) return null;

        const bytes = try self.analysis.source.copy(allocator, 0, tree.source_len);
        defer allocator.free(bytes);

        var segs: std.ArrayList(format.Segment) = .empty;
        defer format.freeSegments(allocator, &segs);
        try format.formatSegments(allocator, tree, bytes, &segs);

        for (segs.items) |seg| {
            if (offset < seg.start or offset > seg.end) continue;
            if (std.mem.eql(u8, seg.formatted, bytes[seg.start..seg.end])) return null;
            const range = (try self.rangeFromBytes(seg.start, seg.end)) orelse return null;
            return TextEdit{ .range = range, .new_text = try allocator.dupe(u8, seg.formatted) };
        }
        return null;
    }

    fn blockAt(self: *const Index, offset: u32) ?syntax.NodeId {
        const tree = self.analysis.parse_tree;
        for (tree.extras(tree.root)) |child| {
            if (tree.nodeTag(child) != .block) continue;
            const span = tree.nodeSpan(child);
            if (offset >= span.start and offset <= span.end()) return child;
        }
        return null;
    }

    fn segOverlaps(seg: format.Segment, lo: u32, hi: u32) bool {
        if (lo == hi) return seg.start <= lo and lo <= seg.end;
        return seg.start < hi and seg.end > lo;
    }

    fn firstNameInSpan(self: *const Index, start: u32, end: u32) ?NameEntry {
        var lo: usize = 0;
        var hi: usize = self.names.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.names[mid].start < start) lo = mid + 1 else hi = mid;
        }
        if (lo >= self.names.len) return null;
        const entry = self.names[lo];
        return if (entry.start < end) entry else null;
    }

    fn nameAtPosition(self: *const Index, position: Position) !?NameEntry {
        if (position.anchor == Atom.root) return self.nameAt(0);
        const anchor = (try self.analysis.source.atomToPos(position.anchor)) orelse return null;
        const len: u32 = @intCast(self.analysis.parse_tree.source_len);
        const caret = switch (position.affinity) {
            .before => anchor,
            .after => @min(anchor + 1, len),
        };
        // A caret is a boundary, while name spans occupy bytes. Prefer the byte on the affinity
        // side, then probe the byte immediately before it so both edges of an identifier work.
        if (self.nameAt(caret)) |name| return name;
        if (caret > 0) return self.nameAt(caret - 1);
        return null;
    }

    fn refAt(self: *const Index, position: Position) !?RefEntry {
        const name = (try self.nameAtPosition(position)) orelse return null;
        if (self.ref_by_atom.get(atomKey(name.atom))) |ref| return ref;
        var tid: typed.NodeId = 0;
        while (tid < self.analysis.typed_tree.nodes.items.len) : (tid += 1) {
            const node = self.analysis.typed_tree.node(tid);
            if (node.tag != .external_ref) continue;
            const origin = self.analysis.typed_tree.nodeOrigin(tid);
            const pos = (try self.analysis.source.atomToPos(origin)) orelse continue;
            if ((pos >= name.start and pos < name.end) or pos + 1 == name.start) {
                return .{ .node = tid, .value = typed.missing_node };
            }
        }
        return null;
    }

    fn nameAt(self: *const Index, offset: u32) ?NameEntry {
        var lo: usize = 0;
        var hi: usize = self.names.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.names[mid].start <= offset) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return null;
        const entry = self.names[lo - 1];
        return if (offset < entry.end) entry else null;
    }

    fn probeOffset(self: *const Index, position: Position) !?u32 {
        if (position.anchor == Atom.root) return 0;
        return try self.analysis.source.atomToPos(position.anchor);
    }

    fn cursorOffset(self: *const Index, position: Position) !?u32 {
        if (position.anchor == Atom.root) return 0;
        const pos = (try self.analysis.source.atomToPos(position.anchor)) orelse return null;
        const len: u32 = @intCast(self.analysis.parse_tree.source_len);
        return switch (position.affinity) {
            .before => pos,
            .after => @min(pos + 1, len),
        };
    }

    fn rangeForAtomKey(self: *const Index, key: u64) !?Range {
        const bytes = self.span_by_atom.get(key) orelse return null;
        return self.rangeFromBytes(bytes.start, bytes.end);
    }

    fn rangeFromBytes(self: *const Index, start: u32, end: u32) !?Range {
        return .{
            .start = (try self.positionAtOffset(start)) orelse return null,
            .end = (try self.positionAtOffset(end)) orelse return null,
        };
    }

    fn positionAtOffset(self: *const Index, offset: u32) !?Position {
        if (offset == 0) return Position.at(Atom.root, .after);
        const len: u32 = @intCast(self.analysis.parse_tree.source_len);
        if (len == 0) return Position.at(Atom.root, .after);
        if (offset >= len) {
            const atom = (try self.analysis.source.posToAtom(len - 1)) orelse return null;
            return Position.at(atom, .after);
        }
        const atom = (try self.analysis.source.posToAtom(offset)) orelse return null;
        return Position.at(atom, .before);
    }
};

/// The type a display surface should format a cell's runtime value with. A def cell's own type
/// is void (the statement); the bound value's type lives on its CheckedDef.
pub fn cellDisplayType(defs: []const check.CheckedDef, cell: cell_mod.Cell) typed.TypeId {
    for (defs) |def| {
        if (def.cell != null and std.meta.eql(def.cell.?, cell.id)) return def.ty;
    }
    for (defs) |def| {
        if (def.symbol == cell.name) return def.ty;
    }
    return cell.ty;
}
