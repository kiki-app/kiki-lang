//! Hindley-Milner type inference and checking over the core tree.
//! Produces a typed tree and patches node types with interned ids in a final zonk pass.
//! Function defs generalize; non-function defs default residual numeric vars to int.

const std = @import("std");
const check_match = @import("check_match.zig");
const check_effect = @import("check_effect.zig");
const check_table = @import("check_table.zig");
const check_projection = @import("check_projection.zig");
const check_query = @import("check_query.zig");
const check_type = @import("check_type.zig");
const format_flow = @import("format_flow.zig");

const desugar = @import("desugar.zig");
const diagnostic = @import("diagnostic.zig");
const core = @import("../ir/core.zig");
const infer = @import("infer.zig");
const source_mod = @import("../base/source.zig");
pub const Atom = source_mod.Atom;
const sym = @import("../base/symbol.zig");
const symbol_table = @import("../base/symbol_table.zig");
const syntax = @import("../ir/syntax.zig");
const type_table = @import("../runtime/type_table.zig");
const typed = @import("../ir/typed.zig");
const decimal_mod = @import("../runtime/decimal.zig");
const native = @import("../runtime/native.zig");
const obj_mod = @import("../runtime/object.zig");
const presentation_mod = @import("kiki_presentation");
const cell_mod = @import("cell.zig");
const module_mod = @import("module.zig");
const extra_mod = @import("../base/extra.zig");

pub const Error = std.mem.Allocator.Error;

pub const AggResult = struct { node: typed.NodeId, result_ref: infer.Ref };

pub const ResolvedImport = struct {
    origin: Atom,
    module: module_mod.ModuleId = module_mod.none,
    interface: ?*const module_mod.Interface = null,
    code: ?diagnostic.Code = null,
};

pub const ResolvedStdModule = struct {
    alias: symbol_table.SymbolId,
    module: module_mod.ModuleId,
    interface: *const module_mod.Interface,
    // Open modules expose every export unqualified; promoted modules expose only these names.
    // checkName scans both after the prelude.
    open: bool = false,
    promoted: []const []const u8 = &.{},
};

pub const ResolvedPrelude = struct {
    module: module_mod.ModuleId,
    interface: *const module_mod.Interface,
};

/// A host-registered collection: `<alias>.<member>` reads as a typed provider table served by
/// the host executor. The embedding registers the schema, write facts, and host op with the
/// workspace; the checker only needs the resolved row type and the collection id the runtime
/// dereferences.
pub const HostCollection = struct {
    alias: []const u8,
    member: []const u8,
    id: u32,
    /// Each collection is a distinct typed host capability. Its runtime effect remains
    /// `host-table`, while this key keeps incompatible table replies separate in effect rows.
    effect_name: u32,
    row_ty: type_table.TypeId,
};

pub const Input = struct {
    allocator: std.mem.Allocator,
    module: module_mod.ModuleId = module_mod.none,
    types: *type_table.Table,
    // Mutable for the constructors that intern synthesized constants (choice's joined options).
    symbols: *symbol_table.Table,
    desugar: *const desugar.Output,
    imports: []const ResolvedImport = &.{},
    prelude: ?ResolvedPrelude = null,
    std_modules: []const ResolvedStdModule = &.{},
    host_collections: []const HostCollection = &.{},
    templates: []const module_mod.Template = &.{},
    // The native registry's parsed schemes, keyed by native id (Workspace.internNativeSignatures).
    // Empty while the schemes are themselves being parsed (signatures reference no natives).
    native_schemes: []const type_table.TypeId = &.{},
    source_native_module: symbol_table.SymbolId = 0,
};

pub const Output = struct {
    tree: typed.Tree,
    diagnostics: diagnostic.List = .empty,
    dependencies: std.ArrayList(cell_mod.Dependency) = .empty,
    defs: std.ArrayList(CheckedDef) = .empty,
    scopes: std.ArrayList(ScopeRegion) = .empty,
    binders: std.ArrayList(Binder) = .empty,
    /// Definitions a statement of this page reads (`> requests`, `> requests |> sort -From`,
    /// `> deals |> view.board Stage`): the page shows its own view of that value, so a table
    /// literal among them shows nothing at its own line (`face.zig`).
    shown_defs: std.ArrayList(symbol_table.SymbolId) = .empty,
    /// Pre-indexed metadata side-table built once at the end of checking so rendering and
    /// editor queries read cell types, view faces, literal seats, and static column presentations
    /// in O(1) without re-walking `typed.Tree`.
    metadata: CheckedMetadata = .{},
    /// Compile-time value and table format propagation side-table.
    formats: format_flow.FormatInfo = .{},

    pub fn deinit(self: *Output, allocator: std.mem.Allocator) void {
        self.formats.deinit(allocator);
        self.metadata.deinit(allocator);
        self.shown_defs.deinit(allocator);
        self.binders.deinit(allocator);
        self.scopes.deinit(allocator);
        self.defs.deinit(allocator);
        self.dependencies.deinit(allocator);
        self.diagnostics.deinit(allocator);
        self.tree.deinit();
        self.* = undefined;
    }
};

pub const CheckedMetadata = struct {
    pub const TableColumnKey = struct {
        atom: u64,
        column: u32,
    };

    defs_by_symbol: std.AutoHashMapUnmanaged(symbol_table.SymbolId, u32) = .empty,
    table_column_presentations: std.AutoHashMapUnmanaged(TableColumnKey, DecoratedControl) = .empty,
    literal_seat_types: std.AutoHashMapUnmanaged(u64, typed.TypeId) = .empty,
    decorated_controls: std.AutoHashMapUnmanaged(u64, DecoratedControl) = .empty,

    pub fn deinit(self: *CheckedMetadata, allocator: std.mem.Allocator) void {
        self.defs_by_symbol.deinit(allocator);
        self.table_column_presentations.deinit(allocator);
        self.literal_seat_types.deinit(allocator);
        self.decorated_controls.deinit(allocator);
        self.* = .{};
    }

    pub fn defBySymbol(self: *const CheckedMetadata, defs: []const CheckedDef, symbol: symbol_table.SymbolId) ?CheckedDef {
        const index = self.defs_by_symbol.get(symbol) orelse return null;
        return defs[index];
    }

    pub fn tableColumnPresentation(self: *const CheckedMetadata, table_atom: Atom, column_index: u32) ?DecoratedControl {
        return self.table_column_presentations.get(.{ .atom = @bitCast(table_atom), .column = column_index });
    }

    pub fn literalSeat(self: *const CheckedMetadata, atom: Atom) ?typed.TypeId {
        return self.literal_seat_types.get(@bitCast(atom));
    }

    pub fn decoratedControlFor(self: *const CheckedMetadata, atom: Atom) ?DecoratedControl {
        return self.decorated_controls.get(@bitCast(atom));
    }

    pub fn build(
        allocator: std.mem.Allocator,
        tree: *const typed.Tree,
        symbols: *const symbol_table.Table,
        defs: []const CheckedDef,
    ) !CheckedMetadata {
        var meta: CheckedMetadata = .{};
        errdefer meta.deinit(allocator);

        for (defs, 0..) |def, index| {
            const entry = try meta.defs_by_symbol.getOrPut(allocator, def.symbol);
            if (!entry.found_existing) entry.value_ptr.* = @intCast(index);
        }

        // Top-level cells (blocks and paragraph inline escapes): record controls.
        if (tree.node(tree.root).tag == .document) {
            for (tree.extras(tree.root)) |child| {
                const node = tree.node(child);
                if (node.tag == .paragraph) {
                    for (tree.extras(child)) |expression| {
                        try recordCellExpr(allocator, tree, symbols, tree.nodeOrigin(expression), expression, &meta);
                    }
                    continue;
                }
                if (node.tag == .block) {
                    try recordCellExpr(allocator, tree, symbols, tree.nodeOrigin(child), node.unary(), &meta);
                }
            }
        }

        // Single scan of typed nodes for literal-table column presentations and literal cell seats.
        for (tree.nodes.items, 0..) |node, index| {
            const node_id: typed.NodeId = @intCast(index);
            if (node.tag == .query and node.c == sym.Symbol.select.value()) {
                const children = tree.extras(node_id);
                if (children.len == 2 and tree.node(children[0]).tag == .table) {
                    if (projectionRecordNode(tree, children[1])) |record_id| {
                        const table_atom: u64 = @bitCast(tree.nodeOrigin(node_id));
                        for (tree.extras(record_id), 0..) |field_id, col_idx| {
                            if (nodeStaticDecoration(tree, symbols, field_id)) |decorated| {
                                const entry = try meta.table_column_presentations.getOrPut(allocator, .{
                                    .atom = table_atom,
                                    .column = @intCast(col_idx),
                                });
                                if (!entry.found_existing) entry.value_ptr.* = decorated;
                            }
                        }
                    }
                }
            }
            const is_seat = node.tag == .literal or
                (node.tag == .variant and node.a == typed.missing_node) or
                (node.tag == .neg and tree.node(node.a).tag == .literal);
            if (is_seat and node.ty != .none) {
                const atom_bits: u64 = @bitCast(tree.nodeOrigin(node_id));
                const entry = try meta.literal_seat_types.getOrPut(allocator, atom_bits);
                if (!entry.found_existing) entry.value_ptr.* = node.ty;
            }
        }

        return meta;
    }

    fn recordCellExpr(
        allocator: std.mem.Allocator,
        tree: *const typed.Tree,
        symbols: *const symbol_table.Table,
        atom: Atom,
        expression: typed.NodeId,
        meta: *CheckedMetadata,
    ) !void {
        const atom_bits: u64 = @bitCast(atom);
        if (nodeDecoratedControl(tree, symbols, expression)) |decorated| {
            const entry = try meta.decorated_controls.getOrPut(allocator, atom_bits);
            if (!entry.found_existing) entry.value_ptr.* = decorated;
        }
    }

    fn projectionRecordNode(tree: *const typed.Tree, node_id: typed.NodeId) ?typed.NodeId {
        return switch (tree.node(node_id).tag) {
            .record => node_id,
            .scope => blk: {
                const items = tree.extras(node_id);
                if (items.len == 0) break :blk null;
                break :blk projectionRecordNode(tree, items[items.len - 1]);
            },
            else => null,
        };
    }
};

pub const CheckedDef = struct {
    symbol: symbol_table.SymbolId = 0,
    name_atom: Atom = .root,
    value: typed.NodeId = typed.missing_node,
    ty: typed.TypeId = .none,
    cell: ?cell_mod.CellId = null,
    /// For a parameter def (one whose value is a widget), the element type its reads see:
    /// the spec record's default field. .none for ordinary defs.
    param_elem: typed.TypeId = .none,
    /// A non-fn value export's thunk arrow `fn () -> ty !row`, capturing the body's accumulated
    /// effect row so an importer can synthesize an auto-applied reference. `.none` for fns.
    thunk_ty: typed.TypeId = .none,
    /// A hash of the checked body's node subtree, folded into the interface hash for template
    /// exports so editing an embedded body marks importers stale.
    body_hash: u64 = 0,
};

/// The typed expression a cell's block holds (or a paragraph's splice), by the cell's atom.
pub fn typedExpressionForCell(tree: *const typed.Tree, atom: Atom) ?typed.NodeId {
    if (tree.node(tree.root).tag != .document) return null;
    for (tree.extras(tree.root)) |child| {
        const node = tree.node(child);
        if (node.tag == .paragraph) {
            for (tree.extras(child)) |expression| {
                if (tree.nodeOrigin(expression) == atom) return expression;
            }
            continue;
        }
        if (node.tag == .block and tree.nodeOrigin(child) == atom)
            return node.unary();
    }
    return null;
}

/// The `(face a)` decoration a cell's expression discharges into a control face: the accumulated
/// control spec plus the static constructor payloads a control face needs (slider bounds,
/// choice options).
pub const DecoratedControl = struct {
    spec: presentation_mod.Spec = .{},
    /// Compiled temporal pattern when spec.format is date/time/timestamp with a pattern.
    temporal: ?presentation_mod.TemporalProgram = null,
    /// Money currency and fraction digits when spec.format == .money.
    money: ?presentation_mod.Money = null,
    /// Slider minimum, maximum, and step as decimal bits when spec.control == .slider.
    slider: [3]u64 = .{ 0, 0, 0 },
    /// Symbol ID of the static presentation program carrying "\n"-joined choice options when
    /// `spec.control == .choice` and the options are written out in source. Stored as an ID
    /// (not a slice) because `symbol_table.Table` grows and reallocates its backing buffer.
    options_symbol: symbol_table.SymbolId = 0,
    /// The list expression when the options are computed from data. Its value exists only at
    /// run time, so a reader needs a carrier for it: a table's column program, or a state's
    /// spec record.
    options_node: ?typed.NodeId = null,
    /// The decorated operand's literal atom: the source seat a control writes back to.
    /// Null when the operand is computed (no seat: the face renders passively).
    seat: ?Atom = null,

    pub fn options(self: DecoratedControl, symbols: *const symbol_table.Table) []const u8 {
        if (self.options_symbol == 0) return "";
        return presentation_mod.controlPayload(symbols.name(self.options_symbol));
    }
};

/// Collects the control decoration across a cell's expression (e.g. `state (toggle false)`).
/// Decoration lives on the typed tree rather than the spec record, so this walks into apply
/// arguments to reach a state def's default.
pub fn decoratedControl(
    tree: *const typed.Tree,
    symbols: *const symbol_table.Table,
    atom: Atom,
) ?DecoratedControl {
    const expression = typedExpressionForCell(tree, atom) orelse return null;
    return nodeDecoratedControl(tree, symbols, expression);
}

/// The decoration accumulated across one checked node: a projection field of a decorated
/// table literal reads its control payloads (slider bounds, choice options) through the same
/// walk a scalar cell uses.
pub fn nodeDecoratedControl(
    tree: *const typed.Tree,
    symbols: *const symbol_table.Table,
    node_id: typed.NodeId,
) ?DecoratedControl {
    var result: DecoratedControl = .{};
    var found = false;
    collectDecoration(tree, symbols, node_id, &result, &found, false, true) catch return null;
    return if (found) result else null;
}

/// The statically discharged presentation (spec, style, payloads) directly wrapping a
/// projection column node, without descending into arbitrary call arguments.
pub fn nodeStaticDecoration(
    tree: *const typed.Tree,
    symbols: *const symbol_table.Table,
    node_id: typed.NodeId,
) ?DecoratedControl {
    var result: DecoratedControl = .{};
    var found = false;
    collectDecoration(tree, symbols, node_id, &result, &found, false, false) catch return null;
    if (result.spec.isDefault()) return null;
    return result;
}

/// Returns the interned static presentation program bytes (`SymbolId`) for a typed node
/// that statically evaluates to a `:(face a)` descriptor, or `0` if dynamic / not a face.
pub fn staticFaceSymbol(tree: *const typed.Tree, node_id: typed.NodeId) symbol_table.SymbolId {
    var cur = node_id;
    var depth: u8 = 0;
    while (cur != typed.missing_node and depth < 16) : (depth += 1) {
        const node = tree.node(cur);
        switch (node.tag) {
            .face_value, .face_merge, .external_ref => return node.c,
            .name_ref => cur = node.a,
            else => return 0,
        }
    }
    return 0;
}

/// Returns the statically known `presentation.Spec` for a typed node that evaluates to a
/// `:(face a)` descriptor (including dynamic `choice` faces).
pub fn staticFaceSpec(tree: *const typed.Tree, node_id: typed.NodeId) presentation_mod.Spec {
    return staticFaceSpecDepth(tree, node_id, 0);
}

fn staticFaceSpecDepth(tree: *const typed.Tree, node_id: typed.NodeId, depth: u8) presentation_mod.Spec {
    if (node_id == typed.missing_node or depth >= 16) return .{};
    const node = tree.node(node_id);
    return switch (node.tag) {
        .name_ref => staticFaceSpecDepth(tree, node.a, depth + 1),
        .face_value => blk: {
            const code = tree.node(node.a);
            if (code.tag != .literal) break :blk .{};
            break :blk presentation_mod.Spec.fromBits(code.literalValue());
        },
        .face_merge => blk: {
            const base = staticFaceSpecDepth(tree, node.a, depth + 1);
            const overlay = staticFaceSpecDepth(tree, node.b, depth + 1);
            break :blk presentation_mod.mergeSpec(base, overlay) catch base;
        },
        else => .{},
    };
}

fn collectFaceDecoration(
    tree: *const typed.Tree,
    symbols: *const symbol_table.Table,
    node_id: typed.NodeId,
    result: *DecoratedControl,
    found: *bool,
) !void {
    if (node_id == typed.missing_node) return;
    const static_sym = staticFaceSymbol(tree, node_id);
    if (static_sym != 0) {
        const bytes = symbols.name(static_sym);
        const overlay = presentation_mod.spec(bytes);
        result.spec = try presentation_mod.mergeSpec(result.spec, overlay);
        found.* = true;
        const fp = presentation_mod.formatPayload(bytes);
        switch (overlay.format) {
            .money => if (presentation_mod.decodeMoney(fp)) |m| {
                result.money = m;
            },
            .date, .time, .timestamp => if (fp.len != 0) {
                result.temporal = try presentation_mod.TemporalProgram.init(fp);
            },
            else => {},
        }
        if (result.spec.format == .money) {
            if (result.money) |*m| {
                const opts = presentation_mod.MoneyOptions.fromBits(result.spec.format_arg);
                m.fraction_digits = opts.fraction_digits;
                m.compact = opts.compact;
            }
        }
        const cp = presentation_mod.controlPayload(bytes);
        switch (overlay.control) {
            .slider => if (presentation_mod.decodeSlider(cp)) |s| {
                result.slider = .{ s.minimum, s.maximum, s.step };
            },
            .choice => if (cp.len != 0) {
                result.options_symbol = static_sym;
            },
            else => {},
        }
        return;
    }
    const node = tree.node(node_id);
    switch (node.tag) {
        .name_ref => if (node.a != typed.missing_node) {
            try collectFaceDecoration(tree, symbols, node.a, result, found);
        },
        .face_value => {
            const code = tree.node(node.a);
            if (code.tag != .literal) return;
            const overlay = presentation_mod.Spec.fromBits(code.literalValue());
            result.spec = try presentation_mod.mergeSpec(result.spec, overlay);
            found.* = true;
            if (overlay.control == .choice) {
                const payload = node.faceValuePayload(tree);
                if (payload.len > 0) result.options_node = payload[0];
            }
        },
        .face_merge => {
            try collectFaceDecoration(tree, symbols, node.a, result, found);
            try collectFaceDecoration(tree, symbols, node.b, result, found);
        },
        else => {},
    }
}

fn collectDecoration(
    tree: *const typed.Tree,
    symbols: *const symbol_table.Table,
    node_id: typed.NodeId,
    result: *DecoratedControl,
    found: *bool,
    in_operand: bool,
    descend_apply: bool,
) !void {
    const node = tree.node(node_id);
    switch (node.tag) {
        // The decorated operand's own literal (or nullary variant / negated numeric literal) is
        // the seat; literals reached any other way (constructor arguments, unrelated
        // sub-expressions) are not.
        .literal => if (in_operand and result.seat == null) {
            result.seat = tree.nodeOrigin(node_id);
        },
        .variant => if (in_operand and result.seat == null and node.a == typed.missing_node) {
            result.seat = tree.nodeOrigin(node_id);
        },
        .neg => if (in_operand and result.seat == null and tree.node(node.a).tag == .literal) {
            result.seat = tree.nodeOrigin(node_id);
        },
        .column_presentation => {
            try collectDecoration(tree, symbols, node.a, result, found, true, descend_apply);
            try collectFaceDecoration(tree, symbols, node.b, result, found);
        },
        .wrap_cast, .brand_cast, .view_wrap, .widen_cast, .unwrap_cast => try collectDecoration(tree, symbols, node.unary(), result, found, in_operand, descend_apply),
        .binding => if (descend_apply) try collectDecoration(tree, symbols, node.binding().value, result, found, false, true),
        .apply => if (descend_apply) {
            const parts = node.apply(tree);
            try collectDecoration(tree, symbols, parts.callee, result, found, false, true);
            for (parts.args) |argument| try collectDecoration(tree, symbols, argument, result, found, false, true);
        },
        else => {},
    }
}

pub const ScopeRegion = struct {
    origin: Atom,
    kind: enum(u8) { locals, row },
    row_value: typed.NodeId = typed.missing_node,
    binder_start: u32 = 0,
    binder_len: u32 = 0,
};

pub const Binder = struct {
    symbol: symbol_table.SymbolId,
    ty: typed.TypeId = .none,
};

pub fn run(input: Input) Error!Output {
    var builder = Builder{
        .allocator = input.allocator,
        .env = .{
            .module = input.module,
            .imports = input.imports,
            .prelude = input.prelude,
            .std_modules = input.std_modules,
            .host_collections = input.host_collections,
            .templates = input.templates,
            .native_schemes = input.native_schemes,
            .source_native_module = input.source_native_module,
        },
        .types = input.types,
        .symbols = input.symbols,
        .desugar = input.desugar,
        .core_tree = &input.desugar.tree,
        .typed_tree = try typed.Tree.init(input.allocator),
        .engine = infer.Engine.init(input.allocator, input.types),
        .resolver = DefResolver.init(input.allocator),
        .diagnostics = .empty,
        .dependencies = .empty,
    };
    defer {
        builder.resolver.deinitScratch(input.allocator);
        builder.zonk_table.deinit(input.allocator);
        builder.ide.deinitScratch(input.allocator);
        builder.lexical.deinit(input.allocator);
        builder.node_refs.deinit(input.allocator);
        builder.node_flows.deinit(input.allocator);
        builder.engine.deinit();
    }
    errdefer {
        builder.resolver.deinitOwned(input.allocator);
        builder.ide.deinitOwned(input.allocator);
        builder.dependencies.deinit(input.allocator);
        builder.typed_tree.deinit();
        builder.diagnostics.deinit(input.allocator);
    }

    builder.none_ref = try builder.engine.concrete(.none);
    builder.void_ref = try builder.engine.concrete(.void);
    builder.bool_ref = try builder.engine.concrete(.bool);
    builder.err_ref = try builder.engine.concrete(.err);
    builder.lexical.current_effects = try builder.engine.freshEffects();
    try builder.node_refs.append(input.allocator, builder.err_ref);
    try builder.node_flows.append(input.allocator, .continues);
    try builder.resolver.node_defs.append(input.allocator, no_def_scope);

    try builder.collectDocumentBindings(input.desugar.tree.root);
    builder.typed_tree.root = try builder.checkNode(input.desugar.tree.root);
    try builder.zonk();
    try builder.computeBodyHashes();
    var metadata = try CheckedMetadata.build(input.allocator, &builder.typed_tree, input.symbols, builder.resolver.defs.items);
    errdefer metadata.deinit(input.allocator);
    const formats = try format_flow.run(.{
        .allocator = input.allocator,
        .module = input.module,
        .tree = &builder.typed_tree,
        .types = input.types,
        .symbols = input.symbols,
        .defs = builder.resolver.defs.items,
        .imports = input.imports,
        .prelude = input.prelude,
        .std_modules = input.std_modules,
        .templates = input.templates,
        .diagnostics = &builder.diagnostics,
    });

    return .{
        .tree = builder.typed_tree,
        .diagnostics = builder.diagnostics,
        .dependencies = builder.dependencies,
        .defs = builder.resolver.defs,
        .scopes = builder.ide.scopes,
        .binders = builder.ide.binders,
        .shown_defs = builder.resolver.shown_defs,
        .metadata = metadata,
        .formats = formats,
    };
}

