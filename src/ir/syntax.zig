//! Concrete syntax tree (lossless; every source byte belongs to a node).

const std = @import("std");
const extra_mod = @import("../base/extra.zig");
const source_mod = @import("../base/source.zig");
const symbol_table = @import("../base/symbol_table.zig");

const Atom = source_mod.Atom;
const Extra = extra_mod.Extra;

/// Grammar epoch. Bump only on breaking grammar changes; additive changes do not bump this.
pub const lang_version: u32 = 3;

pub const NodeId = u32;
pub const SymbolId = symbol_table.SymbolId;
pub const TokenId = u32;

pub const missing_node: NodeId = 0; // always node 0

pub const Operator = enum(u8) {
    add,
    sub,
    mul,
    div,
    mod,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    in,
    @"and",
    @"or",
    or_else,
    not,
    neg,
    compose,
    pipe,

    pub fn text(self: Operator) []const u8 {
        return switch (self) {
            .add => "+",
            .sub, .neg => "-",
            .mul => "*",
            .div => "/",
            .mod => "%",
            .eq => "==",
            .ne => "!=",
            .lt => "<",
            .le => "<=",
            .gt => ">",
            .ge => ">=",
            .in => "in",
            .@"and" => "and",
            .@"or" => "or",
            .or_else => "or-else",
            .not => "not",
            .compose => ".",
            .pipe => "|>",
        };
    }

    pub fn precedence(self: Operator) u8 {
        return switch (self) {
            .mul, .div, .mod => Precedence.multiplicative,
            .add, .sub => Precedence.additive,
            .eq, .ne, .lt, .le, .gt, .ge, .in => Precedence.compare,
            .@"and" => Precedence.@"and",
            .@"or", .or_else, .pipe => Precedence.pipe,
            .compose => Precedence.compose,
            .not, .neg => Precedence.unary,
        };
    }

    pub fn rightAssociative(self: Operator) bool {
        return self == .compose;
    }
};

/// The one infix precedence ladder, shared by the parser (binding powers in parseInfix) and
/// the formatter (parenthesization contexts) so the two can never drift. Application binds
/// tighter than any infix operator; unary, postfix, and atoms sit above it for the
/// formatter's needs-parens checks.
pub const Precedence = struct {
    pub const expect: u8 = 0;
    pub const pipe: u8 = 1;
    pub const @"and": u8 = 2;
    pub const compare: u8 = 3;
    pub const additive: u8 = 4;
    pub const multiplicative: u8 = 5;
    pub const compose: u8 = 6;
    pub const app: u8 = 7;
    pub const unary: u8 = 8;
    pub const postfix: u8 = 9;
    pub const atom: u8 = 10;
};

pub const LiteralKind = enum(u8) {
    // zig fmt: off
    number,
    string,
    email,
    url,
    true,
    false,
    null,
    effect,
    prose, // ~ prose literal, typed :prose
    raw,   // ~~ verbatim literal, typed :string
    gap,   // literal text run inside "a \(expr) b", typed :string
    // zig fmt: on
};

/// Decodes the escape sequences of a plain string literal's body (the bytes between the quotes).
/// An unknown escape keeps its backslash verbatim; lowering and every display face agree on this
/// one mapping. Caller owns the returned slice.
pub fn decodeStringEscapes(allocator: std.mem.Allocator, body: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    var k: usize = 0;
    while (k < body.len) {
        if (body[k] == '\\' and k + 1 < body.len) {
            const mapped: ?u8 = switch (body[k + 1]) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                '"' => '"',
                '\\' => '\\',
                else => null,
            };
            if (mapped) |byte| {
                try buf.append(allocator, byte);
            } else {
                try buf.appendSlice(allocator, body[k .. k + 2]);
            }
            k += 2;
            continue;
        }
        try buf.append(allocator, body[k]);
        k += 1;
    }
    return buf.toOwnedSlice(allocator);
}

pub const Span = packed struct {
    start: u32 = 0,
    len: u32 = 0,

    pub fn end(self: Span) u32 {
        return self.start + self.len;
    }

    pub fn format(self: Span, writer: *std.Io.Writer) !void {
        try writer.print("{d}..{d}", .{ self.start, self.start + self.len });
    }
};

pub const ReshapeField = union(enum) {
    key: struct { name: SymbolId },
    spread: struct { axis: SymbolId },
    binding: struct { name: SymbolId, value: NodeId },
    unpivot: struct { axis: SymbolId, sources: NodeId, value: SymbolId },
};

