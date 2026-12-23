//! Compile-time value format propagation over `typed.Tree`.
//!
//! Computes static `Shape`s (`scalar`, `list`, `record`, `table`) for every checked expression,
//! top-level def, and cell, and exports a compact `FormatTable` on `module.Interface`.

const std = @import("std");
const check = @import("check.zig");
const diagnostic = @import("diagnostic.zig");
const module_mod = @import("module.zig");
const obj_mod = @import("../runtime/object.zig");
const presentation_mod = @import("kiki_presentation");
const source_mod = @import("../base/source.zig");
const sym = @import("../base/symbol.zig");
const symbol_table = @import("../base/symbol_table.zig");
const type_table = @import("../runtime/type_table.zig");
const typed = @import("../ir/typed.zig");

const Atom = source_mod.Atom;
const Error = std.mem.Allocator.Error;

pub const FormatId = symbol_table.SymbolId;
pub const ShapeId = u32;
pub const no_shape: ShapeId = 0;

pub const FieldShape = struct {
    name: typed.NameId,
    shape: ShapeId,
};

pub const FieldRange = struct {
    start: u32,
    len: u32,
};

pub const Shape = union(enum) {
    none,
    scalar: FormatId,
    list: ShapeId,
    record: FieldRange,
    table: FieldRange,
};

/// Compact arena of format shapes, shared between `FormatInfo` (per-module) and `module.Interface`
/// (cross-module export). Index `0` is always `.none`.
pub const FormatTable = struct {
    shapes: std.ArrayListUnmanaged(Shape) = .empty,
    fields: std.ArrayListUnmanaged(FieldShape) = .empty,

    pub fn init(allocator: std.mem.Allocator) Error!FormatTable {
        var self: FormatTable = .{};
        try self.shapes.append(allocator, .none);
        return self;
    }

    pub fn deinit(self: *FormatTable, allocator: std.mem.Allocator) void {
        self.shapes.deinit(allocator);
        self.fields.deinit(allocator);
        self.* = .{};
    }

    pub fn clone(self: *const FormatTable, allocator: std.mem.Allocator) Error!FormatTable {
        var shapes = try self.shapes.clone(allocator);
        errdefer shapes.deinit(allocator);
        const fields = try self.fields.clone(allocator);
        return .{ .shapes = shapes, .fields = fields };
    }

    pub fn get(self: *const FormatTable, id: ShapeId) Shape {
        if (id >= self.shapes.items.len) return .none;
        return self.shapes.items[id];
    }

    pub fn fieldSlice(self: *const FormatTable, start: u32, len: u32) []const FieldShape {
        return self.fields.items[start .. start + len];
    }

    fn ensureBase(self: *FormatTable, allocator: std.mem.Allocator) Error!void {
        if (self.shapes.items.len == 0) try self.shapes.append(allocator, .none);
    }

    pub fn addScalar(self: *FormatTable, allocator: std.mem.Allocator, fmt: FormatId) Error!ShapeId {
        if (fmt == 0) return no_shape;
        try self.ensureBase(allocator);
        const id: ShapeId = @intCast(self.shapes.items.len);
        try self.shapes.append(allocator, .{ .scalar = fmt });
        return id;
    }

    pub fn addList(self: *FormatTable, allocator: std.mem.Allocator, elem: ShapeId) Error!ShapeId {
        if (elem == no_shape) return no_shape;
        try self.ensureBase(allocator);
        const id: ShapeId = @intCast(self.shapes.items.len);
        try self.shapes.append(allocator, .{ .list = elem });
        return id;
    }

    pub fn addRecord(self: *FormatTable, allocator: std.mem.Allocator, items: []const FieldShape) Error!ShapeId {
        return self.addFields(allocator, items, false);
    }

    pub fn addTable(self: *FormatTable, allocator: std.mem.Allocator, items: []const FieldShape) Error!ShapeId {
        return self.addFields(allocator, items, true);
    }

    fn addFields(self: *FormatTable, allocator: std.mem.Allocator, items: []const FieldShape, is_table: bool) Error!ShapeId {
        var any = false;
        for (items) |f| {
            if (f.shape != no_shape) {
                any = true;
                break;
            }
        }
        if (!any) return no_shape;
        try self.ensureBase(allocator);
        const start: u32 = @intCast(self.fields.items.len);
        try self.fields.appendSlice(allocator, items);
        const id: ShapeId = @intCast(self.shapes.items.len);
        try self.shapes.append(allocator, if (is_table)
            .{ .table = .{ .start = start, .len = @intCast(items.len) } }
        else
            .{ .record = .{ .start = start, .len = @intCast(items.len) } });
        return id;
    }

    pub fn fieldLookup(self: *const FormatTable, shape_id: ShapeId, name: typed.NameId) ShapeId {
        const range = switch (self.get(shape_id)) {
            .record => |r| r,
            .table => |t| t,
            else => return no_shape,
        };
        for (self.fieldSlice(range.start, range.len)) |f| {
            if (f.name == name) return f.shape;
        }
        return no_shape;
    }

    pub fn scalarFormat(self: *const FormatTable, shape_id: ShapeId) FormatId {
        return switch (self.get(shape_id)) {
            .scalar => |fmt| fmt,
            else => 0,
        };
    }

    /// Deep-copies `src_id` from `src` into `self` (used when exporting to `Interface` or
    /// importing from another module's `Interface`).
    pub fn importFrom(self: *FormatTable, allocator: std.mem.Allocator, src: *const FormatTable, src_id: ShapeId) Error!ShapeId {
        if (src_id == no_shape) return no_shape;
        return switch (src.get(src_id)) {
            .none => no_shape,
            .scalar => |fmt| self.addScalar(allocator, fmt),
            .list => |elem| self.addList(allocator, try self.importFrom(allocator, src, elem)),
            .record => |r| blk: {
                const src_fields = src.fieldSlice(r.start, r.len);
                const tmp = try allocator.alloc(FieldShape, src_fields.len);
                defer allocator.free(tmp);
                for (src_fields, 0..) |f, i| {
                    tmp[i] = .{ .name = f.name, .shape = try self.importFrom(allocator, src, f.shape) };
                }
                break :blk try self.addRecord(allocator, tmp);
            },
            .table => |t| blk: {
                const src_fields = src.fieldSlice(t.start, t.len);
                const tmp = try allocator.alloc(FieldShape, src_fields.len);
                defer allocator.free(tmp);
                for (src_fields, 0..) |f, i| {
                    tmp[i] = .{ .name = f.name, .shape = try self.importFrom(allocator, src, f.shape) };
                }
                break :blk try self.addTable(allocator, tmp);
            },
        };
    }

    pub fn hashShape(self: *const FormatTable, hasher: *std.hash.Wyhash, id: ShapeId) void {
        const shape = self.get(id);
        hasher.update(&.{@backingInt(shape)});
        switch (shape) {
            .none => {},
            .scalar => |fmt| hasher.update(std.mem.asBytes(&fmt)),
            .list => |elem| self.hashShape(hasher, elem),
            .record => |r| {
                const len: u32 = r.len;
                hasher.update(std.mem.asBytes(&len));
                for (self.fieldSlice(r.start, r.len)) |f| {
                    hasher.update(std.mem.asBytes(&f.name));
                    self.hashShape(hasher, f.shape);
                }
            },
            .table => |t| {
                const len: u32 = t.len;
                hasher.update(std.mem.asBytes(&len));
                for (self.fieldSlice(t.start, t.len)) |f| {
                    hasher.update(std.mem.asBytes(&f.name));
                    self.hashShape(hasher, f.shape);
                }
            },
        }
    }
};