const BindingInfo = struct {
    binding: core.NodeId,
    cell: ?cell_mod.CellId = null,
};

const ResolverBinding = union(enum) {
    local_def: BindingInfo,
    module_ref: ResolvedImport,
};

/// Variable spellings of one annotation, each bound to a fresh inference variable.
pub const TypeVars = std.AutoHashMap(symbol_table.SymbolId, infer.Ref);

pub const Local = struct {
    symbol: symbol_table.SymbolId,
    ref: infer.Ref,
    // Marks a parameter binding (fn, pattern, or handle payload) whose type may carry an
    // unknown caller-supplied callback's effect row.
    is_param: bool = false,
    // Marks the continuation binding of a handler body; applying it produces a resume node.
    // The fn depth pins it to its handler: a resume captured by a nested fn would be an
    // escaping continuation, which one-shot fibers cannot represent.
    is_resume: bool = false,
    // The resume binding of a handler for an abort-only trap effect (`!div-by-zero`, `!null`,
    // `!parse-error`): applying it is refused, so such a handler can only give the value of
    // the expression it handles.
    abort_only: bool = false,
    // Marks a select field's sequential binding. The fn depth pins it to its projection's row
    // expressions: a nested fn or task closure captures the row, not per-row computed values,
    // so deeper references fall through to column resolution.
    is_projection: bool = false,
    fn_depth: u32 = 0,
};

/// A query-verb's implicit row. value is a typed node carrying the row record (the field
/// access receiver for a resolved column); row is its row type, extended as columns resolve.
pub const RowScope = struct {
    value: typed.NodeId,
    row: infer.Ref,
    is_list: bool = false,
};

pub const Flow = enum {
    continues,
    exits,
    mixed,

    pub fn canContinue(self: Flow) bool {
        return self != .exits;
    }

    pub fn combine(a: Flow, b: Flow) Flow {
        if (a == b) return a;
        return .mixed;
    }
};

/// The generalization scope of one def. While a def's value checks, every typed node created
/// attributes to it (the innermost def wins by stack discipline, with no dependence on node
/// numbering); vars is filled in when the def generalizes, and nodes attributed to a
/// non-generalizing scope zonk with defaults like any other node.
const DefScope = struct {
    vars: ?std.AutoHashMap(infer.Ref, u32) = null,
};

const no_def_scope: u32 = std.math.maxInt(u32);

/// One def on the demand-driven checking stack. Cycles in the reference graph are discovered
/// as resolveBinding recurses (Tarjan over the demand order): a def whose body reaches back
/// into an in-progress def stays on the stack after its own body checks, and the group root:
/// the first-entered member: generalizes every member together under one shared variable
/// numbering. Within a group every member reference is monomorphic (the seed), the standard
/// binding-group rule that keeps premature per-member schemes from overclaiming.
const GroupMember = struct {
    symbol: symbol_table.SymbolId,
    seed: ?infer.Ref,
    scope: u32,
    lowlink: u32,
    info_cell: ?cell_mod.CellId,
    name_atom: Atom = .root,
    target: typed.NodeId = typed.missing_node,
    generalizes: bool = false,
    ty: typed.TypeId = .none,
    thunk_ty: typed.TypeId = .none,
};

/// An intra-group reference awaiting the group's shared scheme: once the root generalizes,
/// the node's value is patched in and its instantiation recorded as the identity over the
/// group's quantified vars.
const GroupRef = struct {
    node: typed.NodeId,
    member: u32,
};

/// A use-site instantiation of a generalized def: which fresh ref each quantified var
/// became, resolved to types at zonk and attached to the name_ref node.
const Instantiation = struct {
    node: typed.NodeId,
    start: u32,
    len: u32,
};

const InstantiationPair = struct {
    var_index: u32,
    ref: infer.Ref,
};

pub const LexicalContext = struct {
    locals: std.ArrayList(Local) = .empty,
    // Active query-verb row scopes (innermost last): a name unresolved as a local or binding
    // resolves to a column of the nearest row, the SQL-style fallback that makes a verb body
    // read columns by bare name.
    row_scopes: std.ArrayList(RowScope) = .empty,
    /// Whether the node being checked sits in a statement block (one that is not a definition):
    /// a page definition it reads is shown by the page (`Output.shown_defs`).
    in_statement: bool = false,
    // The ambient effect row: every call in the current fn body (or cell) unifies its
    // latent effects into it, so the row accumulates the union of possible effects.
    current_effects: infer.Ref = 0,
    fn_depth: u32 = 0,
    current_return_ref: infer.Ref = 0,

    pub fn deinit(self: *LexicalContext, allocator: std.mem.Allocator) void {
        self.locals.deinit(allocator);
        self.row_scopes.deinit(allocator);
    }
};

pub const PendingKeyInsertFact = struct {
    table: typed.NodeId,
    column: usize,
};

pub const DefScopeGuard = struct {
    old_lexical: LexicalContext,
    old_cell: ?cell_mod.CellId,

    pub fn begin(b: *Builder, cell: ?cell_mod.CellId) Error!DefScopeGuard {
        const effects = try b.engine.freshEffects();
        const saved: DefScopeGuard = .{
            .old_lexical = b.lexical,
            .old_cell = b.current_cell,
        };
        // Isolate top-level def checking from the caller's lexical scope so demand-driven
        // resolution never captures a caller's locals, query row scopes, or return target.
        // `in_statement` intentionally stays inherited so `shown_defs` transitively records
        // table literals consumed by a rendered page statement.
        b.lexical = .{
            .in_statement = saved.old_lexical.in_statement,
            .current_effects = effects,
        };
        b.current_cell = cell;
        return saved;
    }

    pub fn end(self: DefScopeGuard, b: *Builder) void {
        b.lexical.deinit(b.allocator);
        b.lexical = self.old_lexical;
        b.current_cell = self.old_cell;
    }
};

/// Scoped guard for any runtime closure/frame boundary (`fn`, `multi_fn`, task thunk, `handle`
/// body): increments `fn_depth` (preventing outer `resume` escapes and projection-local leaks),
/// installs the frame's effect row and return target, and restores all three on exit.
pub const FrameGuard = struct {
    old_effects: infer.Ref,
    old_return_ref: infer.Ref,
    old_fn_depth: u32,

    pub fn begin(b: *Builder, effects: infer.Ref, return_ref: infer.Ref) FrameGuard {
        const saved: FrameGuard = .{
            .old_effects = b.lexical.current_effects,
            .old_return_ref = b.lexical.current_return_ref,
            .old_fn_depth = b.lexical.fn_depth,
        };
        b.lexical.current_effects = effects;
        b.lexical.current_return_ref = return_ref;
        b.lexical.fn_depth += 1;
        return saved;
    }

    pub fn end(self: FrameGuard, b: *Builder) void {
        b.lexical.fn_depth = self.old_fn_depth;
        b.lexical.current_effects = self.old_effects;
        b.lexical.current_return_ref = self.old_return_ref;
    }
};

/// Scoped guard for a query verb's row scope: pushes `scope` onto `row_scopes` and, when
/// `isolate_frame` is true (every verb that compiles its specs into a row closure), isolates
/// `fn_depth` and clears `current_return_ref` so neither `resume` nor `return` can escape into
/// the row closure.
pub const RowScopeGuard = struct {
    old_return_ref: infer.Ref,
    old_fn_depth: u32,
    isolated: bool,

    pub fn begin(b: *Builder, scope: RowScope, isolate_frame: bool) Error!RowScopeGuard {
        try b.lexical.row_scopes.append(b.allocator, scope);
        const saved: RowScopeGuard = .{
            .old_return_ref = b.lexical.current_return_ref,
            .old_fn_depth = b.lexical.fn_depth,
            .isolated = isolate_frame,
        };
        if (isolate_frame) {
            b.lexical.current_return_ref = 0;
            b.lexical.fn_depth += 1;
        }
        return saved;
    }

    pub fn end(self: RowScopeGuard, b: *Builder) void {
        _ = b.lexical.row_scopes.pop();
        if (self.isolated) {
            b.lexical.fn_depth = self.old_fn_depth;
            b.lexical.current_return_ref = self.old_return_ref;
        }
    }
};

pub const EffectsGuard = struct {
    old_effects: infer.Ref,

    pub fn begin(b: *Builder, effects: infer.Ref) EffectsGuard {
        const saved: EffectsGuard = .{ .old_effects = b.lexical.current_effects };
        b.lexical.current_effects = effects;
        return saved;
    }

    pub fn end(self: EffectsGuard, b: *Builder) void {
        b.lexical.current_effects = self.old_effects;
    }
};

/// Immutable module compilation environment and unified prelude/std/import member resolution.
pub const CheckEnv = struct {
    module: module_mod.ModuleId,
    imports: []const ResolvedImport,
    prelude: ?ResolvedPrelude,
    std_modules: []const ResolvedStdModule,
    host_collections: []const HostCollection,
    templates: []const module_mod.Template,
    native_schemes: []const type_table.TypeId,
    source_native_module: symbol_table.SymbolId,

    pub const UnqualifiedMember = struct {
        module: module_mod.ModuleId,
        entry: module_mod.InterfaceEntry,
        is_std: bool,
    };

    pub const QualifiedMember = union(enum) {
        not_a_module,
        import_failed,
        missing_member,
        found_import: struct { module: module_mod.ModuleId, entry: module_mod.InterfaceEntry },
        found_std: struct { module: module_mod.ModuleId, entry: module_mod.InterfaceEntry },
        found_host_collection: HostCollection,
    };

    pub fn stdModule(self: *const CheckEnv, alias: symbol_table.SymbolId) ?ResolvedStdModule {
        for (self.std_modules) |module| {
            if (module.alias == alias) return module;
        }
        return null;
    }

    pub fn hostCollectionFor(
        self: *const CheckEnv,
        symbols: *const symbol_table.Table,
        alias: symbol_table.SymbolId,
        member: symbol_table.SymbolId,
    ) ?HostCollection {
        const alias_name = symbols.name(alias);
        const member_name = symbols.name(member);
        for (self.host_collections) |collection| {
            if (std.mem.eql(u8, collection.alias, alias_name) and
                std.mem.eql(u8, collection.member, member_name)) return collection;
        }
        return null;
    }

    /// Resolves an unqualified name against prelude and open/promoted stdlib exports.
    pub fn findUnqualifiedMember(
        self: *const CheckEnv,
        symbols: *const symbol_table.Table,
        symbol: symbol_table.SymbolId,
    ) ?UnqualifiedMember {
        if (self.prelude) |prelude| {
            if (prelude.interface.find(symbol)) |entry| {
                return .{ .module = prelude.module, .entry = entry, .is_std = false };
            }
        }
        for (self.std_modules) |module| {
            if (!module.open) {
                const name = symbols.name(symbol);
                var promoted = false;
                for (module.promoted) |item| {
                    if (std.mem.eql(u8, item, name)) {
                        promoted = true;
                        break;
                    }
                }
                if (!promoted) continue;
            }
            if (module.interface.find(symbol)) |entry| {
                return .{ .module = module.module, .entry = entry, .is_std = true };
            }
        }
        return null;
    }

    /// Resolves a qualified `receiver.member` access against imported module bindings and std modules.
    pub fn findQualifiedMember(
        self: *const CheckEnv,
        symbols: *const symbol_table.Table,
        bindings: *const std.AutoHashMap(symbol_table.SymbolId, ResolverBinding),
        receiver_symbol: symbol_table.SymbolId,
        member: symbol_table.SymbolId,
        include_host_collections: bool,
    ) QualifiedMember {
        if (bindings.get(receiver_symbol)) |binding| {
            switch (binding) {
                .module_ref => |imported| {
                    if (imported.interface) |interface| {
                        if (interface.find(member)) |entry| {
                            return .{ .found_import = .{ .module = imported.module, .entry = entry } };
                        }
                    }
                    return if (imported.code != null) .import_failed else .missing_member;
                },
                .local_def => return .not_a_module,
            }
        }
        if (self.stdModule(receiver_symbol)) |module| {
            if (include_host_collections) {
                if (self.hostCollectionFor(symbols, receiver_symbol, member)) |collection| {
                    return .{ .found_host_collection = collection };
                }
            }
            if (module.interface.find(member)) |entry| {
                return .{ .found_std = .{ .module = module.module, .entry = entry } };
            }
            return .missing_member;
        }
        return .not_a_module;
    }
};

/// IDE lexical scope and binder metadata accumulated during type checking.
pub const IdeRecorder = struct {
    scopes: std.ArrayList(ScopeRegion) = .empty,
    binders: std.ArrayList(Binder) = .empty,
    binder_refs: std.ArrayList(infer.Ref) = .empty,
    binder_defs: std.ArrayList(u32) = .empty,

    pub fn deinitScratch(self: *IdeRecorder, allocator: std.mem.Allocator) void {
        self.binder_refs.deinit(allocator);
        self.binder_defs.deinit(allocator);
    }

    pub fn deinitOwned(self: *IdeRecorder, allocator: std.mem.Allocator) void {
        self.binders.deinit(allocator);
        self.scopes.deinit(allocator);
    }
};

/// Deferred zonking bookkeeping: numeric literal re-encoding, instantiations, handle payloads,
/// empty table text-column defaulting, and value-scoped key-column insert facts.
pub const ZonkTable = struct {
    int_literals: std.ArrayList(typed.NodeId) = .empty,
    neg_literals: std.ArrayList(typed.NodeId) = .empty,
    instantiations: std.ArrayList(Instantiation) = .empty,
    instantiation_pairs: std.ArrayList(InstantiationPair) = .empty,
    handle_payloads: std.ArrayList(struct { range: extra_mod.Extra.Range, ref: infer.Ref, scope: u32 }) = .empty,
    pending_text_columns: std.ArrayList(infer.Ref) = .empty,
    pending_key_insert_facts: std.ArrayList(PendingKeyInsertFact) = .empty,
    key_insert_facts: std.AutoHashMapUnmanaged(typed.NodeId, type_table.TableFacts) = .empty,

    pub fn deinit(self: *ZonkTable, allocator: std.mem.Allocator) void {
        self.int_literals.deinit(allocator);
        self.neg_literals.deinit(allocator);
        self.instantiations.deinit(allocator);
        self.instantiation_pairs.deinit(allocator);
        self.handle_payloads.deinit(allocator);
        self.pending_text_columns.deinit(allocator);
        self.pending_key_insert_facts.deinit(allocator);
        self.key_insert_facts.deinit(allocator);
    }
};

/// Top-level definition resolution, SCC recursion groups, and nominal type binding state.
pub const DefResolver = struct {
    defs: std.ArrayList(CheckedDef) = .empty,
    shown_defs: std.ArrayList(symbol_table.SymbolId) = .empty,
    bindings: std.AutoHashMap(symbol_table.SymbolId, ResolverBinding),
    checked_defs: std.AutoHashMap(symbol_table.SymbolId, CheckedDef),
    type_bindings: std.AutoHashMap(symbol_table.SymbolId, typed.TypeId),
    cyclic_reported: std.AutoHashMap(symbol_table.SymbolId, void),
    def_scopes: std.ArrayList(DefScope) = .empty,
    def_stack: std.ArrayList(u32) = .empty,
    node_defs: std.ArrayList(u32) = .empty,
    group_stack: std.ArrayList(GroupMember) = .empty,
    group_index: std.AutoHashMap(symbol_table.SymbolId, u32),
    active_defs: std.ArrayList(u32) = .empty,
    group_refs: std.ArrayList(GroupRef) = .empty,

    pub fn init(allocator: std.mem.Allocator) DefResolver {
        return .{
            .bindings = std.AutoHashMap(symbol_table.SymbolId, ResolverBinding).init(allocator),
            .checked_defs = std.AutoHashMap(symbol_table.SymbolId, CheckedDef).init(allocator),
            .type_bindings = std.AutoHashMap(symbol_table.SymbolId, typed.TypeId).init(allocator),
            .cyclic_reported = std.AutoHashMap(symbol_table.SymbolId, void).init(allocator),
            .group_index = std.AutoHashMap(symbol_table.SymbolId, u32).init(allocator),
        };
    }

    pub fn deinitScratch(self: *DefResolver, allocator: std.mem.Allocator) void {
        for (self.def_scopes.items) |*scope| if (scope.vars) |*vars| vars.deinit();
        self.def_scopes.deinit(allocator);
        self.def_stack.deinit(allocator);
        self.node_defs.deinit(allocator);
        self.group_stack.deinit(allocator);
        self.group_index.deinit();
        self.active_defs.deinit(allocator);
        self.group_refs.deinit(allocator);
        self.cyclic_reported.deinit();
        self.checked_defs.deinit();
        self.type_bindings.deinit();
        self.bindings.deinit();
    }

    pub fn deinitOwned(self: *DefResolver, allocator: std.mem.Allocator) void {
        self.shown_defs.deinit(allocator);
        self.defs.deinit(allocator);
    }
};

