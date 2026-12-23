//! Typed tree.

const std = @import("std");
const core = @import("core.zig");
const debug = @import("debug.zig");
const extra_mod = @import("../base/extra.zig");
const object_mod = @import("../runtime/object.zig");
const source_mod = @import("../base/source.zig");
const type_table = @import("../runtime/type_table.zig");

const Atom = source_mod.Atom;
const Extra = extra_mod.Extra;

pub const NodeId = u32;
/// Field or tag name interned in `type_table.Table` (distinct from `symbol_table.SymbolId`).
pub const NameId = u32;
pub const missing_node: NodeId = 0;
pub const TypeId = type_table.TypeId;

pub const NodeTag = enum(u8) {
    missing,

    // Operators
    add,
    sub,
    mul,
    div,
    mod,
    eq,
    lt,
    le,
    gt,
    ge,
    in,
    @"and",
    @"or",
    or_else,
    neg,
    not,

    // zig fmt: off
    // Document
    document,            // Root node. a/b = Extra range of top-level blocks
    block,               // Code block. a = inner NodeId (missing if none)
    paragraph,           // Prose block. a/b = Extra range of item nodes
    prose,               // Prose template. a/b = Extra range of ProsePieces (5 u32s per piece)
    string,              // String template. a/b = Extra range of piece NodeIds
    example,             // Verbatim example block

    // Scope
    binding,             // name = value. a = SymbolId, b = value NodeId
    scope,               // Expression sequence. a/b = Extra range of item nodes

    // Identifier
    name_ref,            // Identifier reference. a = value NodeId, b = SymbolId, c = inst extra start + 1 (0 if none)
    external_ref,        // External reference. a = ModuleId, b = SymbolId
    template_ref,        // Imported generic template. a = ModuleId, b = SymbolId, c = inst extra start + 1 (0 if none)
    native_ref,          // Native reference. b = native id (call-only)

    // Literals
    literal,             // Literal constant. a/b = 64-bit payload

    // Expression
    @"if",               // If chain. a/b = Extra range of [cond-or-missing, body] pairs
    @"return",           // return expr. a = expr NodeId
    apply,               // Function call. a = callee NodeId, b/c = Extra range of args

    perform,             // Perform effect. a = payload NodeId (missing if none), b = effect SymbolId
    handle,              // Handle expression. a = extra start of [tag, param, body, rest, payload TypeId]
    @"resume",           // Resume handler. a = argument NodeId, b = resume SymbolId

    brand_cast,          // Nominal brand cast. a = value NodeId
    widen_cast,          // Numeric widening (int -> decimal/float, decimal -> float). a = operand NodeId
    wrap_cast,           // Lift T into T?. a = operand NodeId
    unwrap_cast,         // Force T? into T. a = operand NodeId
    view_wrap,           // Coerce chart/table/[view] into :view. a = operand NodeId
    face_value,          // First-class :(face a) descriptor. a = spec literal NodeId, b = payload extra start + 1 (0 if none), c = static program SymbolId (0 if dynamic)
    face_merge,          // Composed :(face a) descriptor. a = base face NodeId, b = overlay face NodeId, c = static program SymbolId (0 if dynamic)
    column_presentation, // Apply :(face a) to value. a = logical operand, b = face expr NodeId, c = 0

    get_item,            // List item by index. a = receiver NodeId, b = index
    get_field,           // Record field by index. a = receiver NodeId, b = field index
    get_row,             // Table row by index. a = receiver NodeId, b = row index
    load_field,          // Record field by name. a = receiver NodeId, b = NameId, c = 1 for a query pick
    load_column,         // Table column by name. a = receiver NodeId, b = NameId
    slice,               // Slice list/table. a = receiver NodeId, b = start, c = end

    query,               // Table query verb. a/b = Extra range of [table, specs...], c = verb SymbolId
    aggregate,           // Query aggregate. a = operand column NodeId, c = Reducer
    reshape_spread,      // Reshape pivot axis. a = source column NodeId, b = axis SymbolId
    reshape_unpivot,     // Reshape unpivot axis. a/b = Extra range of [value SymbolId, source cols...], c = axis SymbolId
    join_key,            // Embed/lookup join key pair. a = left NameId, b = right NameId

    read_table,          // Table file read. a = path NodeId
    parse_table,         // Table parse from in-memory string. a = text NodeId
    table_of,            // Read-only table from record list. a = rows NodeId
    concat_all,          // Concatenate list of sequences. a = list NodeId

    // Data
    variant,             // Variant constructor. a = payload NodeId (missing if none), b = tag SymbolId
    list,                // List literal. a/b = Extra range of element nodes
    record,              // Record literal. a/b = Extra range of field values (written order), c = canonical slots extra start + 1 (0 if identity)
    table,               // Table literal. a/b = Extra range of cell values, c = TableLayout extra start
    nest,                // Nested sub-table column marker

    // Function
    @"fn",               // Function body. a = body NodeId, b = params extra start, c = param count
    multi_fn,            // Multi-clause function. a = extra start, b = extra len, c = column count
    pattern,             // Column pattern. a = PatternKind, b/c = kind-specific payload

    // Testing
    expect_value,        // got => expected container. a/b = Extra range of expect nodes
    expect,              // Assert got equals expected. a = got NodeId, b = expected NodeId
    // zig fmt: on
};

