//! Traces uses of a table literal's column on its page (query specs, `t.Name`, `-Name`).
//! Used by column rename to rewrite matching column references.

const std = @import("std");
const source_mod = @import("../base/source.zig");
const syntax = @import("../ir/syntax.zig");
const typed = @import("../ir/typed.zig");
const sym = @import("../base/symbol.zig");
const cell_mod = @import("../compiler/cell.zig");
const check = @import("../compiler/check.zig");
const type_table = @import("../runtime/type_table.zig");

const Atom = source_mod.Atom;

pub const Input = struct {
    source: *const source_mod.Source,
    parse_tree: *const syntax.Tree,
    typed_tree: *const typed.Tree,
    types: *const type_table.Table,
    defs: []const check.CheckedDef,
    cells: []const cell_mod.Cell,
    scopes: []const check.ScopeRegion,
};

pub const Uses = struct {
    /// The atom of each use's first byte, in no particular order. Owned.
    atoms: []Atom,
    /// Whether an exported binding's value carries the column, so importing pages may read it.
    exported: bool,

    pub fn deinit(self: *Uses, allocator: std.mem.Allocator) void {
        allocator.free(self.atoms);
        self.* = undefined;
    }
};

/// The uses of column `name` of the table literal whose syntax atom is `table`.
pub fn find(allocator: std.mem.Allocator, analysis: Input, table: Atom, name: []const u8) !Uses {
    var tracer: Tracer = .{
        .allocator = allocator,
        .analysis = analysis,
        .name = name,
        .literal = literalNode(analysis.typed_tree, table) orelse return .{ .atoms = &.{}, .exported = false },
    };
    defer tracer.deinit();
    try tracer.indexQueries();

    var atoms: std.ArrayList(Atom) = .empty;
    errdefer atoms.deinit(allocator);
    const tree = analysis.typed_tree;
    var id: typed.NodeId = 1;
    while (id < tree.nodes.items.len) : (id += 1) {
        const node = tree.node(id);
        switch (node.tag) {
            .load_field => {
                if (!tracer.names(node.b)) continue;
                const query = tracer.query_by_row.get(node.a) orelse continue;
                // A pick a query seeds for itself has the query's origin, not a written name.
                if (tree.nodeOrigin(id) == tree.nodeOrigin(query)) continue;
                if (!try tracer.carries(queryInput(tree, query))) continue;
                try atoms.append(allocator, tree.nodeOrigin(id));
            },
            .load_column => {
                if (!tracer.names(node.b) or !try tracer.carries(node.a)) continue;
                if (try memberAtom(analysis, tree.nodeOrigin(id))) |atom| try atoms.append(allocator, atom);
            },
            .query => {
                if (node.c != sym.Symbol.select.value() or !try tracer.carries(queryInput(tree, id))) continue;
                if (try dropAtom(analysis, tree.nodeOrigin(id), name)) |atom| try atoms.append(allocator, atom);
            },
            else => {},
        }
    }

    var exported = false;
    for (analysis.cells) |cell| {
        if (cell.visibility != .public) continue;
        for (analysis.defs) |def| {
            const def_cell = def.cell orelse continue;
            if (@as(u128, @bitCast(def_cell)) != @as(u128, @bitCast(cell.id))) continue;
            if (try tracer.carries(def.value)) exported = true;
        }
    }
    return .{ .atoms = try atoms.toOwnedSlice(allocator), .exported = exported };
}