pub fn tokenTagName(tag: TokenTag) []const u8 {
    return switch (tag) {
        .eof => "end of input",
        .invalid => "invalid token",
        .newline => "end of line",
        .semicolon => "';'",
        .comment => "a comment",
        .identifier => "a name",
        .quoted_identifier => "a quoted name",
        .underscore => "'_'",
        .string => "a string",
        .number => "a number",
        .email => "an email",
        .url => "a url",
        .effect => "an effect tag",
        .variant => "a variant tag",
        .attr => "a column attribute",
        .l_paren => "'('",
        .r_paren => "')'",
        .l_bracket => "'['",
        .r_bracket => "']'",
        .l_brace => "'{'",
        .r_brace => "'}'",
        .colon => "':'",
        .equal => "'='",
        .equal_equal => "'=='",
        .bang_equal => "'!='",
        .fat_arrow => "'=>'",
        .arrow => "'->'",
        .dot => "'.'",
        .dot_dot => "'..'",
        .pipe => "'|>'",
        .bar => "'|'",
        .question => "'?'",
        .comma => "','",
        .tilde => "'~'",
        .tilde_tilde => "'~~'",
        .plus => "'+'",
        .minus => "'-'",
        .star => "'*'",
        .slash => "'/'",
        .percent => "'%'",
        .less => "'<'",
        .less_equal => "'<='",
        .greater => "'>'",
        .greater_equal => "'>='",
    };
}

pub const TokenTag = enum(u8) {
    // zig fmt: off
    eof,
    invalid,
    newline,            // \n plus indentation
    semicolon,          // ;
    comment,            // // comment to end of line

    identifier,         // true, sum, is-older
    quoted_identifier,  // last name
    underscore,         // _ (pattern wildcard or literal-table null)
    string,             // "hi hi"
    number,             // 123
    email,              // alice@example.com
    url,                // https://example.com
    effect,             // !div-by-zero
    variant,            // 'circle 'square
    attr,               // @key @owner

    l_paren,            // (
    r_paren,            // )
    l_bracket,          // [
    r_bracket,          // ]
    l_brace,            // {
    r_brace,            // }

    colon,              // :
    equal,              // =
    equal_equal,        // ==
    bang_equal,         // !=
    fat_arrow,          // =>
    arrow,              // ->
    dot,                // .
    dot_dot,            // ..
    pipe,               // |>
    bar,                // |
    question,           // ?
    comma,              // ,
    tilde,              // ~
    tilde_tilde,        // ~~

    plus,               // +
    minus,              // -
    star,               // *
    slash,              // /
    percent,            // %
    less,               // <
    less_equal,         // <=
    greater,            // >
    greater_equal,      // >=
    // zig fmt: on
};

pub const Token = struct {
    tag: TokenTag,
    start: u32,
    len: u32,
    symbol: SymbolId = 0,

    pub fn span(self: Token) Span {
        return .{ .start = self.start, .len = self.len };
    }
};

pub const NodeTag = enum(u8) {
    missing,

    // zig fmt: off
    // Document
    document,        // Root node. a/b = Extra range of top-level blocks, c = 0
    block,           // Code block. a/b = Extra range of item nodes, c = 0
    paragraph,       // Prose block. a/b = Extra range of item nodes, c = 0
    prose,           // ~ prose: prose template. a/b = Extra range of prose spans/escapes, c = 0
    prose_escape,    // \( expr ) inside a ~ prose template. a = expr NodeId, span = outer \( ... )
    span,            // Text segment in prose. a/b/c = unused (uses span)
    example,         // > example: verbatim example block. a/b/c = unused (uses span)

    // Scope
    binding,         // name = value binding. a = name NodeId, b = value NodeId, c = 0
    @"export",       // export binding. a = binding NodeId, b/c = 0
    import,          // import "path". a = path literal NodeId, b/c = 0
    context_set,     // set patch. a = record NodeId, b/c = 0
    scope,           // Expression sequence. a/b = Extra range of item nodes, c = 0
    comment,         // // comment. a/b/c = unused (uses span)
    @"do",          // do body. a = body NodeId, b/c = 0
    group,           // Grouped expression list (a b c). a/b = Extra range of inner nodes, c = 1 when explicitly parenthesized

    // Identifier
    name,            // Identifier, name reference. a = SymbolId, b/c = 0
    literal,         // Literal constant. a = LiteralKind; for raw block literals, b/c = Extra range of line spans
    variant,         // 'variant tag. a = SymbolId, b/c = 0

    // Type
    type_expr,       // :type value. a = type NodeId, b/c = 0
    type_of,         // type-of expr. a = expr NodeId, b/c = 0
    one_of,          // one-of type. a/b = table-shaped Extra range (no rows), c = tail NodeId
    optional,        // T? optional. a = inner type NodeId, b/c = 0
    type_lambda,     // type a b -> Body. a/b = Extra range of param name nodes, c = body NodeId

    // Expression
    binary,          // a op b. a = lhs NodeId, b = Operator, c = rhs NodeId
    unary,           // op a. a = Operator, b = operand NodeId, c = 0
    pipe,            // a |> b. a = input NodeId, b = step NodeId, c = 0
    @"if",           // If chain. a/b = Extra range of [cond-or-missing, body] pairs, c = 0
    @"return",       // return expr. a = expr NodeId, b/c = 0
    field_access,    // a.b; a = receiver NodeId, b = SymbolId of member, c = 0
    index_access,    // a.0; a = receiver NodeId, b = TokenId of index, c = 0
    slice_access,    // a.0..1; a = receiver NodeId, b = TokenId of start, c = TokenId of end
    query,           // Table query verb. a/b = Extra range of [table, specs...], c = SymbolId of verb

    // Data
    string,          // "string": string template. a/b = Extra range of literal gaps/escapes, c = 0
    list,            // List [x, y]. a/b = Extra range of element nodes, c = 0
    record,          // Record {x, y | tail}. a/b = Extra range of fields, c = tail NodeId (missing if closed)
    field,           // Record or query field. a = SymbolId of name, b = value NodeId, c = 0
    drop_field,      // Select drop `-Name`. a = SymbolId of dropped column, b = missing_node, c = 0
    inferred_field,  // Parenthesized projection field `(Col |> deco)`. a = SymbolId of inferred name, b = value NodeId, c = 0
    reshape_spread,  // Reshape spread `Axis..`. a = SymbolId of axis column, b = missing_node, c = 0
    reshape_unpivot, // Reshape unpivot `Axis = [Cols...] Value`. a = SymbolId of axis, b = list NodeId, c = SymbolId of value column
    table,           // Table literal. a/b = Extra range of [column_count, row_count, header_rows, row_counts..., row_anchors..., columns..., cells...], c = tail NodeId
    column,          // Table column. flags = ColumnRole, a = SymbolId of name, b = type annotation NodeId, c = presentation NodeId

    // Pattern
    bind_pattern,    // Parameter pattern. a = SymbolId, b = type NodeId (missing if none), c = 0
    typed_pattern,   // Typed non-bind pattern `:T pat`. a = pattern NodeId, b = type NodeId, c = 0
    variant_pattern, // 'tag [payload] in match. a = SymbolId of tag, b = payload NodeId (missing if none), c = 0
    list_pattern,    // [a, b | tail] in match. a/b = Extra range of element patterns, c = tail NodeId

    // Function
    @"fn",           // fn body. a/b = Extra range of [guard, params...], c = body NodeId
    handle,          // handle clause. a/b = Extra range of [tag, param, body, rest], c = 0
    context_with,    // with patch; body. a = record NodeId, b = body NodeId, c = 0

    // Testing
    expect_value,    // got => expected; a = got NodeId, b = expected NodeId, c = 0
    expect_error,    // got => error code. a = got NodeId, b = SymbolId of error code, c = 0
    expect_effect,   // got => !effect. a = got NodeId, b = SymbolId of effect, c = 0
    // zig fmt: on
};