pub const Builder = struct {
    allocator: std.mem.Allocator,
    env: CheckEnv,
    types: *type_table.Table,
    symbols: *symbol_table.Table,
    desugar: *const desugar.Output,
    core_tree: *const core.Tree,
    typed_tree: typed.Tree,
    engine: infer.Engine,
    none_ref: infer.Ref = 0,
    void_ref: infer.Ref = 0,
    bool_ref: infer.Ref = 0,
    node_refs: std.ArrayList(infer.Ref) = .empty,
    node_flows: std.ArrayList(Flow) = .empty,
    lexical: LexicalContext = .{},
    ide: IdeRecorder = .{},
    zonk_table: ZonkTable = .{},
    resolver: DefResolver,
    diagnostics: diagnostic.List,
    dependencies: std.ArrayList(cell_mod.Dependency),
    current_cell: ?cell_mod.CellId = null,
    err_ref: infer.Ref = 0,
    error_count: u32 = 0,

    pub fn errorNode(self: *Builder, origin: Atom) Error!typed.NodeId {
        return self.addTyped(.{ .tag = .missing }, origin, self.err_ref);
    }

    pub fn isErrorNode(self: *Builder, id: typed.NodeId) bool {
        return id == typed.missing_node or self.isBlocked(self.refOf(id));
    }

    pub fn currentDefScope(self: *const Builder) u32 {
        return if (self.resolver.def_stack.items.len > 0)
            self.resolver.def_stack.items[self.resolver.def_stack.items.len - 1]
        else
            no_def_scope;
    }

    pub fn addTyped(self: *Builder, node: typed.Node, origin: Atom, ref: infer.Ref) Error!typed.NodeId {
        const id = try self.typed_tree.addNode(node, origin);
        std.debug.assert(id == self.node_refs.items.len);
        try self.node_refs.append(self.allocator, ref);
        try self.node_flows.append(self.allocator, .continues);
        try self.resolver.node_defs.append(self.allocator, self.currentDefScope());
        return id;
    }

    pub fn addTypedFlow(self: *Builder, node: typed.Node, origin: Atom, ref: infer.Ref, flow: Flow) Error!typed.NodeId {
        const id = try self.addTyped(node, origin, ref);
        self.node_flows.items[id] = flow;
        return id;
    }

    /// Emits a `.record` typed node storing field values in written evaluation order alongside
    /// their canonical runtime slot permutation when written order differs from canonical order.
    pub fn addTypedRecord(
        self: *Builder,
        children: []const typed.NodeId,
        fields: []const infer.FieldRef,
        origin: Atom,
        rec_ref: infer.Ref,
    ) Error!typed.NodeId {
        std.debug.assert(children.len == fields.len);
        const val_handle = self.typed_tree.extra.begin();
        defer val_handle.drop();
        try val_handle.pushSlice(self.allocator, children);
        const val_range = try val_handle.commit(self.allocator);

        var slot_extra: u32 = 0;
        if (fields.len > 1) {
            const names = try self.allocator.alloc(u32, fields.len);
            defer self.allocator.free(names);
            for (fields, names) |f, *dst| dst.* = f.name;
            const slots = try self.allocator.alloc(u32, fields.len);
            defer self.allocator.free(slots);
            var is_identity = true;
            for (0..fields.len) |wi| {
                const slot: u32 = @intCast(self.types.canonicalIndexOfNames(names, wi));
                slots[wi] = slot;
                if (slot != wi) is_identity = false;
            }
            if (!is_identity) {
                const slot_handle = self.typed_tree.extra.begin();
                defer slot_handle.drop();
                try slot_handle.pushSlice(self.allocator, slots);
                const slot_range = try slot_handle.commit(self.allocator);
                slot_extra = slot_range.start + 1;
            }
        }
        return self.addTyped(.{
            .tag = .record,
            .a = val_range.start,
            .b = val_range.len,
            .c = slot_extra,
        }, origin, rec_ref);
    }

    pub fn refOf(self: *const Builder, id: typed.NodeId) infer.Ref {
        return self.node_refs.items[id];
    }

    pub fn flowOf(self: *const Builder, id: typed.NodeId) Flow {
        if (id == typed.missing_node) return .continues;
        return self.node_flows.items[id];
    }

    /// Patches every typed node with its final interned type, and re-encodes int literal
    /// bits that inference settled as float. Nodes inside a generalized def's value keep
    /// their quantified vars (numbered as in the def's signature); everything else defaults.
    /// Use-site instantiations resolve under the same rule and land in the name_ref's extra.
    fn zonk(self: *Builder) Error!void {
        try self.defaultTextColumns();

        var vars = std.AutoHashMap(infer.Ref, u32).init(self.allocator);
        defer vars.deinit();
        for (self.node_refs.items, 0..) |ref, index| {
            self.typed_tree.nodes.items[index].ty = if (self.node_flows.items[index] == .exits)
                // A node that always exits (`return`, an if whose every arm returns) never
                // yields a value: its type is a filler, not an undetermined value.
                try self.engine.resolve(ref, &vars, .default_all)
            else if (self.defVars(self.resolver.node_defs.items[index])) |def_vars|
                try self.engine.resolve(ref, def_vars, .generalize_fixed)
            else
                try self.engine.resolveValue(ref, &vars);
        }
        // `view.table` carries its projected table schema on its second child record (the query
        // itself types as `:view`); resolve that child's row ordered so written column order stays.
        for (self.typed_tree.nodes.items) |node| {
            if (node.tag != .query or node.c != sym.Symbol.table.value()) continue;
            const items = self.typed_tree.extra.slice(node.range());
            if (items.len <= 1) continue;
            const spec_id = items[1];
            const spec_ref = self.node_refs.items[spec_id];
            self.typed_tree.nodes.items[spec_id].ty = if (self.defVars(self.resolver.node_defs.items[spec_id])) |def_vars|
                try self.engine.resolveTableRow(spec_ref, def_vars, .generalize_fixed)
            else
                try self.engine.resolveTableRow(spec_ref, &vars, .default_all);
        }
        for (self.ide.binder_refs.items, 0..) |ref, index| {
            self.ide.binders.items[index].ty = if (self.defVars(self.ide.binder_defs.items[index])) |def_vars|
                try self.engine.resolve(ref, def_vars, .generalize_fixed)
            else
                try self.engine.resolveValue(ref, &vars);
        }
        for (self.zonk_table.int_literals.items) |id| {
            const node = &self.typed_tree.nodes.items[id];
            const value: i64 = @bitCast(node.literalValue());
            const bits: u64 = switch (node.ty) {
                .float => @bitCast(@as(f64, @floatFromInt(value))),
                .decimal => decimal_mod.fromInt(value) orelse {
                    try self.addDiagnostic(.int_exceeds_decimal, self.typed_tree.origins.items[id]);
                    continue;
                },
                else => continue,
            };
            node.a = @truncate(bits);
            node.b = @intCast(bits >> 32);
        }
        // Fold arithmetic neg-of-literal into the literal itself so collections of negative
        // cells stay on the constant lane. Runs after int literal re-encoding (operand bits
        // are final) and in creation order, so `-(-x)` chains fold inside-out.
        for (self.zonk_table.neg_literals.items) |id| {
            const node = &self.typed_tree.nodes.items[id];
            const operand = self.typed_tree.nodes.items[node.a];
            if (operand.tag != .literal) continue;
            const bits = operand.literalValue();
            const folded: u64 = switch (node.ty) {
                .int, .duration => value: {
                    const value: i64 = @bitCast(bits);
                    if (value == std.math.minInt(i64)) continue;
                    break :value @bitCast(-value);
                },
                .float => @bitCast(-@as(f64, @bitCast(bits))),
                .decimal => decimal_mod.negate(bits),
                else => continue,
            };
            node.tag = .literal;
            node.a = @truncate(folded);
            node.b = @intCast(folded >> 32);
        }
        for (self.zonk_table.instantiations.items) |inst| {
            const handle = self.typed_tree.extra.begin();
            defer handle.drop();
            try handle.push(self.allocator, inst.len);
            for (self.zonk_table.instantiation_pairs.items[inst.start..][0..inst.len]) |pair| {
                const ty = if (self.defVars(self.resolver.node_defs.items[inst.node])) |def_vars|
                    try self.engine.resolve(pair.ref, def_vars, .generalize_fixed)
                else
                    try self.engine.resolve(pair.ref, &vars, .default_all);
                try handle.push(self.allocator, pair.var_index);
                try handle.push(self.allocator, @backingInt(ty));
            }
            const range = try handle.commit(self.allocator);
            self.typed_tree.nodes.items[inst.node].c = range.start + 1;
        }
        for (self.zonk_table.handle_payloads.items) |item| {
            const ty = if (self.defVars(item.scope)) |def_vars|
                try self.engine.resolve(item.ref, def_vars, .generalize_fixed)
            else
                try self.engine.resolve(item.ref, &vars, .default_all);
            self.typed_tree.extra.sliceMut(item.range)[4] = @backingInt(ty);
        }
    }

    /// Hashes each def's post-zonk reachable semantic subtree (including extra payloads, resolved
    /// types, and transitive local def bodies) so template interface invalidation tracks real
    /// semantic changes without depending on raw node indices or unrelated demand-resolved defs.
    fn computeBodyHashes(self: *Builder) Error!void {
        var visiting = std.AutoHashMap(typed.NodeId, void).init(self.allocator);
        defer visiting.deinit();
        for (self.resolver.defs.items) |*def| {
            if (def.value == typed.missing_node) continue;
            var hasher = std.hash.Wyhash.init(0);
            visiting.clearRetainingCapacity();
            try self.hashTypedNode(def.value, &hasher, &visiting);
            def.body_hash = hasher.final();
            if (self.resolver.checked_defs.getPtr(def.symbol)) |entry| {
                entry.body_hash = def.body_hash;
            }
        }
    }

    fn hashSymbol(self: *const Builder, sym_id: u32, hasher: *std.hash.Wyhash) void {
        const name = self.symbols.name(sym_id);
        const len: u32 = @intCast(name.len);
        hasher.update(std.mem.asBytes(&len));
        hasher.update(name);
    }

    fn hashTypedNode(
        self: *const Builder,
        id: typed.NodeId,
        hasher: *std.hash.Wyhash,
        visiting: *std.AutoHashMap(typed.NodeId, void),
    ) Error!void {
        if (id == typed.missing_node) {
            hasher.update(&.{0x00});
            return;
        }
        if (visiting.contains(id)) {
            hasher.update(&.{0xff});
            return;
        }
        try visiting.put(id, {});
        defer _ = visiting.remove(id);

        const node = self.typed_tree.node(id);
        hasher.update(&.{@backingInt(node.tag)});
        self.types.hashInto(node.ty, hasher);

        switch (node.tag) {
            .missing, .example, .nest => {},
            .join_key => {
                const jk = node.joinKey();
                hasher.update(self.types.name(jk.left));
                hasher.update(&.{0});
                hasher.update(self.types.name(jk.right));
                hasher.update(&.{0});
            },
            .literal => {
                const bits = node.literalValue();
                switch (self.types.unfolded(node.ty)) {
                    .string, .email, .url => self.hashSymbol(@intCast(bits), hasher),
                    .type => self.types.hashInto(@fromBackingInt(@as(u32, @intCast(bits))), hasher),
                    else => hasher.update(std.mem.asBytes(&bits)),
                }
            },
            .native_ref => {
                const native_id = node.nativeId();
                hasher.update(std.mem.asBytes(&native_id));
            },
            .external_ref => {
                const ref = node.externalRef();
                hasher.update(std.mem.asBytes(&ref.module));
                self.hashSymbol(ref.symbol, hasher);
                if (node.c != 0) self.hashSymbol(node.c, hasher);
            },
            .template_ref => {
                const ref = node.templateRef();
                hasher.update(std.mem.asBytes(&ref.module));
                self.hashSymbol(ref.symbol, hasher);
                self.hashInstantiation(node, hasher);
            },
            .name_ref => {
                const ref = node.nameRef();
                self.hashSymbol(ref.symbol, hasher);
                self.hashInstantiation(node, hasher);
                if (ref.value != typed.missing_node) {
                    if (self.resolver.checked_defs.get(ref.symbol)) |dep| {
                        if (dep.value == ref.value) {
                            try self.hashTypedNode(dep.value, hasher, visiting);
                        }
                    }
                }
            },
            .prose => {
                const pieces = node.prosePieces(&self.typed_tree);
                const count: u32 = @intCast(pieces.count());
                hasher.update(std.mem.asBytes(&count));
                for (0..pieces.count()) |i| {
                    switch (pieces.get(i)) {
                        .span => |span| {
                            hasher.update(&.{0});
                            self.hashSymbol(span.text, hasher);
                        },
                        .expr => |expr| {
                            hasher.update(&.{1});
                            try self.hashTypedNode(expr.node, hasher, visiting);
                        },
                    }
                }
            },
            .document, .paragraph, .string, .scope, .@"if", .list, .record, .expect_value => {
                const children = self.typed_tree.extras(id);
                const len: u32 = @intCast(children.len);
                hasher.update(std.mem.asBytes(&len));
                for (children) |child| try self.hashTypedNode(child, hasher, visiting);
            },
            .table => {
                const layout = node.tableLayout(&self.typed_tree);
                const roles = [_]u8{ layout.key_lineage, layout.owner_lineage };
                hasher.update(&roles);
                const col_len: u32 = @intCast(layout.columns.len);
                hasher.update(std.mem.asBytes(&col_len));
                for (layout.columns) |col_name| {
                    const name = self.types.name(col_name);
                    const name_len: u32 = @intCast(name.len);
                    hasher.update(std.mem.asBytes(&name_len));
                    hasher.update(name);
                }
                const cells = self.typed_tree.extras(id);
                const cell_len: u32 = @intCast(cells.len);
                hasher.update(std.mem.asBytes(&cell_len));
                for (cells) |cell_node| try self.hashTypedNode(cell_node, hasher, visiting);
            },
            .query => {
                self.hashSymbol(node.c, hasher);
                const children = self.typed_tree.extras(id);
                const len: u32 = @intCast(children.len);
                hasher.update(std.mem.asBytes(&len));
                for (children) |child| try self.hashTypedNode(child, hasher, visiting);
            },
            .block => try self.hashTypedNode(node.blockInner(), hasher, visiting),
            .binding => {
                const b = node.binding();
                self.hashSymbol(b.symbol, hasher);
                try self.hashTypedNode(b.value, hasher, visiting);
            },
            .@"return", .brand_cast, .widen_cast, .wrap_cast, .unwrap_cast, .view_wrap, .neg, .not, .read_table, .parse_table, .table_of, .concat_all => {
                try self.hashTypedNode(node.unary(), hasher, visiting);
            },
            .reshape_spread => {
                self.hashSymbol(node.b, hasher);
                try self.hashTypedNode(node.a, hasher, visiting);
            },
            .reshape_unpivot => {
                const parts = node.reshapeUnpivot(&self.typed_tree);
                self.hashSymbol(parts.axis, hasher);
                self.hashSymbol(parts.value, hasher);
                const len: u32 = @intCast(parts.columns.len);
                hasher.update(std.mem.asBytes(&len));
                for (parts.columns) |col| try self.hashTypedNode(col, hasher, visiting);
            },
            .aggregate => {
                hasher.update(std.mem.asBytes(&node.c));
                try self.hashTypedNode(node.a, hasher, visiting);
            },
            .perform, .@"resume", .variant => {
                self.hashSymbol(node.b, hasher);
                try self.hashTypedNode(node.a, hasher, visiting);
            },
            .handle => {
                const parts = node.handle(&self.typed_tree);
                self.hashSymbol(parts.tag, hasher);
                self.hashSymbol(parts.param, hasher);
                self.types.hashInto(parts.payload_ty, hasher);
                try self.hashTypedNode(parts.body, hasher, visiting);
                try self.hashTypedNode(parts.rest, hasher, visiting);
            },
            .apply => {
                const parts = node.apply(&self.typed_tree);
                try self.hashTypedNode(parts.callee, hasher, visiting);
                const len: u32 = @intCast(parts.args.len);
                hasher.update(std.mem.asBytes(&len));
                for (parts.args) |arg| try self.hashTypedNode(arg, hasher, visiting);
            },
            .column_presentation => {
                try self.hashTypedNode(node.a, hasher, visiting);
                try self.hashTypedNode(node.b, hasher, visiting);
            },
            .face_value => {
                try self.hashTypedNode(node.a, hasher, visiting);
                if (node.c != 0) self.hashSymbol(node.c, hasher);
                const payload = node.faceValuePayload(&self.typed_tree);
                const len: u32 = @intCast(payload.len);
                hasher.update(std.mem.asBytes(&len));
                for (payload) |arg| try self.hashTypedNode(arg, hasher, visiting);
            },
            .face_merge => {
                try self.hashTypedNode(node.a, hasher, visiting);
                try self.hashTypedNode(node.b, hasher, visiting);
                if (node.c != 0) self.hashSymbol(node.c, hasher);
            },
            .get_item, .get_field, .get_row => {
                hasher.update(std.mem.asBytes(&node.b));
                hasher.update(std.mem.asBytes(&node.c));
                try self.hashTypedNode(node.a, hasher, visiting);
            },
            .load_field, .load_column => {
                const fname = self.types.name(node.b);
                const name_len: u32 = @intCast(fname.len);
                hasher.update(std.mem.asBytes(&name_len));
                hasher.update(fname);
                hasher.update(std.mem.asBytes(&node.c));
                try self.hashTypedNode(node.a, hasher, visiting);
            },
            .slice => {
                const s = node.sliceAccess();
                hasher.update(std.mem.asBytes(&s.start));
                hasher.update(std.mem.asBytes(&s.end));
                try self.hashTypedNode(s.receiver, hasher, visiting);
            },
            .add, .sub, .mul, .div, .mod, .eq, .lt, .le, .gt, .ge, .in, .@"and", .@"or", .or_else, .expect => {
                const bin = node.binary();
                try self.hashTypedNode(bin.lhs, hasher, visiting);
                try self.hashTypedNode(bin.rhs, hasher, visiting);
            },
            .@"fn" => {
                const params = node.fnParams(&self.typed_tree);
                const len: u32 = @intCast(params.len);
                hasher.update(std.mem.asBytes(&len));
                for (params) |param| self.hashSymbol(param, hasher);
                try self.hashTypedNode(node.func().body, hasher, visiting);
            },
            .multi_fn => {
                const multi = node.multiFn(&self.typed_tree);
                const count: u32 = @intCast(multi.count());
                hasher.update(std.mem.asBytes(&count));
                hasher.update(std.mem.asBytes(&node.c));
                for (0..multi.count()) |i| {
                    const clause = multi.clause(i);
                    for (clause.patterns) |pat| try self.hashTypedNode(pat, hasher, visiting);
                    try self.hashTypedNode(clause.guard, hasher, visiting);
                    try self.hashTypedNode(clause.body, hasher, visiting);
                }
            },
            .pattern => {
                const kind = node.patternKind();
                hasher.update(std.mem.asBytes(&kind));
                switch (kind) {
                    .bind => self.hashSymbol(node.b, hasher),
                    .lit => {
                        const bits = node.patternLitBits();
                        switch (self.types.unfolded(node.ty)) {
                            .string, .email, .url => self.hashSymbol(@intCast(bits), hasher),
                            else => hasher.update(std.mem.asBytes(&bits)),
                        }
                    },
                    .variant => {
                        const tag_name = self.types.name(node.b);
                        const name_len: u32 = @intCast(tag_name.len);
                        hasher.update(std.mem.asBytes(&name_len));
                        hasher.update(tag_name);
                        try self.hashTypedNode(node.c, hasher, visiting);
                    },
                    .record => {
                        const rec = node.patternRecord(&self.typed_tree);
                        self.hashSymbol(rec.tail, hasher);
                        const count: u32 = @intCast(rec.count());
                        hasher.update(std.mem.asBytes(&count));
                        for (0..rec.count()) |i| {
                            const field = rec.get(i);
                            const fname = self.types.name(field.name);
                            const name_len: u32 = @intCast(fname.len);
                            hasher.update(std.mem.asBytes(&name_len));
                            hasher.update(fname);
                            try self.hashTypedNode(field.pattern, hasher, visiting);
                        }
                    },
                    .list => {
                        const lp = node.patternList(&self.typed_tree);
                        try self.hashTypedNode(lp.tail, hasher, visiting);
                        const len: u32 = @intCast(lp.elements.len);
                        hasher.update(std.mem.asBytes(&len));
                        for (lp.elements) |el| try self.hashTypedNode(el, hasher, visiting);
                    },
                }
            },
        }
    }

    fn hashInstantiation(self: *const Builder, node: typed.Node, hasher: *std.hash.Wyhash) void {
        const pairs = node.instantiationPairs(&self.typed_tree) orelse {
            hasher.update(&.{0});
            return;
        };
        const len: u32 = @intCast(pairs.len / 2);
        hasher.update(std.mem.asBytes(&len));
        var i: usize = 0;
        while (i < pairs.len) : (i += 2) {
            hasher.update(std.mem.asBytes(&pairs[i]));
            self.types.hashInto(@fromBackingInt(pairs[i + 1]), hasher);
        }
    }

    /// A text-table cell is text, so an untyped column of a cell-less table literal holds text
    /// unless its own cell said otherwise (an expected value, a typed insert). Runs when a def
    /// resolves: before later cells read the table's row type, which relational operators
    /// re-instantiate: and at zonk for statement cells.
    fn defaultTextColumns(self: *Builder) Error!void {
        for (self.zonk_table.pending_text_columns.items) |ref| {
            if (self.engine.isUnconstrained(ref)) _ = try self.tryUnify(ref, try self.engine.concrete(.string));
        }
        self.zonk_table.pending_text_columns.clearRetainingCapacity();
        for (self.zonk_table.pending_key_insert_facts.items) |item| {
            try check_table.registerKeyInsertFacts(self, item.table, item.column);
        }
        self.zonk_table.pending_key_insert_facts.clearRetainingCapacity();
    }

    fn defVars(self: *Builder, scope: u32) ?*std.AutoHashMap(infer.Ref, u32) {
        if (scope == no_def_scope) return null;
        if (self.resolver.def_scopes.items[scope].vars) |*vars| return vars;
        return null;
    }

    pub fn checkNode(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
        const node = self.core_tree.node(node_id);
        return switch (node.tag) {
            .missing => typed.missing_node,
            .document => try self.checkDocument(node_id),
            .block => try self.checkBlock(node_id, node),
            .scope => try self.checkScope(node_id, node),
            .paragraph => try self.checkParagraph(node_id, node),
            .prose => try self.checkProse(node_id, node),
            .string => try self.checkString(node_id, node),
            .example => try self.addTyped(.{ .tag = .example }, self.core_tree.nodeOrigin(node_id), self.void_ref),
            .reshape_spread, .reshape_unpivot => typed.missing_node,
            .column_drop => blk: {
                try self.addDiagnostic(.drop_outside_select, self.core_tree.nodeOrigin(node_id));
                break :blk self.errorNode(self.core_tree.nodeOrigin(node_id));
            },
            .pun => try self.checkName(node.a, self.core_tree.nodeOrigin(node_id)),
            .column_seed => try self.checkNode(node.a),
            .binding => try self.checkBinding(node_id),
            .name_ref => try self.checkNameRef(node_id),
            .field_access => try self.checkFieldAccess(node_id),
            .index_access => try self.checkIndexAccess(node_id),
            .slice_access => try self.checkSliceAccess(node_id),
            .list => try self.checkList(node_id, node),
            .record => try self.checkRecord(node_id),
            .table => try check_table.checkTable(self, node_id),
            .type_name, .type_member, .type_optional, .type_list, .type_record, .type_table, .type_one_of, .type_fn, .type_apply, .type_lambda, .type_invalid => blk: {
                try self.addDiagnostic(.not_a_type, self.core_tree.nodeOrigin(node_id));
                break :blk try self.errorNode(self.core_tree.nodeOrigin(node_id));
            },
            .import => try self.checkImport(node_id),
            .int_lit => try self.checkIntLiteral(node_id),
            .string_lit => try self.addTyped(
                typed.literalNode(node.stringSymbol()),
                self.core_tree.nodeOrigin(node_id),
                try self.engine.concrete(.string),
            ),
            .prose_lit => try self.addTyped(
                typed.literalNode(node.stringSymbol()),
                self.core_tree.nodeOrigin(node_id),
                try self.engine.concrete(.view),
            ),
            .email_lit => try self.addTyped(
                typed.literalNode(node.stringSymbol()),
                self.core_tree.nodeOrigin(node_id),
                try self.engine.concrete(.email),
            ),
            .url_lit => try self.addTyped(
                typed.literalNode(node.stringSymbol()),
                self.core_tree.nodeOrigin(node_id),
                try self.engine.concrete(.url),
            ),
            .float_lit => try self.addTyped(
                typed.literalNode(node.literalBits()),
                self.core_tree.nodeOrigin(node_id),
                try self.engine.concrete(.float),
            ),
            .decimal_lit => try self.addTyped(
                typed.literalNode(node.literalBits()),
                self.core_tree.nodeOrigin(node_id),
                try self.engine.concrete(.decimal),
            ),
            .date_lit => try self.addTyped(
                typed.literalNode(node.literalBits()),
                self.core_tree.nodeOrigin(node_id),
                try self.engine.concrete(.date),
            ),
            .time_lit => try self.addTyped(
                typed.literalNode(node.literalBits()),
                self.core_tree.nodeOrigin(node_id),
                try self.engine.concrete(.time),
            ),
            .timestamp_lit => try self.addTyped(
                typed.literalNode(node.literalBits()),
                self.core_tree.nodeOrigin(node_id),
                try self.engine.concrete(.timestamp),
            ),
            .duration_lit => try self.addTyped(
                typed.literalNode(node.literalBits()),
                self.core_tree.nodeOrigin(node_id),
                try self.engine.concrete(.duration),
            ),
            .bool_lit => try self.addTyped(
                typed.literalNode(node.literalBits()),
                self.core_tree.nodeOrigin(node_id),
                self.bool_ref,
            ),
            .null_lit => try self.addTyped(
                typed.literalNode(0),
                self.core_tree.nodeOrigin(node_id),
                try self.engine.optionalOf(try self.engine.fresh(.none)),
            ),
            .variant => try self.checkVariant(node_id),
            .bind_pattern, .typed_pattern, .variant_pattern, .list_pattern => blk: {
                try self.addDiagnostic(.not_a_type, self.core_tree.nodeOrigin(node_id));
                break :blk try self.errorNode(self.core_tree.nodeOrigin(node_id));
            },
            .binary => try self.checkBinary(node_id),
            .unary => try self.checkUnary(node_id),
            .type_expr => try check_type.checkTypeExpr(self, node_id),
            .@"if" => try check_match.checkIf(self, node_id, false),
            .@"return" => try check_match.checkReturn(self, node_id),
            .@"fn" => try check_match.checkFn(self, node_id),
            .apply => try self.checkApply(node_id),
            .type_of => try self.checkTypeOf(node_id),
            .expect_value => try check_effect.checkExpectValue(self, node_id),
            .effect => try check_effect.checkPerform(self, self.core_tree.nodeOrigin(node_id), node.effect(), &.{}),
            .handle => try check_effect.checkHandle(self, node_id),
            .multi_fn => try check_match.checkMultiFn(self, node_id),
            .query => try check_query.checkQuery(self, node_id),
        };
    }

    fn checkStmt(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
        const node = self.core_tree.node(node_id);
        return switch (node.tag) {
            .@"if" => try check_match.checkIf(self, node_id, true),
            else => try self.checkNode(node_id),
        };
    }

    // Effects, reads, writes and tasks: check_effect.zig.

    fn collectDocumentBindings(self: *Builder, node_id: core.NodeId) Error!void {
        const doc_node = self.core_tree.node(node_id);
        if (doc_node.tag != .document) return;

        for (self.core_tree.extras(node_id)) |child| {
            const block_node = self.core_tree.node(child);
            if (block_node.tag != .block) continue;
            const expr_id = block_node.a;
            if (expr_id == core.missing_node) continue;
            const bind_node = self.core_tree.node(expr_id);
            if (bind_node.tag != .binding) continue;
            const bind = bind_node.binding();
            if (self.resolver.bindings.get(bind.symbol)) |previous| {
                try self.addDiagnosticFull(
                    .duplicate_definition,
                    self.core_tree.nodeOrigin(expr_id),
                    .{ .symbol = bind.symbol },
                    try self.bindingNote(previous, "first defined here"),
                );
                continue;
            }
            const value_node = self.core_tree.node(bind.value);
            if (value_node.tag == .import) {
                const resolved = self.importForOrigin(self.core_tree.nodeOrigin(bind.value)) orelse continue;
                if (resolved.code) |code| try self.addImportDiagnostic(code, self.core_tree.nodeOrigin(bind.value));
                try self.resolver.bindings.put(bind.symbol, .{ .module_ref = resolved });
                continue;
            }
            try self.resolver.bindings.put(bind.symbol, .{ .local_def = .{
                .binding = expr_id,
                .cell = self.cellIdForOrigin(self.core_tree.nodeOrigin(child)),
            } });
        }
    }

    fn checkDocument(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
        var children: std.ArrayList(typed.NodeId) = .empty;
        defer children.deinit(self.allocator);
        for (self.core_tree.extras(node_id)) |child| {
            try children.append(self.allocator, try self.checkNode(child));
        }

        const handle = self.typed_tree.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.allocator, children.items);
        const range = try handle.commit(self.allocator);
        return self.addTyped(.{ .tag = .document, .a = range.start, .b = range.len }, self.core_tree.nodeOrigin(node_id), self.void_ref);
    }

    /// Prose holds its inline escapes as children; each is its own cell, so it is checked under
    /// its own cell id and a fresh effect row, parallel to a block.
    fn checkParagraph(self: *Builder, node_id: core.NodeId, node: core.Node) Error!typed.NodeId {
        _ = node;
        const origin = self.core_tree.nodeOrigin(node_id);
        var children: std.ArrayList(typed.NodeId) = .empty;
        defer children.deinit(self.allocator);
        for (self.core_tree.extras(node_id)) |child| {
            const old_cell = self.current_cell;
            self.current_cell = self.cellIdForOrigin(self.core_tree.nodeOrigin(child));
            defer self.current_cell = old_cell;
            const effects_guard = EffectsGuard.begin(self, try self.engine.freshEffects());
            defer effects_guard.end(self);
            const typed_child = try self.checkNode(child);
            try children.append(self.allocator, typed_child);
        }
        const handle = self.typed_tree.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.allocator, children.items);
        const range = try handle.commit(self.allocator);
        return self.addTyped(.{ .tag = .paragraph, .a = range.start, .b = range.len }, origin, self.void_ref);
    }

    /// A ~ ... template: type each escape piece (a normal sub-expression) and copy the span gaps
    /// through. The whole template is a :prose value.
    fn checkProse(self: *Builder, node_id: core.NodeId, node: core.Node) Error!typed.NodeId {
        const origin = self.core_tree.nodeOrigin(node_id);
        const pieces = node.prosePieces(self.core_tree);
        const handle = self.typed_tree.extra.begin();
        defer handle.drop();
        for (0..pieces.count()) |idx| {
            switch (pieces.get(idx)) {
                .span => |span| try typed.Node.ProsePieces.appendSpan(self.allocator, handle, span.atom, span.len, span.text),
                .expr => |expr| try typed.Node.ProsePieces.appendExpr(self.allocator, handle, try self.checkNode(expr.node), expr.atom, expr.len),
            }
        }
        const range = try handle.commit(self.allocator);
        return self.addTyped(.{ .tag = .prose, .a = range.start, .b = range.len }, origin, try self.engine.concrete(.view));
    }

    fn checkString(self: *Builder, node_id: core.NodeId, node: core.Node) Error!typed.NodeId {
        _ = node;
        const origin = self.core_tree.nodeOrigin(node_id);
        const handle = self.typed_tree.extra.begin();
        defer handle.drop();
        for (self.core_tree.extras(node_id)) |child| {
            try handle.push(self.allocator, try self.checkNode(child));
        }
        const range = try handle.commit(self.allocator);
        return self.addTyped(.{ .tag = .string, .a = range.start, .b = range.len }, origin, try self.engine.concrete(.string));
    }

    fn checkBlock(self: *Builder, node_id: core.NodeId, node: core.Node) Error!typed.NodeId {
        const origin = self.core_tree.nodeOrigin(node_id);
        const old_cell = self.current_cell;
        self.current_cell = self.cellIdForOrigin(origin);
        defer self.current_cell = old_cell;

        const effects_guard = EffectsGuard.begin(self, try self.engine.freshEffects());
        defer effects_guard.end(self);

        const old_in_statement = self.lexical.in_statement;
        self.lexical.in_statement = node.a != core.missing_node and self.core_tree.node(node.a).tag != .binding;
        defer self.lexical.in_statement = old_in_statement;
        var child = if (node.a == core.missing_node) typed.missing_node else try self.checkNode(node.a);
        // The cell is a display boundary: a list of tables, kept as `[|...|]` for data flow, shows
        // as a `[view]` of them here, as it would where a view is expected.
        if (child != typed.missing_node and try self.isTableList(self.refOf(child))) {
            const views = try self.engine.listOf(try self.engine.concrete(.view));
            child = try self.addTyped(.{ .tag = .view_wrap, .a = child }, origin, views);
        }
        return self.addTyped(.{ .tag = .block, .a = child }, origin, self.void_ref);
    }

    fn isTableList(self: *Builder, ref: infer.Ref) Error!bool {
        if (self.engine.listElem(ref)) |elem| {
            return (try self.tableRowOf(elem)) != null;
        }
        return false;
    }

    /// A local scope: each leading item is a binding (in scope for what follows) or an
    /// effectful expression; the last item is the value. Bindings are monomorphic locals.
    fn checkScope(self: *Builder, node_id: core.NodeId, node: core.Node) Error!typed.NodeId {
        _ = node;
        const origin = self.core_tree.nodeOrigin(node_id);
        const items = self.core_tree.extras(node_id);
        const scope_base = self.lexical.locals.items.len;
        defer self.lexical.locals.shrinkRetainingCapacity(scope_base);

        var typed_items: std.ArrayList(typed.NodeId) = .empty;
        defer typed_items.deinit(self.allocator);

        var result_ref = self.void_ref;
        var flow: Flow = .continues;
        for (items, 0..) |item_id, index| {
            const item = self.core_tree.node(item_id);
            const last = index == items.len - 1;
            if (item.tag == .binding) {
                const bind = item.binding();
                const value = try self.checkNode(bind.value);
                const value_ref = if (value == typed.missing_node) self.none_ref else self.refOf(value);
                const typed_binding = try self.addTyped(.{ .tag = .binding, .a = bind.symbol, .b = value }, self.core_tree.nodeOrigin(item_id), self.void_ref);
                try typed_items.append(self.allocator, typed_binding);
                try self.lexical.locals.append(self.allocator, .{ .symbol = bind.symbol, .ref = value_ref });
                if (value != typed.missing_node) {
                    const item_flow = self.flowOf(value);
                    if (flow != .exits) flow = if (item_flow == .exits) .exits else Flow.combine(flow, item_flow);
                }
                if (last) try self.addDiagnostic(.expected_expression, self.core_tree.nodeOrigin(item_id));
            } else {
                const value = if (last) try self.checkNode(item_id) else try self.checkStmt(item_id);
                try typed_items.append(self.allocator, value);
                if (value != typed.missing_node) {
                    const item_flow = self.flowOf(value);
                    if (flow != .exits) flow = if (item_flow == .exits) .exits else Flow.combine(flow, item_flow);
                }
                if (last) result_ref = if (value == typed.missing_node) self.none_ref else self.refOf(value);
            }
        }

        try self.recordLocalScope(origin, scope_base);

        const handle = self.typed_tree.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.allocator, typed_items.items);
        const range = try handle.commit(self.allocator);
        return self.addTypedFlow(.{ .tag = .scope, .a = range.start, .b = range.len }, origin, result_ref, flow);
    }

    fn checkBinding(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
        const node = self.core_tree.node(node_id);
        const origin = self.core_tree.nodeOrigin(node_id);
        const bind = node.binding();
        const def = try self.resolveBinding(bind.symbol, origin);
        return self.addTyped(.{ .tag = .binding, .a = bind.symbol, .b = def.value }, origin, self.void_ref);
    }

    fn checkIntLiteral(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
        const node = self.core_tree.node(node_id);
        const origin = self.core_tree.nodeOrigin(node_id);
        const id = try self.addTyped(
            typed.literalNode(node.literalBits()),
            origin,
            try self.engine.fresh(.numeric),
        );
        try self.zonk_table.int_literals.append(self.allocator, id);
        return id;
    }

    fn checkNameRef(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
        const node = self.core_tree.node(node_id);
        const origin = self.core_tree.nodeOrigin(node_id);
        return self.checkName(node.nameRef(), origin);
    }

    pub fn recordLocalScope(self: *Builder, origin: Atom, scope_base: usize) Error!void {
        const start: u32 = @intCast(self.ide.binders.items.len);
        const scope = self.currentDefScope();
        for (self.lexical.locals.items[scope_base..]) |local| {
            if (local.symbol == 0 or local.is_resume) continue;
            try self.ide.binders.append(self.allocator, .{ .symbol = local.symbol });
            try self.ide.binder_refs.append(self.allocator, local.ref);
            try self.ide.binder_defs.append(self.allocator, scope);
        }
        const len: u32 = @intCast(self.ide.binders.items.len - start);
        if (len == 0) return;
        try self.ide.scopes.append(self.allocator, .{
            .origin = origin,
            .kind = .locals,
            .binder_start = start,
            .binder_len = len,
        });
    }

    pub fn checkName(self: *Builder, symbol: symbol_table.SymbolId, origin: Atom) Error!typed.NodeId {
        var index = self.lexical.locals.items.len;
        while (index > 0) {
            index -= 1;
            const local = self.lexical.locals.items[index];
            if (local.symbol != symbol) continue;
            if (local.is_projection and local.fn_depth != self.lexical.fn_depth) continue;
            // Inside a query verb's row scope, `$` (`$0`) binds the inner query's row, shadowing
            // any enclosing section parameter `$0` from an outer frame.
            if (self.lexical.row_scopes.items.len > 0 and
                local.fn_depth < self.lexical.fn_depth and
                std.mem.eql(u8, self.symbols.name(symbol), "$0"))
            {
                break;
            }
            if (local.is_resume) {
                // The continuation is not a value: it can neither escape nor be aliased.
                try self.addDiagnostic(.invalid_resume, origin);
                return self.errorNode(origin);
            }
            return self.addTyped(.{ .tag = .name_ref, .a = typed.missing_node, .b = symbol }, origin, local.ref);
        }

        const binding = self.resolver.bindings.get(symbol) orelse {
            if (self.env.findUnqualifiedMember(self.symbols, symbol)) |found| {
                if (found.is_std) return self.stdMemberRef(found.module, symbol, found.entry, origin);
                if (found.entry.native_id) |native_id| return self.checkNativeRefWithScheme(native_id, found.entry.ty, origin);
                return self.moduleMemberRef(found.module, symbol, found.entry, origin);
            }
            // Inside a query verb, $ names the whole implicit row. A list row is its bare element;
            // a table row is the record whose fields are also available through the SQL-style bare
            // column fallback below. Bindings still win over columns, while $ is syntax-reserved and
            // therefore cannot collide with a binding or column name.
            if (self.lexical.row_scopes.items.len > 0) {
                const scope = self.lexical.row_scopes.items[self.lexical.row_scopes.items.len - 1];
                if (std.mem.eql(u8, self.symbols.name(symbol), "$0")) {
                    return self.addTyped(.{ .tag = .name_ref, .a = typed.missing_node, .b = sym.Symbol.@"$row".value() }, origin, scope.row);
                }
                if (scope.is_list) {
                    try self.addUnknownNameDiagnostic(origin, symbol);
                    return self.errorNode(origin);
                }
                return check_query.checkColumn(self, scope, symbol, origin);
            }
            try self.addUnknownNameDiagnostic(origin, symbol);
            return self.errorNode(origin);
        };
        const info = switch (binding) {
            .local_def => |info| info,
            .module_ref => |imported| {
                if (imported.code == null) {
                    try self.addDiagnosticFull(.unknown_name, origin, .{ .symbol = symbol }, null);
                }
                return self.errorNode(origin);
            },
        };

        if (self.current_cell) |cell_id| {
            if (info.cell) |def_cell| try self.addDependency(cell_id, def_cell);
        }
        if (self.lexical.in_statement and info.cell != null and
            std.mem.indexOfScalar(symbol_table.SymbolId, self.resolver.shown_defs.items, symbol) == null)
        {
            try self.resolver.shown_defs.append(self.allocator, symbol);
        }

        if (self.resolver.group_index.get(symbol)) |member_index| {
            return self.groupMemberRef(member_index, origin);
        }
        const def = try self.resolveBinding(symbol, origin);
        if (self.resolver.group_index.get(symbol)) |member_index| {
            return self.groupMemberRef(member_index, origin);
        }
        if (def.value != typed.missing_node) {
            const value_node = self.typed_tree.node(def.value);
            if (value_node.tag == .native_ref) {
                return self.checkNativeRefWithScheme(value_node.nativeId(), def.ty, origin);
            }
        }
        var inst_vars = std.AutoHashMap(u32, infer.Ref).init(self.allocator);
        defer inst_vars.deinit();
        const instantiated = try self.engine.instantiate(def.ty, &inst_vars);
        const id = try self.addTyped(.{ .tag = .name_ref, .a = def.value, .b = symbol }, origin, instantiated);
        if (def.param_elem != .none) {
            // A parameter read performs !name with the spec's default as payload: the element
            // value, uniformly, so a user handler's parameter and resume both type as the element.
            const elem = try self.engine.concrete(def.param_elem);
            const default_name = try self.types.internName("default");
            const payload = try self.addTyped(.{ .tag = .load_field, .a = id, .b = default_name }, origin, elem);
            const op_ty = try self.engine.funcWith(&.{elem}, elem, try self.engine.freshEffects());
            const name_id = try self.types.internName(self.symbols.name(symbol));
            if (!try check_effect.extendEffects(self, name_id, op_ty, origin)) return self.errorNode(origin);
            return self.addTyped(.{ .tag = .perform, .a = payload, .b = symbol }, origin, elem);
        }
        if (inst_vars.count() > 0) {
            try self.recordInstantiation(id, &inst_vars);
        }
        return id;
    }

    /// Resolves a member of an interface-only std/host module. A native or template resolves
    /// through its usual path; a scalar literal export inlines through external_ref. Std/host
    /// modules are never scheduled, so a slot-carrying value export never appears here: its
    /// export is a nullary thunk template instead (see moduleMemberRef).
    fn stdMemberRef(
        self: *Builder,
        module: module_mod.ModuleId,
        symbol: symbol_table.SymbolId,
        entry: module_mod.InterfaceEntry,
        origin: Atom,
    ) Error!typed.NodeId {
        if (entry.native_id) |native_id| return self.checkNativeRefWithScheme(native_id, entry.ty, origin);
        return self.moduleMemberRef(module, symbol, entry, origin);
    }

    /// Resolves a template or linked/inlined member shared by every module-member path. A value
    /// thunk (`entry.thunk`) auto-applies its template ref so the body's row joins the referencing
    /// cell exactly as a written-out expression would; a fn template stays a bare template ref; a
    /// linked or scalar-literal export resolves through external_ref.
    fn moduleMemberRef(
        self: *Builder,
        module: module_mod.ModuleId,
        symbol: symbol_table.SymbolId,
        entry: module_mod.InterfaceEntry,
        origin: Atom,
    ) Error!typed.NodeId {
        if (entry.set_aside_rows > 0) try self.noteImport(.imports_partial_table, symbol, origin);
        if (entry.duplicate_keys > 0) try self.noteImport(.imports_duplicate_keys, symbol, origin);
        if (entry.type_value != .none) {
            return self.addTyped(
                typed.literalNode(@backingInt(entry.type_value)),
                origin,
                try self.engine.concrete(.type),
            );
        }
        if (entry.template) {
            const ref = try self.addTemplateRef(module, symbol, entry.ty, origin);
            if (!entry.thunk or ref == typed.missing_node) return ref;
            return self.applyThunk(ref, origin);
        }
        const ext_ref = try self.instantiate(entry.ty);
        const ext = try self.addTyped(.{ .tag = .external_ref, .a = module, .b = symbol, .c = entry.face_symbol }, origin, ext_ref);
        if (entry.face_symbol == 0 and entry.face_spec != 0) {
            const spec_lit = try self.addTyped(
                typed.literalNode(entry.face_spec),
                origin,
                try self.engine.concrete(.int),
            );
            const payload = self.typed_tree.extra.begin();
            defer payload.drop();
            try payload.push(self.allocator, 1);
            try payload.push(self.allocator, ext);
            const payload_start_plus_one = (try payload.commit(self.allocator)).start + 1;
            return self.addTyped(.{
                .tag = .face_value,
                .a = spec_lit,
                .b = payload_start_plus_one,
                .c = 0,
            }, origin, ext_ref);
        }
        return ext;
    }

    /// An info on the first reference to an imported table whose source lost rows, once per
    /// export per page: the page can then say that a total it shows is partial.
    fn noteImport(self: *Builder, code: diagnostic.Code, symbol: symbol_table.SymbolId, origin: Atom) Error!void {
        for (self.diagnostics.items) |item| {
            if (item.code == code and item.args == .symbol and item.args.symbol == symbol) return;
        }
        try self.diagnostics.append(self.allocator, .{
            .stage = .check,
            .severity = .info,
            .owner = self.owner(),
            .code = code,
            .args = .{ .symbol = symbol },
            .location = self.locate(origin),
        });
    }

    /// Synthesizes a niladic application of a value thunk. Unifying the thunk arrow against
    /// `fn () -> result !current_effects` joins the body's effect row into the referencing cell's
    /// accumulation and binds the reference's type, so lowering needs no new cases.
    fn applyThunk(self: *Builder, callee: typed.NodeId, origin: Atom) Error!typed.NodeId {
        const result = try self.engine.fresh(.none);
        const shape = try self.engine.funcWith(&.{}, result, self.lexical.current_effects);
        if (!try check_match.unifyOrPair(self, self.refOf(callee), shape, origin)) return self.errorNode(origin);
        return self.addTyped(.{ .tag = .apply, .a = callee, .b = 0, .c = 0 }, origin, result);
    }

    fn addTemplateRef(
        self: *Builder,
        module: module_mod.ModuleId,
        symbol: symbol_table.SymbolId,
        ty: typed.TypeId,
        origin: Atom,
    ) Error!typed.NodeId {
        var inst_vars = std.AutoHashMap(u32, infer.Ref).init(self.allocator);
        defer inst_vars.deinit();
        const instantiated = try self.engine.instantiate(ty, &inst_vars);
        const id = try self.addTyped(.{ .tag = .template_ref, .a = module, .b = symbol }, origin, instantiated);
        try self.recordInstantiation(id, &inst_vars);
        return id;
    }

    /// A reference to a def whose binding group is still being checked (direct or mutual
    /// recursion): the reference is monomorphic within the group; it types as the member's
    /// seed: and its target and instantiation are patched in when the group root generalizes.
    fn groupMemberRef(self: *Builder, member_index: u32, origin: Atom) Error!typed.NodeId {
        const member = self.resolver.group_stack.items[member_index];
        const seed = member.seed orelse {
            // A value binding reaching back into its own evaluation has no closure to
            // recurse through.
            try self.addCyclicBindingDiagnostic(member.symbol, origin);
            return self.errorNode(origin);
        };
        if (self.resolver.active_defs.items.len > 0) {
            const top_index = self.resolver.active_defs.items[self.resolver.active_defs.items.len - 1];
            const top = &self.resolver.group_stack.items[top_index];
            top.lowlink = @min(top.lowlink, member.lowlink);
        }
        const id = try self.addTyped(
            .{ .tag = .name_ref, .a = typed.missing_node, .b = member.symbol },
            origin,
            seed,
        );
        try self.resolver.group_refs.append(self.allocator, .{ .node = id, .member = member_index });
        return id;
    }

    fn recordInstantiation(self: *Builder, node_id: typed.NodeId, inst_vars: *std.AutoHashMap(u32, infer.Ref)) Error!void {
        const start: u32 = @intCast(self.zonk_table.instantiation_pairs.items.len);
        var entries = inst_vars.iterator();
        while (entries.next()) |entry| {
            try self.zonk_table.instantiation_pairs.append(self.allocator, .{
                .var_index = entry.key_ptr.*,
                .ref = entry.value_ptr.*,
            });
        }
        try self.zonk_table.instantiations.append(self.allocator, .{
            .node = node_id,
            .start = start,
            .len = @intCast(inst_vars.count()),
        });
    }

    /// Builds a reference to a registry native, typed by its declared signature. The native is a
    /// call-only value for now: it carries a function type so application checks against it like any
    /// callee, and lowering turns the enclosing apply into a call_native.
    pub fn checkNativeRef(self: *Builder, native_id: u16, origin: Atom) Error!typed.NodeId {
        // The signature, parsed once at workspace init, is the native's generalized scheme.
        // Instantiating it freshens its quantified vars and reopens its effect row, so each use
        // checks against an independent function type: composite returns and effects included.
        return self.checkNativeRefWithScheme(native_id, self.env.native_schemes[native_id], origin);
    }

    fn checkNativeRefWithScheme(
        self: *Builder,
        native_id: u16,
        scheme: type_table.TypeId,
        origin: Atom,
    ) Error!typed.NodeId {
        var inst_vars = std.AutoHashMap(u32, infer.Ref).init(self.allocator);
        defer inst_vars.deinit();
        const func_ref = try self.engine.instantiate(scheme, &inst_vars);
        if (check_projection.nativeColumnPresentationById(native_id)) |spec_bits| {
            const spec = presentation_mod.Spec.fromBits(spec_bits);
            const static_sym = (try check_projection.internStaticFace(self, spec, &.{})) orelse return self.errorNode(origin);
            const spec_lit = try self.addTyped(
                typed.literalNode(spec_bits),
                origin,
                try self.engine.concrete(.int),
            );
            return self.addTyped(.{
                .tag = .face_value,
                .a = spec_lit,
                .b = 0,
                .c = static_sym,
            }, origin, func_ref);
        }
        return self.addTyped(.{ .tag = .native_ref, .b = native_id }, origin, func_ref);
    }

    fn checkSourceNativeRef(self: *Builder, native_id: u16, target_ref: infer.Ref, origin: Atom) Error!typed.NodeId {
        var inst_vars = std.AutoHashMap(u32, infer.Ref).init(self.allocator);
        defer inst_vars.deinit();
        const native_ref = try self.engine.instantiate(self.env.native_schemes[native_id], &inst_vars);
        if (!try check_match.unifyOrPair(self, native_ref, target_ref, origin)) return self.errorNode(origin);
        return self.addTyped(.{ .tag = .native_ref, .b = native_id }, origin, target_ref);
    }

    pub fn localRef(self: *Builder, symbol: symbol_table.SymbolId) ?infer.Ref {
        var index = self.lexical.locals.items.len;
        while (index > 0) {
            index -= 1;
            const local = self.lexical.locals.items[index];
            if (local.symbol != symbol) continue;
            if (local.is_projection and local.fn_depth != self.lexical.fn_depth) continue;
            if (local.is_resume) return null;
            return local.ref;
        }
        return null;
    }

    pub fn stdModule(self: *const Builder, alias: symbol_table.SymbolId) ?ResolvedStdModule {
        return self.env.stdModule(alias);
    }

    fn checkFieldAccess(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
        const node = self.core_tree.node(node_id);
        const origin = self.core_tree.nodeOrigin(node_id);
        const access = node.fieldAccess();
        const receiver = self.core_tree.node(access.receiver);
        if (receiver.tag == .name_ref and self.localRef(receiver.nameRef()) == null) {
            switch (self.env.findQualifiedMember(self.symbols, &self.resolver.bindings, receiver.nameRef(), access.member, true)) {
                .not_a_module => {},
                .import_failed => return self.errorNode(origin),
                .missing_member => {
                    try self.addDiagnosticFull(.external_definition_unavailable, origin, .{ .symbol = access.member }, null);
                    return self.errorNode(origin);
                },
                .found_import => |found| {
                    if (found.entry.native_id) |native_id| return self.checkNativeRefWithScheme(native_id, found.entry.ty, origin);
                    return self.moduleMemberRef(found.module, access.member, found.entry, origin);
                },
                .found_std => |found| return self.stdMemberRef(found.module, access.member, found.entry, origin),
                .found_host_collection => |collection| return check_effect.checkHostCollectionRead(self, origin, collection),
            }
        }
        const checked = try self.checkNode(access.receiver);
        const ref = self.refOf(checked);
        if (self.isBlocked(ref)) return self.errorNode(origin);
        const name_id = try self.types.internName(self.symbols.name(access.member));
        if (try self.tableRowOf(ref)) |row| {
            const field_ty = (try self.rowFieldType(row, name_id, access.member, origin)) orelse
                return self.errorNode(origin);
            return self.addTyped(.{ .tag = .load_column, .a = checked, .b = name_id }, origin, try self.engine.listOf(field_ty));
        }
        const field_ty = (try self.rowFieldType(ref, name_id, access.member, origin)) orelse
            return self.errorNode(origin);
        return self.addTyped(.{ .tag = .load_field, .a = checked, .b = name_id }, origin, field_ty);
    }

    fn sourceNativeDeclarationId(self: *Builder, symbol: symbol_table.SymbolId, value_node: core.NodeId) Error!?u16 {
        const value = self.core_tree.node(value_node);
        if (value.tag != .apply) return null;
        const parts = value.apply(self.core_tree);
        if (parts.args.len != 1) return null;
        const arg = self.core_tree.node(parts.args[0]);
        if (arg.tag != .name_ref or arg.nameRef() != sym.Symbol.native.value()) return null;
        const callee = self.core_tree.node(parts.callee);
        if (callee.tag != .type_expr) return null;

        const export_name = self.symbols.name(symbol);
        if (self.env.source_native_module != 0) {
            const module_name = self.symbols.name(self.env.source_native_module);
            const key = try self.allocator.print("std/{s}.{s}", .{ module_name, export_name });
            defer self.allocator.free(key);
            if (native.lookupKey(key)) |id| return id;
            return null;
        }

        // Outside source-owned std modules, keep this as a bridge to the existing registry:
        // `> export int = :(fn string -> int !parse-error) native` in std/parse is accepted, while
        // arbitrary FFI names still fail until a real user-native registry exists.
        return native.lookupShort(export_name);
    }

    fn checkSourceNativeDeclaration(
        self: *Builder,
        symbol: symbol_table.SymbolId,
        value_node: core.NodeId,
        origin: Atom,
    ) Error!?typed.NodeId {
        const native_id = (try self.sourceNativeDeclarationId(symbol, value_node)) orelse return null;
        const parts = self.core_tree.node(value_node).apply(self.core_tree);
        const target_ref = try check_type.annotationRef(self, self.core_tree.node(parts.callee).typeExpr());
        return try self.checkSourceNativeRef(native_id, target_ref, origin);
    }

    /// Finds the named field in a row, extending the row through its tail when it is open
    /// (this is the scoped-labels rewrite step that makes field access row-polymorphic).
    pub fn rowFieldType(
        self: *Builder,
        row_ref: infer.Ref,
        name_id: u32,
        member: symbol_table.SymbolId,
        origin: Atom,
    ) Error!?infer.Ref {
        var fields: std.ArrayList(infer.FieldRef) = .empty;
        defer fields.deinit(self.allocator);
        const tail = (try self.engine.collectRow(row_ref, &fields)) orelse {
            try self.addDiagnostic(.unsupported_field_access, origin);
            return null;
        };
        for (fields.items) |field| {
            if (field.name == name_id) return field.ref;
        }
        switch (tail) {
            .closed => {
                if (findClosestField(self.types, self.symbols.name(member), fields.items)) |suggestion| {
                    try self.addDiagnosticFull(.unknown_field, origin, .{ .symbol_hint = .{ .symbol = member, .suggestion = suggestion } }, null);
                } else {
                    try self.addDiagnosticFull(.unknown_field, origin, .{ .symbol = member }, null);
                }
                return null;
            },
            .open => |tail_ref| {
                // An untyped read has no column until its type is written: guessing one here
                // would give each use its own table.
                if (self.engine.isDataTail(tail_ref)) {
                    try self.addDiagnosticFull(.untyped_columns, origin, .{ .symbol = member }, null);
                    return null;
                }
                const field_ty = try self.engine.fresh(.none);
                const rest = if (self.engine.isDynamicTail(tail_ref)) try self.engine.freshDynamicTail() else try self.engine.fresh(.none);
                const extension = try self.engine.openRecordOf(
                    &.{.{ .name = name_id, .ref = field_ty }},
                    rest,
                );
                if (!try self.tryUnify(tail_ref, extension)) {
                    try self.addDiagnostic(.unsupported_field_access, origin);

                    return null;
                }
                return field_ty;
            },
        }
    }

    // Query verbs: check_query.zig.

    /// A value of a named table type, seen as its body: a query verb reads a nominal table's
    /// columns through the name and produces structural results. Any other value passes through.
    pub fn unbrandTable(self: *Builder, value: typed.NodeId) Error!typed.NodeId {
        if (value == typed.missing_node) return value;
        const value_ref = self.refOf(value);
        if (self.engine.peekNamedApp(value_ref)) |app| {
            const args = try self.allocator.dupe(infer.Ref, app.args);
            defer self.allocator.free(args);
            const body_ref = (self.engine.unfoldNamedApp(app.nominal, args) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            }) orelse return value;
            if (self.engine.tableRow(body_ref) == null) return value;
            return self.addTyped(.{ .tag = .brand_cast, .a = value }, self.typed_tree.nodeOrigin(value), body_ref);
        }
        const orig = self.engine.peekConcrete(value_ref) orelse return value;
        if (self.types.get(orig) != .named) return value;
        const body = self.types.unfolded(orig);
        if (self.types.get(body) != .table) return value;
        const body_ref = try self.instantiate(body);
        return self.addTyped(.{ .tag = .brand_cast, .a = value }, self.typed_tree.nodeOrigin(value), body_ref);
    }

    pub fn unbrandRecord(self: *Builder, value: typed.NodeId) Error!typed.NodeId {
        if (value == typed.missing_node) return value;
        const value_ref = self.refOf(value);
        if (self.engine.peekNamedApp(value_ref)) |app| {
            const args = try self.allocator.dupe(infer.Ref, app.args);
            defer self.allocator.free(args);
            const body_ref = (self.engine.unfoldNamedApp(app.nominal, args) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            }) orelse return value;
            if (self.engine.recordFields(body_ref) == null) return value;
            return self.addTyped(.{ .tag = .brand_cast, .a = value }, self.typed_tree.nodeOrigin(value), body_ref);
        }
        const orig = self.engine.peekConcrete(value_ref) orelse return value;
        if (self.types.get(orig) != .named) return value;
        const body = self.types.unfolded(orig);
        if (self.types.get(body) != .record) return value;
        const body_ref = try self.instantiate(body);
        return self.addTyped(.{ .tag = .brand_cast, .a = value }, self.typed_tree.nodeOrigin(value), body_ref);
    }

    /// The row ref of a table-shaped value (structural or named).
    pub fn tableRowOf(self: *Builder, ref: infer.Ref) Error!?infer.Ref {
        if (self.engine.tableRow(ref)) |row| return row;
        if (self.engine.peekNamedApp(ref)) |app| {
            const args = try self.allocator.dupe(infer.Ref, app.args);
            defer self.allocator.free(args);
            const body_ref = (self.engine.unfoldNamedApp(app.nominal, args) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            }) orelse return null;
            return self.engine.tableRow(body_ref);
        }
        const orig = self.engine.peekConcrete(ref) orelse return null;
        const id = self.types.unfolded(orig);
        if (orig == id or self.types.get(id) != .table) return null;
        return self.engine.tableRow(try self.instantiate(id));
    }

    fn checkIndexAccess(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
        const node = self.core_tree.node(node_id);
        const origin = self.core_tree.nodeOrigin(node_id);
        const access = node.indexAccess();
        const checked = try self.checkNode(access.receiver);
        if (self.isErrorNode(checked)) return self.errorNode(origin);
        const ref = self.refOf(checked);
        // A list or table may be shorter than the position: past the end performs !null.
        if (self.engine.listElem(ref)) |elem| {
            if (!try check_effect.registerTrapEffect(self, .null, origin)) return self.errorNode(origin);
            return self.addTyped(.{ .tag = .get_item, .a = checked, .b = access.index }, origin, elem);
        }
        if (try self.tableRowOf(ref)) |row| {
            if (!try check_effect.registerTrapEffect(self, .null, origin)) return self.errorNode(origin);
            return self.addTyped(.{ .tag = .get_row, .a = checked, .b = access.index }, origin, row);
        }
        var fields: std.ArrayList(infer.FieldRef) = .empty;
        defer fields.deinit(self.allocator);
        if (try self.engine.collectRow(ref, &fields)) |tail| {
            // Positional access needs the full row: open rows reject it.
            if (tail == .closed) {
                if (access.index >= fields.items.len) {
                    try self.addDiagnostic(.index_out_of_range, origin);
                    return self.errorNode(origin);
                }
                return self.addTyped(.{ .tag = .get_field, .a = checked, .b = access.index }, origin, fields.items[access.index].ref);
            }
        }
        try self.addDiagnostic(.unsupported_field_access, origin);
        return self.errorNode(origin);
    }

    fn checkSliceAccess(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
        const node = self.core_tree.node(node_id);
        const origin = self.core_tree.nodeOrigin(node_id);
        const slice = node.sliceAccess();
        const checked = try self.checkNode(slice.receiver);
        if (self.isErrorNode(checked)) return self.errorNode(origin);
        const ref = self.refOf(checked);
        // A slice of a list or table yields the same container type: just fewer rows/elements.
        if ((self.engine.listElem(ref)) != null or (try self.tableRowOf(ref)) != null) {
            return self.addTyped(.{ .tag = .slice, .a = checked, .b = slice.start, .c = slice.end }, origin, ref);
        }
        try self.addDiagnostic(.unsupported_field_access, origin);
        return self.errorNode(origin);
    }

    fn checkList(self: *Builder, node_id: core.NodeId, node: core.Node) Error!typed.NodeId {
        _ = node;
        return self.checkListWithExpected(node_id, null);
    }

    fn checkListWithExpected(self: *Builder, node_id: core.NodeId, expected_elem: ?infer.Ref) Error!typed.NodeId {
        const origin = self.core_tree.nodeOrigin(node_id);
        var children: std.ArrayList(typed.NodeId) = .empty;
        defer children.deinit(self.allocator);

        var blocked = false;
        for (self.core_tree.extras(node_id)) |child| {
            const checked = if (expected_elem) |exp|
                try self.checkWithExpected(child, exp)
            else
                try self.checkNode(child);
            try children.append(self.allocator, checked);
            if (checked == typed.missing_node) {
                blocked = true;
                continue;
            }
        }
        if (blocked) return self.errorNode(origin);
        const elem = (try check_table.shapeHomogeneousValues(self, children.items, null, origin, .type_mismatch)) orelse
            return self.errorNode(origin);

        const handle = self.typed_tree.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.allocator, children.items);
        const range = try handle.commit(self.allocator);
        return self.addTyped(.{ .tag = .list, .a = range.start, .b = range.len }, origin, try self.engine.listOf(elem));
    }

    // Table literals: check_table.zig.

    fn checkRecord(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
        return check_projection.checkRecordFields(self, node_id, .record);
    }

    pub fn isEmptyRecord(self: *Builder, node_id: core.NodeId) bool {
        const node = self.core_tree.node(node_id);
        return node.tag == .record and node.rowTail() == core.missing_node and node.record(self.core_tree).count() == 0;
    }

    /// How a record spec reads: a plain record value, a table `select`/`extend`/`view.table`
    /// projection, or a single-record `select`/`extend` projection.
    pub const ProjectionMode = enum { record, select, extend, view_table, record_select, record_extend };

    // Projections and column presentation: check_projection.zig.

    fn checkImport(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
        const origin = self.core_tree.nodeOrigin(node_id);
        if (self.importForOrigin(origin)) |resolved| {
            if (resolved.code) |code| try self.addImportDiagnostic(code, origin);
        }
        return self.errorNode(origin);
    }

    fn checkBinary(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
        const node = self.core_tree.node(node_id);
        const origin = self.core_tree.nodeOrigin(node_id);
        const bin = node.binary();
        if (bin.op == .or_else) return self.checkOrElse(bin.lhs, bin.rhs, origin);
        var lhs = try self.checkNode(bin.lhs);
        var rhs = try self.checkNode(bin.rhs);

        const op = bin.op;
        const tag: typed.NodeTag = switch (op) {
            .add => .add,
            .sub => .sub,
            .mul => .mul,
            .div => .div,
            .mod => .mod,
            .eq => .eq,
            .lt => .lt,
            .le => .le,
            .gt => .gt,
            .ge => .ge,
            .in => .in,
            .@"and" => .@"and",
            .@"or" => .@"or",
            .ne, .or_else => unreachable, // desugared away, and checkOrElse above
            else => {
                try self.addDiagnostic(.unsupported_binary_operator, origin);
                return self.errorNode(origin);
            },
        };

        const result: infer.Ref = switch (op) {
            .add, .sub, .mul, .div => blk: {
                if (self.isErrorNode(lhs) or self.isErrorNode(rhs)) return self.errorNode(origin);
                // Temporal operands follow the affine algebra rather than the homogeneous
                // numeric rule. Duration scaling (dur * int) tolerates an unresolved int
                // literal; the additive combos require both sides concrete temporal.
                const a_id = self.engine.peekConcrete(self.refOf(lhs));
                const b_id = self.engine.peekConcrete(self.refOf(rhs));
                const a_temp = a_id != null and a_id.?.isTemporal();
                const b_temp = b_id != null and b_id.?.isTemporal();
                if (a_temp or b_temp) {
                    if (op == .mul or op == .div) {
                        const int_ref = try self.engine.concrete(.int);
                        if (a_id == .duration) {
                            rhs = (try self.checkAgainst(int_ref, rhs, origin, .expected_numeric_operands, true)) orelse return self.errorNode(origin);
                            if (op == .div and !try check_effect.registerTrapEffect(self, .@"div-by-zero", origin)) return self.errorNode(origin);
                            break :blk try self.engine.concrete(.duration);
                        }
                        if (op == .mul and b_id == .duration) {
                            lhs = (try self.checkAgainst(int_ref, lhs, origin, .expected_numeric_operands, true)) orelse return self.errorNode(origin);
                            break :blk try self.engine.concrete(.duration);
                        }
                    } else if (a_temp and b_temp) {
                        if (temporalArith(op, a_id.?, b_id.?)) |combo| {
                            lhs = (try self.checkAgainst(try self.engine.concrete(combo.lhs), lhs, origin, .expected_numeric_operands, true)) orelse return self.errorNode(origin);
                            rhs = (try self.checkAgainst(try self.engine.concrete(combo.rhs), rhs, origin, .expected_numeric_operands, true)) orelse return self.errorNode(origin);
                            break :blk try self.engine.concrete(combo.result);
                        }
                    }
                    try self.addDiagnostic(.unsupported_binary_operator, origin);
                    return self.errorNode(origin);
                }
                // Division is fractional: operands and result live in decimal or float, so
                // int / int widens to decimal instead of truncating (math.div truncates).
                const operand = try self.engine.fresh(if (op == .div) .fractional else .numeric);
                if (!try self.seedNumericJoin(operand, lhs, rhs, origin)) return self.errorNode(origin);
                lhs = (try self.checkAgainst(operand, lhs, origin, .expected_numeric_operands, true)) orelse return self.errorNode(origin);
                rhs = (try self.checkAgainst(operand, rhs, origin, .expected_numeric_operands, true)) orelse return self.errorNode(origin);
                if (op == .div and !try check_effect.registerTrapEffect(self, .@"div-by-zero", origin)) return self.errorNode(origin);
                break :blk operand;
            },
            .mod => blk: {
                // Modulo is integer-only: both operands and the result are int, and a zero
                // divisor performs the same !div-by-zero effect that / does.
                const int_ref = try self.engine.concrete(.int);
                lhs = (try self.checkAgainst(int_ref, lhs, origin, .expected_numeric_operands, true)) orelse return self.errorNode(origin);
                rhs = (try self.checkAgainst(int_ref, rhs, origin, .expected_numeric_operands, true)) orelse return self.errorNode(origin);
                if (!try check_effect.registerTrapEffect(self, .@"div-by-zero", origin)) return self.errorNode(origin);
                break :blk int_ref;
            },
            .eq => blk: {
                // Equality lifts to the optional level whenever either side is optional, so
                // the scalar side wraps and neither side unwraps: null is a valid comparand.
                const inner = try self.engine.fresh(.equatable);
                if (!try self.seedNumericJoin(inner, lhs, rhs, origin)) return self.errorNode(origin);
                const operand = if (self.isOptional(self.refOf(lhs)) or self.isOptional(self.refOf(rhs)))
                    try self.engine.optionalOf(inner)
                else
                    inner;
                lhs = (try self.checkAgainst(operand, lhs, origin, .unsupported_binary_operator, true)) orelse return self.errorNode(origin);
                rhs = (try self.checkAgainst(operand, rhs, origin, .unsupported_binary_operator, true)) orelse return self.errorNode(origin);
                break :blk self.bool_ref;
            },
            .lt, .le, .gt, .ge => blk: {
                const operand = try self.engine.fresh(.comparable);
                if (!try self.seedNumericJoin(operand, lhs, rhs, origin)) return self.errorNode(origin);
                lhs = (try self.checkAgainst(operand, lhs, origin, .expected_numeric_operands, true)) orelse return self.errorNode(origin);
                rhs = (try self.checkAgainst(operand, rhs, origin, .expected_numeric_operands, true)) orelse return self.errorNode(origin);
                break :blk self.bool_ref;
            },
            .in => blk: {
                // `x in xs`: the list fixes the element type, and the sought value adapts to
                // it as an equality operand would.
                const elem = try self.engine.fresh(.equatable);
                rhs = (try self.checkAgainst(try self.engine.listOf(elem), rhs, origin, .type_mismatch, false)) orelse return self.errorNode(origin);
                lhs = (try self.checkAgainst(elem, lhs, origin, .type_mismatch, true)) orelse return self.errorNode(origin);
                break :blk self.bool_ref;
            },
            else => blk: {
                lhs = (try self.checkAgainst(self.bool_ref, lhs, origin, .expected_bool_operand, true)) orelse return self.errorNode(origin);
                rhs = (try self.checkAgainst(self.bool_ref, rhs, origin, .expected_bool_operand, true)) orelse return self.errorNode(origin);
                break :blk self.bool_ref;
            },
        };

        return self.addTyped(.{ .tag = tag, .a = lhs, .b = rhs }, origin, result);
    }

    /// `lhs or-else rhs` is rhs wherever lhs has no value: lhs is an empty optional, or
    /// evaluating it performs !null (an empty optional used inside it, or a position past the
    /// end of a list). With no !null inside, it is a plain optional default.
    fn checkOrElse(
        self: *Builder,
        lhs_core: core.NodeId,
        rhs_core: core.NodeId,
        origin: Atom,
    ) Error!typed.NodeId {
        const lhs_effects = try self.engine.freshEffects();
        const lhs = blk: {
            const effects_guard = EffectsGuard.begin(self, lhs_effects);
            defer effects_guard.end(self);
            break :blk try self.checkNode(lhs_core);
        };
        const raises_null = (try self.dischargeNull(lhs_effects, origin)) orelse return self.errorNode(origin);
        const rhs = try self.checkNode(rhs_core);
        if (self.isErrorNode(lhs) or self.isErrorNode(rhs)) return self.errorNode(origin);
        if (raises_null) return self.checkOrElseHandled(lhs, rhs, origin);

        const lhs_ref = self.refOf(lhs);
        // A plain default needs an optional on the left.
        const lhs_inner = (try self.orElseOptional(lhs_ref)) orelse {
            try self.addDiagnosticFull(.type_mismatch, origin, .{ .type_pair = .{
                .lhs = try self.engine.resolveFresh(try self.engine.optionalOf(try self.engine.fresh(.none)), .generalize),
                .rhs = try self.engine.resolveFresh(lhs_ref, .generalize),
            } }, null);
            return self.errorNode(origin);
        };

        const rhs_ref = self.refOf(rhs);
        if (self.engine.optionalInner(rhs_ref)) |rhs_inner| {
            if (!try check_match.unifyOrPair(self, lhs_inner, rhs_inner, origin)) return self.errorNode(origin);
            return self.addTyped(.{ .tag = .or_else, .a = lhs, .b = rhs }, origin, try self.engine.optionalOf(lhs_inner));
        }

        if (!try check_match.unifyOrPair(self, lhs_inner, rhs_ref, origin)) return self.errorNode(origin);
        return self.addTyped(.{ .tag = .or_else, .a = lhs, .b = rhs }, origin, lhs_inner);
    }

    /// The value type of an optional `or-else` left side, or null when it is not optional. A
    /// left side not yet known (a column of a row-polymorphic table) becomes optional, so a
    /// generic fn can default an optional column.
    fn orElseOptional(self: *Builder, lhs_ref: infer.Ref) Error!?infer.Ref {
        if (self.engine.optionalInner(lhs_ref)) |inner| return inner;
        if (!self.engine.isUnconstrained(lhs_ref)) return null;
        const inner = try self.engine.fresh(.none);
        if (!try self.tryUnify(lhs_ref, try self.engine.optionalOf(inner))) return null;
        return inner;
    }

    /// Splits !null off the effects lhs performed and forwards the rest to the ambient row;
    /// whether !null was among them, or null on a type error. An effect still unknown (a call
    /// through a parameter) forwards as is, so its !null stays unhandled rather than guessed.
    fn dischargeNull(self: *Builder, effects: infer.Ref, origin: Atom) Error!?bool {
        var fields: std.ArrayList(infer.FieldRef) = .empty;
        defer fields.deinit(self.allocator);
        const tail = (try self.engine.collectRow(effects, &fields)) orelse {
            return if (try check_match.unifyOrPair(self, self.lexical.current_effects, effects, origin)) false else null;
        };
        const null_name = try self.types.internName(self.symbols.name(sym.Symbol.null.value()));
        var raises_null = false;
        var index: usize = 0;
        while (index < fields.items.len) {
            if (fields.items[index].name == null_name) {
                raises_null = true;
                _ = fields.orderedRemove(index);
            } else index += 1;
        }
        const rest_tail = switch (tail) {
            .open => |ref| ref,
            .closed => try self.engine.freshEffectTail(),
        };
        const rest = try self.engine.openRecordOf(fields.items, rest_tail);
        if (!try check_match.unifyOrPair(self, self.lexical.current_effects, rest, origin)) return null;
        return raises_null;
    }

    /// `lhs or-else rhs` where lhs performs !null: a !null handler that aborts to rhs, around
    /// lhs used as a plain value (an optional lhs unwraps, so its own null lands there too).
    fn checkOrElseHandled(self: *Builder, lhs: typed.NodeId, rhs: typed.NodeId, origin: Atom) Error!typed.NodeId {
        const lhs_ref = self.refOf(lhs);
        var value = lhs;
        var value_ref = lhs_ref;
        if (try self.orElseOptional(lhs_ref)) |inner| {
            value = try self.addTyped(.{ .tag = .unwrap_cast, .a = lhs }, origin, inner);
            value_ref = inner;
        }
        var rest = value;
        var result = value_ref;
        var body = rhs;
        const rhs_ref = self.refOf(rhs);
        if (self.engine.optionalInner(rhs_ref)) |rhs_inner| {
            if (!try check_match.unifyOrPair(self, value_ref, rhs_inner, origin)) return self.errorNode(origin);
            result = rhs_ref;
            rest = try self.addTyped(.{ .tag = .wrap_cast, .a = value }, origin, result);
        } else {
            body = (try self.checkAgainst(value_ref, rhs, origin, .type_mismatch, false)) orelse return self.errorNode(origin);
        }

        const handle = self.typed_tree.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.allocator, &.{ sym.Symbol.null.value(), 0, body, rest, 0 });
        const range = try handle.commit(self.allocator);
        try self.zonk_table.handle_payloads.append(self.allocator, .{ .range = range, .ref = self.void_ref, .scope = self.currentDefScope() });
        return self.addTyped(.{ .tag = .handle, .a = range.start, .b = range.len }, origin, result);
    }

    fn checkUnary(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
        const node = self.core_tree.node(node_id);
        const origin = self.core_tree.nodeOrigin(node_id);
        const pre = node.unary();
        const operand = try self.checkNode(pre.operand);

        switch (pre.op) {
            .neg => {
                if (self.engine.peekConcrete(self.refOf(operand)) == .duration) {
                    const dur_ref = try self.engine.concrete(.duration);
                    const id = try self.addTyped(.{ .tag = .neg, .a = operand }, origin, dur_ref);
                    try self.zonk_table.neg_literals.append(self.allocator, id);
                    return id;
                }
                const result = try self.engine.fresh(.numeric);
                const adapted = (try self.checkAgainst(result, operand, origin, .expected_numeric_operands, true)) orelse return self.errorNode(origin);
                const id = try self.addTyped(.{ .tag = .neg, .a = adapted }, origin, result);
                try self.zonk_table.neg_literals.append(self.allocator, id);
                return id;
            },
            .not => {
                const adapted = (try self.checkAgainst(self.bool_ref, operand, origin, .expected_bool_operand, true)) orelse return self.errorNode(origin);
                return self.addTyped(.{ .tag = .not, .a = adapted }, origin, self.bool_ref);
            },
            else => {
                try self.addDiagnostic(.unsupported_unary_operator, origin);
                return self.errorNode(origin);
            },
        }
    }

    fn isBrandableConstructor(self: *const Builder, node_id: core.NodeId) bool {
        const node = self.core_tree.node(node_id);
        return switch (node.tag) {
            .record, .variant, .list, .table => true,
            .apply => self.core_tree.node(node.apply(self.core_tree).callee).tag == .variant,
            else => false,
        };
    }

    /// Checks a sub-expression against an expected type propagated from an enclosing nominal cast.
    /// Raw constructors directly under a nominal expectation unfold one layer and brand in place,
    /// eliminating inner casts in nested/recursive nominal values.
    pub fn checkWithExpected(self: *Builder, node_id: core.NodeId, expected_ref: infer.Ref) Error!typed.NodeId {
        const origin = self.core_tree.nodeOrigin(node_id);
        if (self.engine.nominalId(expected_ref) != null) {
            if (!self.isBrandableConstructor(node_id)) return self.checkNode(node_id);
            const body_ref = (self.engine.unfoldNominal(expected_ref) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            }) orelse return self.checkNode(node_id);
            const inner = try self.checkConstructorWithExpected(node_id, body_ref);
            if (self.isErrorNode(inner)) return self.errorNode(origin);
            if (try self.tryUnify(self.refOf(inner), body_ref)) {
                return self.addTyped(.{ .tag = .brand_cast, .a = inner }, origin, expected_ref);
            }
            return inner;
        }
        if (self.engine.optionalInner(expected_ref)) |inner| {
            return self.checkWithExpected(node_id, inner);
        }
        return self.checkConstructorWithExpected(node_id, expected_ref);
    }

    /// Propagates structural expectations into raw constructor children without crossing an extra
    /// nominal layer on `node_id` itself.
    fn checkConstructorWithExpected(self: *Builder, node_id: core.NodeId, expected_ref: infer.Ref) Error!typed.NodeId {
        const node = self.core_tree.node(node_id);
        const origin = self.core_tree.nodeOrigin(node_id);
        return switch (node.tag) {
            .record => check_projection.checkRecordFieldsWithExpected(self, node_id, .record, expected_ref),
            .list => self.checkListWithExpected(node_id, self.engine.listElem(expected_ref)),
            .apply => blk: {
                const parts = node.apply(self.core_tree);
                const callee = self.core_tree.node(parts.callee);
                if (callee.tag == .variant) {
                    break :blk self.checkVariantApplyExpected(origin, callee, parts.args, expected_ref);
                }
                break :blk self.checkNode(node_id);
            },
            else => self.checkNode(node_id),
        };
    }

    /// Evaluates a cast to a target type: brands/unbrands nominals symmetrically, unifies when
    /// it can, coerces when optional/view/numeric widening allows it, and errors otherwise.
    fn checkCast(self: *Builder, value_node: core.NodeId, target_ref: infer.Ref, origin: Atom) Error!typed.NodeId {
        // A written type over a read is the read's own type: the columns are the ones it names,
        // never a row guessed from the data and matched afterwards.
        if (check_effect.readVerbAt(self, value_node)) |verb| return check_effect.checkTypedRead(self, verb, value_node, target_ref, origin);

        // A cast to a nominal (plain or parameterized) unfolds one layer and brands the result.
        // Raw constructors receive the unfolded body bidirectionally so nested nominal values
        // do not need inner casts.
        if (self.engine.nominalId(target_ref)) |target_nominal| {
            const unfolded = self.engine.unfoldNominal(target_ref) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            const value = if (unfolded != null and self.isBrandableConstructor(value_node))
                try self.checkConstructorWithExpected(value_node, unfolded.?)
            else
                try self.checkNode(value_node);
            const value_ref = self.refOf(value);
            if (self.isBlocked(value_ref)) return self.errorNode(origin);
            if (self.engine.nominalId(value_ref) == target_nominal) {
                if (try self.tryUnify(value_ref, target_ref)) return value;
            }
            if (unfolded) |body_ref| {
                if (try self.tryUnify(value_ref, body_ref)) {
                    return self.addTyped(.{ .tag = .brand_cast, .a = value }, origin, target_ref);
                }
            }
            const actual = try self.engine.resolveFresh(value_ref, .generalize);
            const target = try self.engine.resolveFresh(target_ref, .generalize);
            try self.addDiagnosticFull(.invalid_cast, origin, .{ .type_pair = .{ .lhs = actual, .rhs = target } }, null);
            return self.errorNode(origin);
        }

        const value = try self.checkNode(value_node);
        const value_ref = self.refOf(value);
        if (self.isBlocked(value_ref)) return self.errorNode(origin);

        // A cast to widget brands a spec record: the value must be a record with a default
        // field (the element every read resumes); the brand wraps the record's own row so the
        // committed value keeps its layout for the payload unwrap.
        if (self.engine.widgetRow(target_ref)) |row_ref| {
            const default_name = try self.types.internName("default");
            const shape = try self.engine.openRecordOf(
                &.{.{ .name = default_name, .ref = try self.engine.fresh(.none) }},
                try self.engine.fresh(.none),
            );
            if (try self.tryUnify(value_ref, shape) and try self.tryUnify(row_ref, value_ref)) {
                return self.addTyped(.{ .tag = .brand_cast, .a = value }, origin, target_ref);
            }
            const actual = try self.engine.resolveFresh(value_ref, .generalize);
            const target = try self.engine.resolveFresh(target_ref, .generalize);
            try self.addDiagnosticFull(.invalid_cast, origin, .{ .type_pair = .{ .lhs = actual, .rhs = target } }, null);
            return self.errorNode(origin);
        }
        self.engine.unify(value_ref, target_ref) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Mismatch, error.Constraint, error.Arity => {
                // Symmetric nominal unbranding: casting a nominal value to its structural body
                // unfolds one layer.
                if (self.engine.nominalId(value_ref) != null) {
                    const unfolded = self.engine.unfoldNominal(value_ref) catch |uerr| switch (uerr) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => null,
                    };
                    if (unfolded) |body_ref| {
                        if (try self.tryUnify(body_ref, target_ref)) {
                            return self.addTyped(.{ .tag = .brand_cast, .a = value }, origin, target_ref);
                        }
                    }
                }
                if (try self.coerceView(target_ref, value, origin)) |adapted| {
                    return adapted;
                }
                if (try self.coerceOptional(target_ref, value, origin, true)) |adapted| {
                    return adapted;
                }
                const actual = try self.engine.resolveFresh(value_ref, .generalize);
                const target = try self.engine.resolveFresh(target_ref, .generalize);
                const numeric_cast = (actual == .int and (target == .float or target == .decimal)) or
                    (actual == .decimal and target == .float) or
                    (actual == .float and target == .decimal);
                if (numeric_cast) {
                    return self.addTyped(.{ .tag = .widen_cast, .a = value }, origin, target_ref);
                }
                // A string refined to email/url: validate a literal at compile time, then brand
                // (the runtime value is the same StringObject).
                if (actual == .string and (target == .email or target == .url)) {
                    if (!try check_type.validateRefined(self, target, value_node, origin)) return self.errorNode(origin);
                    return self.addTyped(.{ .tag = .brand_cast, .a = value }, origin, target_ref);
                }
                try self.addDiagnosticFull(
                    .invalid_cast,
                    origin,
                    .{ .type_pair = .{ .lhs = actual, .rhs = target } },
                    null,
                );
                return self.errorNode(origin);
            },
        };
        return value;
    }

    // Type expressions and annotations: check_type.zig.

    // If, functions, match and patterns: check_match.zig.

    fn checkVariant(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
        const node = self.core_tree.node(node_id);
        const origin = self.core_tree.nodeOrigin(node_id);
        const tag_name = try self.types.internName(self.symbols.name(node.nameRef()));
        const tail = try self.engine.fresh(.none);
        const variant_ref = try self.engine.variantOf(
            &.{.{ .name = tag_name, .ref = try self.engine.concrete(.void) }},
            tail,
        );
        return self.addTyped(.{ .tag = .variant, .a = typed.missing_node, .b = tag_name }, origin, variant_ref);
    }

    fn checkVariantApply(self: *Builder, origin: Atom, callee: core.Node, args: []const core.NodeId) Error!typed.NodeId {
        return self.checkVariantApplyExpected(origin, callee, args, null);
    }

    fn checkVariantApplyExpected(
        self: *Builder,
        origin: Atom,
        callee: core.Node,
        args: []const core.NodeId,
        expected_variant: ?infer.Ref,
    ) Error!typed.NodeId {
        const tag_name = try self.types.internName(self.symbols.name(callee.nameRef()));
        if (args.len != 1) {
            try self.addDiagnostic(.arity_mismatch, origin);
            return self.errorNode(origin);
        }
        var payload_expected: ?infer.Ref = null;
        if (expected_variant) |variant_ref| {
            var arms: std.ArrayList(infer.FieldRef) = .empty;
            defer arms.deinit(self.allocator);
            if ((try self.engine.collectRowOf(.variant, variant_ref, &arms)) != null) {
                for (arms.items) |arm| {
                    if (arm.name == tag_name) {
                        payload_expected = arm.ref;
                        break;
                    }
                }
            }
        }
        const payload = if (payload_expected) |exp|
            try self.checkWithExpected(args[0], exp)
        else
            try self.checkNode(args[0]);
        const tail = try self.engine.fresh(.none);
        const variant_ref = try self.engine.variantOf(
            &.{.{ .name = tag_name, .ref = self.refOf(payload) }},
            tail,
        );
        return self.addTyped(.{ .tag = .variant, .a = payload, .b = tag_name }, origin, variant_ref);
    }

    /// A call with more arguments than a curried callee takes reads as applying its result,
    /// which needs parentheses (`(f a) b`, `x |> (f a)`); say so instead of a bare arity error.
    fn callArityCode(self: *Builder, callee_ref: infer.Ref, arg_count: usize) Error!diagnostic.Code {
        const shape = (self.engine.funcArityAndResult(callee_ref)) orelse return .arity_mismatch;
        if (shape.params >= arg_count) return .arity_mismatch;
        if ((self.engine.funcArityAndResult(shape.ret)) == null) return .arity_mismatch;
        return .extra_arguments_to_returned_function;
    }

    fn checkApply(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
        const node = self.core_tree.node(node_id);
        const origin = self.core_tree.nodeOrigin(node_id);
        const parts = node.apply(self.core_tree);
        const callee_node = self.core_tree.node(parts.callee);

        if (check_effect.stdVerb(self, callee_node, parts.args.len)) |verb| return switch (verb) {
            .table_insert => check_effect.checkTableMutation(self, origin, parts.args, .insert),
            .table_delete => check_effect.checkTableMutation(self, origin, parts.args, .delete),
            .table_update => check_effect.checkTableMutation(self, origin, parts.args, .update),
            .table_selection => check_effect.checkTableSelection(self, origin, parts.args),
            .table_of => check_effect.checkTableOf(self, origin, parts.args),
            .files_list => check_effect.checkListFiles(self, origin, parts.args),
            .files_search => check_effect.checkFilesSearch(self, origin, parts.args),
            .read_table => check_effect.checkReadTable(self, origin, parts.args),
            .parse_table => check_effect.checkParseTable(self, origin, parts.args),
            .concat_all => check_effect.checkConcatAll(self, origin, parts.args[0]),
            .write_file => check_effect.checkWriteFile(self, origin, parts.args),
            .task => check_effect.checkTask(self, origin, parts.args),
            .print => check_effect.checkPrint(self, origin, parts.args),
            .ui_reset => check_effect.checkUiReset(self, origin, parts.args),
        };

        var is_cast = false;
        var target_ref: ?infer.Ref = null;
        if (callee_node.tag == .type_expr) {
            is_cast = true;
            target_ref = try check_type.annotationRef(self, callee_node.typeExpr());
        } else if (callee_node.tag == .name_ref and self.localRef(callee_node.nameRef()) == null) {
            const name_sym = callee_node.nameRef();
            if (self.resolver.type_bindings.get(name_sym)) |type_id| {
                is_cast = true;
                target_ref = try self.engine.concrete(type_id);
            } else if (self.resolver.bindings.get(name_sym)) |binding| switch (binding) {
                .local_def => |info| {
                    if (self.core_tree.node(self.core_tree.node(info.binding).binding().value).tag == .type_expr) {
                        _ = try self.resolveBinding(name_sym, origin);
                        if (self.resolver.type_bindings.get(name_sym)) |type_id| {
                            is_cast = true;
                            target_ref = try self.engine.concrete(type_id);
                        }
                    }
                },
                .module_ref => {},
            };
        }

        if (is_cast) {
            if (parts.args.len != 1) {
                try self.addDiagnostic(.arity_mismatch, origin);
                return self.errorNode(origin);
            }
            return self.checkCast(parts.args[0], target_ref.?, origin);
        }
        if (callee_node.tag == .effect) {
            return check_effect.checkPerform(self, origin, callee_node.effect(), parts.args);
        }
        if (callee_node.tag == .variant) {
            return self.checkVariantApply(origin, callee_node, parts.args);
        }
        if (callee_node.tag == .name_ref) {
            if (check_effect.resumeLocal(self, callee_node.nameRef())) |local| {
                if (local.fn_depth != self.lexical.fn_depth) {
                    try self.addDiagnostic(.invalid_resume, origin);
                    return self.errorNode(origin);
                }
                return check_effect.checkResume(self, origin, local, parts.args);
            }
        }
        const callee = try self.checkNode(parts.callee);
        if (callee == typed.missing_node or self.isBlocked(self.refOf(callee))) {
            for (parts.args) |arg| _ = try self.checkNode(arg);
            return self.errorNode(origin);
        }

        // First-class `:(face T)` value applied directly or via pipe (`usd x`, `x |> usd`,
        // `toggle false`, `percent1 |> ratio-slider`).
        if (self.engine.faceInner(self.refOf(callee)) != null) {
            if (parts.args.len != 1) {
                try self.addDiagnostic(.arity_mismatch, origin);
                return self.errorNode(origin);
            }
            const arg = try self.checkNode(parts.args[0]);
            if (self.isErrorNode(arg)) return self.errorNode(origin);
            return check_projection.applyFaceToArg(self, callee, arg, origin);
        }

        // Piped call to a Face-returning function (`x |> format.money "USD"`,
        // `pct |> slider 0 1 0.01`, `format.percent 1 |> slider 0 1 0.01`, or user fn
        // `fn ... -> (face T)`): pipe desugaring splices the target into `args[0]`.
        if (self.engine.funcReturnFace(self.refOf(callee)) != null) {
            if (self.engine.funcParamRefs(self.refOf(callee))) |params| {
                if (parts.args.len == params.len + 1) {
                    const target = try self.checkNode(parts.args[0]);
                    const face_node = try self.checkApplyCheckedCallee(callee, parts.args[1..], origin, false);
                    if (self.isErrorNode(target) or self.isErrorNode(face_node)) return self.errorNode(origin);
                    return check_projection.applyFaceToArg(self, face_node, target, origin);
                }
            }
        }

        return self.checkApplyCheckedCallee(callee, parts.args, origin, self.isInlineMatcher(parts.callee));
    }

    /// True when a call's callee is an inline pattern matcher (`x |> (fn 'a -> ... fn 'b -> ...)`
    /// or `x |> (fn {a b} -> ...)`), which acts as a destructuring eliminator over nominal values.
    fn isInlineMatcher(self: *const Builder, callee_id: core.NodeId) bool {
        const node = self.core_tree.node(callee_id);
        if (node.tag == .multi_fn) return true;
        if (node.tag == .@"fn") {
            for (node.func(self.core_tree).params) |param_id| {
                if (self.core_tree.node(param_id).tag != .bind_pattern) return true;
            }
        }
        return false;
    }

    fn isLambdaCoreNode(self: *const Builder, node_id: core.NodeId) bool {
        const tag = self.core_tree.node(node_id).tag;
        return tag == .@"fn" or tag == .multi_fn;
    }

    fn checkLambdaWithExpected(
        self: *Builder,
        node_id: core.NodeId,
        expected_params: ?[]const infer.Ref,
    ) Error!typed.NodeId {
        return switch (self.core_tree.node(node_id).tag) {
            .@"fn" => check_match.checkFnExpected(self, node_id, expected_params),
            .multi_fn => check_match.checkMultiFnExpected(self, node_id, expected_params),
            else => self.checkNode(node_id),
        };
    }

    fn checkCallArg(
        self: *Builder,
        arg: core.NodeId,
        absorb: bool,
        expected_param: ?infer.Ref,
    ) Error!typed.NodeId {
        if (absorb) return check_effect.absorbTaskArg(self, arg);
        if (expected_param) |exp| {
            if (self.isBrandableConstructor(arg)) {
                return self.checkWithExpected(arg, exp);
            }
        }
        return self.checkNode(arg);
    }

    fn checkApplyCheckedCallee(
        self: *Builder,
        callee: typed.NodeId,
        args: []const core.NodeId,
        origin: Atom,
        is_inline_matcher: bool,
    ) Error!typed.NodeId {
        var children: std.ArrayList(typed.NodeId) = .empty;
        defer children.deinit(self.allocator);
        try children.append(self.allocator, callee);

        var arg_refs: std.ArrayList(infer.Ref) = .empty;
        defer arg_refs.deinit(self.allocator);

        var blocked = callee == typed.missing_node or self.isBlocked(self.refOf(callee));
        // Task-expectation per argument is decided up front: funcParamRefs returns a slice into
        // the engine's param store, which reallocates as argument checking grows the graph.
        var absorb_args: std.ArrayList(bool) = .empty;
        defer absorb_args.deinit(self.allocator);
        var callee_params: std.ArrayList(infer.Ref) = .empty;
        defer callee_params.deinit(self.allocator);
        if (callee != typed.missing_node) {
            if (self.engine.funcParamRefs(self.refOf(callee))) |params| {
                try callee_params.appendSlice(self.allocator, params);
                for (params) |param| {
                    try absorb_args.append(self.allocator, check_effect.refExpectsTask(self, param));
                }
            }
        }

        // When calling a known function with inline lambda arguments (e.g. `list.fold ds (fn acc d -> ...) 0`),
        // check non-lambda arguments first and propagate instantiated nominal parameter types into the lambdas.
        var has_deferred_lambda = false;
        if (!blocked and callee_params.items.len == args.len) {
            for (args, 0..) |arg, idx| {
                const absorb = idx < absorb_args.items.len and absorb_args.items[idx];
                if (!absorb and self.isLambdaCoreNode(arg)) {
                    has_deferred_lambda = true;
                    break;
                }
            }
        }

        if (has_deferred_lambda) {
            const checked_args = try self.allocator.alloc(typed.NodeId, args.len);
            defer self.allocator.free(checked_args);
            @memset(checked_args, typed.missing_node);

            var non_lambda_params: std.ArrayList(infer.Ref) = .empty;
            defer non_lambda_params.deinit(self.allocator);
            var non_lambda_refs: std.ArrayList(infer.Ref) = .empty;
            defer non_lambda_refs.deinit(self.allocator);

            for (args, 0..) |arg, index| {
                const absorb = index < absorb_args.items.len and absorb_args.items[index];
                if (!absorb and self.isLambdaCoreNode(arg)) continue;
                const checked = try self.checkCallArg(arg, absorb, callee_params.items[index]);
                checked_args[index] = checked;
                if (self.isErrorNode(checked)) {
                    blocked = true;
                    continue;
                }
                try non_lambda_params.append(self.allocator, callee_params.items[index]);
                try non_lambda_refs.append(self.allocator, self.refOf(checked));
            }
            if (!blocked and non_lambda_params.items.len > 0) {
                if (!try self.seedCallNumericJoins(non_lambda_params.items, non_lambda_refs.items, origin)) {
                    return self.errorNode(origin);
                }
                for (non_lambda_params.items, non_lambda_refs.items) |param, ref| {
                    _ = try self.tryUnify(param, ref);
                }
            }

            for (args, 0..) |arg, index| {
                const absorb = index < absorb_args.items.len and absorb_args.items[index];
                if (absorb or !self.isLambdaCoreNode(arg)) continue;
                var expected_fn_params: std.ArrayList(infer.Ref) = .empty;
                defer expected_fn_params.deinit(self.allocator);
                if (!blocked) {
                    if (self.engine.funcParamRefs(callee_params.items[index])) |fn_params| {
                        try expected_fn_params.appendSlice(self.allocator, fn_params);
                    }
                }
                const checked = try self.checkLambdaWithExpected(
                    arg,
                    if (expected_fn_params.items.len > 0) expected_fn_params.items else null,
                );
                checked_args[index] = checked;
                if (self.isErrorNode(checked)) blocked = true;
            }

            for (checked_args) |checked| {
                try children.append(self.allocator, checked);
                if (!self.isErrorNode(checked)) {
                    try arg_refs.append(self.allocator, self.refOf(checked));
                }
            }
        } else {
            const has_expected_params = !blocked and callee_params.items.len == args.len;
            for (args, 0..) |arg, index| {
                const absorb = index < absorb_args.items.len and absorb_args.items[index];
                const expected_param: ?infer.Ref = if (has_expected_params) callee_params.items[index] else null;
                const checked = try self.checkCallArg(arg, absorb, expected_param);
                try children.append(self.allocator, checked);
                if (self.isErrorNode(checked)) {
                    blocked = true;
                    continue;
                }
                try arg_refs.append(self.allocator, self.refOf(checked));
            }
        }
        if (blocked) return self.errorNode(origin);

        // Coerce optional and numeric argument mismatches against a known callee shape;
        // failures fall through to the whole-shape unification below for its diagnostics.
        if (self.engine.funcParamRefs(self.refOf(callee))) |params| {
            if (params.len == arg_refs.items.len) {
                var param_copy: std.ArrayList(infer.Ref) = .empty;
                defer param_copy.deinit(self.allocator);
                try param_copy.appendSlice(self.allocator, params);
                if (!try self.seedCallNumericJoins(param_copy.items, arg_refs.items, origin)) {
                    return self.errorNode(origin);
                }
                for (param_copy.items, 0..) |param, index| {
                    if (try self.tryUnify(param, arg_refs.items[index])) continue;
                    // Inline pattern matchers eliminate a nominal value by unfolding one layer.
                    if (is_inline_matcher and self.engine.nominalId(arg_refs.items[index]) != null) {
                        const unfolded = self.engine.unfoldNominal(arg_refs.items[index]) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => null,
                        };
                        if (unfolded) |body_ref| {
                            if (try self.tryUnify(param, body_ref)) {
                                const arg_node = children.items[index + 1];
                                const unbranded = try self.addTyped(.{ .tag = .brand_cast, .a = arg_node }, self.typed_tree.nodeOrigin(arg_node), body_ref);
                                children.items[index + 1] = unbranded;
                                arg_refs.items[index] = body_ref;
                                continue;
                            }
                        }
                    }
                    const adapted = (try self.tryCoerce(param, children.items[index + 1], origin, .wrap_and_unwrap)) orelse continue;
                    if (self.isErrorNode(adapted)) return self.errorNode(origin);
                    children.items[index + 1] = adapted;
                    arg_refs.items[index] = self.refOf(adapted);
                }
            }
        }

        const result = try self.engine.fresh(.none);
        const call_shape = try self.engine.funcWith(arg_refs.items, result, self.lexical.current_effects);
        self.engine.unify(self.refOf(callee), call_shape) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Arity => {
                try self.addDiagnostic(try self.callArityCode(self.refOf(callee), arg_refs.items.len), origin);
                return self.errorNode(origin);
            },
            error.Mismatch, error.Constraint => {
                try self.addDiagnosticFull(.type_mismatch, origin, .{ .type_pair = .{
                    .lhs = try self.engine.resolveFresh(self.refOf(callee), .generalize),
                    .rhs = try self.engine.resolveFresh(call_shape, .generalize),
                } }, null);
                return self.errorNode(origin);
            },
        };

        if (check_projection.nativeColumnPresentationConstructor(self, callee)) |constructor| {
            return check_projection.buildFaceValue(
                self,
                constructor,
                children.items[1..],
                result,
                origin,
            );
        }

        // `input` places a state or named source control in a view without a label.
        // The lowering builds the placement from the control's cell, never from its value.
        if (children.items.len == 2 and check_projection.isNativeNamed(self, callee, "input")) {
            if (check_projection.controlReadSymbol(self, children.items[1]) == null) {
                try self.addDiagnostic(.input_needs_control, origin);
                return self.errorNode(origin);
            }
        }
        // `field` places a state or named source control in a view with a label.
        if (children.items.len == 3 and check_projection.isNativeNamed(self, callee, "field")) {
            if (check_projection.controlReadSymbol(self, children.items[2]) == null) {
                try self.addDiagnostic(.field_needs_control, origin);
                return self.errorNode(origin);
            }
        }
        const handle = self.typed_tree.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.allocator, children.items[1..]);
        const range = try handle.commit(self.allocator);
        return self.addTyped(.{ .tag = .apply, .a = callee, .b = range.start, .c = range.len }, origin, result);
    }

    /// Evaluates to a first-class type value. A direct reference to a def reports the def's
    /// generalized signature; any other expression reports its evaluation type, with
    /// residual constrained variables defaulted exactly as evaluating it here would.
    fn checkTypeOf(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
        const node = self.core_tree.node(node_id);
        const origin = self.core_tree.nodeOrigin(node_id);
        const value = try self.checkNode(node.typeOf());
        var ty: typed.TypeId = .none;
        if (value != typed.missing_node) {
            ty = try self.engine.resolveFresh(self.refOf(value), .default);
            const value_node = self.typed_tree.node(value);
            if (value_node.tag == .native_ref) {
                // A native is a generalized scheme like a def: report it generalized (so a seq/
                // num var shows as seq/num), not defaulted.
                ty = self.env.native_schemes[value_node.nativeId()];
            } else {
                const operand = self.core_tree.node(node.typeOf());
                if (operand.tag == .name_ref and self.localRef(operand.nameRef()) == null) {
                    if (self.resolver.checked_defs.get(operand.nameRef())) |def| {
                        if (def.ty != .none) ty = def.ty;
                    }
                }
            }
            ty = try self.types.observable(ty);
        }
        return self.addTyped(
            typed.literalNode(@backingInt(ty)),
            origin,
            try self.engine.concrete(.type),
        );
    }

    pub const OptionalCoercion = enum { none, wrap_only, wrap_and_unwrap };

    /// Tries the implicit coercion ladder (optional, numeric widening, view absorption) after
    /// direct unification fails.
    pub fn tryCoerce(
        self: *Builder,
        expected: infer.Ref,
        operand: typed.NodeId,
        origin: Atom,
        optional: OptionalCoercion,
    ) Error!?typed.NodeId {
        if (optional != .none) {
            if (try self.coerceOptional(expected, operand, origin, optional == .wrap_and_unwrap)) |adapted| return adapted;
        }
        if (try self.coerceNumeric(expected, operand, origin)) |adapted| return adapted;
        return self.coerceView(expected, operand, origin);
    }

    /// Checks an operand against an expectation, returning the node to use in its place, or
    /// null when blocked or diagnosed. When coerce is set, an optional mismatch is bridged
    /// rather than reported: a T where T? is expected wraps, and a T? where T is expected
    /// unwraps (performing !null). Operands already resolved to none stay silent.
    pub fn checkAgainst(
        self: *Builder,
        expected: infer.Ref,
        operand: typed.NodeId,
        origin: Atom,
        constraint_code: diagnostic.Code,
        coerce: bool,
    ) Error!?typed.NodeId {
        const actual = self.refOf(operand);
        if (self.isBlocked(actual)) return null;
        self.engine.unify(expected, actual) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                const mode: OptionalCoercion = if (coerce) .wrap_and_unwrap else .none;
                if (try self.tryCoerce(expected, operand, origin, mode)) |adapted| return adapted;
                try self.diagnoseUnify(err, expected, actual, origin, constraint_code);
                return null;
            },
        };
        return operand;
    }

    /// Reports a unification failure: a constraint failure blames the operand's type, any
    /// other mismatch reports the expected/actual pair. An exact decimal meeting an
    /// approximate float is the one numeric mix promotion refuses to bridge, so that pair
    /// reports its own code pointing at the explicit casts.
    pub fn diagnoseUnify(
        self: *Builder,
        err: infer.UnifyError,
        expected: infer.Ref,
        actual: infer.Ref,
        origin: Atom,
        constraint_code: diagnostic.Code,
    ) Error!void {
        switch (err) {
            error.OutOfMemory => unreachable,
            error.Constraint => try self.addDiagnosticFull(
                constraint_code,
                origin,
                .{ .ty = try self.engine.resolveFresh(actual, .generalize) },
                null,
            ),
            error.Mismatch, error.Arity => {
                const lhs = try self.engine.resolveFresh(expected, .generalize);
                const rhs = try self.engine.resolveFresh(actual, .generalize);
                if (check_match.hasDataColumns(self, lhs) or check_match.hasDataColumns(self, rhs)) return self.addDiagnostic(.untyped_columns, origin);
                const code: diagnostic.Code = if (isExactnessMix(lhs, rhs)) .mixed_exactness else .type_mismatch;
                try self.addDiagnosticFull(code, origin, .{ .type_pair = .{ .lhs = lhs, .rhs = rhs } }, null);
            },
        }
    }

    /// Attempts an optional coercion of the operand toward the expectation; null when
    /// neither direction applies. The unwrap direction adds !null to the ambient effects.
    fn coerceOptional(
        self: *Builder,
        expected: infer.Ref,
        operand: typed.NodeId,
        origin: Atom,
        allow_unwrap: bool,
    ) Error!?typed.NodeId {
        const actual = self.refOf(operand);
        if (self.engine.optionalInner(expected)) |inner| {
            // Widen optional ints in place (int? -> decimal? / float?) without double-wrapping;
            // other optional-to-optional cases (e.g. int? -> int??) fall through to wrap.
            if (self.engine.optionalInner(actual)) |actual_inner| {
                if (self.engine.peekConcrete(actual_inner) == .int) {
                    const target = self.engine.peekConcrete(inner);
                    if (target == .decimal or target == .float) {
                        return try self.addTyped(.{ .tag = .widen_cast, .a = operand }, origin, expected);
                    }
                }
            }
            // The value may need widening or view coercion first: int -> decimal?, string -> view?.
            const value = if (try self.tryUnify(inner, actual))
                operand
            else
                (try self.tryCoerce(inner, operand, origin, .none)) orelse return null;
            return try self.addTyped(.{ .tag = .wrap_cast, .a = value }, origin, expected);
        }
        if (allow_unwrap) if (self.engine.optionalInner(actual)) |inner| {
            if (try self.tryUnify(expected, inner)) {
                if (!try check_effect.registerTrapEffect(self, .null, origin)) return try self.errorNode(origin);
                return try self.addTyped(.{ .tag = .unwrap_cast, .a = operand }, origin, inner);
            }
            // Also allow numeric widening after unwrap (int? -> decimal / float).
            if (self.engine.peekConcrete(inner) == .int) {
                const unwrapped = try self.addTyped(.{ .tag = .unwrap_cast, .a = operand }, origin, inner);
                if (try self.coerceNumeric(expected, unwrapped, origin)) |widened| {
                    if (!try check_effect.registerTrapEffect(self, .null, origin)) return try self.errorNode(origin);
                    return widened;
                }
            }
        };
        return null;
    }

    /// Attempts a value-preserving numeric widening of an int operand toward the
    /// expectation: an expected decimal or float accepts an int, and a fractional
    /// variable (what division expects) settles to decimal to accept one. Lossy
    /// directions never widen implicitly, so decimal and float only mix through an
    /// explicit cast.
    pub fn coerceNumeric(
        self: *Builder,
        expected: infer.Ref,
        operand: typed.NodeId,
        origin: Atom,
    ) Error!?typed.NodeId {
        if (self.engine.peekConcrete(self.refOf(operand)) != .int) return null;
        const target = self.engine.peekConcrete(expected) orelse blk: {
            if (!self.engine.peekFractional(expected)) return null;
            if (!try self.tryUnify(expected, try self.engine.concrete(.decimal))) return null;
            break :blk .decimal;
        };
        if (target != .decimal and target != .float) return null;
        return try self.addTyped(.{ .tag = .widen_cast, .a = operand }, origin, expected);
    }

    /// Coerces a value to an expected `:view`: strings retype in place (a string leaf is a valid
    /// view at runtime), charts and tables wrap as value leaves, and lists of views or tables
    /// become a single-column container.
    pub fn coerceView(
        self: *Builder,
        expected: infer.Ref,
        operand: typed.NodeId,
        origin: Atom,
    ) Error!?typed.NodeId {
        if (try self.coerceViewList(expected, operand, origin)) |adapted| return adapted;
        if (self.engine.peekConcrete(expected) != .view) return null;
        const actual = self.refOf(operand);
        if (self.engine.peekConcrete(actual)) |id| {
            switch (id) {
                .string, .email, .url => return try self.addTyped(.{ .tag = .brand_cast, .a = operand }, origin, expected),
                .chart => return try self.addTyped(.{ .tag = .view_wrap, .a = operand }, origin, expected),
                else => {},
            }
        }
        if (self.engine.listElem(actual)) |elem| {
            // A list of tables stacks them, like a list of views.
            if ((try self.tableRowOf(elem)) != null) {
                return try self.addTyped(.{ .tag = .view_wrap, .a = operand }, origin, expected);
            }
            if (self.engine.peekConcrete(elem)) |elem_id| {
                switch (elem_id) {
                    .view, .string, .email, .url => {
                        return try self.addTyped(.{ .tag = .view_wrap, .a = operand }, origin, expected);
                    },
                    else => return null,
                }
            }
            if (!try self.tryUnify(elem, try self.engine.concrete(.view))) return null;
            return try self.addTyped(.{ .tag = .view_wrap, .a = operand }, origin, expected);
        }
        if ((try self.tableRowOf(actual)) != null) {
            return try self.addTyped(.{ .tag = .view_wrap, .a = operand }, origin, expected);
        }
        return null;
    }

    /// Coerces a list toward an expected `[view]`, the boundary a container parameter draws:
    /// a list of text retypes in place (a string leaf is a valid view at runtime), and a list
    /// of tables converts to a list of table leaves.
    fn coerceViewList(
        self: *Builder,
        expected: infer.Ref,
        operand: typed.NodeId,
        origin: Atom,
    ) Error!?typed.NodeId {
        const expected_elem = (self.engine.listElem(expected)) orelse return null;
        if (self.engine.peekConcrete(expected_elem) != .view) return null;
        const actual = self.refOf(operand);
        const elem = (self.engine.listElem(actual)) orelse return null;
        if ((try self.tableRowOf(elem)) != null) {
            return try self.addTyped(.{ .tag = .view_wrap, .a = operand }, origin, expected);
        }
        const elem_id = self.engine.peekConcrete(elem) orelse return null;
        switch (elem_id) {
            .string, .email, .url => return try self.addTyped(.{ .tag = .brand_cast, .a = operand }, origin, expected),
            else => return null,
        }
    }

    /// Pre-seeds shared unbound parameter variables when a call mixes numeric types
    /// (e.g. `int` and `decimal` to `fn num num -> num`), so `int` widens symmetrically
    /// regardless of argument order. A `decimal` meeting a `float` on the same variable is
    /// diagnosed as `.mixed_exactness`.
    fn seedCallNumericJoins(
        self: *Builder,
        params: []const infer.Ref,
        arg_refs: []const infer.Ref,
        origin: Atom,
    ) Error!bool {
        for (params, 0..) |param, i| {
            const info = self.engine.peekUnbound(param) orelse continue;
            var seen = false;
            for (params[0..i]) |prev| {
                if (self.engine.peekUnbound(prev)) |prev_info| {
                    if (prev_info.root == info.root) {
                        seen = true;
                        break;
                    }
                }
            }
            if (seen) continue;

            var join: ?typed.TypeId = null;
            var widened = false;
            var non_numeric = false;
            for (params[i..], arg_refs[i..]) |other_param, arg_ref| {
                const elem_match = if (self.engine.peekUnbound(other_param)) |other|
                    if (other.root == info.root) arg_ref else null
                else if (self.engine.listElem(other_param)) |p_elem|
                    if (self.engine.peekUnbound(p_elem)) |other|
                        if (other.root == info.root) self.engine.listElem(arg_ref) else null
                    else
                        null
                else
                    null;
                const matched_arg = elem_match orelse continue;
                const concrete = self.engine.peekConcrete(self.engine.optionalInner(matched_arg) orelse matched_arg) orelse continue;
                if (concrete != .int and concrete != .decimal and concrete != .float) {
                    non_numeric = true;
                    break;
                }
                if (join) |prev| {
                    if (isExactnessMix(prev, concrete)) {
                        try self.addDiagnosticFull(.mixed_exactness, origin, .{ .type_pair = .{ .lhs = prev, .rhs = concrete } }, null);
                        return false;
                    }
                    if (numericJoin(prev, concrete)) |wider| {
                        join = wider;
                        widened = true;
                    }
                } else {
                    join = concrete;
                }
            }
            if (non_numeric or !widened) continue;
            const wider = join.?;
            if (!self.types.entails(info.constraint, wider)) continue;
            _ = try self.tryUnify(info.root, try self.engine.concrete(wider));
        }
        return true;
    }

    /// Seeds a binary operator's shared operand variable with the value-preserving join
    /// of the two operand types when both are already concrete, so an int meets a decimal
    /// or float the same way on either side. A decimal meeting a float has no implicit
    /// join: that mix is diagnosed here and returns false.
    fn seedNumericJoin(
        self: *Builder,
        operand: infer.Ref,
        lhs: typed.NodeId,
        rhs: typed.NodeId,
        origin: Atom,
    ) Error!bool {
        const a = self.engine.peekConcrete(self.refOf(lhs)) orelse return true;
        const b = self.engine.peekConcrete(self.refOf(rhs)) orelse return true;
        if (isExactnessMix(a, b)) {
            try self.addDiagnosticFull(.mixed_exactness, origin, .{ .type_pair = .{ .lhs = a, .rhs = b } }, null);
            return false;
        }
        if (numericJoin(a, b)) |join| _ = try self.tryUnify(operand, try self.engine.concrete(join));
        return true;
    }

    pub fn tryUnify(self: *Builder, a: infer.Ref, b: infer.Ref) Error!bool {
        return self.engine.tryUnify(a, b);
    }

    pub fn isBlocked(self: *Builder, ref: infer.Ref) bool {
        const concrete = self.engine.peekConcrete(ref);
        return concrete == .none or concrete == .err;
    }

    fn isOptional(self: *Builder, ref: infer.Ref) bool {
        return self.engine.optionalInner(ref) != null;
    }

    pub fn instantiate(self: *Builder, ty: typed.TypeId) Error!infer.Ref {
        var vars = std.AutoHashMap(u32, infer.Ref).init(self.allocator);
        defer vars.deinit();
        return self.engine.instantiate(ty, &vars);
    }

    pub fn addDiagnostic(self: *Builder, code: diagnostic.Code, origin: Atom) Error!void {
        try self.addDiagnosticFull(code, origin, .none, null);
    }

    /// An import that did not resolve. A page still loading is not an error: it is an info,
    /// and the cells that use it wait for the compile after it arrives.
    fn addImportDiagnostic(self: *Builder, code: diagnostic.Code, origin: Atom) Error!void {
        if (code != .import_loading) return self.addDiagnostic(code, origin);
        try self.diagnostics.append(self.allocator, .{
            .stage = .check,
            .severity = .info,
            .owner = self.owner(),
            .code = code,
            .args = .none,
            .location = self.locate(origin),
        });
    }

    /// A diagnostic that reports a cost the compiler already paid (a table row set aside) and
    /// so does not fail the cell. It never counts toward `error_count`.
    pub fn addWarning(
        self: *Builder,
        code: diagnostic.Code,
        origin: Atom,
        args: diagnostic.Args,
    ) Error!void {
        try self.diagnostics.append(self.allocator, .{
            .stage = .check,
            .severity = .warning,
            .owner = self.owner(),
            .code = code,
            .args = args,
            .location = self.locate(origin),
        });
    }

    fn addUnknownNameDiagnostic(self: *Builder, origin: Atom, symbol: symbol_table.SymbolId) Error!void {
        if (sqlOrExcelHint(self.symbols.name(symbol))) |hint| {
            try self.addDiagnosticFull(.unknown_name, origin, .{ .symbol_note = .{ .symbol = symbol, .hint = hint } }, null);
        } else {
            try self.addDiagnosticFull(.unknown_name, origin, .{ .symbol = symbol }, null);
        }
    }

    pub fn addDiagnosticFull(
        self: *Builder,
        code: diagnostic.Code,
        origin: Atom,
        args: diagnostic.Args,
        note: ?diagnostic.Note,
    ) Error!void {
        self.error_count += 1;
        try self.diagnostics.append(self.allocator, .{
            .stage = .check,
            .severity = .@"error",
            .owner = self.owner(),
            .code = code,
            .args = args,
            .location = self.locate(origin),
            .note = note,
        });
    }

    fn bindingNote(self: *Builder, binding: ResolverBinding, message: []const u8) Error!diagnostic.Note {
        const location: diagnostic.Location = switch (binding) {
            .local_def => |info| self.locate(self.core_tree.nodeOrigin(info.binding)),
            .module_ref => |imported| self.locate(imported.origin),
        };
        return .{ .message = message, .location = location };
    }

    /// A `name = :Type` or `name = :(type a b -> Body)` binding introduces a nominal type scoped
    /// to `(module, symbol)`. A fresh draft nominal handle is allocated with its declared arity
    /// before resolving the body so recursive self-references tie the knot without mutating any
    /// live `NominalId` already held by other artifacts or running cells. On success, unchanged
    /// definitions reuse the existing published handle; changed definitions publish the draft as
    /// a new immutable handle.
    pub fn checkTypeBinding(self: *Builder, symbol: symbol_table.SymbolId, value_node: core.NodeId) Error!typed.NodeId {
        const origin = self.core_tree.nodeOrigin(value_node);
        const inner = self.core_tree.node(value_node).typeExpr();
        const inner_node = self.core_tree.node(inner);

        var type_vars = TypeVars.init(self.allocator);
        defer type_vars.deinit();
        var param_refs: std.ArrayList(infer.Ref) = .empty;
        defer param_refs.deinit(self.allocator);

        var body_node = inner;
        if (inner_node.tag == .type_lambda) {
            const tl = inner_node.typeLambda(self.core_tree);
            if (tl.params.len > std.math.maxInt(u8)) {
                try self.addDiagnostic(.arity_mismatch, origin);
                return self.errorNode(origin);
            }
            for (tl.params) |param_id| {
                const param = self.core_tree.node(param_id);
                const param_origin = self.core_tree.nodeOrigin(param_id);
                if (param.tag != .type_name or check_type.primForSymbol(param.typeName()) != null) {
                    try self.addDiagnostic(.not_a_type, param_origin);
                    return self.errorNode(origin);
                }
                const param_sym = param.typeName();
                if (type_vars.contains(param_sym)) {
                    try self.addDiagnosticFull(.duplicate_definition, param_origin, .{ .symbol = param_sym }, null);
                    return self.errorNode(origin);
                }
                const constraint = check_type.typeVarConstraint(self.symbols.name(param_sym)) orelse infer.Constraint.none;
                const ref = try self.engine.fresh(constraint);
                try type_vars.put(param_sym, ref);
                try param_refs.append(self.allocator, ref);
            }
            body_node = tl.body;
        } else {
            // Shorthand parameterized nominals (`pair = :{first = a second = b}`) collect free
            // type variables in alphabetical order, equivalent to `:(type a b -> ...)`.
            var implicit_syms: std.ArrayList(symbol_table.SymbolId) = .empty;
            defer implicit_syms.deinit(self.allocator);
            try check_type.collectImplicitTypeVars(self, inner, &implicit_syms);
            if (implicit_syms.items.len > std.math.maxInt(u8)) {
                try self.addDiagnostic(.arity_mismatch, origin);
                return self.errorNode(origin);
            }
            for (implicit_syms.items) |param_sym| {
                const constraint = check_type.typeVarConstraint(self.symbols.name(param_sym)).?;
                const ref = try self.engine.fresh(constraint);
                try type_vars.put(param_sym, ref);
                try param_refs.append(self.allocator, ref);
            }
        }
        const param_count: u8 = @intCast(param_refs.items.len);

        const draft_id = try self.types.createNominalDraft(
            .{ .module = self.env.module, .binding = symbol },
            self.symbols.name(symbol),
            param_count,
        );
        const draft_named = try self.types.intern(.{ .named = draft_id });
        try self.resolver.type_bindings.put(symbol, draft_named);

        const body_ref = try check_type.typeRefWithMode(self, body_node, &type_vars, .explicit_only);

        // Pre-seed the generalization map in written parameter order so var indices match the
        // explicit `type a b -> ...` header even when fields appear in a different order.
        var resolve_vars = std.AutoHashMap(infer.Ref, u32).init(self.allocator);
        defer resolve_vars.deinit();
        for (param_refs.items, 0..) |param_ref, idx| {
            try resolve_vars.put(self.engine.find(param_ref), @intCast(idx));
        }
        const resolved = try self.engine.resolve(body_ref, &resolve_vars, .generalize);
        const body_ty = try self.types.observable(resolved);
        if (self.hasUnguardedNamedCycle(draft_id, body_ty)) {
            try self.addCyclicBindingDiagnostic(symbol, origin);
            return self.errorNode(origin);
        }
        const final_id = try self.types.commitNominalDraft(draft_id, body_ty, param_count);
        const named_id = try self.types.intern(.{ .named = final_id });
        try self.resolver.type_bindings.put(symbol, named_id);

        return self.addTyped(
            typed.literalNode(@backingInt(named_id)),
            origin,
            try self.engine.concrete(.type),
        );
    }

    fn hasUnguardedNamedCycle(self: *const Builder, target: type_table.NominalId, start: typed.TypeId) bool {
        var cur = start;
        var steps: u32 = 0;
        while (steps < 64) : (steps += 1) {
            switch (self.types.get(cur)) {
                .named => |nid| {
                    if (nid == target) return true;
                    cur = self.types.nominalBody(nid);
                    if (cur == .none) return false;
                },
                .named_app => |app| {
                    if (app.nominal == target) return true;
                    cur = app.body;
                    if (cur == .none) return false;
                },
                else => return false,
            }
        }
        return true;
    }

    /// If `node_id` evaluates to a known compile-time `:type` (a type literal or a reference to
    /// an already-bound type alias/definition), returns its interned `TypeId`.
    fn compileTimeTypeValue(self: *Builder, node_id: typed.NodeId) ?typed.TypeId {
        if (self.engine.peekConcrete(self.refOf(node_id)) != .type) return null;
        const node = self.typed_tree.node(node_id);
        return switch (node.tag) {
            .literal => @fromBackingInt(@as(u32, @truncate(node.literalValue()))),
            .name_ref => self.resolver.type_bindings.get(node.nameRef().symbol),
            else => null,
        };
    }

    pub fn resolveBinding(self: *Builder, symbol: symbol_table.SymbolId, reference_origin: Atom) Error!CheckedDef {
        if (self.resolver.checked_defs.get(symbol)) |checked| return checked;
        if (self.resolver.group_index.get(symbol)) |member_index| {
            // Callers that can type a monomorphic in-group reference route through
            // groupMemberRef before getting here; anything else (a value or type binding
            // reaching back into itself) is a genuine cycle with no closure to recurse through.
            if (self.resolver.group_stack.items[member_index].seed == null) {
                try self.addCyclicBindingDiagnostic(symbol, reference_origin);
            }
            return .{ .symbol = symbol };
        }

        const resolver_binding = self.resolver.bindings.get(symbol) orelse return .{ .symbol = symbol };
        const info = switch (resolver_binding) {
            .local_def => |info| info,
            .module_ref => return .{ .symbol = symbol },
        };
        const bind_node = self.core_tree.node(info.binding);
        const binding = bind_node.binding();

        const def_guard = try DefScopeGuard.begin(self, info.cell);
        defer def_guard.end(self);

        // A fn-valued def (including a type-annotated fn) may recurse (directly or mutually):
        // seed a monomorphic reference for the group machinery to hand to in-group uses,
        // unified with the checked type after the body.
        var self_ref: ?infer.Ref = null;
        var seed_node = self.core_tree.node(binding.value);
        if (seed_node.tag == .apply) {
            const parts = seed_node.apply(self.core_tree);
            if (parts.args.len == 1 and self.core_tree.node(parts.callee).tag == .type_expr) {
                seed_node = self.core_tree.node(parts.args[0]);
            }
        }
        if (seed_node.tag == .@"fn" or seed_node.tag == .multi_fn) {
            self_ref = try self.engine.fresh(.none);
        }

        const def_scope: u32 = @intCast(self.resolver.def_scopes.items.len);
        try self.resolver.def_scopes.append(self.allocator, .{});
        try self.resolver.def_stack.append(self.allocator, def_scope);
        defer _ = self.resolver.def_stack.pop();

        const member_index: u32 = @intCast(self.resolver.group_stack.items.len);
        try self.resolver.group_stack.append(self.allocator, .{
            .symbol = symbol,
            .seed = self_ref,
            .scope = def_scope,
            .lowlink = member_index,
            .info_cell = info.cell,
            .name_atom = self.core_tree.nodeOrigin(info.binding),
        });
        try self.resolver.group_index.put(symbol, member_index);
        try self.resolver.active_defs.append(self.allocator, member_index);
        defer _ = self.resolver.active_defs.pop();

        const errors_before = self.error_count;
        const checked_target = if (try self.checkSourceNativeDeclaration(symbol, binding.value, self.core_tree.nodeOrigin(binding.value))) |native_decl|
            native_decl
        else if (self.core_tree.node(binding.value).tag == .type_expr)
            try self.checkTypeBinding(symbol, binding.value)
        else
            try self.checkNode(binding.value);
        var target = if (self.error_count > errors_before) typed.missing_node else checked_target;
        // A non-`:T` binding whose value is a compile-time `:type` (e.g. an imported type
        // `my-layout = till.layout-v1` or local alias `c = celsius`) registers in `type_bindings`
        // as a transparent alias to the same TypeId and folds to a type literal for re-export.
        if (target != typed.missing_node and !self.resolver.type_bindings.contains(symbol)) {
            if (self.compileTimeTypeValue(target)) |aliased_ty| {
                try self.resolver.type_bindings.put(symbol, aliased_ty);
                if (self.typed_tree.node(target).tag != .literal) {
                    target = try self.addTyped(
                        typed.literalNode(@backingInt(aliased_ty)),
                        self.core_tree.nodeOrigin(binding.value),
                        try self.engine.concrete(.type),
                    );
                }
            }
        }
        // The seed is what the body's own recursive calls assumed; a body that settled on another
        // type (an int product beside a decimal arm) fails the def rather than compiling calls
        // that disagree with the function they reach.
        if (self_ref) |ref| {
            if (target != typed.missing_node) {
                const actual = self.refOf(target);
                self.engine.unify(ref, actual) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        try self.addDiagnosticFull(.recursive_call_mismatch, self.core_tree.nodeOrigin(info.binding), .{ .type_pair = .{
                            .lhs = try self.engine.resolveFresh(ref, .generalize),
                            .rhs = try self.engine.resolveFresh(actual, .generalize),
                        } }, null);
                        target = typed.missing_node;
                    },
                };
            }
        }
        try self.defaultTextColumns();
        const value_tag = seed_node.tag;
        const target_is_face = target != typed.missing_node and
            (staticFaceSymbol(&self.typed_tree, target) != 0 or switch (self.typed_tree.node(target).tag) {
                .face_value, .face_merge => true,
                else => false,
            });

        var thunk_ty: typed.TypeId = .none;
        if (target != typed.missing_node and value_tag != .@"fn" and value_tag != .multi_fn and !target_is_face) {
            const arrow = try self.engine.funcWith(&.{}, self.refOf(target), self.lexical.current_effects);
            thunk_ty = try self.engine.resolveFresh(arrow, .default);
        }

        const member = &self.resolver.group_stack.items[member_index];
        member.target = target;
        member.generalizes = value_tag == .@"fn" or value_tag == .multi_fn or
            target_is_face or
            (target != typed.missing_node and self.typed_tree.node(target).tag == .native_ref);
        member.thunk_ty = thunk_ty;

        const my_lowlink = member.lowlink;
        if (self.resolver.active_defs.items.len > 1) {
            const parent_index = self.resolver.active_defs.items[self.resolver.active_defs.items.len - 2];
            const parent = &self.resolver.group_stack.items[parent_index];
            parent.lowlink = @min(parent.lowlink, my_lowlink);
        }
        if (my_lowlink == member_index) return try self.finishGroup(member_index);
        // Part of a cycle rooted below: the def stays on the stack until its group root
        // finishes; the caller re-routes through groupMemberRef for a monomorphic reference.
        return .{ .symbol = symbol };
    }

    /// Completes the binding group rooted at `base` (usually a single def): generalizes every
    /// member under one shared quantified-variable numbering, records the members' schemes,
    /// and patches intra-group references with their target and an identity instantiation so
    /// lowering can monomorphize through the cycle.
    fn finishGroup(self: *Builder, base: u32) Error!CheckedDef {
        const members = self.resolver.group_stack.items[base..];
        var shared = std.AutoHashMap(infer.Ref, u32).init(self.allocator);
        var shared_moved = false;
        defer if (!shared_moved) shared.deinit();

        for (members) |*member| {
            if (member.target == typed.missing_node) continue;
            if (member.generalizes) {
                member.ty = try self.engine.resolve(self.refOf(member.target), &shared, .generalize);
            } else {
                var local_vars = std.AutoHashMap(infer.Ref, u32).init(self.allocator);
                errdefer local_vars.deinit();
                member.ty = try self.engine.resolve(self.refOf(member.target), &local_vars, .default);
                if (local_vars.count() > 0) {
                    // Non-fn value defs with residual unconstrained vars (e.g. `empty = []`,
                    // `t = |A| null`) generalize those vars in their scheme, so keep the same
                    // var numbering on their scope for zonk and monomorphization.
                    self.resolver.def_scopes.items[member.scope].vars = local_vars;
                } else {
                    local_vars.deinit();
                }
            }
        }

        var pairs = std.AutoHashMap(u32, infer.Ref).init(self.allocator);
        defer pairs.deinit();
        var shared_entries = shared.iterator();
        while (shared_entries.next()) |entry| {
            try pairs.put(entry.value_ptr.*, entry.key_ptr.*);
        }
        var kept: usize = 0;
        for (self.resolver.group_refs.items) |group_ref| {
            if (group_ref.member < base) {
                self.resolver.group_refs.items[kept] = group_ref;
                kept += 1;
                continue;
            }
            const member = self.resolver.group_stack.items[group_ref.member];
            if (member.target == typed.missing_node) continue;
            self.typed_tree.nodes.items[group_ref.node].a = member.target;
            if (pairs.count() > 0) try self.recordInstantiation(group_ref.node, &pairs);
        }
        self.resolver.group_refs.shrinkRetainingCapacity(kept);

        var index = members.len;
        while (index > 0) {
            index -= 1;
            const member = &members[index];
            if (member.generalizes and member.target != typed.missing_node) {
                if (members.len == 1) {
                    self.resolver.def_scopes.items[member.scope].vars = shared;
                    shared_moved = true;
                } else {
                    self.resolver.def_scopes.items[member.scope].vars = try shared.clone();
                }
            }
            const checked: CheckedDef = .{
                .symbol = member.symbol,
                .name_atom = member.name_atom,
                .value = member.target,
                .ty = member.ty,
                .cell = member.info_cell,
                .param_elem = self.types.widgetElem(member.ty) orelse .none,
                .thunk_ty = member.thunk_ty,
            };
            // Prose is code compiled with the document: what a reader writes in a rich-text
            // block can only be an edit to the source, never a value held for the session.
            if (checked.param_elem != .none and member.target != typed.missing_node) {
                if (nodeDecoratedControl(&self.typed_tree, self.symbols, member.target)) |decorated| {
                    if (decorated.spec.control == .rich_text)
                        try self.addDiagnostic(.state_rich_text, self.typed_tree.nodeOrigin(member.target));
                }
            }
            try self.resolver.checked_defs.put(member.symbol, checked);
            try self.resolver.defs.append(self.allocator, checked);
            _ = self.resolver.group_index.remove(member.symbol);
        }
        const root_symbol = members[0].symbol;
        self.resolver.group_stack.shrinkRetainingCapacity(base);
        return self.resolver.checked_defs.get(root_symbol) orelse unreachable;
    }

    fn addCyclicBindingDiagnostic(self: *Builder, symbol: symbol_table.SymbolId, origin: Atom) Error!void {
        if (self.resolver.cyclic_reported.contains(symbol)) return;
        try self.resolver.cyclic_reported.put(symbol, {});
        const note = if (self.resolver.bindings.get(symbol)) |binding|
            try self.bindingNote(binding, "defined here")
        else
            null;
        try self.addDiagnosticFull(.cyclic_binding, origin, .{ .symbol = symbol }, note);
    }

    fn addDependency(self: *Builder, cell_id: cell_mod.CellId, reads: cell_mod.CellId) Error!void {
        const edge: cell_mod.Dependency = .{ .cell = cell_id, .reads = reads };
        for (self.dependencies.items) |item| {
            if (item.cell == edge.cell and item.reads == edge.reads) return;
        }
        try self.dependencies.append(self.allocator, edge);
    }

    pub fn cellIdForOrigin(self: *Builder, origin_value: Atom) ?cell_mod.CellId {
        if (origin_value == Atom.root) return null;
        return .{ .module = self.env.module, .atom = origin_value };
    }

    fn importForOrigin(self: *const Builder, origin_value: Atom) ?ResolvedImport {
        for (self.env.imports) |item| {
            if (item.origin == origin_value) return item;
        }
        return null;
    }

    fn owner(self: *Builder) diagnostic.Owner {
        return diagnostic.owner(self.env.module);
    }

    fn locate(self: *Builder, origin: Atom) diagnostic.Location {
        return .{ .module = self.env.module, .atom = origin };
    }
};