pub const FormatInfo = struct {
    table: FormatTable = .{},
    node_shapes: []ShapeId = &.{},
    def_shapes: std.AutoHashMapUnmanaged(symbol_table.SymbolId, ShapeId) = .empty,
    cell_formats: std.AutoHashMapUnmanaged(u64, FormatId) = .empty,

    pub fn deinit(self: *FormatInfo, allocator: std.mem.Allocator) void {
        self.table.deinit(allocator);
        if (self.node_shapes.len > 0) allocator.free(self.node_shapes);
        self.def_shapes.deinit(allocator);
        self.cell_formats.deinit(allocator);
        self.* = .{};
    }

    pub fn nodeShape(self: *const FormatInfo, node_id: typed.NodeId) ShapeId {
        if (node_id >= self.node_shapes.len) return no_shape;
        return self.node_shapes[node_id];
    }

    pub fn defShape(self: *const FormatInfo, symbol: symbol_table.SymbolId) ShapeId {
        return self.def_shapes.get(symbol) orelse no_shape;
    }

    pub fn cellFormat(self: *const FormatInfo, atom: Atom) FormatId {
        return self.cell_formats.get(@bitCast(atom)) orelse 0;
    }
};

pub const EnvBinding = struct {
    symbol: symbol_table.SymbolId,
    shape: ShapeId,
};

pub const Input = struct {
    allocator: std.mem.Allocator,
    module: module_mod.ModuleId,
    tree: *const typed.Tree,
    types: *const type_table.Table,
    symbols: *symbol_table.Table,
    defs: []const check.CheckedDef,
    imports: []const check.ResolvedImport,
    prelude: ?check.ResolvedPrelude,
    std_modules: []const check.ResolvedStdModule,
    templates: []const module_mod.Template,
    diagnostics: *diagnostic.List,
};

pub fn run(input: Input) Error!FormatInfo {
    var table = try FormatTable.init(input.allocator);
    errdefer table.deinit(input.allocator);
    const node_shapes = try input.allocator.alloc(ShapeId, input.tree.nodes.items.len);
    errdefer input.allocator.free(node_shapes);
    @memset(node_shapes, no_shape);

    var def_shapes: std.AutoHashMapUnmanaged(symbol_table.SymbolId, ShapeId) = .empty;
    errdefer def_shapes.deinit(input.allocator);
    var cell_formats: std.AutoHashMapUnmanaged(u64, FormatId) = .empty;
    errdefer cell_formats.deinit(input.allocator);

    var evaluator: Evaluator = .{
        .allocator = input.allocator,
        .module = input.module,
        .root_tree = input.tree,
        .types = input.types,
        .symbols = input.symbols,
        .defs = input.defs,
        .imports = input.imports,
        .prelude = input.prelude,
        .std_modules = input.std_modules,
        .templates = input.templates,
        .table = &table,
        .node_shapes = node_shapes,
        .def_shapes = &def_shapes,
        .cell_formats = &cell_formats,
        .diagnostics = input.diagnostics,
    };
    defer evaluator.deinit();

    // Pre-populate top-level defs so forward references (e.g. helper or table declared later in
    // the file) resolve cleanly.
    for (input.defs) |def| {
        _ = try evaluator.evalDef(def.symbol);
    }

    // Walk top-level document blocks and paragraph splices.
    if (input.tree.root != typed.missing_node and input.tree.node(input.tree.root).tag == .document) {
        for (input.tree.extras(input.tree.root)) |child| {
            const node = input.tree.node(child);
            if (node.tag == .paragraph) {
                for (input.tree.extras(child)) |expr_id| {
                    const shape = try evaluator.eval(input.tree, expr_id, true, 0);
                    const fmt = table.scalarFormat(shape);
                    if (fmt != 0) {
                        try cell_formats.put(input.allocator, @bitCast(input.tree.nodeOrigin(expr_id)), fmt);
                    }
                }
                continue;
            }
            if (node.tag == .block) {
                const inner = node.unary();
                if (inner == typed.missing_node) continue;
                const inner_node = input.tree.node(inner);
                const shape = if (inner_node.tag == .binding)
                    try evaluator.eval(input.tree, inner_node.binding().value, true, 0)
                else
                    try evaluator.eval(input.tree, inner, true, 0);
                const fmt = table.scalarFormat(shape);
                if (fmt != 0) {
                    try cell_formats.put(input.allocator, @bitCast(input.tree.nodeOrigin(child)), fmt);
                }
            }
        }
    }

    return .{
        .table = table,
        .node_shapes = node_shapes,
        .def_shapes = def_shapes,
        .cell_formats = cell_formats,
    };
}