/// A clause column pattern stored in a `.pattern` node (`a = PatternKind`):
///   bind:    b = SymbolId (0 is wildcard); ty is the bound type.
///   lit:     (c << 32 | b) = literal bits; ty is the literal type.
///   variant: b = TypeTable tag name id, c = sub-pattern NodeId (missing when nullary); ty is the column.
///   record:  b = extra start, c = field count; extra is [tail SymbolId, (TypeTable field name id, sub)...];
///            a missing sub means a pun binder of the field name; ty is the record.
///   list:    b = extra start, c = element count; extra is [tail pattern, element patterns...]
///            where tail is a bind pattern node (or missing for exact length); ty is the list.
pub const PatternKind = enum(u32) { bind, lit, variant, record, list };

pub const Node = struct {
    tag: NodeTag,
    a: u32 = 0,
    b: u32 = 0,
    c: u32 = 0,
    ty: TypeId = .none,

    // General Helpers
    pub inline fn range(self: Node) Extra.Range {
        return .{ .start = self.a, .len = self.b };
    }

    /// Canonical runtime slot for the `written_idx`-th field of a `.record` literal.
    pub inline fn recordSlot(self: Node, tree: *const Tree, written_idx: usize) usize {
        if (self.c == 0) return written_idx;
        return tree.extra.slice(.{ .start = self.c - 1, .len = self.b })[written_idx];
    }

    /// A `.table` node's cells are row-major in its own column order, which `c` records:
    /// [column count, roles (key_lineage | owner_lineage << 8), column name ids..., anchor count, anchor atom pairs...] in `extra`.
    pub const TableLayout = struct {
        /// Type-table field name ids, in the cells' column order.
        columns: []const u32,
        /// Each kept row's source atom as (low, high) u32 pairs; empty for a nested cell table.
        anchors: []const u32,
        /// 1-based display column index for `@key` and `@owner` (`0` = none).
        key_lineage: u8 = 0,
        owner_lineage: u8 = 0,
    };

    pub fn tableLayout(self: Node, tree: *const Tree) TableLayout {
        const header = tree.extra.slice(.{ .start = self.c, .len = 2 });
        const column_count = header[0];
        const roles = header[1];
        const columns = tree.extra.slice(.{ .start = self.c + 2, .len = column_count });
        const anchor_start = self.c + 2 + column_count;
        const anchor_count = tree.extra.slice(.{ .start = anchor_start, .len = 1 })[0];
        return .{
            .columns = columns,
            .anchors = tree.extra.slice(.{ .start = anchor_start + 1, .len = anchor_count * 2 }),
            .key_lineage = @truncate(roles),
            .owner_lineage = @truncate(roles >> 8),
        };
    }

    // Document
    pub inline fn blockInner(self: Node) NodeId {
        return self.a;
    }

    pub fn prosePieces(self: Node, tree: *const Tree) ProsePieces {
        return .{ .raw = tree.extra.slice(self.range()) };
    }

    // Scope
    pub inline fn binding(self: Node) struct { symbol: u32, value: NodeId } {
        return .{ .symbol = self.a, .value = self.b };
    }

    // Identifier
    pub inline fn nameRef(self: Node) struct { value: NodeId, symbol: u32 } {
        return .{ .value = self.a, .symbol = self.b };
    }

    pub inline fn externalRef(self: Node) struct { module: u32, symbol: u32 } {
        return .{ .module = self.a, .symbol = self.b };
    }

    pub inline fn templateRef(self: Node) struct { module: u32, symbol: u32 } {
        return .{ .module = self.a, .symbol = self.b };
    }

    /// Quantified `(var_index, TypeId)` instantiation pairs attached to `.name_ref` or
    /// `.template_ref` by zonk (`c` stores `extra_start + 1`, so `0` means none).
    pub fn instantiationPairs(self: Node, tree: *const Tree) ?[]const u32 {
        if ((self.tag != .name_ref and self.tag != .template_ref) or self.c == 0) return null;
        const start = self.c - 1;
        const len = tree.extra.slice(.{ .start = start, .len = 1 })[0];
        return tree.extra.slice(.{ .start = start + 1, .len = len * 2 });
    }

    pub inline fn nativeId(self: Node) u16 {
        return @intCast(self.b);
    }

    pub inline fn variant(self: Node) struct { payload: NodeId, symbol: u32 } {
        return .{ .payload = self.a, .symbol = self.b };
    }

    // Literals
    pub inline fn literalValue(self: Node) u64 {
        return (@as(u64, self.b) << 32) | self.a;
    }

    // Expression
    pub inline fn apply(self: Node, tree: *const Tree) struct { callee: NodeId, args: []const NodeId } {
        return .{ .callee = self.a, .args = tree.extra.slice(.{ .start = self.b, .len = self.c }) };
    }

    pub inline fn perform(self: Node) struct { payload: NodeId, effect: u32 } {
        return .{ .payload = self.a, .effect = self.b };
    }

    /// Extra layout: [tag symbol, param symbol, handler body, rest, payload TypeId].
    pub fn handle(self: Node, tree: *const Tree) struct {
        tag: u32,
        param: u32,
        body: NodeId,
        rest: NodeId,
        payload_ty: TypeId,
    } {
        const payload = tree.extra.slice(.{ .start = self.a, .len = 5 });
        return .{
            .tag = payload[0],
            .param = payload[1],
            .body = payload[2],
            .rest = payload[3],
            .payload_ty = @fromBackingInt(payload[4]),
        };
    }

    pub inline fn @"resume"(self: Node) struct { arg: NodeId, symbol: u32 } {
        return .{ .arg = self.a, .symbol = self.b };
    }

    pub inline fn access(self: Node) struct { receiver: NodeId, index: u32 } {
        return .{ .receiver = self.a, .index = self.b };
    }

    pub inline fn fieldName(self: Node) struct { receiver: NodeId, name: NameId } {
        return .{ .receiver = self.a, .name = self.b };
    }

    /// Whether a `.load_field` is a direct query column pick (`markPick` in `check_query.zig`).
    pub inline fn isPick(self: Node) bool {
        return self.tag == .load_field and self.c == 1;
    }

    pub inline fn sliceAccess(self: Node) struct { receiver: NodeId, start: u32, end: u32 } {
        return .{ .receiver = self.a, .start = self.b, .end = self.c };
    }

    pub fn reshapeUnpivot(self: Node, tree: *const Tree) struct { axis: u32, value: u32, columns: []const NodeId } {
        const items = tree.extra.slice(self.range());
        return .{ .axis = self.c, .value = items[0], .columns = items[1..] };
    }

    pub inline fn readTable(self: Node) NodeId {
        return self.a;
    }

    pub inline fn joinKey(self: Node) struct { left: NameId, right: NameId } {
        return .{ .left = self.a, .right = self.b };
    }

    /// Extra payload expressions of a `.face_value` node, or empty when none.
    /// Payload is stored length-prefixed in `extra` at `b - 1`: `[len, payload_nodes...]`.
    pub fn faceValuePayload(self: Node, tree: *const Tree) []const NodeId {
        if (self.b == 0) return &.{};
        const start = self.b - 1;
        const len = tree.extra.slice(.{ .start = start, .len = 1 })[0];
        return tree.extra.slice(.{ .start = start + 1, .len = len });
    }

    // Pattern
    pub inline fn patternKind(self: Node) PatternKind {
        return @fromBackingInt(self.a);
    }

    pub inline fn patternLitBits(self: Node) u64 {
        return (@as(u64, self.c) << 32) | self.b;
    }

    /// Record-pattern extra: [tail symbol, (field name id, sub-pattern node)...]; c fields.
    pub fn patternRecord(self: Node, tree: *const Tree) RecordPattern {
        const items = tree.extra.slice(.{ .start = self.b, .len = 1 + self.c * 2 });
        return .{ .tail = items[0], .fields_raw = items[1..] };
    }

    /// List-pattern extra: [tail pattern node, element pattern nodes...]; c elements. tail is
    /// missing_node for an exact-length pattern.
    pub fn patternList(self: Node, tree: *const Tree) struct { tail: NodeId, elements: []const NodeId } {
        const items = tree.extra.slice(.{ .start = self.b, .len = 1 + self.c });
        return .{ .tail = items[0], .elements = items[1..] };
    }

    // Function
    pub inline fn func(self: Node) struct { body: NodeId, param_count: u32 } {
        return .{ .body = self.a, .param_count = self.c };
    }

    /// Param symbols live in extra at b with count c.
    pub fn fnParams(self: Node, tree: *const Tree) []const u32 {
        return tree.extra.slice(.{ .start = self.b, .len = self.c });
    }

    pub fn multiFn(self: Node, tree: *const Tree) MultiFn {
        const stride = self.multiFnStride();
        return .{
            .stride = stride,
            .clauses_raw = tree.extra.slice(self.range()),
        };
    }

    pub inline fn multiFnStride(self: Node) u32 {
        return 2 + self.c;
    }

    // Testing
    pub inline fn expectSides(self: Node) struct { got: NodeId, expected: NodeId } {
        return .{ .got = self.a, .expected = self.b };
    }

    // Operators
    pub inline fn binary(self: Node) struct { lhs: NodeId, rhs: NodeId } {
        return .{ .lhs = self.a, .rhs = self.b };
    }

    pub inline fn unary(self: Node) NodeId {
        return self.a;
    }

    pub inline fn returnValue(self: Node) NodeId {
        return self.a;
    }

    pub const RecordPattern = struct {
        tail: u32,
        fields_raw: []const u32,
        pub inline fn count(self: RecordPattern) usize {
            return self.fields_raw.len / 2;
        }
        pub inline fn get(self: RecordPattern, index: usize) struct { name: NameId, pattern: NodeId } {
            return .{
                .name = self.fields_raw[index * 2],
                .pattern = self.fields_raw[index * 2 + 1],
            };
        }
    };

    pub const MultiFn = struct {
        stride: u32,
        clauses_raw: []const u32,
        pub inline fn count(self: MultiFn) usize {
            return self.clauses_raw.len / self.stride;
        }
        pub inline fn clause(self: MultiFn, index: usize) Clause {
            const start = index * self.stride;
            return .{
                .guard = self.clauses_raw[start],
                .body = self.clauses_raw[start + 1],
                .patterns = self.clauses_raw[start + 2 .. start + self.stride],
            };
        }
        pub const Clause = struct {
            guard: NodeId,
            body: NodeId,
            patterns: []const NodeId,
        };
    };

    pub const ProsePieces = core.Node.ProsePieces;
};