pub fn validCurrencyCode(code: []const u8) bool {
    if (code.len != 3) return false;
    for (code) |byte| if (byte < 'A' or byte > 'Z') return false;
    return true;
}

fn isExactnessMix(a: typed.TypeId, b: typed.TypeId) bool {
    return (a == .decimal and b == .float) or (a == .float and b == .decimal);
}

/// The join of two concrete numeric types under value-preserving widening: int widens
/// into either fractional type. Decimal and float have no implicit join, and
/// non-numeric operands have no join at all.
pub fn numericJoin(a: typed.TypeId, b: typed.TypeId) ?typed.TypeId {
    if (a == b) return null;
    const ok = struct {
        fn num(id: typed.TypeId) bool {
            return id == .int or id == .decimal or id == .float;
        }
    };
    if (!ok.num(a) or !ok.num(b)) return null;
    if (isExactnessMix(a, b)) return null;
    return if (a == .int) b else a;
}

const TemporalCombo = struct { result: typed.TypeId, lhs: typed.TypeId, rhs: typed.TypeId };

/// The affine algebra as a lookup over concrete operand types. Returns null for combinations
/// that aren't valid temporal arithmetic (e.g. timestamp + timestamp, date * int).
fn temporalArith(op: syntax.Operator, a: typed.TypeId, b: typed.TypeId) ?TemporalCombo {
    const dur: typed.TypeId = .duration;
    const combo = struct {
        fn of(result: typed.TypeId, lhs: typed.TypeId, rhs: typed.TypeId) TemporalCombo {
            return .{ .result = result, .lhs = lhs, .rhs = rhs };
        }
    }.of;
    switch (op) {
        .add => {
            if (a == .timestamp and b == dur) return combo(.timestamp, .timestamp, dur);
            if (a == dur and b == .timestamp) return combo(.timestamp, dur, .timestamp);
            if (a == .date and b == dur) return combo(.date, .date, dur);
            if (a == dur and b == .date) return combo(.date, dur, .date);
            if (a == .time and b == dur) return combo(.time, .time, dur);
            if (a == dur and b == .time) return combo(.time, dur, .time);
            if (a == .date and b == .time) return combo(.timestamp, .date, .time);
            if (a == .time and b == .date) return combo(.timestamp, .time, .date);
            if (a == dur and b == dur) return combo(dur, dur, dur);
            return null;
        },
        .sub => {
            if (a == .timestamp and b == .timestamp) return combo(dur, .timestamp, .timestamp);
            if (a == .timestamp and b == dur) return combo(.timestamp, .timestamp, dur);
            if (a == .date and b == .date) return combo(dur, .date, .date);
            if (a == .date and b == dur) return combo(.date, .date, dur);
            if (a == .time and b == .time) return combo(dur, .time, .time);
            if (a == .time and b == dur) return combo(.time, .time, dur);
            if (a == dur and b == dur) return combo(dur, dur, dur);
            return null;
        },
        else => return null,
    }
}