/// Evaluates the static scalar `FormatId` of `node_id` in `tree` under a caller-supplied
/// parameter shape environment (used by `lower.zig` inside monomorphized/specialized bodies such
/// as `ui.metric "Net" net`).
pub fn evalWithEnv(
    allocator: std.mem.Allocator,
    table: *FormatTable,
    tree: *const typed.Tree,
    types: *const type_table.Table,
    symbols: *symbol_table.Table,
    info: *const FormatInfo,
    defs: []const check.CheckedDef,
    imports: []const check.ResolvedImport,
    prelude: ?check.ResolvedPrelude,
    std_modules: []const check.ResolvedStdModule,
    templates: []const module_mod.Template,
    env_bindings: []const EnvBinding,
    node_id: typed.NodeId,
) Error!ShapeId {
    var dummy_diags: diagnostic.List = .empty;
    defer dummy_diags.deinit(allocator);
    var dummy_cells: std.AutoHashMapUnmanaged(u64, FormatId) = .empty;
    defer dummy_cells.deinit(allocator);

    var evaluator: Evaluator = .{
        .allocator = allocator,
        .module = module_mod.none,
        .root_tree = tree,
        .types = types,
        .symbols = symbols,
        .defs = defs,
        .imports = imports,
        .prelude = prelude,
        .std_modules = std_modules,
        .templates = templates,
        .table = table,
        .node_shapes = info.node_shapes,
        .def_shapes = @constCast(&info.def_shapes),
        .cell_formats = &dummy_cells,
        .diagnostics = &dummy_diags,
        .read_only_defs = true,
    };
    defer evaluator.deinit();
    try evaluator.env.appendSlice(allocator, env_bindings);
    return evaluator.eval(tree, node_id, false, 0);
}

const max_call_depth: u8 = 8;

