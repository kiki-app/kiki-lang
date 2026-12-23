//! Lower typed tree into SSA program.

const std = @import("std");

const check = @import("check.zig");
const format_flow = @import("format_flow.zig");
const lower_query = @import("lower_query.zig");
const lower_match = @import("lower_match.zig");
const lower_table = @import("lower_table.zig");
const lower_mono = @import("lower_mono.zig");
const diagnostic = @import("diagnostic.zig");
const sym = @import("../base/symbol.zig");
const obj_mod = @import("../runtime/object.zig");
const native_mod = @import("../runtime/native.zig");
const decimal_mod = @import("../runtime/decimal.zig");
const presentation_mod = @import("kiki_presentation");
const ssa = @import("../ir/ssa.zig");
const type_abi = @import("../runtime/type_abi.zig");
const type_table = @import("../runtime/type_table.zig");
const typed = @import("../ir/typed.zig");
const cell_mod = @import("cell.zig");
const module_mod = @import("module.zig");
const symbol_table = @import("../base/symbol_table.zig");
const source_mod = @import("../base/source.zig");
const Atom = source_mod.Atom;

pub const Error = std.mem.Allocator.Error || error{ ExternalRef, Unsupported };

const optional_some_tag: u32 = 0;

pub const Link = struct {
    symbol: u32,
    slot: u16,
};

pub const Extern = struct {
    module: module_mod.ModuleId,
    symbol: u32,
    slot: ?u16 = null,
    value_bits: u64 = 0,
};

pub const Template = module_mod.Template;

pub const Input = struct {
    allocator: std.mem.Allocator,
    module: module_mod.ModuleId = module_mod.none,
    types: *type_table.Table,
    symbols: *symbol_table.Table,
    checked: *const check.Output,
    cells: []const cell_mod.Cell = &.{},
    links: []const Link = &.{},
    externs: []const Extern = &.{},
    templates: []const Template = &.{},
};

pub const Output = struct {
    program: ssa.Program,
    diagnostics: diagnostic.List = .empty,

    pub fn deinit(self: *Output, allocator: std.mem.Allocator) void {
        self.diagnostics.deinit(allocator);
        self.program.deinit();
        self.* = undefined;
    }
};

pub fn run(input: Input) !Output {
    var builder = Builder{
        .allocator = input.allocator,
        .module = input.module,
        .types = input.types,
        .symbols = input.symbols,
        .typed_tree = &input.checked.tree,
        .tree_module = input.module,
        .checked = input.checked,
        .checked_defs = input.checked.defs.items,
        .cells = input.cells,
        .links = input.links,
        .externs = input.externs,
        .templates = input.templates,
        .program = ssa.Program.init(input.allocator),
        .diagnostics = .empty,
    };
    defer {
        builder.format_env.deinit(input.allocator);
        builder.format_table.deinit(input.allocator);
        builder.mono_cache.deinit(input.allocator);
        builder.recursion.deinit(input.allocator);
        builder.locals.deinit(input.allocator);
        builder.hoists.deinit(input.allocator);
        var captures = builder.closure_captures.valueIterator();
        while (captures.next()) |symbols| input.allocator.free(symbols.*);
        builder.closure_captures.deinit(input.allocator);
    }
    errdefer {
        builder.diagnostics.deinit(input.allocator);
        builder.program.deinit();
    }

    try builder.lowerRoot(input.checked.tree.root);

    return .{
        .program = builder.program,
        .diagnostics = builder.diagnostics,
    };
}

const Fail = struct {
    code: diagnostic.Code,
    module: module_mod.ModuleId,
    origin: Atom,
};

pub const Local = struct {
    symbol: u32,
    value: ssa.ValueId,
    function: u32,
};

const Hoist = struct {
    tree: *const typed.Tree,
    node: typed.NodeId,
    symbol: u32,
};

pub const SubstPair = type_table.Table.VarSubst;

pub const MonoEntry = struct {
    module: module_mod.ModuleId,
    symbol: u32,
    ty: typed.TypeId,
    format_hash: u64 = 0,
    function: u32,
};

/// A generic def currently being monomorphized: its seeded self-reference resolves to a fresh
/// closure over function (re-reading its captures), giving monomorphic recursion (a concrete recursive def
/// recurses through its global slot instead: see the name_ref lowering).
pub const RecursionFrame = struct {
    module: module_mod.ModuleId,
    symbol: u32,
    signature: typed.TypeId,
    function: u32,
};

/// Scoped guard for temporarily lowering inside another module's typed tree (template instantiation).
pub const ModuleGuard = struct {
    old_tree: *const typed.Tree,
    old_module: module_mod.ModuleId,

    pub fn begin(b: *Builder, tree: *const typed.Tree, module: module_mod.ModuleId) ModuleGuard {
        const saved: ModuleGuard = .{
            .old_tree = b.typed_tree,
            .old_module = b.tree_module,
        };
        b.typed_tree = tree;
        b.tree_module = module;
        return saved;
    }

    pub fn end(self: ModuleGuard, b: *Builder) void {
        b.typed_tree = self.old_tree;
        b.tree_module = self.old_module;
    }
};

/// Scoped guard for active type-variable substitution during monomorphization.
pub const SubstGuard = struct {
    old_subst: ?[]const SubstPair,

    pub fn begin(b: *Builder, subst: ?[]const SubstPair) SubstGuard {
        const saved: SubstGuard = .{ .old_subst = b.subst };
        b.subst = subst;
        return saved;
    }

    pub fn end(self: SubstGuard, b: *Builder) void {
        b.subst = self.old_subst;
    }
};

/// Scoped guard for the active generic self-recursion candidate (`mono_self`).
pub const MonoSelfGuard = struct {
    old_self: ?RecursionFrame,

    pub fn begin(b: *Builder, frame: ?RecursionFrame) MonoSelfGuard {
        const saved: MonoSelfGuard = .{ .old_self = b.mono_self };
        b.mono_self = frame;
        return saved;
    }

    pub fn end(self: MonoSelfGuard, b: *Builder) void {
        b.mono_self = self.old_self;
    }
};

/// Scoped guard for entering a child SSA function: switches `current_function` and restores
/// `current_function` and `locals` on exit.
pub const FunctionGuard = struct {
    old_function: u32,
    locals_base: usize,

    pub fn begin(b: *Builder, child: u32) FunctionGuard {
        const saved: FunctionGuard = .{
            .old_function = b.current_function,
            .locals_base = b.locals.items.len,
        };
        b.current_function = child;
        return saved;
    }

    pub fn end(self: FunctionGuard, b: *Builder) void {
        b.locals.shrinkRetainingCapacity(self.locals_base);
        b.current_function = self.old_function;
    }
};

/// Scoped guard for lexical bindings inside a block or match clause.
pub const LocalScopeGuard = struct {
    locals_base: usize,

    pub fn begin(b: *Builder) LocalScopeGuard {
        return .{ .locals_base = b.locals.items.len };
    }

    pub fn end(self: LocalScopeGuard, b: *Builder) void {
        b.locals.shrinkRetainingCapacity(self.locals_base);
    }
};

fn appendFree(allocator: std.mem.Allocator, out: *std.ArrayList(u32), symbol: u32) !void {
    for (out.items) |item| {
        if (item == symbol) return;
    }
    try out.append(allocator, symbol);
}