pub fn reducerSymbol(symbol: u32) ?obj_mod.Reducer {
    if (symbol == sym.Symbol.count.value()) return .count;
    if (symbol == sym.Symbol.@"count-distinct".value()) return .count_distinct;
    if (symbol == sym.Symbol.sum.value()) return .sum;
    if (symbol == sym.Symbol.min.value()) return .min;
    if (symbol == sym.Symbol.max.value()) return .max;
    if (symbol == sym.Symbol.avg.value()) return .avg;
    if (symbol == sym.Symbol.product.value()) return .product;
    if (symbol == sym.Symbol.all.value()) return .all;
    if (symbol == sym.Symbol.any.value()) return .any;
    if (symbol == sym.Symbol.stddev.value()) return .stddev;
    if (symbol == sym.Symbol.variance.value()) return .variance;
    if (symbol == sym.Symbol.median.value()) return .median;
    return null;
}

/// Suggest the closest field name on a closed record/table row for typos and case mismatches
/// (e.g. `price` -> `Price`, `Categry` -> `Category`).
pub fn findClosestField(
    types: *const type_table.Table,
    want_name: []const u8,
    fields: []const infer.FieldRef,
) ?u32 {
    if (want_name.len == 0) return null;
    for (fields) |field| {
        if (std.ascii.eqlIgnoreCase(want_name, types.name(field.name))) return field.name;
    }
    const max_dist: usize = if (want_name.len <= 4) 1 else 2;
    var best: ?u32 = null;
    var best_dist: usize = max_dist + 1;
    for (fields) |field| {
        const dist = caseInsensitiveEditDistance(want_name, types.name(field.name), max_dist);
        if (dist < best_dist) {
            best_dist = dist;
            best = field.name;
        }
    }
    return best;
}