const Evaluator = struct {
    allocator: std.mem.Allocator,
    module: module_mod.ModuleId,
    root_tree: *const typed.Tree,
    types: *const type_table.Table,
    symbols: *symbol_table.Table,
    defs: []const check.CheckedDef,
    imports: []const check.ResolvedImport,
    prelude: ?check.ResolvedPrelude,
    std_modules: []const check.ResolvedStdModule,
    templates: []const module_mod.Template,
    table: *FormatTable,
    node_shapes: []ShapeId,
    def_shapes: *std.AutoHashMapUnmanaged(symbol_table.SymbolId, ShapeId),
    cell_formats: *std.AutoHashMapUnmanaged(u64, FormatId),
    diagnostics: *diagnostic.List,
    read_only_defs: bool = false,

    env: std.ArrayListUnmanaged(EnvBinding) = .empty,
    active_defs: std.ArrayListUnmanaged(symbol_table.SymbolId) = .empty,
    evaluated_nodes: std.AutoHashMapUnmanaged(typed.NodeId, void) = .empty,

    fn deinit(self: *Evaluator) void {
        self.env.deinit(self.allocator);
        self.active_defs.deinit(self.allocator);
        self.evaluated_nodes.deinit(self.allocator);
    }

    fn lookupEnv(self: *const Evaluator, symbol: symbol_table.SymbolId) ?ShapeId {
        var i = self.env.items.len;
        while (i > 0) {
            i -= 1;
            if (self.env.items[i].symbol == symbol) return self.env.items[i].shape;
        }
        return null;
    }

    fn findDef(self: *const Evaluator, symbol: symbol_table.SymbolId) ?check.CheckedDef {
        for (self.defs) |def| {
            if (def.symbol == symbol) return def;
        }
        return null;
    }

    fn findInterface(self: *const Evaluator, mod: module_mod.ModuleId) ?*const module_mod.Interface {
        if (self.prelude) |p| if (p.module == mod) return p.interface;
        for (self.std_modules) |s| if (s.module == mod) return s.interface;
        for (self.imports) |imp| if (imp.module == mod) return imp.interface;
        return null;
    }

    fn findTemplate(self: *const Evaluator, mod: module_mod.ModuleId, symbol: symbol_table.SymbolId) ?module_mod.Template {
        for (self.templates) |t| {
            if (t.module == mod and t.symbol == symbol) return t;
        }
        return null;
    }

    fn evalDef(self: *Evaluator, symbol: symbol_table.SymbolId) Error!ShapeId {
        if (self.def_shapes.get(symbol)) |cached| return cached;
        if (self.read_only_defs) return no_shape;
        for (self.active_defs.items) |active| {
            if (active == symbol) return no_shape;
        }
        const def = self.findDef(symbol) orelse return no_shape;
        if (def.value == typed.missing_node) return no_shape;
        try self.active_defs.append(self.allocator, symbol);
        defer _ = self.active_defs.pop();

        const raw = try self.eval(self.root_tree, def.value, true, 0);
        // Controls and column labels stay on the def's seat; readers receive only formats
        // (or table/record/list shapes). Keep Face values untouched so `usd`, `stage`, etc.
        // retain their full descriptor program when applied later.
        const stored = if (self.types.get(self.types.unfolded(def.ty)) == .face)
            raw
        else
            try self.stripSeatIfScalar(raw);
        try self.def_shapes.put(self.allocator, symbol, stored);
        return stored;
    }

    fn stripSeatFormat(self: *Evaluator, fmt: FormatId) Error!FormatId {
        if (fmt == 0) return 0;
        const bytes = self.symbols.name(fmt);
        var buf: [presentation_mod.program_max_len]u8 = undefined;
        const stripped = presentation_mod.withoutSeat(&buf, bytes);
        if (stripped.len == 0) return 0;
        return self.symbols.intern(stripped);
    }

    fn stripSeatIfScalar(self: *Evaluator, shape_id: ShapeId) Error!ShapeId {
        return switch (self.table.get(shape_id)) {
            .scalar => |fmt| self.table.addScalar(self.allocator, try self.stripSeatFormat(fmt)),
            else => shape_id,
        };
    }

    fn mergeScalarFormats(self: *Evaluator, base_fmt: FormatId, overlay_fmt: FormatId) Error!FormatId {
        if (base_fmt == 0) return overlay_fmt;
        if (overlay_fmt == 0) return base_fmt;
        var buf: [presentation_mod.program_max_len]u8 = undefined;
        const merged = presentation_mod.merge(&buf, self.symbols.name(base_fmt), self.symbols.name(overlay_fmt)) catch return overlay_fmt;
        if (merged.len == 0) return 0;
        return self.symbols.intern(merged);
    }

    fn joinShapes(self: *Evaluator, a: ShapeId, b: ShapeId, origin: Atom, report: bool) Error!ShapeId {
        if (a == no_shape) return b;
        if (b == no_shape) return a;
        if (a == b) return a;
        const sa = self.table.get(a);
        const sb = self.table.get(b);
        return switch (sa) {
            .none => b,
            .scalar => |fa| switch (sb) {
                .none => a,
                .scalar => |fb| blk: {
                    if (fa == fb) break :blk a;
                    var buf: [presentation_mod.program_max_len]u8 = undefined;
                    const joined = presentation_mod.join(&buf, self.symbols.name(fa), self.symbols.name(fb)) catch |err| switch (err) {
                        error.FormatConflict, error.ControlConflict => {
                            if (report) {
                                try self.diagnostics.append(self.allocator, .{
                                    .stage = .check,
                                    .severity = .@"error",
                                    .owner = .{ .module = self.module },
                                    .code = .presentation_conflict,
                                    .location = .{ .module = self.module, .atom = origin },
                                });
                            }
                            break :blk no_shape;
                        },
                        error.InvalidProgram => break :blk no_shape,
                    };
                    if (joined.len == 0) break :blk no_shape;
                    break :blk try self.table.addScalar(self.allocator, try self.symbols.intern(joined));
                },
                else => no_shape,
            },
            .list => |ea| switch (sb) {
                .list => |eb| self.table.addList(self.allocator, try self.joinShapes(ea, eb, origin, report)),
                else => no_shape,
            },
            .record => |ra| switch (sb) {
                .record => |rb| self.joinFieldShapes(ra.start, ra.len, rb.start, rb.len, false, origin, report),
                else => no_shape,
            },
            .table => |ta| switch (sb) {
                .table => |tb| self.joinFieldShapes(ta.start, ta.len, tb.start, tb.len, true, origin, report),
                else => no_shape,
            },
        };
    }

    fn joinFieldShapes(
        self: *Evaluator,
        a_start: u32,
        a_len: u32,
        b_start: u32,
        b_len: u32,
        is_table: bool,
        origin: Atom,
        report: bool,
    ) Error!ShapeId {
        const a_fields = try self.allocator.dupe(FieldShape, self.table.fieldSlice(a_start, a_len));
        defer self.allocator.free(a_fields);
        const b_fields = try self.allocator.dupe(FieldShape, self.table.fieldSlice(b_start, b_len));
        defer self.allocator.free(b_fields);
        var out: std.ArrayListUnmanaged(FieldShape) = .empty;
        defer out.deinit(self.allocator);
        for (a_fields) |fa| {
            var matched: ShapeId = no_shape;
            for (b_fields) |fb| {
                if (fb.name == fa.name) {
                    matched = fb.shape;
                    break;
                }
            }
            try out.append(self.allocator, .{
                .name = fa.name,
                .shape = try self.joinShapes(fa.shape, matched, origin, report),
            });
        }
        for (b_fields) |fb| {
            var exists = false;
            for (a_fields) |fa| {
                if (fa.name == fb.name) {
                    exists = true;
                    break;
                }
            }
            if (!exists) try out.append(self.allocator, fb);
        }
        return if (is_table) self.table.addTable(self.allocator, out.items) else self.table.addRecord(self.allocator, out.items);
    }

    fn tableAsRecord(self: *Evaluator, shape_id: ShapeId) Error!ShapeId {
        return switch (self.table.get(shape_id)) {
            .table => |t| blk: {
                const copy = try self.allocator.dupe(FieldShape, self.table.fieldSlice(t.start, t.len));
                defer self.allocator.free(copy);
                break :blk try self.table.addRecord(self.allocator, copy);
            },
            .record => shape_id,
            else => no_shape,
        };
    }

    fn recordAsTable(self: *Evaluator, shape_id: ShapeId) Error!ShapeId {
        return switch (self.table.get(shape_id)) {
            .record => |r| blk: {
                const copy = try self.allocator.dupe(FieldShape, self.table.fieldSlice(r.start, r.len));
                defer self.allocator.free(copy);
                break :blk try self.table.addTable(self.allocator, copy);
            },
            .table => shape_id,
            else => no_shape,
        };
    }

    fn eval(self: *Evaluator, tree: *const typed.Tree, node_id: typed.NodeId, record_nodes: bool, depth: u8) Error!ShapeId {
        if (node_id == typed.missing_node) return no_shape;
        if (record_nodes and tree == self.root_tree and self.env.items.len == 0) {
            if (self.evaluated_nodes.contains(node_id)) return self.node_shapes[node_id];
        }
        const shape = try self.evalNode(tree, node_id, record_nodes, depth);
        if (record_nodes and tree == self.root_tree and node_id < self.node_shapes.len) {
            self.node_shapes[node_id] = shape;
            if (self.env.items.len == 0) {
                try self.evaluated_nodes.put(self.allocator, node_id, {});
            }
        }
        return shape;
    }

    fn evalNode(self: *Evaluator, tree: *const typed.Tree, node_id: typed.NodeId, record_nodes: bool, depth: u8) Error!ShapeId {
        const node = tree.node(node_id);
        const origin = tree.nodeOrigin(node_id);
        switch (node.tag) {
            .missing, .literal, .example, .nest, .pattern, .native_ref, .read_table, .parse_table => return no_shape,

            .face_value => {
                const s = check.staticFaceSymbol(tree, node_id);
                return self.table.addScalar(self.allocator, s);
            },
            .face_merge => {
                const s = check.staticFaceSymbol(tree, node_id);
                if (s != 0) return self.table.addScalar(self.allocator, s);
                const a = try self.eval(tree, node.a, record_nodes, depth);
                const b = try self.eval(tree, node.b, record_nodes, depth);
                return self.table.addScalar(self.allocator, try self.mergeScalarFormats(
                    self.table.scalarFormat(a),
                    self.table.scalarFormat(b),
                ));
            },
            .column_presentation => {
                const base = try self.eval(tree, node.a, record_nodes, depth);
                const face = try self.eval(tree, node.b, record_nodes, depth);
                const overlay_fmt = self.table.scalarFormat(face);
                if (overlay_fmt == 0) return base;
                const base_fmt = self.table.scalarFormat(base);
                return self.table.addScalar(self.allocator, try self.mergeScalarFormats(base_fmt, overlay_fmt));
            },

            .brand_cast, .widen_cast, .wrap_cast, .unwrap_cast => return self.eval(tree, node.unary(), record_nodes, depth),

            .view_wrap => {
                _ = try self.eval(tree, node.unary(), record_nodes, depth);
                return no_shape;
            },

            .name_ref => {
                const ref = node.nameRef();
                if (self.lookupEnv(ref.symbol)) |bound| return bound;
                if (tree == self.root_tree) {
                    if (self.findDef(ref.symbol) != null) return self.evalDef(ref.symbol);
                }
                if (ref.value != typed.missing_node) {
                    const val_tag = tree.node(ref.value).tag;
                    if (val_tag == .@"fn" or val_tag == .multi_fn) return no_shape;
                    if (depth >= max_call_depth) return no_shape;
                    const inner = try self.eval(tree, ref.value, false, depth + 1);
                    if (self.types.get(self.types.unfolded(node.ty)) == .face) return inner;
                    return self.stripSeatIfScalar(inner);
                }
                return no_shape;
            },

            .external_ref => {
                const ref = node.externalRef();
                const iface = self.findInterface(ref.module) orelse return no_shape;
                const entry = iface.find(ref.symbol) orelse return no_shape;
                if (entry.face_symbol != 0) return self.table.addScalar(self.allocator, entry.face_symbol);
                if (entry.format_shape != no_shape) {
                    return self.table.importFrom(self.allocator, &iface.format_table, entry.format_shape);
                }
                return no_shape;
            },

            .template_ref => return no_shape,

            .add, .sub => {
                const a = try self.stripSeatIfScalar(try self.eval(tree, node.a, record_nodes, depth));
                const b = try self.stripSeatIfScalar(try self.eval(tree, node.b, record_nodes, depth));
                const fa = self.table.scalarFormat(a);
                const fb = self.table.scalarFormat(b);
                if (fa != 0 and fa == fb) return a;
                return no_shape;
            },

            .or_else => {
                const a = try self.stripSeatIfScalar(try self.eval(tree, node.a, record_nodes, depth));
                const b = try self.stripSeatIfScalar(try self.eval(tree, node.b, record_nodes, depth));
                return self.joinShapes(a, b, origin, record_nodes);
            },

            .mul, .div, .mod, .eq, .lt, .le, .gt, .ge, .in, .@"and", .@"or" => {
                _ = try self.eval(tree, node.a, record_nodes, depth);
                _ = try self.eval(tree, node.b, record_nodes, depth);
                return no_shape;
            },

            .neg, .not, .@"return", .@"resume", .perform => {
                if (node.a != typed.missing_node) _ = try self.eval(tree, node.a, record_nodes, depth);
                return no_shape;
            },

            .prose => {
                const pieces = node.prosePieces(tree);
                for (0..pieces.count()) |i| {
                    switch (pieces.get(i)) {
                        .span => {},
                        .expr => |esc| _ = try self.eval(tree, esc.node, record_nodes, depth),
                    }
                }
                return no_shape;
            },

            .string => {
                for (tree.extras(node_id)) |piece| _ = try self.eval(tree, piece, record_nodes, depth);
                return no_shape;
            },

            .binding => {
                const b = node.binding();
                return self.eval(tree, b.value, record_nodes, depth);
            },

            .scope => {
                const saved_env = self.env.items.len;
                defer self.env.shrinkRetainingCapacity(saved_env);
                var last: ShapeId = no_shape;
                for (tree.extras(node_id)) |item| {
                    const item_node = tree.node(item);
                    if (item_node.tag == .binding) {
                        const b = item_node.binding();
                        const val_shape = try self.eval(tree, b.value, record_nodes, depth);
                        const bound_shape = if (self.types.get(self.types.unfolded(item_node.ty)) == .face)
                            val_shape
                        else
                            try self.stripSeatIfScalar(val_shape);
                        try self.env.append(self.allocator, .{ .symbol = b.symbol, .shape = bound_shape });
                        last = val_shape;
                    } else {
                        last = try self.eval(tree, item, record_nodes, depth);
                    }
                }
                return last;
            },

            .@"if" => {
                const items = tree.extras(node_id);
                var acc: ShapeId = no_shape;
                var first = true;
                var i: usize = 0;
                while (i + 1 < items.len) : (i += 2) {
                    if (items[i] != typed.missing_node) {
                        _ = try self.eval(tree, items[i], record_nodes, depth);
                    }
                    const body_shape = try self.eval(tree, items[i + 1], record_nodes, depth);
                    if (first) {
                        acc = body_shape;
                        first = false;
                    } else {
                        acc = try self.joinShapes(acc, body_shape, origin, record_nodes);
                    }
                }
                return acc;
            },

            .handle => {
                const h = node.handle(tree);
                _ = try self.eval(tree, h.body, record_nodes, depth);
                return self.eval(tree, h.rest, record_nodes, depth);
            },

            .record => {
                const rec_ty = self.types.recordType(node.ty) orelse {
                    for (tree.extras(node_id)) |child| _ = try self.eval(tree, child, record_nodes, depth);
                    return no_shape;
                };
                const children = tree.extras(node_id);
                const count = @min(children.len, rec_ty.fields.len);
                const tmp = try self.allocator.alloc(FieldShape, count);
                defer self.allocator.free(tmp);
                for (0..count) |i| {
                    tmp[i] = .{
                        .name = rec_ty.slotField(node.recordSlot(tree, i)).name,
                        .shape = try self.eval(tree, children[i], record_nodes, depth),
                    };
                }
                return self.table.addRecord(self.allocator, tmp);
            },

            .list => {
                var acc: ShapeId = no_shape;
                var first = true;
                for (tree.extras(node_id)) |elem| {
                    const es = try self.eval(tree, elem, record_nodes, depth);
                    if (first) {
                        acc = es;
                        first = false;
                    } else {
                        acc = try self.joinShapes(acc, es, origin, false);
                    }
                }
                return self.table.addList(self.allocator, acc);
            },

            .table => {
                for (tree.extras(node_id)) |cell| _ = try self.eval(tree, cell, record_nodes, depth);
                return no_shape;
            },

            .table_of => {
                const list_shape = try self.eval(tree, node.unary(), record_nodes, depth);
                return switch (self.table.get(list_shape)) {
                    .list => |elem| self.recordAsTable(elem),
                    else => no_shape,
                };
            },

            .concat_all => {
                const outer = try self.eval(tree, node.unary(), record_nodes, depth);
                return switch (self.table.get(outer)) {
                    .list => |inner| inner,
                    else => no_shape,
                };
            },

            .get_item => {
                const recv = try self.eval(tree, node.a, record_nodes, depth);
                return switch (self.table.get(recv)) {
                    .list => |elem| elem,
                    else => no_shape,
                };
            },

            .get_row => {
                const recv = try self.eval(tree, node.a, record_nodes, depth);
                return self.tableAsRecord(recv);
            },

            .get_field => {
                const recv = try self.eval(tree, node.a, record_nodes, depth);
                const rec_ty = self.types.recordType(tree.node(node.a).ty) orelse return no_shape;
                if (node.b >= rec_ty.fields.len) return no_shape;
                const found = self.table.fieldLookup(recv, rec_ty.fields[node.b].name);
                return self.stripSeatIfScalar(found);
            },

            .load_field => {
                const recv = try self.eval(tree, node.a, record_nodes, depth);
                const found = self.table.fieldLookup(recv, node.fieldName().name);
                if (node.c != 0) return found;
                return self.stripSeatIfScalar(found);
            },

            .load_column => {
                const recv = try self.eval(tree, node.a, record_nodes, depth);
                const col = try self.stripSeatIfScalar(self.table.fieldLookup(recv, node.fieldName().name));
                return self.table.addList(self.allocator, col);
            },

            .slice => return self.eval(tree, node.a, record_nodes, depth),

            .variant => {
                if (node.a != typed.missing_node) _ = try self.eval(tree, node.a, record_nodes, depth);
                return no_shape;
            },

            .@"fn" => {
                _ = try self.eval(tree, node.func().body, record_nodes, depth);
                return no_shape;
            },

            .multi_fn => {
                const clauses = node.multiFn(tree);
                for (0..clauses.count()) |i| {
                    _ = try self.eval(tree, clauses.clause(i).body, record_nodes, depth);
                }
                return no_shape;
            },

            .apply => return self.evalApply(tree, node_id, record_nodes, depth),
            .query => return self.evalQuery(tree, node_id, record_nodes, depth),

            .expect_value => {
                for (tree.extras(node_id)) |e| _ = try self.eval(tree, e, record_nodes, depth);
                return no_shape;
            },
            .expect => {
                _ = try self.eval(tree, node.a, record_nodes, depth);
                _ = try self.eval(tree, node.b, record_nodes, depth);
                return no_shape;
            },

            .document, .block, .paragraph, .aggregate, .reshape_spread, .reshape_unpivot, .join_key => return no_shape,
        }
    }

    fn evalApply(self: *Evaluator, tree: *const typed.Tree, node_id: typed.NodeId, record_nodes: bool, depth: u8) Error!ShapeId {
        const node = tree.node(node_id);
        const origin = tree.nodeOrigin(node_id);
        const parts = node.apply(tree);
        _ = try self.eval(tree, parts.callee, record_nodes, depth);
        const arg_shapes = try self.allocator.alloc(ShapeId, parts.args.len);
        defer self.allocator.free(arg_shapes);
        for (parts.args, 0..) |arg, i| {
            arg_shapes[i] = try self.eval(tree, arg, record_nodes, depth);
        }

        // Resolve known function target for compile-time format propagation through helpers
        // (`(fn v -> v) net`, `amount-of first`, `apply-face percent1 0.25`, `concat a b`).
        const callee_node = tree.node(parts.callee);
        if (callee_node.tag == .native_ref) {
            if (parts.args.len == 2 and (arg_shapes[0] != no_shape or arg_shapes[1] != no_shape)) {
                const ty = self.types.unfolded(node.ty);
                if (self.types.get(ty) == .list or self.types.get(ty) == .table) {
                    return self.joinShapes(arg_shapes[0], arg_shapes[1], origin, false);
                }
            }
            return no_shape;
        }
        if (depth >= max_call_depth) return no_shape;

        var target_tree: *const typed.Tree = tree;
        var target_fn: typed.NodeId = typed.missing_node;
        switch (callee_node.tag) {
            .@"fn" => target_fn = parts.callee,
            .name_ref => {
                const ref = callee_node.nameRef();
                if (ref.value != typed.missing_node and tree.node(ref.value).tag == .@"fn") {
                    target_fn = ref.value;
                }
            },
            .template_ref => {
                const ref = callee_node.templateRef();
                if (self.findTemplate(ref.module, ref.symbol)) |tmpl| {
                    if (tmpl.tree.node(tmpl.value).tag == .@"fn") {
                        target_tree = tmpl.tree;
                        target_fn = tmpl.value;
                    }
                }
            },
            else => {},
        }
        if (target_fn == typed.missing_node) return no_shape;

        const fn_node = target_tree.node(target_fn);
        const params = fn_node.fnParams(target_tree);
        if (params.len != arg_shapes.len) return no_shape;
        const saved_env = self.env.items.len;
        defer self.env.shrinkRetainingCapacity(saved_env);
        for (params, 0..) |param_sym, i| {
            try self.env.append(self.allocator, .{ .symbol = param_sym, .shape = arg_shapes[i] });
        }
        return self.eval(target_tree, fn_node.func().body, false, depth + 1);
    }

    fn evalQuery(self: *Evaluator, tree: *const typed.Tree, node_id: typed.NodeId, record_nodes: bool, depth: u8) Error!ShapeId {
        const node = tree.node(node_id);
        const items = tree.extras(node_id);
        if (items.len == 0) return no_shape;
        const verb: sym.Symbol = @fromBackingInt(node.c);
        const in_shape = try self.eval(tree, items[0], record_nodes, depth);
        const in_ty = self.types.unfolded(tree.node(items[0]).ty);

        switch (verb) {
            .filter, .@"drop-null", .sort, .distinct, .reverse => {
                const saved = self.env.items.len;
                defer self.env.shrinkRetainingCapacity(saved);
                const row_shape = if (self.types.get(in_ty) == .list)
                    switch (self.table.get(in_shape)) {
                        .list => |elem| elem,
                        else => no_shape,
                    }
                else
                    try self.tableAsRecord(in_shape);
                try self.env.append(self.allocator, .{ .symbol = sym.Symbol.@"$row".value(), .shape = row_shape });
                for (items[1..]) |spec| _ = try self.eval(tree, spec, record_nodes, depth);
                return in_shape;
            },
            .map => {
                if (items.len < 2) return no_shape;
                const saved = self.env.items.len;
                defer self.env.shrinkRetainingCapacity(saved);
                const row_shape = if (self.types.get(in_ty) == .list)
                    switch (self.table.get(in_shape)) {
                        .list => |elem| elem,
                        else => no_shape,
                    }
                else
                    try self.tableAsRecord(in_shape);
                try self.env.append(self.allocator, .{ .symbol = sym.Symbol.@"$row".value(), .shape = row_shape });
                const elem_shape = try self.eval(tree, items[1], record_nodes, depth);
                return self.table.addList(self.allocator, elem_shape);
            },
            .select, .extend, .table => {
                if (items.len < 2) return no_shape;
                const saved = self.env.items.len;
                defer self.env.shrinkRetainingCapacity(saved);
                const row_shape = try self.tableAsRecord(in_shape);
                try self.env.append(self.allocator, .{ .symbol = sym.Symbol.@"$row".value(), .shape = row_shape });
                const body_shape = try self.eval(tree, items[1], record_nodes, depth);
                if (verb == .table) return no_shape;
                if (self.types.get(in_ty) == .record) return body_shape;
                return self.recordAsTable(body_shape);
            },
            .aggregate => {
                if (items.len < 2) return no_shape;
                const agg = tree.node(items[1]);
                if (agg.tag != .aggregate or agg.a == typed.missing_node) return no_shape;
                const saved = self.env.items.len;
                defer self.env.shrinkRetainingCapacity(saved);
                const row_shape = if (self.types.get(in_ty) == .list)
                    switch (self.table.get(in_shape)) {
                        .list => |elem| elem,
                        else => no_shape,
                    }
                else
                    try self.tableAsRecord(in_shape);
                try self.env.append(self.allocator, .{ .symbol = sym.Symbol.@"$row".value(), .shape = row_shape });
                const op_shape = try self.eval(tree, agg.a, record_nodes, depth);
                const reducer: obj_mod.Reducer = @fromBackingInt(@as(u8, @intCast(agg.c)));
                if (reducerPreservesFormat(reducer)) return self.stripSeatIfScalar(op_shape);
                return no_shape;
            },
            .group, .running => {
                if (items.len < 2) return no_shape;
                const saved = self.env.items.len;
                defer self.env.shrinkRetainingCapacity(saved);
                const row_shape = try self.tableAsRecord(in_shape);
                try self.env.append(self.allocator, .{ .symbol = sym.Symbol.@"$row".value(), .shape = row_shape });

                const rec_id = items[1];
                const rec_node = tree.node(rec_id);
                const rec_ty = self.types.recordType(rec_node.ty) orelse return no_shape;
                const field_ids = tree.extras(rec_id);
                const count = @min(field_ids.len, rec_ty.fields.len);
                const tmp = try self.allocator.alloc(FieldShape, count);
                defer self.allocator.free(tmp);
                for (0..count) |i| {
                    const fnode = tree.node(field_ids[i]);
                    const fshape: ShapeId = switch (fnode.tag) {
                        .nest => in_shape,
                        .aggregate => blk: {
                            if (fnode.a == typed.missing_node) break :blk no_shape;
                            const op_shape = try self.eval(tree, fnode.a, record_nodes, depth);
                            const reducer: obj_mod.Reducer = @fromBackingInt(@as(u8, @intCast(fnode.c)));
                            break :blk if (reducerPreservesFormat(reducer)) try self.stripSeatIfScalar(op_shape) else no_shape;
                        },
                        else => try self.eval(tree, field_ids[i], record_nodes, depth),
                    };
                    tmp[i] = .{ .name = rec_ty.fields[i].name, .shape = fshape };
                }
                for (items[2..]) |extra_spec| _ = try self.eval(tree, extra_spec, record_nodes, depth);
                return self.table.addTable(self.allocator, tmp);
            },
            .embed, .lookup => {
                if (items.len < 2) return no_shape;
                const right_shape = try self.eval(tree, items[1], record_nodes, depth);
                const out_row = self.types.tableRow(node.ty) orelse return no_shape;
                const out_rec = self.types.recordType(out_row) orelse return no_shape;
                const tmp = try self.allocator.alloc(FieldShape, out_rec.fields.len);
                defer self.allocator.free(tmp);
                if (verb == .embed) {
                    for (out_rec.fields, 0..) |f, i| {
                        tmp[i] = .{
                            .name = f.name,
                            .shape = if (i + 1 == out_rec.fields.len)
                                right_shape
                            else
                                self.table.fieldLookup(in_shape, f.name),
                        };
                    }
                } else {
                    for (out_rec.fields, 0..) |f, i| {
                        const from_left = self.table.fieldLookup(in_shape, f.name);
                        const fshape = if (from_left != no_shape)
                            from_left
                        else
                            try self.stripSeatIfScalar(self.table.fieldLookup(right_shape, f.name));
                        tmp[i] = .{ .name = f.name, .shape = fshape };
                    }
                }
                return self.table.addTable(self.allocator, tmp);
            },
            .flatten => {
                if (self.types.get(in_ty) == .list) {
                    return switch (self.table.get(in_shape)) {
                        .list => |inner| inner,
                        else => no_shape,
                    };
                }
                const in_row = self.types.tableRow(in_ty) orelse return no_shape;
                const in_rec = self.types.recordType(in_row) orelse return no_shape;
                var nested_shape: ShapeId = no_shape;
                for (in_rec.fields) |f| {
                    if (self.types.get(self.types.unfolded(f.ty)) == .table) {
                        nested_shape = self.table.fieldLookup(in_shape, f.name);
                    }
                }
                const out_row = self.types.tableRow(node.ty) orelse return no_shape;
                const out_rec = self.types.recordType(out_row) orelse return no_shape;
                const tmp = try self.allocator.alloc(FieldShape, out_rec.fields.len);
                defer self.allocator.free(tmp);
                for (out_rec.fields, 0..) |f, i| {
                    const from_outer = self.table.fieldLookup(in_shape, f.name);
                    const fshape = if (from_outer != no_shape) from_outer else self.table.fieldLookup(nested_shape, f.name);
                    tmp[i] = .{ .name = f.name, .shape = fshape };
                }
                return self.table.addTable(self.allocator, tmp);
            },
            else => {
                const saved = self.env.items.len;
                defer self.env.shrinkRetainingCapacity(saved);
                const row_shape = try self.tableAsRecord(in_shape);
                try self.env.append(self.allocator, .{ .symbol = sym.Symbol.@"$row".value(), .shape = row_shape });
                for (items[1..]) |spec| _ = try self.eval(tree, spec, record_nodes, depth);
                return no_shape;
            },
        }
    }
};

fn reducerPreservesFormat(reducer: obj_mod.Reducer) bool {
    return switch (reducer) {
        .sum, .min, .max, .avg, .median, .lag, .lead => true,
        .count, .count_distinct, .product, .all, .any, .stddev, .variance => false,
    };
}