pub fn literalNode(bits: u64) Node {
    return .{
        .tag = .literal,
        .a = @truncate(bits),
        .b = @intCast(bits >> 32),
    };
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
        _ = try tree.addNode(.{ .tag = .missing }, .root);
        return tree;
    }

    pub fn deinit(self: *Tree) void {
        self.origins.deinit(self.allocator);
        self.extra.deinit(self.allocator);
        self.nodes.deinit(self.allocator);
        self.* = undefined;
    }

    pub const CompactResult = struct {
        tree: Tree,
        /// Remapped `NodeId` for each requested root, in the caller's order.
        roots: []NodeId,
    };

    /// Copies only the subtrees reachable from `roots` (following direct children and intra-tree
    /// `.name_ref` value edges) into a dense new `Tree`, remapping all `NodeId`s. Handles cyclic
    /// `.name_ref` graphs (recursive / mutually recursive defs).
    pub fn compactSubtrees(self: *const Tree, allocator: std.mem.Allocator, roots: []const NodeId) !CompactResult {
        const remap = try allocator.alloc(NodeId, self.nodes.items.len);
        defer allocator.free(remap);
        @memset(remap, missing_node);

        var queue: std.ArrayList(NodeId) = .empty;
        defer queue.deinit(allocator);

        const Enqueue = struct {
            allocator: std.mem.Allocator,
            remap: []NodeId,
            queue: *std.ArrayList(NodeId),

            fn add(ctx: @This(), old_id: NodeId) std.mem.Allocator.Error!void {
                if (old_id == missing_node or ctx.remap[old_id] != missing_node) return;
                const new_id: NodeId = @intCast(ctx.queue.items.len + 1);
                ctx.remap[old_id] = new_id;
                try ctx.queue.append(ctx.allocator, old_id);
            }
        };
        const enq: Enqueue = .{ .allocator = allocator, .remap = remap, .queue = &queue };

        for (roots) |root_id| try enq.add(root_id);

        var cursor: usize = 0;
        while (cursor < queue.items.len) : (cursor += 1) {
            const old_id = queue.items[cursor];
            try self.forEachChild(old_id, enq, Enqueue.add);
            const n = self.node(old_id);
            if (n.tag == .name_ref and n.a != missing_node) try enq.add(n.a);
        }

        var out = try Tree.init(allocator);
        errdefer out.deinit();
        try out.nodes.ensureTotalCapacity(allocator, queue.items.len + 1);
        try out.origins.ensureTotalCapacity(allocator, queue.items.len + 1);

        for (queue.items) |old_id| {
            var n = self.node(old_id);
            switch (n.tag) {
                .missing, .example, .external_ref, .native_ref, .literal, .nest, .join_key => {},
                .name_ref => {
                    n.a = remapNodeId(remap, n.a);
                    if (n.c != 0) n.c = try copyInstantiationPairs(self, &out, allocator, n.c);
                },
                .template_ref => {
                    if (n.c != 0) n.c = try copyInstantiationPairs(self, &out, allocator, n.c);
                },
                .block,
                .@"return",
                .brand_cast,
                .widen_cast,
                .wrap_cast,
                .unwrap_cast,
                .view_wrap,
                .neg,
                .not,
                .read_table,
                .parse_table,
                .table_of,
                .concat_all,
                .reshape_spread,
                .perform,
                .variant,
                .aggregate,
                .@"resume",
                .get_item,
                .get_field,
                .get_row,
                .load_field,
                .load_column,
                .slice,
                => {
                    n.a = remapNodeId(remap, n.a);
                },
                .binding => {
                    n.b = remapNodeId(remap, n.b);
                },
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
                .or_else,
                .expect,
                .column_presentation,
                .face_merge,
                => {
                    n.a = remapNodeId(remap, n.a);
                    n.b = remapNodeId(remap, n.b);
                },
                .apply => {
                    n.a = remapNodeId(remap, n.a);
                    const range = try copyRemappedSlice(&out, allocator, remap, self.extra.slice(.{ .start = n.b, .len = n.c }));
                    n.b = range.start;
                    n.c = range.len;
                },
                .handle => {
                    const parts = n.handle(self);
                    const h = out.extra.begin();
                    defer h.drop();
                    try h.pushSlice(allocator, &.{
                        parts.tag,
                        parts.param,
                        remapNodeId(remap, parts.body),
                        remapNodeId(remap, parts.rest),
                        @backingInt(parts.payload_ty),
                    });
                    const range = try h.commit(allocator);
                    n.a = range.start;
                },
                .face_value => {
                    n.a = remapNodeId(remap, n.a);
                    if (n.b != 0) {
                        const payload = n.faceValuePayload(self);
                        const h = out.extra.begin();
                        defer h.drop();
                        try h.push(allocator, @intCast(payload.len));
                        for (payload) |item| try h.push(allocator, remapNodeId(remap, item));
                        const range = try h.commit(allocator);
                        n.b = range.start + 1;
                    }
                },
                .prose => {
                    const pieces = n.prosePieces(self);
                    const h = out.extra.begin();
                    defer h.drop();
                    for (0..pieces.count()) |i| {
                        switch (pieces.get(i)) {
                            .span => |s| try Node.ProsePieces.appendSpan(allocator, h, s.atom, s.len, s.text),
                            .expr => |e| try Node.ProsePieces.appendExpr(allocator, h, remapNodeId(remap, e.node), e.atom, e.len),
                        }
                    }
                    const range = try h.commit(allocator);
                    n.a = range.start;
                    n.b = range.len;
                },
                .document, .paragraph, .string, .scope, .@"if", .list, .query, .expect_value => {
                    const range = try copyRemappedSlice(&out, allocator, remap, self.extras(old_id));
                    n.a = range.start;
                    n.b = range.len;
                },
                .record => {
                    const range = try copyRemappedSlice(&out, allocator, remap, self.extras(old_id));
                    n.a = range.start;
                    n.b = range.len;
                    if (n.c != 0) {
                        const slots = self.extra.slice(.{ .start = n.c - 1, .len = n.b });
                        const slots_range = try copyRawSlice(&out, allocator, slots);
                        n.c = slots_range.start + 1;
                    }
                },
                .table => {
                    const range = try copyRemappedSlice(&out, allocator, remap, self.extras(old_id));
                    n.a = range.start;
                    n.b = range.len;
                    const layout = n.tableLayout(self);
                    const layout_len: u32 = @intCast(2 + layout.columns.len + 1 + layout.anchors.len);
                    const layout_range = try copyRawSlice(&out, allocator, self.extra.slice(.{ .start = n.c, .len = layout_len }));
                    n.c = layout_range.start;
                },
                .reshape_unpivot => {
                    const items = self.extra.slice(n.range());
                    const h = out.extra.begin();
                    defer h.drop();
                    try h.push(allocator, items[0]);
                    for (items[1..]) |col| try h.push(allocator, remapNodeId(remap, col));
                    const range = try h.commit(allocator);
                    n.a = range.start;
                    n.b = range.len;
                },
                .@"fn" => {
                    n.a = remapNodeId(remap, n.a);
                    const params_range = try copyRawSlice(&out, allocator, n.fnParams(self));
                    n.b = params_range.start;
                },
                .multi_fn => {
                    const range = try copyRemappedSlice(&out, allocator, remap, self.extra.slice(n.range()));
                    n.a = range.start;
                    n.b = range.len;
                },
                .pattern => switch (n.patternKind()) {
                    .bind, .lit => {},
                    .variant => n.c = remapNodeId(remap, n.c),
                    .record => {
                        const rec = n.patternRecord(self);
                        const h = out.extra.begin();
                        defer h.drop();
                        try h.push(allocator, rec.tail);
                        for (0..rec.count()) |i| {
                            const f = rec.get(i);
                            try h.push(allocator, f.name);
                            try h.push(allocator, remapNodeId(remap, f.pattern));
                        }
                        const range = try h.commit(allocator);
                        n.b = range.start;
                    },
                    .list => {
                        const lst = n.patternList(self);
                        const h = out.extra.begin();
                        defer h.drop();
                        try h.push(allocator, remapNodeId(remap, lst.tail));
                        for (lst.elements) |elem| try h.push(allocator, remapNodeId(remap, elem));
                        const range = try h.commit(allocator);
                        n.b = range.start;
                    },
                },
            }
            const new_id = try out.addNode(n, self.nodeOrigin(old_id));
            std.debug.assert(new_id == remap[old_id]);
        }

        const out_roots = try allocator.alloc(NodeId, roots.len);
        for (roots, 0..) |root_id, i| {
            out_roots[i] = remapNodeId(remap, root_id);
        }
        return .{ .tree = out, .roots = out_roots };
    }

    pub fn clone(self: *const Tree, allocator: std.mem.Allocator) !Tree {
        var tree: Tree = .{
            .allocator = allocator,
            .nodes = try self.nodes.clone(allocator),
            .root = self.root,
        };
        errdefer tree.nodes.deinit(allocator);
        tree.origins = try self.origins.clone(allocator);
        errdefer tree.origins.deinit(allocator);
        tree.extra = try self.extra.clone(allocator);
        return tree;
    }

    pub fn addNode(self: *Tree, node_item: Node, origin_value: Atom) !NodeId {
        try self.nodes.ensureUnusedCapacity(self.allocator, 1);
        try self.origins.ensureUnusedCapacity(self.allocator, 1);
        const id: NodeId = @intCast(self.nodes.items.len);
        self.nodes.appendAssumeCapacity(node_item);
        self.origins.appendAssumeCapacity(origin_value);
        return id;
    }

    pub fn addNodeWithChildren(self: *Tree, tag: NodeTag, child_ids: []const NodeId, origin_value: Atom) !NodeId {
        const handle_arg = self.extra.begin();
        defer handle_arg.drop();
        try handle_arg.pushSlice(self.allocator, child_ids);
        const range_val = try handle_arg.commit(self.allocator);
        return self.addNode(.{
            .tag = tag,
            .a = range_val.start,
            .b = range_val.len,
        }, origin_value);
    }

    pub fn extras(self: *const Tree, id: NodeId) []const u32 {
        return self.extra.slice(self.node(id).range());
    }

    pub fn node(self: *const Tree, id: NodeId) Node {
        std.debug.assert(id < self.nodes.items.len);
        return self.nodes.items[id];
    }

    pub fn nodeType(self: *const Tree, id: NodeId) TypeId {
        return nodeResultType(self, id);
    }

    pub fn nodeOrigin(self: *const Tree, id: NodeId) Atom {
        return self.origins.items[id];
    }

    /// Visits a node's direct child expressions in source order, skipping missing slots. Covers
    /// every tag by its layout; which names a child sees (binders) is the caller's concern. Patterns
    /// and the bodies of fn literals are children too: a caller that wants evaluated code only
    /// stops at `.fn` and `.multi_fn` itself.
    pub fn forEachChild(
        self: *const Tree,
        id: NodeId,
        ctx: anytype,
        comptime visit: anytype,
    ) @TypeOf(visit(ctx, @as(NodeId, 0))) {
        const is_error_union = @typeInfo(@TypeOf(visit(ctx, @as(NodeId, 0)))) == .error_union;
        const call = struct {
            inline fn go(c: @TypeOf(ctx), child: NodeId) @TypeOf(visit(ctx, @as(NodeId, 0))) {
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
            .missing, .example, .name_ref, .external_ref, .template_ref, .native_ref, .literal, .nest, .join_key => {},
            .pattern => switch (n.patternKind()) {
                .bind, .lit => {},
                .variant => if (is_error_union) try call(ctx, n.c) else call(ctx, n.c),
                .record => {
                    const rec = n.patternRecord(self);
                    for (0..rec.count()) |i| {
                        const sub = rec.get(i).pattern;
                        if (is_error_union) try call(ctx, sub) else call(ctx, sub);
                    }
                },
                .list => {
                    const lst = n.patternList(self);
                    if (is_error_union) try call(ctx, lst.tail) else call(ctx, lst.tail);
                    for (lst.elements) |elem| {
                        if (is_error_union) try call(ctx, elem) else call(ctx, elem);
                    }
                },
            },
            .prose => {
                const pieces = n.prosePieces(self);
                for (0..pieces.count()) |i| {
                    switch (pieces.get(i)) {
                        .expr => |expr| if (is_error_union) try call(ctx, expr.node) else call(ctx, expr.node),
                        .span => {},
                    }
                }
            },
            .document, .paragraph, .string, .scope, .@"if", .list, .record, .table, .query, .expect_value => {
                for (self.extras(id)) |child| {
                    if (is_error_union) try call(ctx, child) else call(ctx, child);
                }
            },
            .block => if (is_error_union) try call(ctx, n.blockInner()) else call(ctx, n.blockInner()),
            .binding => if (is_error_union) try call(ctx, n.binding().value) else call(ctx, n.binding().value),
            .@"return", .brand_cast, .widen_cast, .wrap_cast, .unwrap_cast, .view_wrap, .neg, .not, .read_table, .parse_table, .table_of, .concat_all, .reshape_spread => {
                if (is_error_union) try call(ctx, n.unary()) else call(ctx, n.unary());
            },
            .perform, .variant, .aggregate => {
                if (is_error_union) try call(ctx, n.a) else call(ctx, n.a);
            },
            .@"resume" => if (is_error_union) try call(ctx, n.@"resume"().arg) else call(ctx, n.@"resume"().arg),
            .apply => {
                const parts = n.apply(self);
                if (is_error_union) try call(ctx, parts.callee) else call(ctx, parts.callee);
                for (parts.args) |arg| {
                    if (is_error_union) try call(ctx, arg) else call(ctx, arg);
                }
            },
            .handle => {
                const parts = n.handle(self);
                if (is_error_union) {
                    try call(ctx, parts.body);
                    try call(ctx, parts.rest);
                } else {
                    call(ctx, parts.body);
                    call(ctx, parts.rest);
                }
            },
            .column_presentation, .face_merge => {
                if (is_error_union) {
                    try call(ctx, n.a);
                    try call(ctx, n.b);
                } else {
                    call(ctx, n.a);
                    call(ctx, n.b);
                }
            },
            .face_value => {
                if (is_error_union) {
                    try call(ctx, n.a);
                } else {
                    call(ctx, n.a);
                }
                for (n.faceValuePayload(self)) |arg| {
                    if (is_error_union) try call(ctx, arg) else call(ctx, arg);
                }
            },
            .get_item, .get_field, .get_row, .load_field, .load_column, .slice => {
                if (is_error_union) try call(ctx, n.access().receiver) else call(ctx, n.access().receiver);
            },
            .add, .sub, .mul, .div, .mod, .eq, .lt, .le, .gt, .ge, .in, .@"and", .@"or", .or_else, .expect => {
                if (is_error_union) {
                    try call(ctx, n.binary().lhs);
                    try call(ctx, n.binary().rhs);
                } else {
                    call(ctx, n.binary().lhs);
                    call(ctx, n.binary().rhs);
                }
            },
            .reshape_unpivot => {
                for (n.reshapeUnpivot(self).columns) |col| {
                    if (is_error_union) try call(ctx, col) else call(ctx, col);
                }
            },
            .@"fn" => if (is_error_union) try call(ctx, n.func().body) else call(ctx, n.func().body),
            .multi_fn => {
                const multi = n.multiFn(self);
                for (0..multi.count()) |i| {
                    const clause = multi.clause(i);
                    for (clause.patterns) |pat| {
                        if (is_error_union) try call(ctx, pat) else call(ctx, pat);
                    }
                    if (is_error_union) {
                        try call(ctx, clause.guard);
                        try call(ctx, clause.body);
                    } else {
                        call(ctx, clause.guard);
                        call(ctx, clause.body);
                    }
                }
            },
        }
    }

    pub fn appendChildren(self: *const Tree, id: NodeId, allocator: std.mem.Allocator, out: *std.ArrayList(NodeId)) !void {
        const Ctx = struct { allocator: std.mem.Allocator, out: *std.ArrayList(NodeId) };
        try self.forEachChild(id, Ctx{ .allocator = allocator, .out = out }, struct {
            fn visit(c: Ctx, child: NodeId) std.mem.Allocator.Error!void {
                try c.out.append(c.allocator, child);
            }
        }.visit);
    }
};

