//! Core IR after desugaring syntax.

const std = @import("std");
const debug = @import("debug.zig");
const extra_mod = @import("../base/extra.zig");
const source_mod = @import("../base/source.zig");
const symbol_table = @import("../base/symbol_table.zig");

pub const ColumnRole = syntax.ColumnRole;
const syntax = @import("syntax.zig");

const Atom = source_mod.Atom;
const Extra = extra_mod.Extra;
const SymbolId = symbol_table.SymbolId;

pub const NodeId = u32;

pub const missing_node: NodeId = 0;

pub const NodeTag = enum(u8) {
    missing,

    // zig fmt: off
    // Document
    document,        // Root node. a/b = Extra range of top-level blocks, c = 0
    block,           // Code block. a = inner NodeId (missing if none), b/c = 0
    paragraph,       // Prose block. a/b = Extra range of item nodes, c = 0
    prose,           // Prose template. a/b = Extra range of ProsePieces (5 u32s per piece), c = 0
    string,          // String template. a/b = Extra range of pieces, c = 0
    example,         // Verbatim example block. a/b/c = unused

    // Scope
    binding,         // name = value binding. a = SymbolId of name, b = value NodeId, c = 0
    import,          // import "path". a = path literal NodeId, b/c = 0
    scope,           // Sequence of expressions. a/b = Extra range of item nodes, c = 0

    // Identifier
    name_ref,        // Identifier reference. a = SymbolId, b/c = 0
    variant,         // 'variant tag. a = SymbolId, b/c = 0
    effect,          // Effect tag. a = SymbolId, b/c = 0

    // Literals. For a scalar literal that is a table cell, c = SymbolId of the cell's source
    // text (a string column takes any token as its text); c = 0 elsewhere.
    int_lit,         // Integer literal. a/b = value bits (i64)
    float_lit,       // Float literal. a/b = value bits (f64)
    decimal_lit,     // Decimal literal. a/b = value bits
    date_lit,        // Date literal. a/b = value bits
    time_lit,        // Time literal. a/b = value bits
    timestamp_lit,   // Timestamp literal. a/b = value bits
    duration_lit,    // Duration literal. a/b = value bits
    bool_lit,        // Boolean literal. a/b = value bits
    string_lit,      // String literal. a = SymbolId of text, b/c = 0
    email_lit,       // Email literal. a = SymbolId of text, b = 0
    url_lit,         // URL literal. a = SymbolId of text, b = 0
    null_lit,        // Null literal. a/b/c = 0
    prose_lit,       // Prose literal. a = SymbolId of text, b/c = 0

    // Type
    type_expr,       // Type expression literal. a = type NodeId, b/c = 0
    type_of,         // type-of expr. a = expr NodeId, b/c = 0
    type_name,       // Type identifier. a = SymbolId, b/c = 0
    type_member,     // Qualified module type mod.T. a = receiver NodeId, b = member SymbolId, c = 0
    type_optional,   // T? optional. a = inner type NodeId, b/c = 0
    type_list,       // [T] list type. a = element type NodeId, b/c = 0
    type_record,     // {a = T | r} record type. a/b = Extra range of (SymbolId, type NodeId) pairs, c = tail NodeId
    type_table,      // | a = T | table type. a/b = Extra range of (SymbolId, type NodeId) pairs, c = tail NodeId
    type_one_of,     // one-of a = T b | r variant type. a/b = Extra range of (SymbolId, type NodeId) pairs, c = tail NodeId
    type_fn,         // fn A B -> C !e. a/b = Extra range of [param_count, params..., effects...], c = return type NodeId
    type_apply,      // (pair a b) type application. a = callee NodeId, b/c = Extra range of arg NodeIds
    type_lambda,     // type a b -> body. a/b = Extra range of param NodeIds, c = body NodeId
    type_invalid,    // Non-type syntax written in type context. a/b/c = 0

    // Expression
    binary,          // a op b. a = lhs NodeId, b = Operator, c = rhs NodeId
    unary,           // op a. a = Operator, b = operand NodeId, c = 0
    @"if",           // If chain. a/b = Extra range of [cond-or-missing, body] pairs, c = 0
    @"return",       // return expr. a = expr NodeId, b/c = 0
    apply,           // Function call. a = callee NodeId, b/c = Extra range of args
    query,           // Table query verb. a/b = Extra range of [table, specs...], c = SymbolId of verb
    column_drop,     // A select spec field `-Name`. a = SymbolId of the dropped column
    pun,             // A projection's bare pick `Name`. a = SymbolId; origin is the name itself
    column_seed,     // A projection's `(Name |> fmt)` field. a = value NodeId; name inferred from seed
    reshape_spread,  // Reshape pivot axis. a = SymbolId of source column
    reshape_unpivot, // Reshape unpivot axis. a/b = Extra range of [value SymbolId, source column nodes...], c = axis SymbolId
    field_access,    // a.b; a = receiver NodeId, b = SymbolId of member, c = 0
    index_access,    // a.0; a = receiver NodeId, b = index u32, c = 0
    slice_access,    // a.0..1; a = receiver NodeId, b = start u32, c = end u32

    // Data
    list,            // List [x, y]. a/b = Extra range of element nodes, c = 0
    record,          // Record {x, y | tail}. a/b = Extra range of fields (symbol/value pairs), c = tail NodeId
    table,           // Table literal. a/b = Extra range of [column_count, row_count, header_rows, row_counts..., row_anchors..., (name,type)..., cells...], c = tail NodeId

    // Pattern
    bind_pattern,    // Parameter pattern. a = SymbolId, b = type NodeId (missing if none), c = 0
    typed_pattern,   // Typed pattern `:T pat`. a = pattern NodeId, b = type NodeId, c = 0
    variant_pattern, // Variant pattern. a = SymbolId of tag, b = binder bind node (missing if none), c = 0
    list_pattern,    // List pattern. a/b = Extra range of element patterns, c = tail bind NodeId (missing if none)

    // Function
    @"fn",           // Function body. a/b = Extra range of parameters, c = body NodeId
    multi_fn,        // Multi-clause function. a/b = Extra range of [clause fn node, guard node] pairs, c = 0
    handle,          // Handle clause. a/b = Extra range of handler parts, c = 0

    // Testing
    expect_value,    // got => expected; a/b = Extra range of expect nodes, c = 0
    // zig fmt: on
};