const Tracer = struct {
    allocator: std.mem.Allocator,
    analysis: Input,
    name: []const u8,
    literal: typed.NodeId,
    /// A query's row value (the `$row` its specs read) to the query.
    query_by_row: std.AutoHashMapUnmanaged(typed.NodeId, typed.NodeId) = .empty,
    /// Whether a table-valued node carries the column; false while it is being decided.
    memo: std.AutoHashMapUnmanaged(typed.NodeId, bool) = .empty,

    fn deinit(self: *Tracer) void {
        self.query_by_row.deinit(self.allocator);
        self.memo.deinit(self.allocator);
    }

    fn names(self: *const Tracer, name_id: u32) bool {
        return std.mem.eql(u8, self.analysis.types.name(name_id), self.name);
    }

    /// A query and its row value share an origin: the checker records the row's scope at the
    /// query's origin before it adds the query.
    fn indexQueries(self: *Tracer) !void {
        const tree = self.analysis.typed_tree;
        var by_origin: std.AutoHashMapUnmanaged(u64, typed.NodeId) = .empty;
        defer by_origin.deinit(self.allocator);
        var id: typed.NodeId = 1;
        while (id < tree.nodes.items.len) : (id += 1) {
            if (tree.node(id).tag == .query) try by_origin.put(self.allocator, atomKey(tree.nodeOrigin(id)), id);
        }
        for (self.analysis.scopes) |scope| {
            if (scope.kind != .row or scope.row_value == typed.missing_node) continue;
            const query = by_origin.get(atomKey(scope.origin)) orelse continue;
            try self.query_by_row.put(self.allocator, scope.row_value, query);
        }
    }

    /// Whether the table `id` evaluates to has the column under its name.
    fn carries(self: *Tracer, id: typed.NodeId) error{OutOfMemory}!bool {
        if (id == typed.missing_node) return false;
        if (self.memo.get(id)) |known| return known;
        try self.memo.put(self.allocator, id, false);
        const result = try self.decide(id);
        try self.memo.put(self.allocator, id, result);
        return result;
    }

    fn decide(self: *Tracer, id: typed.NodeId) !bool {
        const tree = self.analysis.typed_tree;
        const node = tree.node(id);
        return switch (node.tag) {
            .table => id == self.literal,
            .name_ref => self.carries(node.nameRef().value),
            .brand_cast, .wrap_cast, .unwrap_cast => self.carries(node.a),
            .scope => blk: {
                const items = tree.extras(id);
                break :blk items.len > 0 and try self.carries(items[items.len - 1]);
            },
            .query => blk: {
                const children = tree.extras(id);
                if (!try self.carries(children[0])) break :blk false;
                const verb: sym.Symbol = @fromBackingInt(node.c);
                break :blk switch (verb) {
                    .filter, .@"drop-null", .sort, .distinct, .reverse, .board, .calendar, .embed, .lookup => true,
                    .select, .extend, .group, .running => children.len > 1 and self.picks(children[1]),
                    else => false,
                };
            },
            else => false,
        };
    }

    /// Whether a query's spec record passes the column on: one of its fields is a pick of it.
    fn picks(self: *const Tracer, spec: typed.NodeId) bool {
        const tree = self.analysis.typed_tree;
        var record = spec;
        if (tree.node(record).tag == .scope) {
            const items = tree.extras(record);
            if (items.len == 0) return false;
            record = items[items.len - 1];
        }
        if (tree.node(record).tag != .record) return false;
        for (tree.extras(record)) |child| {
            if (child == typed.missing_node) continue;
            // A decorated header's column is a pick under its decoration.
            var operand = child;
            while (tree.node(operand).tag == .column_presentation) operand = tree.node(operand).a;
            const field = tree.node(operand);
            if (field.isPick() and self.names(field.b)) return true;
        }
        return false;
    }
};

fn literalNode(tree: *const typed.Tree, table: Atom) ?typed.NodeId {
    var id: typed.NodeId = 1;
    while (id < tree.nodes.items.len) : (id += 1) {
        if (tree.node(id).tag == .table and tree.nodeOrigin(id) == table) return id;
    }
    return null;
}

fn queryInput(tree: *const typed.Tree, query: typed.NodeId) typed.NodeId {
    const children = tree.extras(query);
    return if (children.len == 0) typed.missing_node else children[0];
}

/// The atom of the member name of the `a.b` access at `origin`.
fn memberAtom(analysis: Input, origin: Atom) !?Atom {
    const parse_tree = analysis.parse_tree;
    const access_id = parse_tree.nodeByAtom(origin, .field_access) orelse return null;
    const receiver = parse_tree.node(access_id).fieldAccess().receiver;
    return analysis.source.posToAtom(parse_tree.nodeSpan(receiver).end() + 1);
}

/// The atom of the name in a `-Name` drop among the specs of the select at `origin`.
fn dropAtom(analysis: Input, origin: Atom, name: []const u8) !?Atom {
    const parse_tree = analysis.parse_tree;
    const query_id = parse_tree.nodeByAtom(origin, .query) orelse return null;
    for (parse_tree.node(query_id).query(parse_tree).specs) |spec| {
        const field = parse_tree.node(spec);
        if (!field.dropField()) continue;
        if (!std.mem.eql(u8, parse_tree.symbols.name(field.field().name), name)) continue;
        const span = parse_tree.nodeSpan(spec);
        return analysis.source.posToAtom(span.end() - @as(u32, @intCast(name.len)));
    }
    return null;
}

fn atomKey(atom: Atom) u64 {
    return @bitCast(atom);
}