pub const ColumnRole = enum(u8) {
    none = 0,
    key = 1,
    owner = 2,
};

pub const Node = struct {
    tag: NodeTag,
    flags: u8 = 0,
    a: u32 = 0,
    b: u32 = 0,
    c: u32 = 0,

    pub fn range(self: Node) Extra.Range {
        return .{ .start = self.a, .len = self.b };
    }

    pub fn binding(self: Node) struct { name: NodeId, value: NodeId } {
        return .{ .name = self.a, .value = self.b };
    }

    pub fn @"export"(self: Node) NodeId {
        return self.a;
    }

    pub fn import(self: Node) NodeId {
        return self.a;
    }

    pub fn contextSet(self: Node) NodeId {
        return self.a;
    }

    pub fn do(self: Node) NodeId {
        return self.a;
    }

    pub fn contextWith(self: Node) struct { patch: NodeId, body: NodeId } {
        return .{ .patch = self.a, .body = self.b };
    }

    pub fn name(self: Node) SymbolId {
        return self.a;
    }

    pub fn literalKind(self: Node) LiteralKind {
        return @fromBackingInt(@intCast(self.a));
    }

    /// A raw block literal's per-line span children (see parseRawBlock): the kind is in `a`,
    /// so unlike ordinary child ranges the extra range lives in `b`/`c`.
    pub fn literalLines(self: Node) Extra.Range {
        return .{ .start = self.b, .len = self.c };
    }

    /// Whether a group was written with explicit parentheses: `(f a)` against the bare
    /// juxtaposition `f a`. A pipe step reads this: a parenthesized step is a value the piped
    /// input applies to, a bare call splices the input as its first argument.
    pub fn groupParenthesized(self: Node) bool {
        return self.c != 0;
    }

    pub fn variant(self: Node) SymbolId {
        return self.a;
    }

    pub fn typeExpr(self: Node) NodeId {
        return self.a;
    }

    pub fn bindPattern(self: Node) struct { name: SymbolId, ty: NodeId, explicit_wildcard: bool } {
        return .{ .name = self.a, .ty = self.b, .explicit_wildcard = self.c != 0 };
    }

    pub fn typedPattern(self: Node) struct { pattern: NodeId, ty: NodeId } {
        return .{ .pattern = self.a, .ty = self.b };
    }

    pub fn typeOf(self: Node) NodeId {
        return self.a;
    }

    pub fn optionalInner(self: Node) NodeId {
        return self.a;
    }

    pub fn typeLambda(self: Node, tree: *const Tree) struct { params: []const NodeId, body: NodeId } {
        return .{ .params = tree.extra.slice(self.range()), .body = self.c };
    }

    pub fn binary(self: Node) struct { lhs: NodeId, op: Operator, rhs: NodeId } {
        return .{ .lhs = self.a, .op = @fromBackingInt(@intCast(self.b)), .rhs = self.c };
    }

    pub fn unary(self: Node) struct { op: Operator, operand: NodeId } {
        return .{ .op = @fromBackingInt(@intCast(self.a)), .operand = self.b };
    }

    pub fn returnValue(self: Node) NodeId {
        return self.a;
    }

    pub fn pipe(self: Node) struct { input: NodeId, step: NodeId } {
        return .{ .input = self.a, .step = self.b };
    }

    pub fn fieldAccess(self: Node) struct { receiver: NodeId, member: SymbolId } {
        return .{ .receiver = self.a, .member = self.b };
    }

    pub fn indexAccess(self: Node) struct { receiver: NodeId, index_token: TokenId } {
        return .{ .receiver = self.a, .index_token = self.b };
    }

    pub fn sliceAccess(self: Node) struct { receiver: NodeId, start_token: TokenId, end_token: TokenId } {
        // end_token == 0 marks an open-ended range (xs.3..).
        return .{ .receiver = self.a, .start_token = self.b, .end_token = self.c };
    }

    pub fn query(self: Node, tree: *const Tree) struct { verb: SymbolId, table: NodeId, specs: []const NodeId } {
        const items = tree.extra.slice(self.range());
        return .{ .verb = self.c, .table = items[0], .specs = items[1..] };
    }

    pub fn rowTail(self: Node) NodeId {
        return self.c;
    }

    pub fn field(self: Node) struct { name: SymbolId, value: NodeId } {
        return .{ .name = self.a, .value = self.b };
    }

    pub fn isProjectionField(self: Node) bool {
        return switch (self.tag) {
            .field, .drop_field, .inferred_field => true,
            else => false,
        };
    }

    pub fn isReshapeField(self: Node) bool {
        return switch (self.tag) {
            .field, .reshape_spread, .reshape_unpivot => true,
            else => false,
        };
    }

    pub fn dropField(self: Node) bool {
        return self.tag == .drop_field;
    }

    pub fn inferredField(self: Node) bool {
        return self.tag == .inferred_field;
    }

    pub fn reshapeField(self: Node) ReshapeField {
        return switch (self.tag) {
            .reshape_spread => .{ .spread = .{ .axis = self.a } },
            .reshape_unpivot => .{ .unpivot = .{
                .axis = self.a,
                .sources = self.b,
                .value = self.c,
            } },
            else => blk: {
                const field_view = self.field();
                if (field_view.value == missing_node) break :blk .{ .key = .{ .name = field_view.name } };
                break :blk .{ .binding = .{ .name = field_view.name, .value = field_view.value } };
            },
        };
    }

    pub fn table(self: Node, tree: *const Tree) Table {
        const payload = tree.extra.slice(self.range());
        const count = payload[0];
        const row_count = payload[1];
        const anchors_start = 3 + row_count;
        const columns_start = anchors_start + row_count * 2;
        return .{
            .column_count = count,
            .row_counts = payload[3..anchors_start],
            .header_rows = payload[2],
            .row_anchors = payload[anchors_start..columns_start],
            .columns = payload[columns_start .. columns_start + count],
            .cells = payload[columns_start + count ..],
        };
    }

    pub fn column(self: Node) struct { name: SymbolId, annotation: NodeId, presentation: NodeId, role: ColumnRole } {
        return .{ .name = self.a, .annotation = self.b, .presentation = self.c, .role = @enumFromInt(self.flags) };
    }

    /// A table literal's rows. A row is the cells that start on one line, except on the header
    /// line, where cells flow in groups of `column_count`: a one-line table has no line break
    /// between its rows. The header line's rows therefore come first, and every later line is
    /// a row of its own however many cells it holds, so a short row costs itself and nothing
    /// after it.
    pub const Table = struct {
        column_count: u32,
        /// Cells per row, in source order.
        row_counts: []const u32,
        /// How many of the first rows sit on the header line.
        header_rows: u32,
        /// One handle per row as (low, high) u32 pairs; see `rowAnchor`.
        row_anchors: []const u32,
        columns: []const NodeId,
        cells: []const NodeId,

        pub fn rowCount(self: Table) usize {
            return self.row_counts.len;
        }

        /// Whether the row sits on a line of its own, below the header, so its cells are laid
        /// out in columns and it owns the line break before it.
        pub fn onOwnLine(self: Table, row: usize) bool {
            return row >= self.header_rows;
        }

        /// Whether any row sits on a line of its own: what makes a table multi-line.
        pub fn hasLineRows(self: Table) bool {
            return self.row_counts.len > self.header_rows;
        }

        /// The row's handle: for a row on its own line the atom of the line break before it,
        /// which no cell edit rewrites and which the row's deletion removes; for a row on the
        /// header line, its first cell. Runtime row keys carry it, so a selected row finds its
        /// source row through it however its cells have changed.
        pub fn rowAnchor(self: Table, row: usize) u64 {
            return (@as(u64, self.row_anchors[row * 2 + 1]) << 32) | self.row_anchors[row * 2];
        }
    };

    pub fn variantPattern(self: Node) struct { tag: SymbolId, payload: NodeId } {
        return .{ .tag = self.a, .payload = self.b };
    }

    pub fn listPattern(self: Node, tree: *const Tree) struct { elements: []const NodeId, tail: NodeId } {
        return .{ .elements = tree.extra.slice(self.range()), .tail = self.c };
    }

    pub fn func(self: Node, tree: *const Tree) struct { params: []const NodeId, guard: NodeId, body: NodeId } {
        const extra_slice = tree.extra.slice(self.range());
        return .{
            .guard = extra_slice[0],
            .params = extra_slice[1..],
            .body = self.c,
        };
    }

    pub fn handle(self: Node, tree: *const Tree) struct { tag: SymbolId, param: SymbolId, body: NodeId, rest: NodeId } {
        const payload = tree.extra.slice(self.range());
        return .{ .tag = payload[0], .param = payload[1], .body = payload[2], .rest = payload[3] };
    }

    pub fn expectValue(self: Node) struct { got: NodeId, expected: NodeId } {
        return .{ .got = self.a, .expected = self.b };
    }

    pub fn expectError(self: Node) struct { got: NodeId, code: SymbolId } {
        return .{ .got = self.a, .code = self.b };
    }

    pub fn expectEffect(self: Node) struct { got: NodeId, effect: SymbolId } {
        return .{ .got = self.a, .effect = self.b };
    }
};