fn caseInsensitiveEditDistance(a: []const u8, b: []const u8, max_dist: usize) usize {
    if (a.len > 64 or b.len > 64) return max_dist + 1;
    const diff = if (a.len > b.len) a.len - b.len else b.len - a.len;
    if (diff > max_dist) return max_dist + 1;
    var prev: [65]usize = undefined;
    var curr: [65]usize = undefined;
    for (0..b.len + 1) |j| prev[j] = j;
    for (a, 0..) |ca, i| {
        curr[0] = i + 1;
        var row_min = curr[0];
        const la = std.ascii.toLower(ca);
        for (b, 0..) |cb, j| {
            const cost: usize = if (la == std.ascii.toLower(cb)) 0 else 1;
            const del = prev[j + 1] + 1;
            const ins = curr[j] + 1;
            const sub = prev[j] + cost;
            const m = @min(@min(del, ins), sub);
            curr[j + 1] = m;
            if (m < row_min) row_min = m;
        }
        if (row_min > max_dist) return max_dist + 1;
        @memcpy(prev[0 .. b.len + 1], curr[0 .. b.len + 1]);
    }
    return prev[b.len];
}

fn sqlOrExcelHint(name: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(name, "where")) return "use 'filter'";
    if (std.ascii.eqlIgnoreCase(name, "order") or std.ascii.eqlIgnoreCase(name, "orderby") or std.ascii.eqlIgnoreCase(name, "order-by")) return "use 'sort'";
    if (std.ascii.eqlIgnoreCase(name, "having")) return "use 'filter' after 'group'";
    if (std.ascii.eqlIgnoreCase(name, "groupby") or std.ascii.eqlIgnoreCase(name, "group-by")) return "use 'group'";
    if (std.ascii.eqlIgnoreCase(name, "sum")) return "use 'aggregate sum Col' or 'group ...'";
    if (std.ascii.eqlIgnoreCase(name, "avg") or std.ascii.eqlIgnoreCase(name, "average")) return "use 'aggregate avg Col' or 'group ...'";
    if (std.ascii.eqlIgnoreCase(name, "count")) return "use 'aggregate count' or 'group ...'";
    if (std.ascii.eqlIgnoreCase(name, "min")) return "use 'aggregate min Col' or 'group ...'";
    if (std.ascii.eqlIgnoreCase(name, "max")) return "use 'aggregate max Col' or 'group ...'";
    return null;
}