fn remapNodeId(remap: []const NodeId, old_id: NodeId) NodeId {
    if (old_id == missing_node) return missing_node;
    const mapped = remap[old_id];
    std.debug.assert(mapped != missing_node);
    return mapped;
}

fn copyRawSlice(out: *Tree, allocator: std.mem.Allocator, raw: []const u32) !Extra.Range {
    const h = out.extra.begin();
    defer h.drop();
    try h.pushSlice(allocator, raw);
    return h.commit(allocator);
}

fn copyRemappedSlice(out: *Tree, allocator: std.mem.Allocator, remap: []const NodeId, ids: []const NodeId) !Extra.Range {
    const h = out.extra.begin();
    defer h.drop();
    for (ids) |id| try h.push(allocator, remapNodeId(remap, id));
    return h.commit(allocator);
}

fn copyInstantiationPairs(src: *const Tree, out: *Tree, allocator: std.mem.Allocator, c_field: u32) !u32 {
    const start = c_field - 1;
    const len = src.extra.slice(.{ .start = start, .len = 1 })[0];
    const range = try copyRawSlice(out, allocator, src.extra.slice(.{ .start = start, .len = 1 + len * 2 }));
    return range.start + 1;
}

fn nodeResultType(tree: *const Tree, node_id: NodeId) TypeId {
    const node_item = tree.node(node_id);
    return switch (node_item.tag) {
        .document => .void,
        .block => {
            const child = node_item.blockInner();
            if (child == missing_node) return .none;
            return nodeResultType(tree, child);
        },
        .binding => .void,
        else => node_item.ty,
    };
}