pub const Node = struct {
    tag: NodeTag,
    a: u32 = 0,
    b: u32 = 0,
    c: u32 = 0,

    // General Helpers
    pub inline fn range(self: Node) Extra.Range {
        return .{ .start = self.a, .len = self.b };
    }

    // Document
    pub inline fn blockInner(self: Node) NodeId {
        return self.a;
    }

    pub fn prosePieces(self: Node, tree: *const Tree) ProsePieces {
        return .{ .raw = tree.extra.slice(self.range()) };
    }

    // Scope
    pub inline fn binding(self: Node) struct { symbol: SymbolId, value: NodeId } {
        return .{ .symbol = self.a, .value = self.b };
    }

    pub inline fn import(self: Node) NodeId {
        return self.a;
    }

    // Identifier
    pub inline fn nameRef(self: Node) SymbolId {
        return self.a;
    }

    pub inline fn variant(self: Node) SymbolId {
        return self.a;
    }

    pub inline fn effect(self: Node) SymbolId {
        return self.a;
    }

    // Literals
    pub inline fn literalBits(self: Node) u64 {
        return (@as(u64, self.b) << 32) | self.a;
    }

    pub inline fn stringSymbol(self: Node) SymbolId {
        return self.a;
    }

    /// The source text a scalar literal kept because it is a table cell, or null.
    pub inline fn cellText(self: Node) ?SymbolId {
        return switch (self.tag) {
            .int_lit, .float_lit, .decimal_lit, .date_lit, .time_lit, .timestamp_lit, .duration_lit, .bool_lit, .email_lit, .url_lit => if (self.c == 0) null else self.c,
            else => null,
        };
    }

    // Type
    pub inline fn typeExpr(self: Node) NodeId {
        return self.a;
    }

    pub inline fn typeOf(self: Node) NodeId {
        return self.a;
    }

    pub inline fn typeName(self: Node) SymbolId {
        return self.a;
    }

    pub inline fn typeMember(self: Node) struct { receiver: NodeId, member: SymbolId } {
        return .{ .receiver = self.a, .member = self.b };
    }

    pub inline fn typeOptionalInner(self: Node) NodeId {
        return self.a;
    }

    pub inline fn typeListElem(self: Node) NodeId {
        return self.a;
    }

    pub fn typeFields(self: Node, tree: *const Tree) Record {
        return .{ .fields = tree.extra.slice(self.range()) };
    }

    pub fn typeFn(self: Node, tree: *const Tree) struct {
        params: []const NodeId,
        effects: []const NodeId,
        ret: NodeId,
    } {
        const payload = tree.extra.slice(self.range());
        const param_count = payload[0];
        return .{
            .params = payload[1 .. 1 + param_count],
            .effects = payload[1 + param_count ..],
            .ret = self.c,
        };
    }

    pub fn typeApply(self: Node, tree: *const Tree) struct { callee: NodeId, args: []const NodeId } {
        return .{ .callee = self.a, .args = tree.extra.slice(.{ .start = self.b, .len = self.c }) };
    }

    pub fn typeLambda(self: Node, tree: *const Tree) struct { params: []const NodeId, body: NodeId } {
        return .{ .params = tree.extra.slice(self.range()), .body = self.c };
    }

    // Expression
    pub inline fn binary(self: Node) struct { lhs: NodeId, op: syntax.Operator, rhs: NodeId } {
        return .{ .lhs = self.a, .op = @fromBackingInt(@intCast(self.b)), .rhs = self.c };
    }

    pub inline fn unary(self: Node) struct { op: syntax.Operator, operand: NodeId } {
        return .{ .op = @fromBackingInt(@intCast(self.a)), .operand = self.b };
    }

    pub inline fn returnValue(self: Node) NodeId {
        return self.a;
    }

    pub fn apply(self: Node, tree: *const Tree) struct { callee: NodeId, args: []const NodeId } {
        return .{ .callee = self.a, .args = tree.extra.slice(.{ .start = self.b, .len = self.c }) };
    }

    pub fn query(self: Node, tree: *const Tree) struct { verb: SymbolId, table: NodeId, specs: []const NodeId } {
        const items = tree.extra.slice(self.range());
        return .{ .verb = self.c, .table = items[0], .specs = items[1..] };
    }

    pub fn reshapeUnpivot(self: Node, tree: *const Tree) struct { axis: SymbolId, value: SymbolId, columns: []const NodeId } {
        const items = tree.extra.slice(self.range());
        return .{ .axis = self.c, .value = items[0], .columns = items[1..] };
    }

    pub inline fn fieldAccess(self: Node) struct { receiver: NodeId, member: SymbolId } {
        return .{ .receiver = self.a, .member = self.b };
    }

    pub inline fn indexAccess(self: Node) struct { receiver: NodeId, index: u32 } {
        return .{ .receiver = self.a, .index = self.b };
    }

    pub inline fn sliceAccess(self: Node) struct { receiver: NodeId, start: u32, end: u32 } {
        return .{ .receiver = self.a, .start = self.b, .end = self.c };
    }

    // Data
    pub inline fn recordFieldCount(self: Node) u32 {
        return self.b / 2;
    }

    pub fn record(self: Node, tree: *const Tree) Record {
        return .{ .fields = tree.extra.slice(self.range()) };
    }

    pub inline fn rowTail(self: Node) NodeId {
        return self.c;
    }

    pub fn table(self: Node, tree: *const Tree) Table {
        const payload = tree.extra.slice(self.range());
        const count = payload[0];
        const row_count = payload[1];
        const anchors_start = 3 + row_count;
        const columns_start = anchors_start + row_count * 2;
        return .{
            .row_counts = payload[3..anchors_start],
            .header_rows = payload[2],
            .row_anchors = payload[anchors_start..columns_start],
            .columns_raw = payload[columns_start .. columns_start + count * 3],
            .cells = payload[columns_start + count * 3 ..],
        };
    }

    // Pattern
    pub inline fn bindPattern(self: Node) struct { symbol: SymbolId, ty: NodeId } {
        return .{ .symbol = self.a, .ty = self.b };
    }

    pub inline fn typedPattern(self: Node) struct { pattern: NodeId, ty: NodeId } {
        return .{ .pattern = self.a, .ty = self.b };
    }

    pub inline fn variantPattern(self: Node) struct { tag: SymbolId, binder: NodeId } {
        return .{ .tag = self.a, .binder = self.b };
    }

    pub fn listPattern(self: Node, tree: *const Tree) struct { elements: []const NodeId, tail: NodeId } {
        return .{ .elements = tree.extra.slice(.{ .start = self.a, .len = self.b }), .tail = self.c };
    }

    // Function
    pub fn func(self: Node, tree: *const Tree) struct { params: []const NodeId, count: u32, body: NodeId } {
        return .{ .params = tree.extra.slice(.{ .start = self.a, .len = self.b }), .count = self.b, .body = self.c };
    }

    pub fn multiFn(self: Node, tree: *const Tree) MultiFn {
        return .{ .clauses = tree.extra.slice(self.range()) };
    }

    pub fn handle(self: Node, tree: *const Tree) struct {
        tag: SymbolId,
        param: SymbolId,
        resume_symbol: SymbolId,
        body: NodeId,
        rest: NodeId,
    } {
        const payload = tree.extra.slice(.{ .start = self.a, .len = 5 });
        return .{
            .tag = payload[0],
            .param = payload[1],
            .resume_symbol = payload[2],
            .body = payload[3],
            .rest = payload[4],
        };
    }

    pub const Record = struct {
        fields: []const u32,
        pub inline fn count(self: Record) usize {
            return self.fields.len / 2;
        }
        pub inline fn get(self: Record, index: usize) struct { symbol: SymbolId, value: NodeId } {
            return .{
                .symbol = self.fields[index * 2],
                .value = self.fields[index * 2 + 1],
            };
        }
    };

    /// Mirrors syntax.Node.Table: cells per row, how many of the first rows share the header
    /// line, and one handle per row.
    pub const Table = struct {
        row_counts: []const u32,
        header_rows: u32,
        /// Row handles as (low, high) u32 pairs; see syntax.Node.Table.rowAnchor.
        row_anchors: []const u32,
        columns_raw: []const u32,
        cells: []const NodeId,
        pub inline fn rowAnchor(self: Table, row: usize) u64 {
            return (@as(u64, self.row_anchors[row * 2 + 1]) << 32) | self.row_anchors[row * 2];
        }
        pub inline fn columnCount(self: Table) usize {
            return self.columns_raw.len / 3;
        }
        pub inline fn column(self: Table, index: usize) struct { symbol: SymbolId, ty: NodeId, role: ColumnRole } {
            return .{
                .symbol = self.columns_raw[index * 3],
                .ty = self.columns_raw[index * 3 + 1],
                .role = @fromBackingInt(@intCast(@as(u8, @truncate(self.columns_raw[index * 3 + 2])))),
            };
        }
    };

    pub const MultiFn = struct {
        clauses: []const NodeId,
        pub inline fn count(self: MultiFn) usize {
            return self.clauses.len / 2;
        }
        pub inline fn get(self: MultiFn, index: usize) struct { func: NodeId, guard: NodeId } {
            return .{
                .func = self.clauses[index * 2],
                .guard = self.clauses[index * 2 + 1],
            };
        }
    };

    pub const ProsePieces = struct {
        pub const stride: usize = 5;
        raw: []const u32,

        pub inline fn count(self: ProsePieces) usize {
            return self.raw.len / stride;
        }

        pub inline fn get(self: ProsePieces, index: usize) Piece {
            const start = index * stride;
            const tag: PieceTag = @fromBackingInt(self.raw[start]);
            return switch (tag) {
                .span => .{
                    .span = .{
                        .atom = @bitCast((@as(u64, self.raw[start + 2]) << 32) | self.raw[start + 1]),
                        .len = self.raw[start + 3],
                        .text = self.raw[start + 4],
                    },
                },
                .expr => .{
                    .expr = .{
                        .node = self.raw[start + 1],
                        .atom = @bitCast((@as(u64, self.raw[start + 3]) << 32) | self.raw[start + 2]),
                        .len = self.raw[start + 4],
                    },
                },
            };
        }

        pub fn appendSpan(
            allocator: std.mem.Allocator,
            out: Extra.Handle,
            atom: Atom,
            len: u32,
            text: SymbolId,
        ) std.mem.Allocator.Error!void {
            const bits: u64 = @bitCast(atom);
            try out.pushSlice(allocator, &.{
                @backingInt(PieceTag.span),
                @truncate(bits),
                @intCast(bits >> 32),
                len,
                text,
            });
        }

        pub fn appendExpr(
            allocator: std.mem.Allocator,
            out: Extra.Handle,
            node: u32,
            atom: Atom,
            len: u32,
        ) std.mem.Allocator.Error!void {
            const bits: u64 = @bitCast(atom);
            try out.pushSlice(allocator, &.{
                @backingInt(PieceTag.expr),
                node,
                @truncate(bits),
                @intCast(bits >> 32),
                len,
            });
        }

        pub const PieceTag = enum(u32) { span = 0, expr = 1 };
        pub const Piece = union(PieceTag) {
            span: struct { atom: Atom, len: u32, text: SymbolId },
            expr: struct { node: u32, atom: Atom, len: u32 },
        };
    };
};