pub const Builder = struct {
    allocator: std.mem.Allocator,
    module: module_mod.ModuleId,
    types: *type_table.Table,
    symbols: *symbol_table.Table,
    typed_tree: *const typed.Tree,
    tree_module: module_mod.ModuleId,
    checked: *const check.Output,
    checked_defs: []const check.CheckedDef,
    cells: []const cell_mod.Cell,
    links: []const Link,
    externs: []const Extern,
    templates: []const Template,
    program: ssa.Program,
    diagnostics: diagnostic.List,
    fail: ?Fail = null,
    locals: std.ArrayList(Local) = .empty,
    subst: ?[]const SubstPair = null,
    format_env: std.ArrayListUnmanaged(format_flow.EnvBinding) = .empty,
    format_table: format_flow.FormatTable = .{},
    mono_cache: std.ArrayList(MonoEntry) = .empty,
    recursion: std.ArrayList(RecursionFrame) = .empty,
    mono_self: ?RecursionFrame = null,
    current_function: u32 = 0,
    // Row-body hoisting: a query row closure runs in the columnar engine, where a perform
    // cannot suspend and a slot read has no cell context. Both are row-invariant, so `scanFree`
    // collects hoistable param-read performs and slot-linked name_refs into a side-effect-free
    // list, which `lowerClosure` lowers in the parent and passes into the closure as captures.
    // `hoists` records each hoisted node's synthetic symbol for child lowering (`hoistedLocal`).
    hoists: std.ArrayList(Hoist) = .empty,
    hoist_counter: u32 = 0,
    // The capture symbols of each closure's child function, in capture order. A closure over an
    // already-lowered function (a mono cache hit, a recursive self-reference) re-reads them from
    // the locals at its own site: a def lowered inside a query row captures its hoisted reads.
    closure_captures: std.AutoHashMapUnmanaged(u32, []const u32) = .empty,

    fn lowerRoot(self: *Builder, node_id: typed.NodeId) Error!void {
        const node = self.typed_tree.node(node_id);
        if (node.tag == .document) {
            for (self.typed_tree.extras(node_id)) |child| {
                const child_node = self.typed_tree.node(child);
                switch (child_node.tag) {
                    .block => try self.lowerBlock(child),
                    .paragraph => for (self.typed_tree.extras(child)) |expr| try self.lowerProseCell(expr),
                    else => {},
                }
            }
            return;
        }
        try self.lowerBlock(node_id);
    }

    pub fn addExtra(self: *Builder, items: []const u32) Error!u32 {
        return self.program.addExtra(self.current_function, items);
    }

    const CellRollback = struct {
        functions: usize,
        plans: usize,
    };

    /// Begins lowering a fresh top-level cell function and returns rollback checkpoints
    /// so any unsupported-cell failure can roll back all functions and plans emitted for this cell.
    fn beginCellFunction(self: *Builder, cell_id: source_mod.CellId) Error!CellRollback {
        const rollback: CellRollback = .{
            .functions = self.program.functions.items.len,
            .plans = self.program.plans.items.len,
        };
        self.mono_cache.clearRetainingCapacity();
        self.current_function = try self.program.addFunction(cell_id);
        return rollback;
    }

    /// An inline prose escape is its own anonymous cell: lower the expression into a function keyed
    /// by its atom and return the value, so the renderer can splice it. Void escapes produce nothing.
    fn lowerProseCell(self: *Builder, expr_id: typed.NodeId) Error!void {
        const origin = self.typed_tree.nodeOrigin(expr_id);
        const cell = self.cellForOrigin(origin) orelse return;
        if (cell.status != .ok) return;
        const node_ty = self.typed_tree.nodeType(expr_id);
        if (node_ty == .none or node_ty == .void or node_ty == .err) return;

        const base = try self.beginCellFunction(cell.id);
        const value = self.lowerNode(expr_id) catch |err| switch (err) {
            error.ExternalRef, error.Unsupported => {
                try self.dropCellWithDiagnostic(base, err, origin);
                return;
            },
            else => return err,
        };
        _ = try self.program.addOp(self.current_function, .{
            .tag = .ret,
            .a = value,
        }, origin, .void);
    }

    /// A local scope: each binding evaluates to an SSA value bound for the rest of the scope,
    /// each non-binding item runs for its effects, and the last item is the scope's value.
    pub fn lowerScope(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        return (try self.lowerScopeInner(node_id, false)) orelse 0;
    }

    fn lowerScopeInner(self: *Builder, node_id: typed.NodeId, tail: bool) Error!?ssa.ValueId {
        const items = self.typed_tree.extras(node_id);
        const scope = LocalScopeGuard.begin(self);
        defer scope.end(self);

        var result: ?ssa.ValueId = 0;
        for (items, 0..) |item_id, idx| {
            const is_last = idx + 1 == items.len;
            const item = self.typed_tree.node(item_id);
            if (item.tag == .binding) {
                const bind = item.binding();
                const value = try self.lowerNode(bind.value);
                if (self.blockTerminated()) return null;
                try self.locals.append(self.allocator, .{
                    .symbol = bind.symbol,
                    .value = value,
                    .function = self.current_function,
                });
                result = value;
            } else if (item.tag == .expect_value) {
                for (self.typed_tree.extras(item_id)) |expect_id| {
                    result = try self.lowerAssert(expect_id);
                    if (self.blockTerminated()) return null;
                }
            } else if (is_last and tail) {
                result = try self.lowerTail(item_id);
                if (result == null or self.blockTerminated()) return null;
            } else {
                result = try self.lowerNode(item_id);
                if (self.blockTerminated()) return null;
            }
        }
        return result;
    }

    fn lowerBlock(self: *Builder, node_id: typed.NodeId) Error!void {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        const child = node.unary();
        if (child != typed.missing_node and self.typed_tree.node(child).tag == .expect_value) {
            return self.lowerExpects(child);
        }

        const cell = self.cellForOrigin(origin);
        if (cell != null and cell.?.status != .ok) return;
        const node_ty = self.typed_tree.nodeType(node_id);
        if (node_ty == .err) return;
        const link = if (cell) |cell_item| self.linkFor(cell_item.name) else null;
        if (link == null and (node_ty == .none or (node_ty == .void and !self.isExecutableVoid(child)))) return;

        const base = try self.beginCellFunction(if (cell) |cell_item| cell_item.id else .{});
        const value = self.lowerNode(node_id) catch |err| switch (err) {
            error.ExternalRef, error.Unsupported => {
                try self.dropCellWithDiagnostic(base, err, origin);
                return;
            },
            else => return err,
        };
        if (link) |slot| {
            _ = try self.program.addOp(self.current_function, .{
                .tag = .set_slot,
                .a = value,
                .data = slot,
            }, origin, .void);
        }
        _ = try self.program.addOp(self.current_function, .{
            .tag = .ret,
            .a = value,
        }, origin, .void);
    }

    fn isExecutableVoid(self: *const Builder, node_id: typed.NodeId) bool {
        if (node_id == typed.missing_node) return false;
        return switch (self.typed_tree.node(node_id).tag) {
            .apply, .scope, .@"if", .handle, .expect_value => true,
            else => false,
        };
    }

    /// Every expect runs as its own cell: compute both sides, compare, trap with the
    /// values on mismatch, and return the got value so the IDE can show it.
    fn lowerExpects(self: *Builder, container: typed.NodeId) Error!void {
        for (self.typed_tree.extras(container)) |pair_id| {
            const cell = self.cellForOrigin(self.typed_tree.nodeOrigin(pair_id)) orelse continue;
            if (cell.status != .ok) continue;

            const base = try self.beginCellFunction(cell.id);
            self.lowerExpect(pair_id) catch |err| switch (err) {
                error.ExternalRef, error.Unsupported => {
                    try self.dropCellWithDiagnostic(base, err, self.typed_tree.nodeOrigin(pair_id));
                    continue;
                },
                else => return err,
            };
        }
    }

    fn lowerExpect(self: *Builder, pair_id: typed.NodeId) Error!void {
        const origin = self.typed_tree.nodeOrigin(pair_id);
        const got = try self.lowerAssert(pair_id);
        _ = try self.program.addOp(self.current_function, .{
            .tag = .ret,
            .a = got,
        }, origin, .void);
    }

    /// Emits the comparison and trap for an => assertion, returning the got value. Shared by
    /// a top-level expect cell and an inline assert that sits mid-scope and runs for its effect.
    fn lowerAssert(self: *Builder, pair_id: typed.NodeId) Error!ssa.ValueId {
        const pair = self.typed_tree.node(pair_id);
        const origin = self.typed_tree.nodeOrigin(pair_id);
        const sides = pair.expectSides();
        const got = try self.lowerNode(sides.got);
        const expected = try self.lowerNode(sides.expected);
        const ok = try self.program.addOp(self.current_function, .{
            .tag = .eq,
            .a = got,
            .b = expected,
        }, origin, .bool);
        _ = try self.program.addOp(self.current_function, .{
            .tag = .assert,
            .a = ok,
            .b = got,
            .c = expected,
        }, origin, .void);
        return got;
    }

    /// Assembles a ~ ... value from its pieces via builder natives: each span gap becomes a
    /// __view_span carrying its text and where it was written (module and source atoms), each escape is embedded by type (a prose used directly,
    /// a string wrapped, a scalar carried with its type for the renderer), and the pieces nest
    /// through __view_join.
    fn lowerProse(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        const pieces = node.prosePieces(self.typed_tree);
        var acc: ?ssa.ValueId = null;
        for (0..pieces.count()) |idx| {
            const piece_val = switch (pieces.get(idx)) {
                .span => |span| blk: {
                    const atom_bits: u64 = @bitCast(span.atom);
                    const start_v = try self.emitConst(atom_bits, origin);
                    const len_v = try self.emitConst(span.len, origin);
                    const module_v = try self.emitConst(self.tree_module, origin);
                    const text_v = try self.program.addOp(self.current_function, .{ .tag = .const_str, .data = span.text }, origin, .string);
                    break :blk try self.emitNative("__view_span", &.{ start_v, len_v, module_v, text_v }, origin);
                },
                .expr => |escape| blk: {
                    const value = try self.lowerNode(escape.node);
                    const ety = try self.substTy(self.typed_tree.nodeType(escape.node));
                    const unfolded = self.types.unfolded(ety);
                    const origin_bits: u64 = @bitCast(escape.atom);
                    const origin_v = try self.emitConst(origin_bits, origin);
                    const len_v = try self.emitConst(escape.len, origin);
                    if (unfolded == .view) {
                        break :blk try self.emitNative("__view_child", &.{ value, origin_v, len_v }, origin);
                    }
                    if (unfolded == .string or unfolded == .email or unfolded == .url) {
                        break :blk try self.emitNative("__view_str", &.{ value, origin_v, len_v }, origin);
                    }
                    const tid = try self.emitConst(@backingInt(ety), origin);
                    // A value that lives on the heap (an optional's box, a list, a record) is
                    // held by the leaf, so the view keeps it alive and durable with itself.
                    const holds = try self.emitConst(@intFromBool(try self.valueIsHeapObject(ety)), origin);
                    const fmt_sym = try self.resolveValueFormatSymbol(escape.node);
                    const prog_v = if (fmt_sym != 0)
                        try self.program.addOp(self.current_function, .{ .tag = .const_str, .data = fmt_sym }, origin, ssa.opaque_object)
                    else
                        try self.emitConst(0, origin);
                    break :blk try self.emitNative("__view_scalar", &.{ value, tid, origin_v, len_v, holds, prog_v }, origin);
                },
            };
            acc = if (acc) |prev| try self.emitNative("__view_join", &.{ prev, piece_val }, origin) else piece_val;
        }
        return acc orelse try self.emitNative("__view_empty", &.{}, origin);
    }

    /// Coerces a chart or table into a value-leaf view, and a [view] into the degenerate col
    /// container. Strings never reach here: they retype via brand_cast.
    fn lowerViewWrap(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        const operand = node.unary();
        const value = try self.lowerNode(operand);
        const oty = try self.substTy(self.typed_tree.nodeType(operand));
        switch (self.types.get(self.types.unfolded(oty))) {
            // A list of tables becomes table leaves: a `[view]` of them where a list is expected,
            // else stacked in a col. A list of views or text is a col.
            .list => |elem| {
                if (self.types.get(self.types.unfolded(elem)) == .table) {
                    const to_list = self.types.get(self.types.unfolded(try self.substTy(node.ty))) == .list;
                    const tid = try self.emitConst(@backingInt(elem), origin);
                    return self.emitNative(if (to_list) "__view_leaves" else "__view_value_list", &.{ value, tid }, origin);
                }
                return self.emitNative("col", &.{value}, origin);
            },
            else => {},
        }
        const tid = try self.emitConst(@backingInt(oty), origin);
        const producer = self.viewValueProducer(operand);
        const producer_atom = try self.emitConst(if (producer) |id| @bitCast(id.atom) else 0, origin);
        const producer_module = try self.emitConst(if (producer) |id| id.module else 0, origin);
        return self.emitNative("__view_value", &.{ value, tid, producer_atom, producer_module }, origin);
    }

    /// Lowers a binding's value. When a state default has a `choice` over computed options,
    /// embeds the evaluated options into its spec record here.
    pub fn lowerBindingValue(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        const binding = self.typed_tree.node(node_id).binding();
        const value = try self.lowerNode(binding.value);
        if (self.types.widgetElem(try self.substTy(self.typed_tree.nodeType(binding.value))) == null) return value;
        const decorated = check.nodeDecoratedControl(self.typed_tree, self.symbols, binding.value) orelse return value;
        const options_node = decorated.options_node orelse return value;
        const origin = self.typed_tree.nodeOrigin(options_node);
        const options_ty = self.types.unfolded(try self.substTy(self.typed_tree.nodeType(options_node)));
        const options = if (self.types.get(options_ty) == .face)
            try self.emitNative("__face_choice_options", &.{try self.lowerNode(options_node)}, origin)
        else blk: {
            const elem_ty: type_table.TypeId = switch (self.types.get(options_ty)) {
                .list => |elem| elem,
                else => .string,
            };
            const tid = try self.emitConst(@backingInt(elem_ty), origin);
            break :blk try self.emitNative("__choice_options", &.{ try self.lowerNode(options_node), tid }, origin);
        };
        return self.emitNative("__state_options", &.{ value, options }, origin);
    }

    fn lowerFaceValue(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        if (node.c != 0) {
            return self.program.addOp(self.current_function, .{
                .tag = .const_str,
                .data = node.c,
            }, origin, ssa.opaque_object);
        }
        const code_node = self.typed_tree.node(node.a);
        if (code_node.tag != .literal) return error.Unsupported;
        const spec = presentation_mod.Spec.fromBits(code_node.literalValue());
        const typed_payload = node.faceValuePayload(self.typed_tree);
        if (typed_payload.len != 1) return error.Unsupported;
        const payload_node = typed_payload[0];
        const payload_ty = self.types.unfolded(try self.substTy(self.typed_tree.nodeType(payload_node)));
        if (self.types.get(payload_ty) == .face) {
            return self.lowerNode(payload_node);
        }
        if (spec.control != .choice) return error.Unsupported;
        const lowered = try self.lowerNode(payload_node);
        const elem_ty: type_table.TypeId = switch (self.types.get(payload_ty)) {
            .list => |elem| elem,
            else => .string,
        };
        const tid = try self.emitConst(@backingInt(elem_ty), origin);
        const joined = try self.emitNative("__choice_options", &.{ lowered, tid }, origin);
        const payload_start = try self.addExtra(&.{joined});
        return self.program.addOp(self.current_function, .{
            .tag = .make_presentation,
            .a = try self.emitConst(spec.bits(), origin),
            .b = payload_start,
            .c = 1,
        }, origin, ssa.opaque_object);
    }

    fn lowerFaceMerge(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        if (node.c != 0) {
            return self.program.addOp(self.current_function, .{
                .tag = .const_str,
                .data = node.c,
            }, origin, ssa.opaque_object);
        }
        const base = try self.lowerNode(node.a);
        const overlay = try self.lowerNode(node.b);
        return self.program.addOp(self.current_function, .{
            .tag = .merge_presentation,
            .a = base,
            .b = overlay,
        }, origin, ssa.opaque_object);
    }

    fn lowerColumnPresentation(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        return self.lowerNode(self.typed_tree.node(node_id).a);
    }

    pub fn resolveNodeFormatShape(self: *Builder, node_id: typed.NodeId) Error!struct { table: *const format_flow.FormatTable, shape: format_flow.ShapeId } {
        if (self.format_env.items.len == 0 and self.tree_module == self.module) {
            return .{ .table = &self.checked.formats.table, .shape = self.checked.formats.nodeShape(node_id) };
        }
        const shape = try format_flow.evalWithEnv(
            self.allocator,
            &self.format_table,
            self.typed_tree,
            self.types,
            self.symbols,
            &self.checked.formats,
            self.checked_defs,
            &.{},
            null,
            &.{},
            self.templates,
            self.format_env.items,
            node_id,
        );
        return .{ .table = &self.format_table, .shape = shape };
    }

    /// Resolves the static scalar presentation program for `node_id` (keeping seat attributes).
    pub fn resolveNodeScalarProgram(self: *Builder, node_id: typed.NodeId) Error!symbol_table.SymbolId {
        const res = try self.resolveNodeFormatShape(node_id);
        return res.table.scalarFormat(res.shape);
    }

    /// Resolves the static value format (seat control/label stripped) for string/prose interpolation.
    pub fn resolveValueFormatSymbol(self: *Builder, node_id: typed.NodeId) Error!symbol_table.SymbolId {
        const raw = try self.resolveNodeScalarProgram(node_id);
        if (raw == 0) return 0;
        var buf: [presentation_mod.program_max_len]u8 = undefined;
        const stripped = presentation_mod.withoutSeat(&buf, self.symbols.name(raw));
        if (stripped.len == 0) return 0;
        return self.symbols.intern(stripped);
    }

    fn viewValueProducer(self: *const Builder, operand: typed.NodeId) ?cell_mod.CellId {
        if (self.tree_module != self.module) return null;
        const node = self.typed_tree.node(operand);
        if (node.tag != .name_ref) return null;
        const ref = node.nameRef();
        const target = ref.value;
        if (target == typed.missing_node) return null;
        for (self.cells) |cell| {
            if (cell.name == ref.symbol) return cell.id;
        }
        return if (self.cellForOrigin(self.typed_tree.nodeOrigin(target))) |cell| cell.id else null;
    }

    fn lowerString(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        const origin = self.typed_tree.nodeOrigin(node_id);
        const pieces = self.typed_tree.extras(node_id);
        var acc: ?ssa.ValueId = null;
        var raw_piece = false;
        for (pieces) |child| {
            const value = try self.lowerNode(child);
            const ety = try self.substTy(self.typed_tree.nodeType(child));
            const unfolded = self.types.unfolded(ety);
            // A value piece presents as the value would display; the presentation pass fills
            // in the program its value carries (none shows the canonical text).
            raw_piece = unfolded == .string or unfolded == .email or unfolded == .url;
            const piece = if (raw_piece)
                value
            else blk: {
                const tid = try self.emitConst(@backingInt(ety), origin);
                const fmt_sym = try self.resolveValueFormatSymbol(child);
                const prog_v = if (fmt_sym != 0)
                    try self.program.addOp(self.current_function, .{ .tag = .const_str, .data = fmt_sym }, origin, ssa.opaque_object)
                else
                    try self.emitConst(0, origin);
                break :blk try self.emitNative("__present_text", &.{ value, tid, prog_v }, origin);
            };
            acc = if (acc) |prev| try self.emitNative("concat", &.{ prev, piece }, origin) else piece;
        }
        return acc orelse try self.emitConstString("", origin);
    }

    pub fn emitConst(self: *Builder, bits: u64, origin: Atom) Error!ssa.ValueId {
        return self.program.addOp(self.current_function, .{ .tag = .const_val, .data = bits }, origin, .int);
    }

    pub fn emitConstString(self: *Builder, bytes: []const u8, origin: Atom) Error!ssa.ValueId {
        const symbol = try self.symbols.intern(bytes);
        return self.program.addOp(self.current_function, .{ .tag = .const_str, .data = symbol }, origin, .string);
    }

    pub fn emitNative(self: *Builder, name: []const u8, args: []const ssa.ValueId, origin: Atom) Error!ssa.ValueId {
        return self.emitNativeTyped(name, args, origin, ssa.opaque_object);
    }

    pub fn emitNativeTyped(self: *Builder, name: []const u8, args: []const ssa.ValueId, origin: Atom, result_ty: typed.TypeId) Error!ssa.ValueId {
        const id = native_mod.lookupShort(name).?;
        const start = try self.addExtra(args);
        return self.program.addOp(self.current_function, .{
            .tag = .call_native,
            .b = start,
            .c = @intCast(args.len),
            .data = id,
        }, origin, result_ty);
    }

    fn linkFor(self: *const Builder, symbol: u32) ?u16 {
        if (symbol == 0) return null;
        for (self.links) |link| {
            if (link.symbol == symbol) return link.slot;
        }
        return null;
    }

    fn externFor(self: *const Builder, module: module_mod.ModuleId, symbol: u32) ?Extern {
        for (self.externs) |item| {
            if (item.module == module and item.symbol == symbol) return item;
        }
        return null;
    }

    /// A cell that fails to lower produces no prototype, so emit a diagnostic instead of
    /// silently dropping it. Unresolved externs get their own code.
    fn dropCellWithDiagnostic(self: *Builder, rollback: CellRollback, err: Error, origin: Atom) Error!void {
        self.dropFunctionsFrom(rollback);
        const fail = self.fail;
        self.fail = null;
        if (err != error.ExternalRef) {
            if (fail) |f| return self.addDiagnostic(f.code, f.origin);
        }
        try self.addDiagnostic(switch (err) {
            error.ExternalRef => .external_definition_not_linked,
            else => .cell_lowering_unsupported,
        }, origin);
    }

    pub fn unsupported(self: *Builder, code: diagnostic.Code, origin: Atom) Error {
        if (self.fail == null) self.fail = .{ .code = code, .module = self.tree_module, .origin = origin };
        return error.Unsupported;
    }

    fn dropFunctionsFrom(self: *Builder, rollback: CellRollback) void {
        while (self.program.plans.items.len > rollback.plans) {
            var p = self.program.plans.pop().?;
            p.deinit(self.allocator);
        }
        while (self.program.functions.items.len > rollback.functions) {
            const index: u32 = @intCast(self.program.functions.items.len - 1);
            if (self.closure_captures.fetchRemove(index)) |removed| {
                self.allocator.free(removed.value);
            }
            self.program.functions.items[index].deinit(self.allocator);
            _ = self.program.functions.pop();
        }
        self.locals.clearRetainingCapacity();
        self.mono_cache.clearRetainingCapacity();
    }

    pub fn lowerNode(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        if (self.hoistedLocal(node_id)) |local| return local.value;
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        // A value whose type nothing determined has no representation to compile; the checker
        // leaves it a bare variable rather than guessing one (`Engine.resolveValue`).
        if (try self.isUndeterminedValue(node.ty)) return self.unsupported(.polymorphic_value_unsupported, origin);
        return switch (node.tag) {
            .missing => error.Unsupported,
            .document => 0,
            .paragraph => 0,
            .prose => try self.lowerProse(node_id),
            .string => try self.lowerString(node_id),
            .example => 0,
            .binding => try self.lowerBindingValue(node_id),
            .external_ref => blk: {
                if (node.c != 0) {
                    break :blk try self.program.addOp(self.current_function, .{
                        .tag = .const_str,
                        .data = node.c,
                    }, origin, ssa.opaque_object);
                }
                const ext = node.externalRef();
                const found = self.externFor(ext.module, ext.symbol) orelse return error.ExternalRef;
                if (found.slot) |slot| {
                    break :blk try self.program.addOp(self.current_function, .{
                        .tag = .get_slot,
                        .data = slot,
                    }, origin, try self.ssaTypeFor(node.ty));
                }
                break :blk try self.program.addOp(self.current_function, .{
                    .tag = .const_val,
                    .data = found.value_bits,
                }, origin, try self.ssaTypeFor(node.ty));
            },
            .template_ref => try self.lowerTemplateRef(node_id),
            // A local resolves to its SSA value; a recursive self-reference or a reference
            // to a linked def reads its global slot; otherwise the def's value subtree is
            // inlined.
            .name_ref => blk: {
                const ref = node.nameRef();
                if (ref.value == typed.missing_node) {
                    if (try self.localValue(ref.symbol)) |value| break :blk value;
                } else {
                    const static_sym = check.staticFaceSymbol(self.typed_tree, ref.value);
                    if (static_sym != 0) {
                        break :blk try self.program.addOp(self.current_function, .{
                            .tag = .const_str,
                            .data = static_sym,
                        }, origin, ssa.opaque_object);
                    }
                }
                // A reference into a monomorphization currently being built (direct self-
                // recursion or an intra-group reference of a recursive binding group):
                // rebuild a closure over its child function. Its captures are in scope: they are
                // the child's own capture args, and scanFree threads them into nested closures.
                const sig = try self.substTy(node.ty);
                if (self.recursionFor(self.tree_module, ref.symbol, sig)) |child| {
                    break :blk try self.recloseAt(child, sig, origin) orelse
                        self.unsupported(.cross_function_capture, origin);
                }
                if (self.tree_module == self.module) {
                    if (self.linkFor(ref.symbol)) |slot| {
                        if (!self.defIsGeneric(ref.symbol)) {
                            break :blk try self.program.addOp(self.current_function, .{
                                .tag = .get_slot,
                                .data = slot,
                            }, origin, try self.ssaTypeFor(node.ty));
                        }
                    }
                } else if (self.externFor(self.tree_module, ref.symbol)) |found| {
                    // An exported non-generic def from the template's own module may already be
                    // linked as an extern slot/constant; private helpers fall through to template.tree.
                    const is_value_generic = ref.value != typed.missing_node and
                        self.typeHasVar(self.typed_tree.node(ref.value).ty);
                    if (!is_value_generic) {
                        if (found.slot) |slot| {
                            break :blk try self.program.addOp(self.current_function, .{
                                .tag = .get_slot,
                                .data = slot,
                            }, origin, try self.ssaTypeFor(node.ty));
                        }
                    }
                }
                if (ref.value == typed.missing_node) return self.unsupported(.references_failed_definition, origin);
                if (self.instantiationPairs(node)) |pairs| {
                    break :blk try self.lowerMono(self.tree_module, ref.symbol, ref.value, pairs, origin);
                }
                // A monomorphic fn def with no slot here (a module-private helper reached
                // through an export's template) still goes through lowerMono: its empty
                // substitution keys the recursion frame and the mono cache, so a
                // self-recursive helper closes over its own child function instead of
                // re-inlining its body forever.
                const ref_tag = self.typed_tree.node(ref.value).tag;
                if (ref_tag == .@"fn" or ref_tag == .multi_fn) {
                    break :blk try self.lowerMono(self.tree_module, ref.symbol, ref.value, &.{}, origin);
                }
                break :blk try self.lowerNode(ref.value);
            },
            // A native is call-only; a bare reference (not in callee position) has no runtime
            // value yet, so it only lowers through lowerApplyParts.
            .native_ref => error.Unsupported,
            .block => {
                const child = node.unary();
                if (child != typed.missing_node) return try self.lowerNode(child) else return 0;
            },
            .scope => try self.lowerScope(node_id),
            .literal => blk: {
                const ty = try self.substTy(node.ty);
                var bits = node.literalValue();
                if (ty == .float and node.ty != .float) {
                    bits = @bitCast(@as(f64, @floatFromInt(@as(i64, @bitCast(bits)))));
                } else if (ty == .decimal and node.ty != .decimal) {
                    bits = decimal_mod.fromInt(@bitCast(bits)) orelse
                        return self.unsupported(.int_exceeds_decimal, origin);
                }
                break :blk try self.program.addOp(self.current_function, .{
                    .tag = if (ty == .string or ty == .email or ty == .url or ty == .view) .const_str else .const_val,
                    .data = bits,
                }, origin, try self.ssaTypeFor(ty));
            },
            .list => try self.lowerList(node_id),
            .record => try self.lowerRecord(node_id),
            .table => try self.lowerTable(node_id),
            .get_field, .load_field, .get_item, .get_row, .load_column => blk: {
                const access = node.access();
                const receiver = try self.lowerNode(access.receiver);
                const tag: ssa.OpTag = switch (node.tag) {
                    .get_row => .get_row,
                    .get_item => .get_item,
                    .get_field, .load_field, .load_column => .get_field,
                    else => unreachable,
                };
                const position: u32 = switch (node.tag) {
                    .get_item, .get_row => access.index,
                    .get_field => @intCast(self.types.canonicalIndex(
                        try self.receiverFields(access.receiver, .record),
                        access.index,
                    )),
                    .load_field => try self.canonicalFieldPosition(
                        try self.receiverFields(access.receiver, .record),
                        access.index,
                    ),
                    .load_column => try self.canonicalFieldPosition(
                        try self.receiverFields(access.receiver, .table),
                        access.index,
                    ),
                    else => unreachable,
                };
                const ty = try self.ssaTypeFor(node.ty);
                if (node.tag == .get_item or node.tag == .get_row) {
                    break :blk try self.lowerPositional(receiver, tag, position, ty, origin);
                }
                break :blk try self.program.addOp(self.current_function, .{
                    .tag = tag,
                    .a = receiver,
                    .data = position,
                }, origin, ty);
            },
            .slice => blk: {
                const slice = node.sliceAccess();
                const receiver = try self.lowerNode(slice.receiver);
                const start = try self.program.addOp(self.current_function, .{
                    .tag = .const_val,
                    .data = slice.start,
                }, origin, .int);
                const end = try self.program.addOp(self.current_function, .{
                    .tag = .const_val,
                    .data = slice.end,
                }, origin, .int);
                break :blk try self.program.addOp(self.current_function, .{
                    .tag = .slice,
                    .a = receiver,
                    .b = start,
                    .c = end,
                }, origin, try self.ssaTypeFor(node.ty));
            },
            .variant => try self.lowerVariant(node_id),
            .widen_cast => try self.lowerWiden(node_id),
            .brand_cast => try self.lowerNode(node.unary()),
            .wrap_cast => try self.lowerWrap(node_id),
            .unwrap_cast => try self.lowerUnwrap(node_id),
            .view_wrap => try self.lowerViewWrap(node_id),
            .column_presentation => try self.lowerColumnPresentation(node_id),
            .face_value => try self.lowerFaceValue(node_id),
            .face_merge => try self.lowerFaceMerge(node_id),
            .@"if" => (try self.lowerIf(node_id, false)) orelse 0,
            .multi_fn => try self.lowerMultiFn(node_id),
            .pattern => error.Unsupported,
            .@"fn" => try self.lowerFn(node_id),
            .apply => try self.lowerApply(node_id),
            .perform => try self.lowerPerform(node_id),
            .read_table => try self.lowerReadTable(node_id),
            .parse_table => try self.lowerParseTable(node_id),
            .table_of => try self.lowerTableOf(node_id),
            .concat_all => try self.lowerConcatAll(node_id),
            .@"resume" => try self.lowerResume(node_id),
            .@"return" => try self.lowerReturn(node_id),
            .handle => try self.lowerHandle(node_id),
            .query => try self.lowerQuery(node_id),
            .aggregate, .nest, .reshape_spread, .reshape_unpivot, .join_key => error.Unsupported, // only valid as query spec children, handled in lowerQuery
            .expect_value => blk: {
                for (self.typed_tree.extras(node_id)) |expect_id| {
                    _ = try self.lowerAssert(expect_id);
                    if (self.blockTerminated()) break :blk 0;
                }
                break :blk try self.emitConst(0, origin);
            },
            .expect => error.Unsupported,
            .add,
            .sub,
            .mul,
            .div,
            .mod,
            .eq,
            .lt,
            .le,
            .gt,
            .ge,
            .in,
            .@"and",
            .@"or",
            => try self.lowerBinary(node_id),
            .or_else => try self.lowerOrElse(node_id),
            .neg,
            .not,
            => try self.lowerUnary(node_id),
        };
    }

    fn lowerVariant(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        const result_ty = try self.ssaTypeFor(node.ty);
        if (node.a == typed.missing_node) {
            const immediate = (@as(u64, node.b) << 1) | 1;
            return self.program.addOp(self.current_function, .{
                .tag = .const_val,
                .data = immediate,
            }, origin, result_ty);
        }
        const payload = try self.lowerNode(node.a);
        const payload_kind = ssa.slotKind(self.types, try self.ssaTypeFor(self.typed_tree.node(node.a).ty));
        return self.program.addOp(self.current_function, .{
            .tag = .make_variant,
            .a = payload,
            .data = ssa.packVariantMeta(node.b, payload_kind),
        }, origin, result_ty);
    }

    /// Numeric widening (`int` -> `decimal` / `float`), including null-preserving lifting
    /// across optionals (`int?` -> `decimal?` / `float?`).
    fn lowerWiden(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        const operand = try self.lowerNode(node.unary());
        const result_ty = self.types.unfolded(try self.substTy(node.ty));
        const result_ssa = try self.ssaTypeFor(result_ty);
        const dst_inner = switch (self.types.get(result_ty)) {
            .optional => |inner| inner,
            else => return self.program.addOp(self.current_function, .{
                .tag = .cast,
                .a = operand,
            }, origin, result_ssa),
        };
        const src_ty = self.types.unfolded(try self.substTy(self.typed_tree.node(node.unary()).ty));
        const src_inner = switch (self.types.get(src_ty)) {
            .optional => |inner| inner,
            else => return error.Unsupported,
        };
        const zero = try self.program.addOp(self.current_function, .{
            .tag = .const_val,
            .data = 0,
        }, origin, .int);
        const is_null = try self.program.addOp(self.current_function, .{
            .tag = .eq,
            .a = operand,
            .b = zero,
        }, origin, .bool);
        const branch_op = try self.program.addOp(self.current_function, .{
            .tag = .branch,
            .a = is_null,
        }, origin, .void);

        self.opAt(branch_op).b = try self.program.startBlock(self.current_function);
        const null_val = try self.program.addOp(self.current_function, .{
            .tag = .const_val,
            .data = 0,
        }, origin, result_ssa);
        const null_args = try self.addExtra(&.{null_val});
        const null_jump = try self.program.addOp(self.current_function, .{
            .tag = .jump,
            .b = null_args,
            .c = 1,
        }, origin, .void);

        self.opAt(branch_op).c = try self.program.startBlock(self.current_function);
        const unboxed = try self.program.addOp(self.current_function, .{
            .tag = .unbox,
            .a = operand,
        }, origin, try self.ssaTypeFor(src_inner));
        const dst_inner_ssa = try self.ssaTypeFor(dst_inner);
        const casted = try self.program.addOp(self.current_function, .{
            .tag = .cast,
            .a = unboxed,
        }, origin, dst_inner_ssa);
        const boxed = try self.program.addOp(self.current_function, .{
            .tag = .make_variant,
            .a = casted,
            .data = ssa.packVariantMeta(optional_some_tag, ssa.slotKind(self.types, dst_inner_ssa)),
        }, origin, result_ssa);
        const present_args = try self.addExtra(&.{boxed});
        const present_jump = try self.program.addOp(self.current_function, .{
            .tag = .jump,
            .b = present_args,
            .c = 1,
        }, origin, .void);

        const join = try self.program.startBlock(self.current_function);
        self.opAt(null_jump).data = join;
        self.opAt(present_jump).data = join;
        return self.program.addArg(self.current_function, result_ssa);
    }

    /// A present optional is a boxed Variant carrying the value; null stays the 0 pointer.
    /// Always boxing (never reusing the inner pointer) keeps nested optionals distinct.
    fn lowerWrap(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        const operand = try self.lowerNode(node.unary());
        const wrapped_ty = self.types.unfolded(try self.substTy(node.ty));
        const inner = switch (self.types.get(wrapped_ty)) {
            .optional => |inner| inner,
            else => return error.Unsupported,
        };
        return self.program.addOp(self.current_function, .{
            .tag = .make_variant,
            .a = operand,
            .data = ssa.packVariantMeta(optional_some_tag, ssa.slotKind(self.types, try self.ssaTypeFor(inner))),
        }, origin, wrapped_ty);
    }

    /// A non-null optional opens in place; null performs `!null` directly in the VM's `.unbox`
    /// instruction (matching division's `!div-by-zero` trap) so row expressions stay single-block
    /// and vectorize natively without a 4-block CFG diamond.
    fn lowerUnwrap(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        const operand = try self.lowerNode(node.unary());
        return self.program.addOp(self.current_function, .{
            .tag = .unbox,
            .a = operand,
        }, origin, try self.ssaTypeFor(node.ty));
    }

    /// A list item or table row by position: past the end there is no value, so like a null
    /// optional it performs !null.
    fn lowerPositional(self: *Builder, receiver: ssa.ValueId, tag: ssa.OpTag, index: u32, ty: typed.TypeId, origin: Atom) Error!ssa.ValueId {
        const len = try self.program.addOp(self.current_function, .{
            .tag = .len,
            .a = receiver,
        }, origin, .int);
        const position = try self.program.addOp(self.current_function, .{
            .tag = .const_val,
            .data = index,
        }, origin, .int);
        const past_end = try self.program.addOp(self.current_function, .{
            .tag = .ge,
            .a = position,
            .b = len,
        }, origin, .bool);
        return self.lowerPresentOrNull(past_end, .{ .tag = tag, .a = receiver, .data = index }, ty, origin);
    }

    /// Lowers as: branch (missing) into a perform block or a block computing `present`, both
    /// jumping to a join that carries the value.
    fn lowerPresentOrNull(self: *Builder, missing: ssa.ValueId, present: ssa.Op, ty: typed.TypeId, origin: Atom) Error!ssa.ValueId {
        const branch_op = try self.program.addOp(self.current_function, .{
            .tag = .branch,
            .a = missing,
        }, origin, .void);

        self.opAt(branch_op).b = try self.program.startBlock(self.current_function);
        const effect_id = try self.program.addOp(self.current_function, .{
            .tag = .const_val,
            .data = sym.Symbol.null.value(),
        }, origin, .int);
        const payload = try self.program.addOp(self.current_function, .{
            .tag = .const_val,
            .data = 0,
        }, origin, .int);
        const reply = try self.program.addOp(self.current_function, .{
            .tag = .perform,
            .a = effect_id,
            .b = payload,
        }, origin, ty);
        const null_args = try self.addExtra(&.{reply});
        const null_jump = try self.program.addOp(self.current_function, .{
            .tag = .jump,
            .b = null_args,
            .c = 1,
        }, origin, .void);

        self.opAt(branch_op).c = try self.program.startBlock(self.current_function);
        const value = try self.program.addOp(self.current_function, present, origin, ty);
        const present_args = try self.addExtra(&.{value});
        const present_jump = try self.program.addOp(self.current_function, .{
            .tag = .jump,
            .b = present_args,
            .c = 1,
        }, origin, .void);

        const join = try self.program.startBlock(self.current_function);
        self.opAt(null_jump).data = join;
        self.opAt(present_jump).data = join;
        return self.program.addArg(self.current_function, ty);
    }

    /// `lhs or-else rhs` only evaluates rhs when lhs is null. If the expression result is still
    /// optional, a present lhs flows through boxed; otherwise the present branch unboxes lhs.
    fn lowerOrElse(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        const bin = node.binary();
        const lhs = try self.lowerNode(bin.lhs);
        const result_ty = try self.substTy(node.ty);
        const result_ssa = try self.ssaTypeFor(result_ty);

        const zero = try self.program.addOp(self.current_function, .{
            .tag = .const_val,
            .data = 0,
        }, origin, .int);
        const is_null = try self.program.addOp(self.current_function, .{
            .tag = .eq,
            .a = lhs,
            .b = zero,
        }, origin, .bool);
        const branch_op = try self.program.addOp(self.current_function, .{
            .tag = .branch,
            .a = is_null,
        }, origin, .void);

        self.opAt(branch_op).b = try self.program.startBlock(self.current_function);
        const fallback = try self.lowerNode(bin.rhs);
        var fallback_jump: ?ssa.ValueId = null;
        if (!self.blockTerminated()) {
            const fallback_args = try self.addExtra(&.{fallback});
            fallback_jump = try self.program.addOp(self.current_function, .{
                .tag = .jump,
                .b = fallback_args,
                .c = 1,
            }, origin, .void);
        }

        self.opAt(branch_op).c = try self.program.startBlock(self.current_function);
        const present = if (self.types.typeIsNullable(result_ty))
            lhs
        else
            try self.program.addOp(self.current_function, .{
                .tag = .unbox,
                .a = lhs,
            }, origin, result_ssa);
        const present_args = try self.addExtra(&.{present});
        const present_jump = try self.program.addOp(self.current_function, .{
            .tag = .jump,
            .b = present_args,
            .c = 1,
        }, origin, .void);

        const join = try self.program.startBlock(self.current_function);
        if (fallback_jump) |j| self.opAt(j).data = join;
        self.opAt(present_jump).data = join;
        return self.program.addArg(self.current_function, result_ssa);
    }

    /// Whether a perform is a parameter read (payload = the default field of the param def's
    /// spec record) whose symbol is not shadowed by a binder in scope: the row-invariant shape
    /// safe to hoist.
    pub fn paramReadPerform(self: *const Builder, node: typed.Node, bound: ?[]const u32) bool {
        if (self.tree_module != self.module) return false;
        if (node.a == typed.missing_node) return false;
        const payload = self.typed_tree.node(node.a);
        const reads_def = switch (payload.tag) {
            .name_ref => true,
            .load_field => self.typed_tree.node(payload.access().receiver).tag == .name_ref,
            else => false,
        };
        if (!reads_def) return false;
        const symbol = node.b;
        if (bound) |items| {
            for (items) |item| {
                if (item == symbol) return false;
            }
        }
        for (self.checked_defs) |def| {
            if (def.symbol == symbol) return def.param_elem != .none;
        }
        return false;
    }

    /// Lowers a hoistable node in the enclosing (pre-closure) function and binds it to a
    /// synthetic local the closure captures like any free variable.
    fn hoistCapture(self: *Builder, node_id: typed.NodeId) Error!u32 {
        const value = try self.lowerNode(node_id);
        const synth = 0x8000_0000 | self.hoist_counter;
        self.hoist_counter += 1;
        try self.locals.append(self.allocator, .{
            .symbol = synth,
            .value = value,
            .function = self.current_function,
        });
        try self.hoists.append(self.allocator, .{ .tree = self.typed_tree, .node = node_id, .symbol = synth });
        return synth;
    }

    /// The local a node was hoisted into, when it is bound in the current function: the parent
    /// a closure is being scanned for, or a child that received it as a capture. A def body
    /// lowers once per instantiation site, so a hoist made for another function or tree is
    /// skipped and the node hoists again here.
    fn hoistedLocal(self: *const Builder, node_id: typed.NodeId) ?Local {
        var index = self.hoists.items.len;
        while (index > 0) {
            index -= 1;
            const hoist = self.hoists.items[index];
            if (hoist.tree != self.typed_tree or hoist.node != node_id) continue;
            const local = self.findLocal(hoist.symbol) orelse continue;
            if (local.function == self.current_function) return local;
        }
        return null;
    }

    /// A def lowered again for a new call site replaces its child's earlier capture list.
    pub fn recordClosureCaptures(self: *Builder, child: u32, captured: []const u32) !void {
        const symbols = try self.allocator.dupe(u32, captured);
        errdefer self.allocator.free(symbols);
        const entry = try self.closure_captures.fetchPut(self.allocator, child, symbols);
        if (entry) |previous| self.allocator.free(previous.value);
    }

    // Queries, row expressions, reshapes, and joins: lower_query.zig.
    pub const lowerQuery = lower_query.lowerQuery;
    pub const applyPerformsFiberEffect = lower_query.applyPerformsFiberEffect;
    pub const lowerReshape = lower_query.lowerReshape;
    pub const lowerSort = lower_query.lowerSort;
    pub const lowerAggregate = lower_query.lowerAggregate;
    pub const lowerGroupVerb = lower_query.lowerGroupVerb;
    pub const lowerRunningVerb = lower_query.lowerRunningVerb;
    pub const lowerFlatten = lower_query.lowerFlatten;
    pub const lowerEmbed = lower_query.lowerEmbed;

    fn lowerFn(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        return self.lowerFnCapturing(node_id, null);
    }

    pub fn lowerFnCapturing(self: *Builder, node_id: typed.NodeId, leading_capture: ?u32) Error!ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        const fn_ty = self.types.unfolded(try self.substTy(node.ty));
        if (self.typeHasVar(fn_ty)) return self.unsupported(.polymorphic_value_unsupported, origin);
        const func_ty = switch (self.types.get(fn_ty)) {
            .func => |f| f,
            else => return error.Unsupported,
        };
        const parts = node.func();
        const param_symbols = node.fnParams(self.typed_tree);
        if (param_symbols.len != func_ty.params.len) return error.Unsupported;

        const effects_ty = func_ty.effects;

        var params: std.ArrayList(ClosureParam) = .empty;
        defer params.deinit(self.allocator);
        for (param_symbols, func_ty.params) |symbol, param_ty| {
            try params.append(self.allocator, .{
                .symbol = symbol,
                .ty = try self.ssaTypeFor(param_ty),
            });
        }
        return self.lowerClosure(.{
            .params = params.items,
            .leading_capture = leading_capture,
            .claim_recursion = true,
            .effects = self.types.classifyEffectRow(effects_ty),
            .closure_ty = fn_ty,
            .origin = origin,
        }, &.{parts.body}, TailBody{ .node_id = parts.body });
    }

    pub const ClosureParam = struct {
        /// Bound symbol inside the child function, or `0` for anonymous positional parameters
        /// (e.g. `multi_fn` scrutinees passed to the body emitter).
        symbol: u32,
        ty: typed.TypeId,
    };

    pub const ClosureSpec = struct {
        params: []const ClosureParam,
        /// Additional symbols bound inside the body (e.g. `$row` inside an effectful fiber loop)
        /// so free-variable scanning does not capture outer locals of the same name.
        extra_bound: []const u32 = &.{},
        /// A symbol captured first whether or not the body reads it; otherwise captures follow
        /// first-use order.
        leading_capture: ?u32 = null,
        /// Enable row-body hoisting while scanning free variables (query/chart row closures).
        hoist_rows: bool = false,
        /// Claim `mono_self` so a generic recursive fn resolves self-references to this child.
        claim_recursion: bool = false,
        /// Effect summary from the type checker; refined by a structural op scan after lowering.
        effects: ssa.EffectSummary = .pure,
        /// SSA TypeId attached to the resulting `.closure` op in the parent function.
        closure_ty: typed.TypeId = ssa.opaque_object,
        origin: Atom,
    };

    const TailBody = struct {
        node_id: typed.NodeId,

        pub fn emit(self: TailBody, b: *Builder, _: []const ssa.ValueId) Error!?ssa.ValueId {
            return b.lowerTail(self.node_id);
        }
    };

    pub const ClosureParts = struct {
        func_index: u32,
        /// Captured SSA values in the enclosing function; caller owns this slice.
        captures: []ssa.ValueId,
    };

    /// Unified closure child-function builder shared by `fn`, `multi_fn`, handlers, query row
    /// expressions, outlined arms, and computed chart columns: optionally enables row hoisting,
    /// scans free variables across `scan_nodes`, creates the child function, binds params and
    /// captures, invokes `body_ctx.emit(b, param_values)`, stamps purity, and resolves the
    /// captured SSA values in the enclosing function.
    pub fn lowerClosureParts(
        self: *Builder,
        spec: ClosureSpec,
        scan_nodes: []const typed.NodeId,
        body_ctx: anytype,
    ) Error!ClosureParts {
        const hoists_base = self.hoists.items.len;
        defer if (spec.hoist_rows) self.hoists.shrinkRetainingCapacity(hoists_base);

        var captured: std.ArrayList(u32) = .empty;
        defer captured.deinit(self.allocator);
        var bound: std.ArrayList(u32) = .empty;
        defer bound.deinit(self.allocator);
        var to_hoist: std.ArrayList(typed.NodeId) = .empty;
        defer to_hoist.deinit(self.allocator);
        for (spec.params) |param| {
            if (param.symbol != 0) try bound.append(self.allocator, param.symbol);
        }
        try bound.appendSlice(self.allocator, spec.extra_bound);
        if (spec.leading_capture) |symbol| try captured.append(self.allocator, symbol);
        const hoist_list: ?*std.ArrayList(typed.NodeId) = if (spec.hoist_rows) &to_hoist else null;
        for (scan_nodes) |scan_node| try self.scanFree(scan_node, &bound, &captured, hoist_list);
        for (to_hoist.items) |hoist_node| {
            const synth = if (self.hoistedLocal(hoist_node)) |local|
                local.symbol
            else
                try self.hoistCapture(hoist_node);
            try appendFree(self.allocator, &captured, synth);
        }

        var capture_types: std.ArrayList(typed.TypeId) = .empty;
        defer capture_types.deinit(self.allocator);
        for (captured.items) |symbol| {
            const outer = self.findLocal(symbol) orelse return self.unsupported(.cross_function_capture, spec.origin);
            const ty = self.program.functions.items[outer.function].types.items[outer.value];
            try capture_types.append(self.allocator, ty);
        }

        const child = try self.program.addChildFunction();
        try self.recordClosureCaptures(child, captured.items);
        const recursing = if (spec.claim_recursion) try self.claimRecursion(child) else false;
        defer if (recursing) {
            _ = self.recursion.pop();
        };

        {
            const fn_guard = FunctionGuard.begin(self, child);
            defer fn_guard.end(self);

            var param_values = try std.ArrayList(ssa.ValueId).initCapacity(self.allocator, spec.params.len);
            defer param_values.deinit(self.allocator);
            for (spec.params) |param| {
                const value = try self.program.addArg(child, param.ty);
                param_values.appendAssumeCapacity(value);
                if (param.symbol != 0) {
                    try self.locals.append(self.allocator, .{
                        .symbol = param.symbol,
                        .value = value,
                        .function = child,
                    });
                }
            }
            for (captured.items, capture_types.items) |symbol, capture_ty| {
                const value = try self.program.addArg(child, capture_ty);
                try self.locals.append(self.allocator, .{
                    .symbol = symbol,
                    .value = value,
                    .function = child,
                });
            }

            if (try body_ctx.emit(self, param_values.items)) |body| {
                _ = try self.program.addOp(child, .{
                    .tag = .ret,
                    .a = body,
                }, spec.origin, .void);
            }
        }

        var effects = spec.effects;
        const child_fn = &self.program.functions.items[child];
        const codes = child_fn.codes.items;
        const tys = child_fn.types.items;
        for (codes, tys) |op, ty| {
            switch (op.tag) {
                .perform => {
                    if (isTrapPerform(codes, op)) {
                        effects.abort_traps = true;
                    } else {
                        effects.general_effects = true;
                    }
                },
                .div, .mod, .unbox, .assert => effects.abort_traps = true,
                .get_slot => effects.reads_ambient = true,
                .call_native => if (op.a != 0) {
                    effects.abort_traps = true;
                },
                .@"resume" => effects.general_effects = true,
                .call, .tail_call, .call_self, .tail_call_self => if (op.data != 0) {
                    effects.general_effects = true;
                },
                else => if (ssa.info(op.tag).effect == .decimal_trapping and ty == .decimal) {
                    effects.abort_traps = true;
                },
            }
        }
        child_fn.effects = effects;

        var capture_values = try std.ArrayList(ssa.ValueId).initCapacity(self.allocator, captured.items.len);
        errdefer capture_values.deinit(self.allocator);
        for (captured.items) |symbol| {
            const value = self.localValue(symbol) catch |err| switch (err) {
                error.Unsupported => return self.unsupported(.cross_function_capture, spec.origin),
                else => return err,
            } orelse return self.unsupported(.cross_function_capture, spec.origin);
            capture_values.appendAssumeCapacity(value);
        }
        return .{
            .func_index = child,
            .captures = try capture_values.toOwnedSlice(self.allocator),
        };
    }

    pub fn lowerClosure(
        self: *Builder,
        spec: ClosureSpec,
        scan_nodes: []const typed.NodeId,
        body_ctx: anytype,
    ) Error!ssa.ValueId {
        const parts = try self.lowerClosureParts(spec, scan_nodes, body_ctx);
        defer self.allocator.free(parts.captures);
        const start = try self.addExtra(parts.captures);
        return self.program.addOp(self.current_function, .{
            .tag = .closure,
            .b = start,
            .c = @intCast(parts.captures.len),
            .data = parts.func_index,
        }, spec.origin, spec.closure_ty);
    }

    pub fn lowerClosureBody(
        self: *Builder,
        params: []const ClosureParam,
        body_node: typed.NodeId,
        origin: Atom,
        leading_capture: ?u32,
    ) Error!ssa.ValueId {
        return self.lowerClosure(.{
            .params = params,
            .leading_capture = leading_capture,
            .origin = origin,
        }, &.{body_node}, TailBody{ .node_id = body_node });
    }

    /// Side-effect-free collection of free variables of a fn body in first-use order: name refs
    /// that are neither bound inside the body nor resolvable as defs, but are locals of an
    /// enclosing fn. When `to_hoist` is non-null, row-invariant param performs and slot-linked
    /// defs are recorded there for the caller to lower in the enclosing function before entering
    /// the child closure.
    pub fn scanFree(
        self: *Builder,
        node_id: typed.NodeId,
        bound: *std.ArrayList(u32),
        out: *std.ArrayList(u32),
        to_hoist: ?*std.ArrayList(typed.NodeId),
    ) Error!void {
        // An already-hoisted node reads its synthetic capture: report it free, don't descend.
        if (self.hoistedLocal(node_id)) |local| return appendFree(self.allocator, out, local.symbol);
        const node = self.typed_tree.node(node_id);
        switch (node.tag) {
            .perform => if (node.a != typed.missing_node) {
                if (to_hoist) |hoist_out| {
                    if (self.paramReadPerform(node, bound.items)) {
                        return appendFree(self.allocator, hoist_out, node_id);
                    }
                }
                try self.scanFree(node.a, bound, out, to_hoist);
            },
            .handle => {
                const parts = node.handle(self.typed_tree);
                // Do not hoist effects out from under a handler that may intercept them.
                try self.scanFree(parts.rest, bound, out, null);
                const base = bound.items.len;
                defer bound.shrinkRetainingCapacity(base);
                if (parts.param != 0) try bound.append(self.allocator, parts.param);
                try bound.append(self.allocator, sym.Symbol.@"resume".value());
                try self.scanFree(parts.body, bound, out, to_hoist);
            },
            .face_value, .face_merge => {
                if (node.c != 0) return;
                if (node.tag == .face_value) {
                    for (node.faceValuePayload(self.typed_tree)) |item| {
                        try self.scanFree(item, bound, out, to_hoist);
                    }
                } else {
                    try self.scanFree(node.a, bound, out, to_hoist);
                    try self.scanFree(node.b, bound, out, to_hoist);
                }
            },
            .name_ref => {
                const ref = node.nameRef();
                if (ref.value != typed.missing_node and check.staticFaceSymbol(self.typed_tree, ref.value) != 0) return;
                if (to_hoist) |hoist_out| {
                    if (self.tree_module == self.module and ref.value != typed.missing_node and
                        self.linkFor(ref.symbol) != null and !self.defIsGeneric(ref.symbol))
                    {
                        return appendFree(self.allocator, hoist_out, node_id);
                    }
                }
                if (ref.value != typed.missing_node) {
                    // A recursive self-reference rebuilds its closure here, reading the
                    // recursing function's captures.
                    if (self.recursionFor(self.tree_module, ref.symbol, try self.substTy(node.ty))) |child| {
                        for (self.closure_captures.get(child) orelse &.{}) |symbol| {
                            try appendFree(self.allocator, out, symbol);
                        }
                    }
                    return;
                }
                for (bound.items) |item| {
                    if (item == ref.symbol) return;
                }
                for (out.items) |item| {
                    if (item == ref.symbol) return;
                }
                for (self.locals.items) |local| {
                    if (local.symbol == ref.symbol) {
                        try out.append(self.allocator, ref.symbol);
                        return;
                    }
                }
            },
            .@"fn" => {
                const base = bound.items.len;
                defer bound.shrinkRetainingCapacity(base);
                for (node.fnParams(self.typed_tree)) |symbol| {
                    try bound.append(self.allocator, symbol);
                }
                try self.scanFree(node.func().body, bound, out, to_hoist);
            },
            .apply => {
                const parts = node.apply(self.typed_tree);
                const callee_node = self.typed_tree.node(parts.callee);
                // `input pick` and `field label pick` reference control cells by symbol without
                // evaluating their control argument; skip it so dead param reads are not hoisted.
                if (callee_node.tag == .native_ref) {
                    if (parts.args.len == 1 and callee_node.nativeId() == native_mod.lookupShort("input").?) return;
                    if (parts.args.len == 2 and callee_node.nativeId() == native_mod.lookupShort("field").?) {
                        try self.scanFree(parts.args[0], bound, out, to_hoist);
                        return;
                    }
                }
                try self.scanFree(parts.callee, bound, out, to_hoist);
                for (parts.args) |arg| {
                    try self.scanFree(arg, bound, out, to_hoist);
                }
            },
            .query => {
                // The table is in the outer scope; the spec bodies see the row binder $row.
                const items = self.typed_tree.extra.slice(node.range());
                if (items.len == 0) return;
                try self.scanFree(items[0], bound, out, to_hoist);
                const verb: sym.Symbol = @fromBackingInt(node.c);
                if (verb == .embed or verb == .lookup) {
                    // t2 is evaluated in the outer scope; items[2..] are column-name markers.
                    if (items.len > 1) try self.scanFree(items[1], bound, out, to_hoist);
                    return;
                }
                const base = bound.items.len;
                defer bound.shrinkRetainingCapacity(base);
                try bound.append(self.allocator, sym.Symbol.@"$row".value());
                for (items[1..]) |spec| try self.scanFree(spec, bound, out, to_hoist);
            },
            .scope => {
                const base = bound.items.len;
                defer bound.shrinkRetainingCapacity(base);
                for (self.typed_tree.extras(node_id)) |item_id| {
                    const item = self.typed_tree.node(item_id);
                    if (item.tag == .binding) {
                        try self.scanFree(item.binding().value, bound, out, to_hoist);
                        try bound.append(self.allocator, item.binding().symbol);
                    } else {
                        try self.scanFree(item_id, bound, out, to_hoist);
                    }
                }
            },
            .multi_fn => {
                const multi_fn = node.multiFn(self.typed_tree);
                for (0..multi_fn.count()) |i| {
                    const clause = multi_fn.clause(i);
                    const base = bound.items.len;
                    for (clause.patterns) |pat| {
                        try self.collectPatternBinders(pat, bound);
                    }
                    if (clause.guard != typed.missing_node) try self.scanFree(clause.guard, bound, out, to_hoist);
                    try self.scanFree(clause.body, bound, out, to_hoist);
                    bound.shrinkRetainingCapacity(base);
                }
            },
            .document, .paragraph => {},
            else => {
                const Ctx = struct {
                    b: *Builder,
                    bound: *std.ArrayList(u32),
                    out: *std.ArrayList(u32),
                    to_hoist: ?*std.ArrayList(typed.NodeId),
                };
                try self.typed_tree.forEachChild(node_id, Ctx{ .b = self, .bound = bound, .out = out, .to_hoist = to_hoist }, struct {
                    fn visit(c: Ctx, child: typed.NodeId) Error!void {
                        try c.b.scanFree(child, c.bound, c.out, c.to_hoist);
                    }
                }.visit);
            },
        }
    }

    // Monomorphization and type substitution: lower_mono.zig.
    pub const instantiationPairs = lower_mono.instantiationPairs;
    pub const templateFor = lower_mono.templateFor;
    pub const lowerTemplateRef = lower_mono.lowerTemplateRef;
    pub const lowerTemplateMono = lower_mono.lowerTemplateMono;
    pub const lowerMono = lower_mono.lowerMono;
    pub const lowerCallCallee = lower_mono.lowerCallCallee;
    pub const claimRecursion = lower_mono.claimRecursion;
    pub const recloseAt = lower_mono.recloseAt;
    pub const recursionFor = lower_mono.recursionFor;
    pub const defIsGeneric = lower_mono.defIsGeneric;
    pub const typeHasVar = lower_mono.typeHasVar;
    pub const substTy = lower_mono.substTy;
    pub const substituteType = lower_mono.substituteType;

    pub fn findLocal(self: *const Builder, symbol: u32) ?Local {
        var index = self.locals.items.len;
        while (index > 0) {
            index -= 1;
            if (self.locals.items[index].symbol == symbol) return self.locals.items[index];
        }
        return null;
    }

    /// Lowers an expression in tail position: a call becomes a tail_call terminator and an
    /// if chain propagates tail position into its arms. Returns null when every path ended
    /// in a tail call, leaving nothing to ret.
    pub fn lowerTail(self: *Builder, node_id: typed.NodeId) Error!?ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        return switch (node.tag) {
            .apply => {
                // A native call yields a value rather than reusing the frame, so it rets normally.
                if (self.typed_tree.node(node.apply(self.typed_tree).callee).tag == .native_ref) {
                    const v = try self.lowerNode(node_id);
                    return if (self.blockTerminated()) null else v;
                }
                _ = try self.lowerApplyParts(node_id, .tail_call);
                return null;
            },
            .@"if" => try self.lowerIf(node_id, true),
            .scope => try self.lowerScopeInner(node_id, true),
            .@"return" => {
                _ = try self.lowerReturn(node_id);
                return null;
            },
            else => {
                const v = try self.lowerNode(node_id);
                return if (self.blockTerminated()) null else v;
            },
        };
    }

    fn lowerApply(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        return self.lowerApplyParts(node_id, .call);
    }

    fn lowerPerform(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        const effect_id = try self.program.addOp(self.current_function, .{
            .tag = .const_val,
            .data = node.b,
        }, origin, .int);
        const payload = if (node.a != typed.missing_node)
            try self.lowerNode(node.a)
        else
            try self.program.addOp(self.current_function, .{
                .tag = .const_val,
                .data = 0,
            }, origin, .int);
        return self.program.addOp(self.current_function, .{
            .tag = .perform,
            .a = effect_id,
            .b = payload,
        }, origin, try self.ssaTypeFor(node.ty));
    }

    // Lists, records, table literals, and table reads: lower_table.zig.
    pub const ValidatedRow = lower_table.ValidatedRow;
    pub const validatedClosedRow = lower_table.validatedClosedRow;
    pub const validatedClosedTableRow = lower_table.validatedClosedTableRow;
    pub const lowerReadTable = lower_table.lowerReadTable;
    pub const lowerConcatAll = lower_table.lowerConcatAll;
    pub const emptySequence = lower_table.emptySequence;
    pub const lowerTableOf = lower_table.lowerTableOf;
    pub const lowerParseTable = lower_table.lowerParseTable;
    pub const readTableFormat = lower_table.readTableFormat;
    pub const lowerList = lower_table.lowerList;
    pub const literalBitsExtra = lower_table.literalBitsExtra;
    pub const literalCell = lower_table.literalCell;
    pub const lowerRecord = lower_table.lowerRecord;
    pub const lowerTable = lower_table.lowerTable;

    fn lowerResume(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        const cont = (try self.localValue(sym.Symbol.@"resume".value())) orelse
            return error.Unsupported;
        const arg = try self.lowerNode(node.a);
        return self.program.addOp(self.current_function, .{
            .tag = .@"resume",
            .a = cont,
            .b = arg,
        }, origin, try self.ssaTypeFor(node.ty));
    }

    /// The rest of the block stays inline between push and pop; only the handler becomes a
    /// (payload, continuation) closure. Handlers whose every resume is in tail position run
    /// inline at the perform site, so they are flagged for the VM's fast path.
    fn lowerHandle(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        const parts = node.handle(self.typed_tree);

        const payload_ty = try self.substTy(parts.payload_ty);
        const handler_params = [_]ClosureParam{
            .{ .symbol = parts.param, .ty = try self.ssaTypeFor(payload_ty) },
            .{ .symbol = sym.Symbol.@"resume".value(), .ty = .int },
        };
        const handler_closure = try self.lowerClosureBody(&handler_params, parts.body, origin, null);

        const effect_id = try self.program.addOp(self.current_function, .{
            .tag = .const_val,
            .data = parts.tag,
        }, origin, .int);
        const push = try self.program.addOp(self.current_function, .{
            .tag = .handle_push,
            .a = handler_closure,
            .b = effect_id,
            .data = @intFromBool(!self.handlerNeedsCapture(parts.body, true)),
        }, origin, .void);
        const rest = try self.lowerNode(parts.rest);
        const pop_input = if (self.blockTerminated()) blk: {
            // An early `return` inside `rest` terminates its block; emit the abort landing pad
            // in a fresh block so `handle_pop` is never placed after a terminator.
            _ = try self.program.startBlock(self.current_function);
            break :blk try self.program.addOp(self.current_function, .{
                .tag = .const_val,
                .data = 0,
            }, origin, try self.ssaTypeFor(node.ty));
        } else rest;
        return self.program.addOp(self.current_function, .{
            .tag = .handle_pop,
            .a = pop_input,
            .b = push,
        }, origin, try self.ssaTypeFor(node.ty));
    }

    /// A handler needs its continuation captured only when a resume's value is used (resume
    /// in non-tail position). Tail-ness propagates through if-chain arms and the final
    /// expression of a scope; a nested handle's rest belongs to this handler but never in
    /// tail position, and its body binds its own resume.
    fn handlerNeedsCapture(self: *Builder, node_id: typed.NodeId, tail: bool) bool {
        if (node_id == typed.missing_node) return false;
        const node = self.typed_tree.node(node_id);
        return switch (node.tag) {
            .document, .paragraph => false,
            .@"resume" => !tail or self.handlerNeedsCapture(node.a, false),
            .@"if" => {
                const items = self.typed_tree.extras(node_id);
                var index: usize = 0;
                while (index + 1 < items.len) : (index += 2) {
                    if (self.handlerNeedsCapture(items[index], false)) return true;
                    if (self.handlerNeedsCapture(items[index + 1], tail)) return true;
                }
                return false;
            },
            .scope => {
                const items = self.typed_tree.extras(node_id);
                for (items, 0..) |item_id, idx| {
                    const is_last = idx + 1 == items.len;
                    const item_tag = self.typed_tree.node(item_id).tag;
                    const item_tail = tail and is_last and item_tag != .binding and item_tag != .expect_value;
                    if (self.handlerNeedsCapture(item_id, item_tail)) return true;
                }
                return false;
            },
            .block => self.handlerNeedsCapture(node.blockInner(), tail),
            .handle => self.handlerNeedsCapture(node.handle(self.typed_tree).rest, false),
            .query => {
                const items = self.typed_tree.extra.slice(node.range());
                if (items.len == 0) return false;
                if (self.handlerNeedsCapture(items[0], false)) return true;
                const verb: sym.Symbol = @fromBackingInt(node.c);
                if (verb == .embed or verb == .lookup) {
                    return items.len > 1 and self.handlerNeedsCapture(items[1], false);
                }
                for (items[1..]) |child| {
                    if (self.handlerNeedsCapture(child, false)) return true;
                }
                return false;
            },
            else => blk: {
                var found = false;
                const Ctx = struct { b: *Builder, found: *bool };
                self.typed_tree.forEachChild(node_id, Ctx{ .b = self, .found = &found }, struct {
                    fn visit(c: Ctx, child: typed.NodeId) void {
                        if (!c.found.* and c.b.handlerNeedsCapture(child, false)) c.found.* = true;
                    }
                }.visit);
                break :blk found;
            },
        };
    }

    fn lowerApplyParts(self: *Builder, node_id: typed.NodeId, tag: ssa.OpTag) Error!ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        const parts = node.apply(self.typed_tree);
        const callee_node = self.typed_tree.node(parts.callee);
        if (callee_node.tag == .native_ref) {
            // `input pick` and `field label pick` name a state or source-control cell; the
            // checker has made sure the argument names a control def of this page, so its value
            // is never read here.
            if (parts.args.len == 1 and callee_node.nativeId() == native_mod.lookupShort("input").?) {
                if (self.tree_module != self.module) return error.Unsupported;
                const symbol = self.typed_tree.node(parts.args[0]).b;
                const target = for (self.cells) |cell| {
                    if (cell.isDef() and cell.name == symbol) break cell.id;
                } else return error.Unsupported;
                return self.emitNative("__view_control", &.{
                    try self.emitConst(@bitCast(target.atom), origin),
                    try self.emitConst(target.module, origin),
                }, origin);
            }
            if (parts.args.len == 2 and callee_node.nativeId() == native_mod.lookupShort("field").?) {
                if (self.tree_module != self.module) return error.Unsupported;
                const symbol = self.typed_tree.node(parts.args[1]).b;
                const target = for (self.cells) |cell| {
                    if (cell.isDef() and cell.name == symbol) break cell.id;
                } else return error.Unsupported;
                const label = try self.lowerNode(parts.args[0]);
                const control_view = try self.emitNative("__view_control", &.{
                    try self.emitConst(@bitCast(target.atom), origin),
                    try self.emitConst(target.module, origin),
                }, origin);
                return self.emitNative("__view_field", &.{ label, control_view }, origin);
            }
            var native_args: std.ArrayList(u32) = .empty;
            defer native_args.deinit(self.allocator);
            for (parts.args) |arg| {
                try native_args.append(self.allocator, try self.lowerNode(arg));
            }
            var native_id = callee_node.nativeId();
            if (native_mod.isNumericPoly(native_id)) {
                if (parts.args.len == 0) return error.Unsupported;
                const arg_ty = self.types.unfolded(try self.substTy(self.typed_tree.nodeType(parts.args[0])));
                const kind: native_mod.NumericKind = switch (arg_ty) {
                    .int => .int,
                    .float => .float,
                    .decimal => .decimal,
                    else => return error.Unsupported,
                };
                native_id = native_mod.specializeNumeric(native_id, kind) orelse return error.Unsupported;
            }
            // Dict constructors (`dict-from-lists`, `__dict_empty`) bake a packed 4-byte
            // `DictMeta` constant at lowering so dict operations never consult `TypeTable`.
            if (native_mod.isDictConstructor(native_id)) {
                const dict_ty = self.types.unfolded(try self.substTy(node.ty));
                const meta: obj_mod.DictMeta = switch (self.types.get(dict_ty)) {
                    .dict => |d| .{
                        .key_dt = type_abi.dataTypeFor(self.types, d.key) orelse .int64,
                        .key_nullable = self.types.typeIsNullable(d.key),
                        .val_dt = type_abi.dataTypeFor(self.types, d.value) orelse .int64,
                        .val_nullable = self.types.typeIsNullable(d.value),
                    },
                    else => .{},
                };
                try native_args.append(self.allocator, try self.emitConst(meta.pack(), origin));
            }
            // A witness native (e.g. show, to-csv, columns) needs the static type of one argument
            // the value-passing ABI would erase; bake it as a trailing TypeId const.
            if (native_mod.entries[native_id].witness) |index| {
                const arg_ty = try self.substTy(self.typed_tree.nodeType(parts.args[index]));
                try native_args.append(self.allocator, try self.emitConst(@backingInt(arg_ty), origin));
            }
            const start = try self.addExtra(native_args.items);
            return self.program.addOp(self.current_function, .{
                .tag = .call_native,
                .a = @intFromBool(self.types.performs(try self.substTy(callee_node.ty))),
                .b = start,
                .c = @intCast(native_args.items.len),
                .data = native_id,
            }, origin, try self.ssaTypeFor(node.ty));
        }
        const call_performs = try self.applyPerformsFiberEffect(callee_node, parts.args);
        // A direct self-call targets the running frame's own prototype, so it needs no closure
        // value (call-self); only when the callee is some other value do we materialize it.
        if (try self.directSelfCall(parts.callee)) {
            var args: std.ArrayList(u32) = .empty;
            defer args.deinit(self.allocator);
            for (parts.args) |arg| {
                try args.append(self.allocator, try self.lowerNode(arg));
            }
            const start = try self.addExtra(args.items);
            const self_tag: ssa.OpTag = if (tag == .tail_call) .tail_call_self else .call_self;
            return self.program.addOp(self.current_function, .{
                .tag = self_tag,
                .b = start,
                .c = @intCast(args.items.len),
                .data = @intFromBool(call_performs),
            }, origin, try self.ssaTypeFor(node.ty));
        }

        const callee = try self.lowerCallCallee(parts.callee, parts.args, origin);
        const callee_op = self.program.functions.items[self.current_function].codes.items[callee];
        const impure_callee = callee_op.tag == .closure and self.program.functions.items[callee_op.funcIndex()].effects.general_effects;

        var args: std.ArrayList(u32) = .empty;
        defer args.deinit(self.allocator);
        for (parts.args) |arg| {
            try args.append(self.allocator, try self.lowerNode(arg));
        }
        const start = try self.addExtra(args.items);
        return self.program.addOp(self.current_function, .{
            .tag = tag,
            .a = callee,
            .b = start,
            .c = @intCast(args.items.len),
            .data = @intFromBool(call_performs or impure_callee),
        }, origin, try self.ssaTypeFor(node.ty));
    }

    /// A call is a direct self-call when its callee is the seeded self-reference of the generic def
    /// whose monomorphic instance is the function currently being built: i.e. the recursion frame
    /// for that symbol resolves to current_function. Then the target is the running frame's own
    /// prototype, reachable without a closure value. A self-reference inside a nested closure
    /// resolves to a different function, so it stays on the closure path.
    fn directSelfCall(self: *Builder, callee: typed.NodeId) Error!bool {
        const node = self.typed_tree.node(callee);
        if (node.tag != .name_ref) return false;
        const ref = node.nameRef();
        if (ref.value == typed.missing_node) return false;
        const target = self.recursionFor(self.tree_module, ref.symbol, try self.substTy(node.ty)) orelse return false;
        if (target != self.current_function) return false;
        // call-self / tail-call-self pass only explicit arguments, so functions carrying captures
        // must re-materialize their closure and go through ordinary call/tail_call.
        if (self.closure_captures.get(target)) |caps| return caps.len == 0;
        return true;
    }

    /// Resolves a local bound in the current function; a local from an enclosing function
    /// that was not captured into `current_function` is an error, and an unknown symbol returns
    /// null so callers can check recursion frames or defs.
    pub fn localValue(self: *Builder, symbol: u32) Error!?ssa.ValueId {
        var index = self.locals.items.len;
        while (index > 0) {
            index -= 1;
            const local = self.locals.items[index];
            if (local.symbol != symbol) continue;
            if (local.function != self.current_function) return error.Unsupported;
            return local.value;
        }
        return null;
    }

    fn lowerIf(self: *Builder, node_id: typed.NodeId, tail: bool) Error!?ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        const items = self.typed_tree.extras(node_id);
        if (node.ty == .void and !self.ifHasFallback(items)) {
            try self.lowerPartialIf(items, origin);
            return null;
        }

        var jump_ops: std.ArrayList(ssa.ValueId) = .empty;
        defer jump_ops.deinit(self.allocator);

        var index: usize = 0;
        while (index + 1 < items.len) : (index += 2) {
            const is_last = index + 2 >= items.len;
            var branch_op: ssa.ValueId = 0;
            if (!is_last and items[index] != typed.missing_node) {
                const cond = try self.lowerNode(items[index]);
                branch_op = try self.program.addOp(self.current_function, .{
                    .tag = .branch,
                    .a = cond,
                }, origin, .void);
                self.opAt(branch_op).b = try self.program.startBlock(self.current_function);
            }
            const value: ?ssa.ValueId = if (tail)
                try self.lowerTail(items[index + 1])
            else blk: {
                const v = try self.lowerNode(items[index + 1]);
                break :blk if (self.blockTerminated()) null else v;
            };
            if (value) |carried| {
                const args = try self.addExtra(&.{carried});
                try jump_ops.append(self.allocator, try self.program.addOp(self.current_function, .{
                    .tag = .jump,
                    .b = args,
                    .c = 1,
                }, origin, .void));
            }
            if (!is_last and items[index] != typed.missing_node) {
                self.opAt(branch_op).c = try self.program.startBlock(self.current_function);
            }
        }

        if (jump_ops.items.len == 0) return null;
        const join_block = try self.program.startBlock(self.current_function);
        for (jump_ops.items) |jump_op| self.opAt(jump_op).data = join_block;
        return try self.program.addArg(self.current_function, try self.ssaTypeFor(node.ty));
    }

    fn ifHasFallback(self: *Builder, items: []const typed.NodeId) bool {
        _ = self;
        return items.len >= 2 and items[items.len - 2] == typed.missing_node;
    }

    fn lowerPartialIf(self: *Builder, items: []const typed.NodeId, origin: Atom) Error!void {
        var fallthrough_jumps: std.ArrayList(ssa.ValueId) = .empty;
        defer fallthrough_jumps.deinit(self.allocator);

        var index: usize = 0;
        while (index + 1 < items.len) : (index += 2) {
            if (items[index] == typed.missing_node) {
                _ = try self.lowerNode(items[index + 1]);
                break;
            }
            const cond = try self.lowerNode(items[index]);
            const branch_op = try self.program.addOp(self.current_function, .{
                .tag = .branch,
                .a = cond,
            }, origin, .void);
            self.opAt(branch_op).b = try self.program.startBlock(self.current_function);
            _ = try self.lowerNode(items[index + 1]);
            if (!self.blockTerminated()) {
                const args = try self.addExtra(&.{});
                try fallthrough_jumps.append(self.allocator, try self.program.addOp(self.current_function, .{
                    .tag = .jump,
                    .b = args,
                    .c = 0,
                }, origin, .void));
            }
            self.opAt(branch_op).c = try self.program.startBlock(self.current_function);
        }

        const after_block = self.currentBlock();
        for (fallthrough_jumps.items) |jump_op| self.opAt(jump_op).data = after_block;
    }

    pub fn currentBlock(self: *Builder) u32 {
        const f = &self.program.functions.items[self.current_function];
        return @intCast(f.block_starts.items.len - 1);
    }

    pub fn blockTerminated(self: *const Builder) bool {
        const f = &self.program.functions.items[self.current_function];
        const start = f.block_starts.items[f.block_starts.items.len - 1];
        if (f.codes.items.len <= start) return false;
        return switch (f.codes.items[f.codes.items.len - 1].tag) {
            .ret, .jump, .branch, .tail_call, .tail_call_self => true,
            else => false,
        };
    }

    fn lowerReturn(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        const value = try self.lowerNode(node.returnValue());
        _ = try self.program.addOp(self.current_function, .{
            .tag = .ret,
            .a = value,
        }, origin, .void);
        return 0;
    }

    // Pattern matching and multi-clause functions: lower_match.zig.
    pub const lowerMultiFn = lower_match.lowerMultiFn;
    pub const compileMatch = lower_match.compileMatch;
    pub const matchPattern = lower_match.matchPattern;
    pub const matchList = lower_match.matchList;
    pub const listElementType = lower_match.listElementType;
    pub const matchRecord = lower_match.matchRecord;
    pub const bindRecordRest = lower_match.bindRecordRest;
    pub const recordRowForType = lower_match.recordRowForType;
    pub const recordFieldsForType = lower_match.recordFieldsForType;
    pub const bindPattern = lower_match.bindPattern;
    pub const testAndBranch = lower_match.testAndBranch;
    pub const payloadValue = lower_match.payloadValue;
    pub const constForPattern = lower_match.constForPattern;
    pub const collectPatternBinders = lower_match.collectPatternBinders;

    pub fn opAt(self: *Builder, id: ssa.ValueId) *ssa.Op {
        return &self.program.functions.items[self.current_function].codes.items[id];
    }

    /// The closed row of an access receiver after substitution; Unsupported while open.
    pub fn receiverFields(
        self: *Builder,
        receiver: typed.NodeId,
        comptime kind: enum { record, table },
    ) Error![]const type_table.Field {
        const ty = self.types.unfolded(try self.substTy(self.typed_tree.node(receiver).ty));
        const row_ty = switch (self.types.get(ty)) {
            .record => |rec| {
                if (kind != .record) return error.Unsupported;
                if (rec.tail != .none and rec.tail != .dynamic and rec.tail != .data) return error.Unsupported;
                return rec.fields;
            },
            .widget => |row| if (kind == .record) self.types.unfolded(row) else return error.Unsupported,
            .table => |row| if (kind == .table) self.types.unfolded(row) else return error.Unsupported,
            else => return error.Unsupported,
        };
        const rec = switch (self.types.get(row_ty)) {
            .record => |rec| rec,
            else => return error.Unsupported,
        };
        if (rec.tail != .none and rec.tail != .dynamic and rec.tail != .data) return error.Unsupported;
        return rec.fields;
    }

    pub fn canonicalFieldPosition(
        self: *Builder,
        fields: []const type_table.Field,
        name_id: u32,
    ) Error!u32 {
        const written = type_table.Table.writtenIndexOfName(fields, name_id) orelse
            return error.Unsupported;
        return @intCast(self.types.canonicalIndex(fields, written));
    }

    pub fn addDiagnostic(self: *Builder, code: diagnostic.Code, origin_value: Atom) Error!void {
        try self.diagnostics.append(self.allocator, .{
            .stage = .lower,
            .severity = .@"error",
            .owner = .{ .module = self.module },
            .code = code,
            .location = .{ .module = self.module, .atom = origin_value },
        });
    }

    /// `a and b` evaluates `b` only where `a` holds, and `a or b` only where it does not: the
    /// shape of `if a -> b else -> false` and `if a -> true else -> b`. A guard such as
    /// `x != null and x in xs` therefore never evaluates its right side on the rows it rules
    /// out, so an effect there (a missing value, a division by zero) stays unperformed. When the
    /// right side performs nothing, the blend pass turns the branch back into a plain select.
    fn lowerShortCircuit(self: *Builder, lhs: typed.NodeId, rhs: typed.NodeId, is_and: bool, origin: Atom) Error!ssa.ValueId {
        const cond = try self.lowerNode(lhs);
        const branch_op = try self.program.addOp(self.current_function, .{ .tag = .branch, .a = cond }, origin, .void);

        self.opAt(branch_op).b = try self.program.startBlock(self.current_function);
        const then_value = if (is_and)
            try self.lowerNode(rhs)
        else
            try self.program.addOp(self.current_function, .{ .tag = .const_val, .data = 1 }, origin, .bool);
        var then_jump: ?ssa.ValueId = null;
        if (!self.blockTerminated()) {
            then_jump = try self.program.addOp(self.current_function, .{
                .tag = .jump,
                .b = try self.addExtra(&.{then_value}),
                .c = 1,
            }, origin, .void);
        }

        self.opAt(branch_op).c = try self.program.startBlock(self.current_function);
        const else_value = if (is_and)
            try self.program.addOp(self.current_function, .{ .tag = .const_val, .data = 0 }, origin, .bool)
        else
            try self.lowerNode(rhs);
        var else_jump: ?ssa.ValueId = null;
        if (!self.blockTerminated()) {
            else_jump = try self.program.addOp(self.current_function, .{
                .tag = .jump,
                .b = try self.addExtra(&.{else_value}),
                .c = 1,
            }, origin, .void);
        }

        const join_block = try self.program.startBlock(self.current_function);
        if (then_jump) |j| self.opAt(j).data = join_block;
        if (else_jump) |j| self.opAt(j).data = join_block;
        return self.program.addArg(self.current_function, .bool);
    }

    fn lowerBinary(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        const bin = node.binary();
        if (node.tag == .@"and" or node.tag == .@"or") return self.lowerShortCircuit(bin.lhs, bin.rhs, node.tag == .@"and", origin);
        const lhs = try self.lowerNode(bin.lhs);
        const rhs = try self.lowerNode(bin.rhs);
        // Membership is one native over the list and the sought value; it batches like any
        // scalar-result native inside a verb body.
        if (node.tag == .in) return self.emitNativeTyped("__in", &.{ rhs, lhs }, origin, .bool);
        if (node.tag == .add or node.tag == .sub) {
            const lt = try self.substTy(self.typed_tree.node(bin.lhs).ty);
            const rt = try self.substTy(self.typed_tree.node(bin.rhs).ty);
            if (try self.lowerTemporalArith(node_id, lt, rt, lhs, rhs)) |value| return value;
        }
        return self.program.addOp(self.current_function, .{
            .tag = ssaOpFor(node.tag),
            .a = lhs,
            .b = rhs,
        }, origin, try self.ssaTypeFor(node.ty));
    }

    /// Date arithmetic (days), time wrapping, and date+time need scaling the plain i64 path
    /// can't express, so they get dedicated ops. The pure-µs combos (timestamp/duration/
    /// time−time) fall through to the generic add/sub, which is already correct. Returns null
    /// when no dedicated op applies. sub of a duration is add of its negation.
    fn lowerTemporalArith(self: *Builder, node_id: typed.NodeId, lt: typed.TypeId, rt: typed.TypeId, lhs: ssa.ValueId, rhs: ssa.ValueId) Error!?ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        const sub = node.tag == .sub;
        const neg = struct {
            fn of(b: *Builder, v: ssa.ValueId, orig: anytype) Error!ssa.ValueId {
                return b.program.addOp(b.current_function, .{ .tag = .neg, .a = v }, orig, .int);
            }
        }.of;
        const emit = struct {
            fn of(b: *Builder, tag: ssa.OpTag, val1: ssa.ValueId, val2: ssa.ValueId, orig: anytype) Error!ssa.ValueId {
                return b.program.addOp(b.current_function, .{ .tag = tag, .a = val1, .b = val2 }, orig, .int);
            }
        }.of;
        if (lt == .date and rt == .date and sub) return try emit(self, .date_diff, lhs, rhs, origin);
        if (lt == .date and rt == .duration) return try emit(self, .date_add, lhs, if (sub) try neg(self, rhs, origin) else rhs, origin);
        if (lt == .duration and rt == .date and !sub) return try emit(self, .date_add, rhs, lhs, origin);
        if (lt == .date and rt == .time and !sub) return try emit(self, .combine_datetime, lhs, rhs, origin);
        if (lt == .time and rt == .date and !sub) return try emit(self, .combine_datetime, rhs, lhs, origin);
        if (lt == .time and rt == .duration) return try emit(self, .time_add, lhs, if (sub) try neg(self, rhs, origin) else rhs, origin);
        if (lt == .duration and rt == .time and !sub) return try emit(self, .time_add, rhs, lhs, origin);
        return null;
    }

    fn lowerUnary(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
        const node = self.typed_tree.node(node_id);
        const origin = self.typed_tree.nodeOrigin(node_id);
        const operand = try self.lowerNode(node.unary());
        return self.program.addOp(self.current_function, .{
            .tag = ssaOpFor(node.tag),
            .a = operand,
        }, origin, try self.ssaTypeFor(node.ty));
    }

    pub fn isUndeterminedValue(self: *Builder, ty: typed.TypeId) Error!bool {
        const substituted = try self.substTy(ty);
        return self.types.get(substituted) == .@"var";
    }

    /// Whether a value of this type may be a heap pointer that views must retain/promote.
    /// Payload-bearing variants are included; viewScalar ignores tagged nullary immediates
    /// (`(bits & 1) != 0`).
    pub fn valueIsHeapObject(self: *Builder, ty: typed.TypeId) Error!bool {
        const substituted = self.types.unfolded(try self.substTy(ty));
        return ssa.regClass(self.types, substituted).isObject();
    }

    /// Normalizes a typed-tree `TypeId` at the `typed -> ssa` boundary: applies any active
    /// monomorphization substitution and unfolds top-level nominal wrappers so downstream
    /// SSA passes carry exact structural `TypeId`s.
    pub fn ssaTypeFor(self: *Builder, ty: typed.TypeId) Error!typed.TypeId {
        const substituted = self.types.unfolded(try self.substTy(ty));
        if (substituted == .err) return error.Unsupported;
        return substituted;
    }

    fn cellForOrigin(self: *const Builder, origin_value: Atom) ?cell_mod.Cell {
        if (origin_value == Atom.root) return null;
        for (self.cells) |cell| {
            if (cell.origin == origin_value) return cell;
        }
        return null;
    }
};

fn isTrapPerform(codes: []const ssa.Op, op: ssa.Op) bool {
    if (op.a >= codes.len or codes[op.a].tag != .const_val) return false;
    const tag = codes[op.a].literalBits();
    return tag <= std.math.maxInt(u32) and sym.isTrapEffect(@intCast(tag));
}

fn ssaOpFor(tag: typed.NodeTag) ssa.OpTag {
    return switch (tag) {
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
        .neg => .neg,
        .not => .not,
        else => unreachable,
    };
}