pub const Tree = struct {
    allocator: std.mem.Allocator,
    source_len: u32 = 0,
    symbols: symbol_table.Table, // desugar only promote valid symbol to workspace level
    tokens: std.ArrayList(Token) = .empty,
    nodes: std.ArrayList(Node) = .empty,
    atoms: std.ArrayList(Atom) = .empty,
    spans: std.ArrayList(Span) = .empty,
    error_offsets: std.ArrayList(u32) = .empty,
    extra: Extra = .empty,
    root: NodeId = missing_node,

    pub fn init(allocator: std.mem.Allocator) !Tree {
        const symbols = try symbol_table.Table.init(allocator);
        var tree: Tree = .{ .allocator = allocator, .symbols = symbols };
        errdefer tree.deinit();

        _ = try tree.addNode(.{ .tag = .missing }, .{ .start = 0, .len = 0 }, Atom.root);
        return tree;
    }

    pub fn deinit(self: *Tree) void {
        self.tokens.deinit(self.allocator);
        self.nodes.deinit(self.allocator);
        self.atoms.deinit(self.allocator);
        self.spans.deinit(self.allocator);
        self.error_offsets.deinit(self.allocator);
        self.extra.deinit(self.allocator);
        self.symbols.deinit();
        self.* = undefined;
    }

    pub fn addErrorOffset(self: *Tree, offset: u32) !void {
        try self.error_offsets.append(self.allocator, offset);
    }

    pub fn hasErrorInRange(self: *const Tree, start: u32, end: u32) bool {
        for (self.error_offsets.items) |off| {
            if (off >= start and off <= end) return true;
        }
        return false;
    }

    /// Records that a group's extent was written in explicit parentheses. A no-op for any
    /// other node: `(x)` parses straight through to `x`, so only groups carry the mark.
    pub fn markGroupParenthesized(self: *Tree, id: NodeId) void {
        if (id == missing_node) return;
        const node_item = &self.nodes.items[id];
        if (node_item.tag == .group) node_item.c = 1;
    }

    pub fn addToken(self: *Tree, token_item: Token) !TokenId {
        const id: TokenId = @intCast(self.tokens.items.len);
        try self.tokens.append(self.allocator, token_item);
        return id;
    }

    pub fn addTokenParts(self: *Tree, tag: TokenTag, start: u32, len: u32, symbol: SymbolId) !TokenId {
        return self.addToken(.{ .tag = tag, .start = start, .len = len, .symbol = symbol });
    }

    pub fn addNode(self: *Tree, node_item: Node, span: Span, atom: Atom) !NodeId {
        try self.nodes.ensureUnusedCapacity(self.allocator, 1);
        try self.spans.ensureUnusedCapacity(self.allocator, 1);
        try self.atoms.ensureUnusedCapacity(self.allocator, 1);
        const id: NodeId = @intCast(self.nodes.items.len);
        self.nodes.appendAssumeCapacity(node_item);
        self.spans.appendAssumeCapacity(span);
        self.atoms.appendAssumeCapacity(atom);
        return id;
    }

    pub fn addNodeParts(self: *Tree, tag: NodeTag, a: u32, b: u32, c: u32) !NodeId {
        return self.addNodeFull(tag, .{ .start = 0, .len = 0 }, Atom.root, a, b, c);
    }

    pub fn addNodeFull(self: *Tree, tag: NodeTag, span: Span, atom: Atom, a: u32, b: u32, c: u32) !NodeId {
        return self.addNode(.{ .tag = tag, .a = a, .b = b, .c = c }, span, atom);
    }

    pub fn addNodeWithChildren(self: *Tree, tag: NodeTag, child_ids: []const NodeId) !NodeId {
        const handle = self.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.allocator, child_ids);
        const range = try handle.commit(self.allocator);
        return self.addNodeParts(tag, range.start, range.len, 0);
    }

    pub fn token(self: *const Tree, id: TokenId) Token {
        std.debug.assert(id < self.tokens.items.len);
        return self.tokens.items[id];
    }

    pub fn tokenTag(self: *const Tree, id: TokenId) TokenTag {
        std.debug.assert(id < self.tokens.items.len);
        return self.tokens.items[id].tag;
    }

    pub fn tokenSpan(self: *const Tree, id: TokenId) Span {
        std.debug.assert(id < self.tokens.items.len);
        return self.tokens.items[id].span();
    }

    pub fn tokenSymbol(self: *const Tree, id: TokenId) SymbolId {
        std.debug.assert(id < self.tokens.items.len);
        return self.tokens.items[id].symbol;
    }

    pub fn tokenText(self: *const Tree, source: []const u8, id: TokenId) []const u8 {
        const span = self.tokenSpan(id);
        return source[span.start..][0..span.len];
    }

    pub fn node(self: *const Tree, id: NodeId) Node {
        std.debug.assert(id < self.nodes.items.len);
        return self.nodes.items[id];
    }

    pub fn nodeTag(self: *const Tree, id: NodeId) NodeTag {
        std.debug.assert(id < self.nodes.items.len);
        return self.nodes.items[id].tag;
    }

    pub fn nodeText(self: *const Tree, source: []const u8, id: NodeId) []const u8 {
        const span_val = self.nodeSpan(id);
        return source[span_val.start..][0..span_val.len];
    }

    pub fn nodeSpan(self: *const Tree, id: NodeId) Span {
        std.debug.assert(id < self.spans.items.len);
        return self.spans.items[id];
    }

    pub fn nodeStart(self: *const Tree, id: NodeId) u32 {
        std.debug.assert(id < self.spans.items.len);
        return self.spans.items[id].start;
    }

    pub fn nodeEnd(self: *const Tree, id: NodeId) u32 {
        const span_val = self.nodeSpan(id);
        return span_val.end();
    }

    pub fn nodeAtom(self: *const Tree, id: NodeId) Atom {
        std.debug.assert(id < self.atoms.items.len);
        return self.atoms.items[id];
    }

    /// Resolve a stable source atom back to the current parse node of the requested kind. Several
    /// nodes may share an atom across syntactic layers, so callers state the semantic shape they
    /// need rather than depending on the tree's storage order.
    pub fn nodeByAtom(self: *const Tree, atom: Atom, tag: NodeTag) ?NodeId {
        for (self.atoms.items, 0..) |candidate, index| {
            if (candidate == atom and self.nodes.items[index].tag == tag) return @intCast(index);
        }
        return null;
    }

    pub fn extras(self: *const Tree, id: NodeId) []const u32 {
        return self.extra.slice(self.node(id).range());
    }

    /// Calls `visit(ctx, child)` for every child node of `id`. Required child slots are always
    /// visited (even if `.missing` from a parse error); optional slots (`missing_node` sentinel)
    /// are skipped. Shared by CST tree walkers (`formatNode`, `supportedNode`).
    pub fn forEachChild(
        self: *const Tree,
        id: NodeId,
        ctx: anytype,
        comptime visit: anytype,
    ) @typeInfo(@TypeOf(visit)).@"fn".return_type.? {
        const node_item = self.node(id);
        const Return = @typeInfo(@TypeOf(visit)).@"fn".return_type.?;
        const is_error_union = @typeInfo(Return) == .error_union;
        const call = struct {
            inline fn run(c: @TypeOf(ctx), child: NodeId) Return {
                return visit(c, child);
            }
        }.run;
        switch (node_item.tag) {
            // Note: `.literal` raw-block line `.span`s (in `literalLines()`) are verbatim text slices, not expression children.
            .missing, .span, .example, .comment, .name, .literal, .variant, .drop_field, .reshape_spread => {},
            .prose_escape => if (is_error_union) try call(ctx, node_item.a) else call(ctx, node_item.a),
            .variant_pattern => {
                const vp = node_item.variantPattern();
                if (vp.payload != missing_node) {
                    if (is_error_union) try call(ctx, vp.payload) else call(ctx, vp.payload);
                }
            },
            .document, .block, .paragraph, .prose, .scope, .group, .query, .string, .list => {
                for (self.extras(id)) |child| {
                    if (is_error_union) try call(ctx, child) else call(ctx, child);
                }
            },
            .binding => {
                const b = node_item.binding();
                if (is_error_union) {
                    try call(ctx, b.name);
                    try call(ctx, b.value);
                } else {
                    call(ctx, b.name);
                    call(ctx, b.value);
                }
            },
            .@"export" => if (is_error_union) try call(ctx, node_item.@"export"()) else call(ctx, node_item.@"export"()),
            .import => if (is_error_union) try call(ctx, node_item.import()) else call(ctx, node_item.import()),
            .context_set => if (is_error_union) try call(ctx, node_item.contextSet()) else call(ctx, node_item.contextSet()),
            .do => if (is_error_union) try call(ctx, node_item.do()) else call(ctx, node_item.do()),
            .type_expr => if (is_error_union) try call(ctx, node_item.typeExpr()) else call(ctx, node_item.typeExpr()),
            .bind_pattern => {
                const b = node_item.bindPattern();
                if (b.ty != missing_node) {
                    if (is_error_union) try call(ctx, b.ty) else call(ctx, b.ty);
                }
            },
            .typed_pattern => {
                const tp = node_item.typedPattern();
                if (is_error_union) {
                    try call(ctx, tp.ty);
                    try call(ctx, tp.pattern);
                } else {
                    call(ctx, tp.ty);
                    call(ctx, tp.pattern);
                }
            },
            .type_of => if (is_error_union) try call(ctx, node_item.typeOf()) else call(ctx, node_item.typeOf()),
            .one_of => {
                const parts = node_item.table(self);
                for (parts.columns) |child| {
                    if (is_error_union) try call(ctx, child) else call(ctx, child);
                }
                if (node_item.rowTail() != missing_node) {
                    if (is_error_union) try call(ctx, node_item.rowTail()) else call(ctx, node_item.rowTail());
                }
            },
            .optional => if (is_error_union) try call(ctx, node_item.optionalInner()) else call(ctx, node_item.optionalInner()),
            .type_lambda => {
                const tl = node_item.typeLambda(self);
                for (tl.params) |param| {
                    if (is_error_union) try call(ctx, param) else call(ctx, param);
                }
                if (is_error_union) try call(ctx, tl.body) else call(ctx, tl.body);
            },
            .binary => {
                const binary = node_item.binary();
                if (is_error_union) {
                    try call(ctx, binary.lhs);
                    try call(ctx, binary.rhs);
                } else {
                    call(ctx, binary.lhs);
                    call(ctx, binary.rhs);
                }
            },
            .unary => if (is_error_union) try call(ctx, node_item.unary().operand) else call(ctx, node_item.unary().operand),
            .@"return" => if (is_error_union) try call(ctx, node_item.returnValue()) else call(ctx, node_item.returnValue()),
            .pipe => {
                const pipe = node_item.pipe();
                if (is_error_union) {
                    try call(ctx, pipe.input);
                    try call(ctx, pipe.step);
                } else {
                    call(ctx, pipe.input);
                    call(ctx, pipe.step);
                }
            },
            .@"if" => {
                const children = self.extras(id);
                var k: usize = 0;
                while (k + 1 < children.len) : (k += 2) {
                    if (children[k] != missing_node) {
                        if (is_error_union) try call(ctx, children[k]) else call(ctx, children[k]);
                    }
                    if (is_error_union) try call(ctx, children[k + 1]) else call(ctx, children[k + 1]);
                }
            },
            .field_access => if (is_error_union) try call(ctx, node_item.fieldAccess().receiver) else call(ctx, node_item.fieldAccess().receiver),
            .index_access => if (is_error_union) try call(ctx, node_item.indexAccess().receiver) else call(ctx, node_item.indexAccess().receiver),
            .slice_access => if (is_error_union) try call(ctx, node_item.sliceAccess().receiver) else call(ctx, node_item.sliceAccess().receiver),
            .record => {
                for (self.extras(id)) |child| {
                    if (is_error_union) try call(ctx, child) else call(ctx, child);
                }
                if (node_item.rowTail() != missing_node) {
                    if (is_error_union) try call(ctx, node_item.rowTail()) else call(ctx, node_item.rowTail());
                }
            },
            .field, .inferred_field => {
                const field = node_item.field();
                if (field.value != missing_node) {
                    if (is_error_union) try call(ctx, field.value) else call(ctx, field.value);
                }
            },
            .reshape_unpivot => {
                const sources = node_item.reshapeField().unpivot.sources;
                if (sources != missing_node) {
                    if (is_error_union) try call(ctx, sources) else call(ctx, sources);
                }
            },
            .table => {
                const table_parts = node_item.table(self);
                for (table_parts.columns) |child| {
                    if (is_error_union) try call(ctx, child) else call(ctx, child);
                }
                for (table_parts.cells) |child| {
                    if (is_error_union) try call(ctx, child) else call(ctx, child);
                }
                if (node_item.rowTail() != missing_node) {
                    if (is_error_union) try call(ctx, node_item.rowTail()) else call(ctx, node_item.rowTail());
                }
            },
            .column => {
                const column = node_item.column();
                if (column.annotation != missing_node) {
                    if (is_error_union) try call(ctx, column.annotation) else call(ctx, column.annotation);
                }
                if (column.presentation != missing_node) {
                    if (is_error_union) try call(ctx, column.presentation) else call(ctx, column.presentation);
                }
            },
            .list_pattern => {
                const pattern = node_item.listPattern(self);
                for (pattern.elements) |element| {
                    if (is_error_union) try call(ctx, element) else call(ctx, element);
                }
                if (pattern.tail != missing_node) {
                    if (is_error_union) try call(ctx, pattern.tail) else call(ctx, pattern.tail);
                }
            },
            .@"fn" => {
                const func = node_item.func(self);
                if (func.guard != missing_node) {
                    if (is_error_union) try call(ctx, func.guard) else call(ctx, func.guard);
                }
                for (func.params) |param| {
                    if (is_error_union) try call(ctx, param) else call(ctx, param);
                }
                if (is_error_union) try call(ctx, func.body) else call(ctx, func.body);
            },
            .handle => {
                const handle = node_item.handle(self);
                if (is_error_union) try call(ctx, handle.body) else call(ctx, handle.body);
                if (handle.rest != missing_node) {
                    if (is_error_union) try call(ctx, handle.rest) else call(ctx, handle.rest);
                }
            },
            .context_with => {
                const form = node_item.contextWith();
                if (is_error_union) {
                    try call(ctx, form.patch);
                    try call(ctx, form.body);
                } else {
                    call(ctx, form.patch);
                    call(ctx, form.body);
                }
            },
            .expect_value => {
                const expect = node_item.expectValue();
                if (is_error_union) {
                    try call(ctx, expect.got);
                    try call(ctx, expect.expected);
                } else {
                    call(ctx, expect.got);
                    call(ctx, expect.expected);
                }
            },
            .expect_error => if (is_error_union) try call(ctx, node_item.expectError().got) else call(ctx, node_item.expectError().got),
            .expect_effect => if (is_error_union) try call(ctx, node_item.expectEffect().got) else call(ctx, node_item.expectEffect().got),
        }
    }
};