pub fn literalNode(tag: NodeTag, bits: u64) Node {
    return .{ .tag = tag, .a = @truncate(bits), .b = @intCast(bits >> 32) };
}

pub const Tree = struct {
    allocator: std.mem.Allocator,
    nodes: std.ArrayList(Node) = .empty,
    origins: std.ArrayList(Atom) = .empty,
    extra: Extra = .empty,
    root: NodeId = missing_node,

    pub fn init(allocator: std.mem.Allocator) !Tree {
        var tree: Tree = .{ .allocator = allocator };
        errdefer tree.deinit();
        _ = try tree.addNode(.{ .tag = .missing }, Atom.root);
        return tree;
    }

    pub fn clear(self: *Tree) void {
        self.extra.deinit(self.allocator);
        self.nodes.deinit(self.allocator);
        self.origins.deinit(self.allocator);
        self.extra = .empty;
        self.nodes = .empty;
        self.origins = .empty;
        self.root = missing_node;
    }

    pub fn deinit(self: *Tree) void {
        self.clear();
        self.* = undefined;
    }

    pub fn addNode(self: *Tree, node_item: Node, origin_value: Atom) !NodeId {
        try self.nodes.ensureUnusedCapacity(self.allocator, 1);
        try self.origins.ensureUnusedCapacity(self.allocator, 1);
        const id: NodeId = @intCast(self.nodes.items.len);
        self.nodes.appendAssumeCapacity(node_item);
        self.origins.appendAssumeCapacity(origin_value);
        return id;
    }

    pub fn node(self: *const Tree, id: NodeId) Node {
        std.debug.assert(id < self.nodes.items.len);
        return self.nodes.items[id];
    }

    pub fn nodeOrigin(self: *const Tree, id: NodeId) Atom {
        std.debug.assert(id < self.origins.items.len);
        return self.origins.items[id];
    }

    /// Whether a record field's value is a pun: a projection's `.pun` pick, or the missing value
    /// of a record literal's `{Name}` and of a pick desugaring made up.
    pub fn isPun(self: *const Tree, id: NodeId) bool {
        return id == missing_node or self.node(id).tag == .pun;
    }

    pub fn addNodeWithChildren(self: *Tree, tag: NodeTag, child_ids: []const NodeId, origin_value: Atom) !NodeId {
        const handle = self.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.allocator, child_ids);
        const range = try handle.commit(self.allocator);
        return self.addNode(.{ .tag = tag, .a = range.start, .b = range.len }, origin_value);
    }

    pub fn extras(self: *const Tree, id: NodeId) []const u32 {
        return self.extra.slice(self.node(id).range());
    }

    /// Visits every direct child node of `id` in source order, skipping `missing_node` slots.
    pub fn forEachChild(
        self: *const Tree,
        id: NodeId,
        ctx: anytype,
        comptime visit: anytype,
    ) @TypeOf(visit(ctx, @as(NodeId, 0))) {
        const Return = @TypeOf(visit(ctx, @as(NodeId, 0)));
        const is_error_union = @typeInfo(Return) == .error_union;
        const call = struct {
            inline fn go(c: @TypeOf(ctx), child: NodeId) Return {
                if (child == missing_node) return;
                if (is_error_union) {
                    try visit(c, child);
                } else {
                    visit(c, child);
                }
            }
        }.go;
        const n = self.node(id);
        switch (n.tag) {
            .missing, .example, .name_ref, .variant, .effect, .int_lit, .float_lit, .decimal_lit, .date_lit, .time_lit, .timestamp_lit, .duration_lit, .bool_lit, .string_lit, .email_lit, .url_lit, .null_lit, .prose_lit, .type_name, .type_invalid, .column_drop, .pun, .reshape_spread => {},
            .document, .paragraph, .string, .scope, .@"if", .list, .expect_value => {
                for (self.extras(id)) |child| {
                    if (is_error_union) try call(ctx, child) else call(ctx, child);
                }
            },
            .block => if (is_error_union) try call(ctx, n.blockInner()) else call(ctx, n.blockInner()),
            .prose => {
                const pieces = n.prosePieces(self);
                for (0..pieces.count()) |i| {
                    switch (pieces.get(i)) {
                        .expr => |expr| if (is_error_union) try call(ctx, expr.node) else call(ctx, expr.node),
                        .span => {},
                    }
                }
            },
            .binding => if (is_error_union) try call(ctx, n.binding().value) else call(ctx, n.binding().value),
            .import => if (is_error_union) try call(ctx, n.import()) else call(ctx, n.import()),
            .type_expr => if (is_error_union) try call(ctx, n.typeExpr()) else call(ctx, n.typeExpr()),
            .type_of => if (is_error_union) try call(ctx, n.typeOf()) else call(ctx, n.typeOf()),
            .type_member => if (is_error_union) try call(ctx, n.typeMember().receiver) else call(ctx, n.typeMember().receiver),
            .type_optional => if (is_error_union) try call(ctx, n.typeOptionalInner()) else call(ctx, n.typeOptionalInner()),
            .type_list => if (is_error_union) try call(ctx, n.typeListElem()) else call(ctx, n.typeListElem()),
            .type_record, .type_table, .type_one_of => {
                const fields = n.typeFields(self);
                for (0..fields.count()) |i| {
                    if (is_error_union) try call(ctx, fields.get(i).value) else call(ctx, fields.get(i).value);
                }
                if (is_error_union) try call(ctx, n.rowTail()) else call(ctx, n.rowTail());
            },
            .type_fn => {
                const tf = n.typeFn(self);
                for (tf.params) |param| {
                    if (is_error_union) try call(ctx, param) else call(ctx, param);
                }
                if (is_error_union) try call(ctx, tf.ret) else call(ctx, tf.ret);
                for (tf.effects) |eff| {
                    if (is_error_union) try call(ctx, eff) else call(ctx, eff);
                }
            },
            .type_apply => {
                const ta = n.typeApply(self);
                if (is_error_union) try call(ctx, ta.callee) else call(ctx, ta.callee);
                for (ta.args) |arg| {
                    if (is_error_union) try call(ctx, arg) else call(ctx, arg);
                }
            },
            .type_lambda => {
                const tl = n.typeLambda(self);
                for (tl.params) |param| {
                    if (is_error_union) try call(ctx, param) else call(ctx, param);
                }
                if (is_error_union) try call(ctx, tl.body) else call(ctx, tl.body);
            },
            .column_seed => if (is_error_union) try call(ctx, n.a) else call(ctx, n.a),
            .binary => {
                const b = n.binary();
                if (is_error_union) {
                    try call(ctx, b.lhs);
                    try call(ctx, b.rhs);
                } else {
                    call(ctx, b.lhs);
                    call(ctx, b.rhs);
                }
            },
            .unary => if (is_error_union) try call(ctx, n.unary().operand) else call(ctx, n.unary().operand),
            .@"return" => if (is_error_union) try call(ctx, n.returnValue()) else call(ctx, n.returnValue()),
            .apply => {
                const a = n.apply(self);
                if (is_error_union) try call(ctx, a.callee) else call(ctx, a.callee);
                for (a.args) |arg| {
                    if (is_error_union) try call(ctx, arg) else call(ctx, arg);
                }
            },
            .query => {
                const q = n.query(self);
                if (is_error_union) try call(ctx, q.table) else call(ctx, q.table);
                for (q.specs) |spec| {
                    if (is_error_union) try call(ctx, spec) else call(ctx, spec);
                }
            },
            .reshape_unpivot => {
                for (n.reshapeUnpivot(self).columns) |col| {
                    if (is_error_union) try call(ctx, col) else call(ctx, col);
                }
            },
            .field_access => if (is_error_union) try call(ctx, n.fieldAccess().receiver) else call(ctx, n.fieldAccess().receiver),
            .index_access => if (is_error_union) try call(ctx, n.indexAccess().receiver) else call(ctx, n.indexAccess().receiver),
            .slice_access => if (is_error_union) try call(ctx, n.sliceAccess().receiver) else call(ctx, n.sliceAccess().receiver),
            .record => {
                const rec = n.record(self);
                for (0..rec.count()) |i| {
                    if (is_error_union) try call(ctx, rec.get(i).value) else call(ctx, rec.get(i).value);
                }
                if (is_error_union) try call(ctx, n.rowTail()) else call(ctx, n.rowTail());
            },
            .table => {
                const tbl = n.table(self);
                for (0..tbl.columnCount()) |i| {
                    if (is_error_union) try call(ctx, tbl.column(i).ty) else call(ctx, tbl.column(i).ty);
                }
                for (tbl.cells) |cell| {
                    if (is_error_union) try call(ctx, cell) else call(ctx, cell);
                }
                if (is_error_union) try call(ctx, n.rowTail()) else call(ctx, n.rowTail());
            },
            .bind_pattern => if (is_error_union) try call(ctx, n.bindPattern().ty) else call(ctx, n.bindPattern().ty),
            .typed_pattern => {
                const tp = n.typedPattern();
                if (is_error_union) {
                    try call(ctx, tp.ty);
                    try call(ctx, tp.pattern);
                } else {
                    call(ctx, tp.ty);
                    call(ctx, tp.pattern);
                }
            },
            .variant_pattern => if (is_error_union) try call(ctx, n.variantPattern().binder) else call(ctx, n.variantPattern().binder),
            .list_pattern => {
                const lp = n.listPattern(self);
                for (lp.elements) |el| {
                    if (is_error_union) try call(ctx, el) else call(ctx, el);
                }
                if (is_error_union) try call(ctx, lp.tail) else call(ctx, lp.tail);
            },
            .@"fn" => {
                const f = n.func(self);
                for (f.params) |param| {
                    if (is_error_union) try call(ctx, param) else call(ctx, param);
                }
                if (is_error_union) try call(ctx, f.body) else call(ctx, f.body);
            },
            .multi_fn => {
                const mf = n.multiFn(self);
                for (0..mf.count()) |i| {
                    const clause = mf.get(i);
                    if (is_error_union) {
                        try call(ctx, clause.guard);
                        try call(ctx, clause.func);
                    } else {
                        call(ctx, clause.guard);
                        call(ctx, clause.func);
                    }
                }
            },
            .handle => {
                const h = n.handle(self);
                if (is_error_union) {
                    try call(ctx, h.body);
                    try call(ctx, h.rest);
                } else {
                    call(ctx, h.body);
                    call(ctx, h.rest);
                }
            },
        }
    }
};