pub fn format(tree: *const Tree, ctx: *const debug.Context, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try formatNode(tree, ctx, writer, tree.root, 0);
}

fn formatNode(tree: *const Tree, ctx: *const debug.Context, writer: *std.Io.Writer, node_id: NodeId, depth: usize) std.Io.Writer.Error!void {
    const node_item = tree.node(node_id);
    try writeIndent(writer, depth);
    try writer.print("{d}: {s} ", .{ node_id, @tagName(node_item.tag) });
    switch (node_item.ty) {
        .none, .int, .float, .decimal, .date, .time, .timestamp, .duration, .email, .url, .bool, .type, .void, .string, .action, .view, .bytes, .chart, .dynamic, .data, .err => try writer.writeAll(@tagName(node_item.ty)),
        _ => try ctx.types.format(node_item.ty, writer),
    }

    switch (node_item.tag) {
        // Scope
        .binding => {
            try writer.print(" {s}", .{ctx.symbolName(node_item.binding().symbol)});
        },
        // Identifier
        .name_ref => {
            const ref = node_item.nameRef();
            try writer.print(" {s} -> node {d}", .{ ctx.symbolName(ref.symbol), ref.value });
        },
        .external_ref, .template_ref => {
            const ext = node_item.externalRef();
            try writer.print(" module {d} symbol {d}", .{ ext.module, ext.symbol });
        },
        .native_ref => try writer.print(" native{d}", .{node_item.nativeId()}),
        .perform => try writer.print(" !{s}", .{ctx.symbolName(node_item.perform().effect)}),
        .variant => try writer.print(" '{s}", .{ctx.symbolName(node_item.variant().symbol)}),
        // Literals
        .literal => switch (node_item.ty) {
            .int => try writer.print(" value {d}", .{@as(i64, @bitCast(node_item.literalValue()))}),
            .float => try writer.print(" value {d}", .{@as(f64, @bitCast(node_item.literalValue()))}),
            .bool => try writer.print(" value {s}", .{if (node_item.literalValue() == 0) "false" else "true"}),
            .string, .email, .url => try writer.print(" \"{s}\"", .{ctx.symbolName(@intCast(node_item.literalValue()))}),
            else => try writer.print(" value {d}", .{node_item.literalValue()}),
        },
        // Expression
        .apply => try writer.print(" args {d}", .{node_item.apply(tree).args.len}),
        .get_item, .get_field, .get_row => try writer.print(" #{d}", .{node_item.access().index}),
        .load_field, .load_column => {
            try writer.print(" .{s}", .{ctx.types.name(node_item.fieldName().name)});
            if (node_item.isPick()) try writer.writeAll(" [pick]");
        },
        .slice => {
            const s = node_item.sliceAccess();
            try writer.print(" {d}..{d}", .{ s.start, s.end });
        },
        .@"fn" => {
            const params = node_item.fnParams(tree);
            try writer.writeAll(" (");
            for (params, 0..) |param, i| {
                if (i > 0) try writer.writeByte(' ');
                try writer.writeAll(ctx.symbolName(param));
            }
            try writer.writeByte(')');
        },
        .pattern => switch (node_item.patternKind()) {
            .bind => try writer.print(" {s}", .{if (node_item.b == 0) "_" else ctx.symbolName(node_item.b)}),
            .lit => try writer.print(" lit {d}", .{node_item.patternLitBits()}),
            .variant => try writer.print(" '{s}", .{ctx.types.name(node_item.b)}),
            .record => try writer.print(" record({d})", .{node_item.c}),
            .list => try writer.print(" list({d})", .{node_item.c}),
        },
        .query => try writer.print(" {s}", .{ctx.symbolName(node_item.c)}),
        .aggregate => try writer.print(" {s}", .{@tagName(@as(object_mod.Reducer, @fromBackingInt(@intCast(node_item.c))))}),
        .reshape_spread => try writer.print(" {s}", .{ctx.symbolName(node_item.b)}),
        .reshape_unpivot => try writer.print(" {s}", .{ctx.symbolName(node_item.reshapeUnpivot(tree).axis)}),
        .join_key => try writer.print(" {s} == {s}", .{
            ctx.types.name(node_item.joinKey().left),
            ctx.types.name(node_item.joinKey().right),
        }),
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

fn writeIndent(writer: *std.Io.Writer, depth: usize) std.Io.Writer.Error!void {
    for (0..depth) |_| try writer.writeAll("  ");
}

test "typed node size" {
    try std.testing.expectEqual(@as(usize, 20), @sizeOf(Node));
}

test "typed tree stores checked int literal" {
    var tree = try Tree.init(std.testing.allocator);
    defer tree.deinit();

    var literal_node = literalNode(@bitCast(@as(i64, 12)));
    literal_node.ty = .int;
    const literal = try tree.addNode(literal_node, .root);
    tree.root = literal;

    try std.testing.expectEqual(TypeId.int, tree.node(literal).ty);
    try std.testing.expectEqual(@as(i64, 12), @as(i64, @bitCast(tree.node(literal).literalValue())));
}

test "typed appendChildren walks prose expressions and reshape_spread operands" {
    var tree = try Tree.init(std.testing.allocator);
    defer tree.deinit();

    var inner = literalNode(@bitCast(@as(i64, 7)));
    inner.ty = .int;
    const expr_id = try tree.addNode(inner, .root);

    const handle = tree.extra.begin();
    defer handle.drop();
    try Node.ProsePieces.appendExpr(std.testing.allocator, handle, expr_id, .root, 1);
    const range = try handle.commit(std.testing.allocator);
    const prose_id = try tree.addNode(.{ .tag = .prose, .a = range.start, .b = range.len, .ty = .view }, .root);
    const spread_id = try tree.addNode(.{ .tag = .reshape_spread, .a = expr_id, .b = 1 }, .root);

    var children: std.ArrayList(NodeId) = .empty;
    defer children.deinit(std.testing.allocator);
    try tree.appendChildren(prose_id, std.testing.allocator, &children);
    try std.testing.expectEqualSlices(NodeId, &.{expr_id}, children.items);

    children.clearRetainingCapacity();
    try tree.appendChildren(spread_id, std.testing.allocator, &children);
    try std.testing.expectEqualSlices(NodeId, &.{expr_id}, children.items);
}