pub fn format(tree: *const Tree, source: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try formatNode(tree, source, writer, tree.root, 0);
}

fn formatNode(tree: *const Tree, source: []const u8, writer: *std.Io.Writer, node_id: NodeId, depth: usize) std.Io.Writer.Error!void {
    const node_item = tree.node(node_id);
    for (0..depth) |_| try writer.writeAll("  ");
    try writer.print("{d}: {s}", .{ node_id, @tagName(node_item.tag) });
    switch (node_item.tag) {
        .name => try formatSymbol(tree, writer, node_item.name()),
        .variant => try formatSymbol(tree, writer, node_item.variant()),
        .variant_pattern => try formatSymbol(tree, writer, node_item.variantPattern().tag),
        .literal => try writer.print(" {s}", .{@tagName(node_item.literalKind())}),
        .binary => try writer.print(" {s}", .{@tagName(node_item.binary().op)}),
        .unary => try writer.print(" {s}", .{@tagName(node_item.unary().op)}),
        .field_access => try formatSymbol(tree, writer, node_item.fieldAccess().member),
        .index_access => try writer.print(" {s}", .{tree.tokenText(source, node_item.indexAccess().index_token)}),
        .slice_access => {
            const slice = node_item.sliceAccess();
            const end_text = if (slice.end_token == 0) "" else tree.tokenText(source, slice.end_token);
            try writer.print(" {s}..{s}", .{ tree.tokenText(source, slice.start_token), end_text });
        },
        .query => try formatSymbol(tree, writer, node_item.query(tree).verb),
        .field, .drop_field, .inferred_field => try formatSymbol(tree, writer, node_item.field().name),
        .reshape_spread => {
            try formatSymbol(tree, writer, node_item.a);
            try writer.writeAll(" spread");
        },
        .reshape_unpivot => {
            try formatSymbol(tree, writer, node_item.a);
            try writer.writeAll(" unpivot ");
            try formatSymbol(tree, writer, node_item.c);
        },
        .column => try formatSymbol(tree, writer, node_item.column().name),
        .bind_pattern => try formatSymbol(tree, writer, node_item.bindPattern().name),
        .expect_error => try formatSymbol(tree, writer, node_item.expectError().code),
        .expect_effect => try formatSymbol(tree, writer, node_item.expectEffect().effect),
        else => {},
    }
    try writer.print("; span {f} atom {f}\n", .{ tree.nodeSpan(node_id), tree.nodeAtom(node_id) });

    const FmtCtx = struct {
        tree: *const Tree,
        source: []const u8,
        writer: *std.Io.Writer,
        depth: usize,
        fn visit(self: @This(), child: NodeId) std.Io.Writer.Error!void {
            try formatNode(self.tree, self.source, self.writer, child, self.depth);
        }
    };
    try tree.forEachChild(node_id, FmtCtx{
        .tree = tree,
        .source = source,
        .writer = writer,
        .depth = depth + 1,
    }, FmtCtx.visit);
}

fn formatSymbol(tree: *const Tree, writer: *std.Io.Writer, symbol: SymbolId) std.Io.Writer.Error!void {
    if (symbol == 0) return;
    try writer.print(" \"{s}\"", .{tree.symbols.name(symbol)});
}

test "syntax node and token sizes" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(Token));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(Node));
}