pub fn format(tree: *const Tree, ctx: *const debug.Context, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try formatNode(tree, ctx, writer, tree.root, 0);
}

fn formatNode(tree: *const Tree, ctx: *const debug.Context, writer: *std.Io.Writer, node_id: NodeId, depth: usize) std.Io.Writer.Error!void {
    const node_item = tree.node(node_id);
    for (0..depth) |_| try writer.writeAll("  ");
    try writer.print("{d}: {s}", .{ node_id, @tagName(node_item.tag) });

    switch (node_item.tag) {
        .binding => try writer.print(" {s}", .{ctx.symbolName(node_item.binding().symbol)}),
        .name_ref => try writer.print(" {s}", .{ctx.symbolName(node_item.nameRef())}),
        .type_name => try writer.print(" {s}", .{ctx.symbolName(node_item.typeName())}),
        .type_member => try writer.print(" .{s}", .{ctx.symbolName(node_item.typeMember().member)}),
        .type_record, .type_table, .type_one_of => try writer.print(" fields {d}", .{node_item.recordFieldCount()}),
        .type_apply => try writer.print(" args {d}", .{node_item.typeApply(tree).args.len}),
        .type_lambda => try writer.print(" params {d}", .{node_item.typeLambda(tree).params.len}),
        .variant => try writer.print(" '{s}", .{ctx.symbolName(node_item.variant())}),
        .effect => try writer.print(" {s}", .{ctx.symbolName(node_item.effect())}),
        .int_lit => try writer.print(" value {d}", .{@as(i64, @bitCast(node_item.literalBits()))}),
        .float_lit => try writer.print(" value {d}", .{@as(f64, @bitCast(node_item.literalBits()))}),
        .bool_lit => try writer.print(" value {s}", .{if (node_item.literalBits() == 0) "false" else "true"}),
        .string_lit, .email_lit, .url_lit, .prose_lit => try writer.print(" {s}", .{ctx.symbolName(node_item.stringSymbol())}),
        .binary => try writer.print(" op {s}", .{@tagName(node_item.binary().op)}),
        .unary => try writer.print(" op {s}", .{@tagName(node_item.unary().op)}),
        .apply => try writer.print(" args {d}", .{node_item.apply(tree).args.len}),
        .query => try writer.print(" {s}", .{ctx.symbolName(node_item.query(tree).verb)}),
        .column_drop, .pun, .reshape_spread => try writer.print(" {s}", .{ctx.symbolName(node_item.a)}),
        .reshape_unpivot => try writer.print(" {s}", .{ctx.symbolName(node_item.reshapeUnpivot(tree).axis)}),
        .field_access => try writer.print(" .{s}", .{ctx.symbolName(node_item.fieldAccess().member)}),
        .index_access => try writer.print(" index {d}", .{node_item.indexAccess().index}),
        .slice_access => try writer.print(" slice {d}..{d}", .{ node_item.sliceAccess().start, node_item.sliceAccess().end }),
        .record => try writer.print(" fields {d}", .{node_item.recordFieldCount()}),
        .bind_pattern => try writer.print(" {s}", .{ctx.symbolName(node_item.bindPattern().symbol)}),
        .variant_pattern => try writer.print(" '{s}", .{ctx.symbolName(node_item.variantPattern().tag)}),
        .@"fn" => try writer.print(" params {d}", .{node_item.func(tree).count}),
        else => {},
    }
    try ctx.writeOrigin(writer, tree.nodeOrigin(node_id));
    try writer.writeByte('\n');

    const FmtCtx = struct { tree: *const Tree, ctx: *const debug.Context, writer: *std.Io.Writer, depth: usize };
    try tree.forEachChild(node_id, FmtCtx{ .tree = tree, .ctx = ctx, .writer = writer, .depth = depth + 1 }, struct {
        fn visit(c: FmtCtx, child: NodeId) std.Io.Writer.Error!void {
            try formatNode(c.tree, c.ctx, c.writer, child, c.depth);
        }
    }.visit);
}

test "core node size" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(Node));
}

test "core tree stores literal value bits" {
    var tree = try Tree.init(std.testing.allocator);
    defer tree.deinit();

    const value: i64 = -12;
    const literal = try tree.addNode(literalNode(.int_lit, @bitCast(value)), .root);
    tree.root = literal;

    try std.testing.expectEqual(NodeTag.int_lit, tree.node(literal).tag);
    try std.testing.expectEqual(value, @as(i64, @bitCast(tree.node(literal).literalBits())));
}
