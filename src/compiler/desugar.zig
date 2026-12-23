//! Desugar syntax tree into core IR.

const std = @import("std");

const diagnostic = @import("diagnostic.zig");
const chart_mod = @import("chart.zig");
const core = @import("../ir/core.zig");
const extra_mod = @import("../base/extra.zig");
const decimal_mod = @import("../runtime/decimal.zig");
const temporal_mod = @import("../runtime/temporal.zig");
const refined = @import("../base/refined.zig");
const source_mod = @import("../base/source.zig");
const Atom = source_mod.Atom;
const sym = @import("../base/symbol.zig");
const symbol_table = @import("../base/symbol_table.zig");
const syntax = @import("../ir/syntax.zig");
const module_mod = @import("module.zig");
const context_mod = @import("context.zig");

pub const Error = std.mem.Allocator.Error || source_mod.Error;

pub const Input = struct {
    allocator: std.mem.Allocator,
    module: module_mod.ModuleId = module_mod.none,
    source: *const source_mod.Source,
    syntax: *const syntax.Tree,
    symbols: *symbol_table.Table,
};

pub const Output = struct {
    tree: core.Tree,
    diagnostics: diagnostic.List = .empty,

    pub fn deinit(self: *Output, allocator: std.mem.Allocator) void {
        self.diagnostics.deinit(allocator);
        self.tree.deinit();
        self.* = undefined;
    }
};

pub fn run(input: Input) Error!Output {
    var builder = Builder{
        .allocator = input.allocator,
        .module = input.module,
        .source = input.source,
        .syntax_tree = input.syntax,
        .symbols = input.symbols,
        .core_tree = try core.Tree.init(input.allocator),
        .diagnostics = .empty,
    };
    errdefer {
        builder.diagnostics.deinit(input.allocator);
        builder.core_tree.deinit();
    }

    builder.core_tree.root = try builder.lowerNode(input.syntax.root);
    return .{ .tree = builder.core_tree, .diagnostics = builder.diagnostics };
}

/// Unwraps leading block-level context/scope wrappers (`with ...`, `do`) so workspace cell
/// discovery and block-tail assertion hoisting see the same inner node that desugar lowers.
pub fn unwrapBlockBody(tree: *const syntax.Tree, node_id: syntax.NodeId) syntax.NodeId {
    var cur = node_id;
    while (cur != syntax.missing_node) {
        const node = tree.node(cur);
        switch (node.tag) {
            .context_with => cur = node.contextWith().body,
            .do => cur = node.do(),
            else => break,
        }
    }
    return cur;
}

/// A block whose statements end in `a => b` asserts the block's result: the expect hoists out
/// of the scope so the pair compares what the whole cell evaluates to (a handler that never
/// resumes discards its continuation, so an assert left inside one would silently never run).
/// Returns the expect node and the syntax node whose atom the hoisted got will carry: the
/// first item when a leading handle absorbs the scope (it collapses to that handle), else the
/// scope itself. Workspace keys the expect cell off the same node.
pub fn blockExpectTail(
    tree: *const syntax.Tree,
    block_id: syntax.NodeId,
) ?struct { expect: syntax.NodeId, got_origin: syntax.NodeId } {
    const children = tree.extras(block_id);
    if (children.len == 0) return null;
    const first = unwrapBlockBody(tree, children[0]);
    if (tree.nodeTag(first) != .scope) return null;
    const items = tree.extras(first);
    var first_item: ?syntax.NodeId = null;
    var last: ?syntax.NodeId = null;
    for (items) |item| {
        if (tree.nodeTag(item) == .comment) continue;
        if (first_item == null) first_item = item;
        last = item;
    }
    if (first_item == null or last == null or first_item.? == last.?) return null;
    if (tree.nodeTag(last.?) != .expect_value) return null;
    const got_origin = if (tree.nodeTag(first_item.?) == .handle) first_item.? else first;
    return .{ .expect = last.?, .got_origin = got_origin };
}

const Builder = struct {
    allocator: std.mem.Allocator,
    module: module_mod.ModuleId,
    source: *const source_mod.Source,
    syntax_tree: *const syntax.Tree,
    symbols: *symbol_table.Table,
    core_tree: core.Tree,
    diagnostics: diagnostic.List,
    in_query_spec: bool = false,
    in_section_body: bool = false,
    hoist_expect: syntax.NodeId = syntax.missing_node,
    context: context_mod.Context = .{},

    fn lowerNode(self: *Builder, node_id: syntax.NodeId) Error!core.NodeId {
        const node = self.syntax_tree.node(node_id);
        return switch (node.tag) {
            .document => try self.lowerDocument(node_id),
            .block => try self.lowerBlock(node_id),
            .binding => try self.lowerBinding(node_id, node),
            .@"export" => try self.lowerNode(node.@"export"()),
            .import => try self.core_tree.addNode(.{
                .tag = .import,
            }, self.originForSyntaxNode(node_id)),
            .context_with => try self.lowerContextWith(node),
            .paragraph => try self.lowerParagraph(node_id),
            .prose => try self.lowerProse(node_id),
            .string => try self.lowerString(node_id),
            .example => try self.core_tree.addNode(.{
                .tag = .example,
            }, self.originForSyntaxNode(node_id)),
            .group => try self.lowerGroup(node_id),
            .scope => try self.lowerScope(node_id),
            .comment => try self.core_tree.addNode(.{ .tag = .missing }, self.originForSyntaxNode(node_id)),
            .do => try self.lowerNode(node.do()),
            .name => try self.lowerNameRef(node_id, node),
            .variant => try self.core_tree.addNode(.{
                .tag = .variant,
                .a = try self.semanticSymbol(node.variant()),
            }, self.originForSyntaxNode(node_id)),
            .literal => try self.lowerLiteral(node_id, node),
            .binary => try self.lowerBinary(node_id, node),
            .pipe => try self.lowerPipe(node_id, node),
            .unary => try self.lowerUnary(node_id, node),
            .@"return" => try self.core_tree.addNode(.{
                .tag = .@"return",
                .a = try self.lowerNode(node.returnValue()),
            }, self.originForSyntaxNode(node_id)),
            .field_access => try self.lowerFieldAccess(node_id, node),
            .index_access => try self.lowerIndexAccess(node_id, node),
            .slice_access => try self.lowerSliceAccess(node_id, node),
            .list => try self.lowerList(node_id),
            .record => try self.lowerRecord(node_id, node),
            .table => try self.lowerTable(node_id, node),
            .one_of => try self.lowerTypeOneOf(node_id, node),
            .type_expr => try self.lowerTypeExpr(node_id, node),
            .type_lambda => try self.lowerTypeLambda(node_id, node),
            .optional => try self.lowerTypeOptional(node_id, node),
            .@"if" => try self.lowerIf(node_id),
            .handle => try self.lowerHandleScoped(node_id, &.{}),
            .@"fn" => try self.lowerFn(node_id, node),
            .type_of => try self.core_tree.addNode(.{
                .tag = .type_of,
                .a = try self.lowerMaybeSection(node.typeOf()),
            }, self.originForSyntaxNode(node_id)),
            .expect_value => try self.lowerExpectValue(node_id),
            .query => try self.lowerQuery(node_id, node),
            .expect_error => try self.lowerNode(node.expectError().got),
            .expect_effect => try self.lowerNode(node.expectEffect().got),
            else => try self.core_tree.addNode(.{ .tag = .missing }, self.originForSyntaxNode(node_id)),
        };
    }

    fn lowerGroup(self: *Builder, node_id: syntax.NodeId) Error!core.NodeId {
        var semantic_children: std.ArrayList(syntax.NodeId) = .empty;
        defer semantic_children.deinit(self.allocator);
        for (self.syntax_tree.extras(node_id)) |child| {
            if (self.syntax_tree.nodeTag(child) != .comment) try semantic_children.append(self.allocator, child);
        }
        const children = semantic_children.items;
        if (children.len == 1) {
            return try self.lowerNode(children[0]);
        }
        if (children.len == 0) {
            // Empty parentheses are not an expression (nested empty sub-tables parse directly
            // as headerless .table nodes), so report the missing expression here.
            try self.addDiagnostic(.expected_expression, self.originForSyntaxNode(node_id));
            return try self.core_tree.addNode(.{ .tag = .missing }, self.originForSyntaxNode(node_id));
        }
        // A group headed by a type literal annotates the rest; the rest applies as usual so
        // :T f x annotates f x.
        if (self.syntax_tree.nodeTag(children[0]) == .type_expr) {
            const callee = try self.lowerNode(children[0]);
            const arg = try self.lowerApply(children[1..], node_id);
            const handle = self.core_tree.extra.begin();
            defer handle.drop();
            try handle.push(self.allocator, arg);
            const range = try handle.commit(self.allocator);
            return self.core_tree.addNode(.{
                .tag = .apply,
                .a = callee,
                .b = range.start,
                .c = 1,
            }, self.originForSyntaxNode(node_id));
        }
        // A group of two or more fn clauses is a clause group: a single-argument function that
        // matches its argument against each clause. Any other fn-headed group is an application
        // of an inline lambda.
        if (self.isClauseGroup(children)) {
            return self.lowerClauseGroup(children);
        }
        return self.lowerApply(children, node_id);
    }

    fn isClauseGroup(self: *const Builder, children: []const syntax.NodeId) bool {
        if (children.len < 2) return false;
        for (children) |child| {
            if (self.syntax_tree.nodeTag(child) != .@"fn") return false;
        }
        return true;
    }

    /// A scope is a sequence of local bindings and effectful expressions ending in a value.
    /// A handle item captures the remaining items as its handled computation (Koka with),
    /// so it absorbs the tail and becomes the scope's final item.
    fn lowerScope(self: *Builder, node_id: syntax.NodeId) Error!core.NodeId {
        return self.lowerScopeItems(self.syntax_tree.extras(node_id), node_id);
    }

    fn lowerScopeItems(self: *Builder, items: []const syntax.NodeId, origin_node: syntax.NodeId) Error!core.NodeId {
        if (items.len == 0) return self.core_tree.addNode(.{ .tag = .missing }, self.originForSyntaxNode(origin_node));

        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        for (items, 0..) |item_id, index| {
            if (self.syntax_tree.nodeTag(item_id) == .comment) continue;
            if (self.syntax_tree.nodeTag(item_id) == .handle) {
                try handle.push(self.allocator, try self.lowerHandleScoped(item_id, items[index + 1 ..]));
                break;
            }
            try handle.push(self.allocator, try self.lowerNode(item_id));
        }
        // A scope that collapsed to a single item (handle-first, or a one-item tail) is just
        // that item; an all-comment scope has no value; otherwise keep the sequence.
        const collected = handle.peek();
        if (collected.len == 0) return self.core_tree.addNode(.{ .tag = .missing }, self.originForSyntaxNode(origin_node));
        if (collected.len == 1) return collected[0];

        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .scope,
            .a = range.start,
            .b = range.len,
        }, self.originForSyntaxNode(origin_node));
    }

    /// `x |> f a` splices the input as the call's first argument (`f x a`); an explicitly
    /// parenthesized step is a value the input applies to: `x |> (f a)` is `(f a) x`, so any
    /// function-valued expression pipes directly without a named binding.
    fn lowerPipe(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        const p = node.pipe();
        var callee_node = p.step;
        var extra_args: []const syntax.NodeId = &.{};
        if (self.syntax_tree.nodeTag(p.step) == .group and
            !self.syntax_tree.node(p.step).groupParenthesized())
        {
            const items = self.syntax_tree.extras(p.step);
            const spliceable = items.len > 0 and
                self.syntax_tree.nodeTag(items[0]) != .type_expr and
                !self.isClauseGroup(items);
            if (spliceable) {
                callee_node = items[0];
                extra_args = items[1..];
            }
        }
        const callee = try self.lowerNode(callee_node);
        var args: std.ArrayList(core.NodeId) = .empty;
        defer args.deinit(self.allocator);
        // The piped input keeps any free `$` hole open for the enclosing section
        // (e.g. `$ |> format.money "USD"`), matching `freeHoleMax`'s pipe rule; trailing
        // step arguments remain section sites (e.g. `xs |> list.any ($ > 2)`).
        try args.append(self.allocator, try self.lowerNode(p.input));
        for (extra_args) |arg| {
            try args.append(self.allocator, try self.lowerMaybeSection(arg));
        }
        return self.applyArgs(callee, args.items, self.originForSyntaxNode(node_id));
    }

    /// Builds an application from juxtaposed operands (callee then args); a lone operand is
    /// just that operand.
    fn lowerApply(self: *Builder, children: []const syntax.NodeId, origin_node: syntax.NodeId) Error!core.NodeId {
        if (children.len == 1) return self.lowerNode(children[0]);
        const callee = try self.lowerNode(children[0]);
        var args: std.ArrayList(core.NodeId) = .empty;
        defer args.deinit(self.allocator);
        for (children[1..]) |child| {
            try args.append(self.allocator, try self.lowerMaybeSection(child));
        }
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.allocator, args.items);
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .apply,
            .a = callee,
            .b = range.start,
            .c = @intCast(args.items.len),
        }, self.originForSyntaxNode(origin_node));
    }

    fn nameRef(self: *Builder, symbol: symbol_table.SymbolId, origin: Atom) Error!core.NodeId {
        return self.core_tree.addNode(.{
            .tag = .name_ref,
            .a = symbol,
        }, origin);
    }

    /// Builds a single-argument apply over already-lowered core nodes.
    fn applyCall(self: *Builder, callee: core.NodeId, arg: core.NodeId, origin: Atom) Error!core.NodeId {
        return self.applyArgs(callee, &.{arg}, origin);
    }

    fn applyArgs(
        self: *Builder,
        callee: core.NodeId,
        args: []const core.NodeId,
        origin: Atom,
    ) Error!core.NodeId {
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.allocator, args);
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .apply,
            .a = callee,
            .b = range.start,
            .c = @intCast(args.len),
        }, origin);
    }

    /// Children stay a flat (condition, body) pair list.
    fn lowerIf(self: *Builder, node_id: syntax.NodeId) Error!core.NodeId {
        var arms: std.ArrayList(core.NodeId) = .empty;
        defer arms.deinit(self.allocator);
        for (self.syntax_tree.extras(node_id)) |child| {
            try arms.append(self.allocator, if (child == syntax.missing_node)
                core.missing_node
            else
                try self.lowerNode(child));
        }
        return self.core_tree.addNodeWithChildren(.@"if", arms.items, self.originForSyntaxNode(node_id));
    }

    /// A fn whose clause needs matching (a guard, or any refutable / destructuring pattern)
    /// becomes a one-clause multi_fn; an ordinary binding fn lowers in place.
    fn lowerFn(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        const fn_node = try self.lowerFnNode(node_id, node);
        const f = node.func(self.syntax_tree);
        var needs_match = f.guard != syntax.missing_node;
        for (f.params) |param_id| {
            if (paramNeedsMatch(self.syntax_tree.nodeTag(param_id))) needs_match = true;
        }
        if (!needs_match) return fn_node;
        const guard = if (f.guard == syntax.missing_node)
            core.missing_node
        else
            try self.lowerNode(f.guard);
        return self.wrapMultiFn(&.{fn_node}, &.{guard}, self.originForSyntaxNode(node_id));
    }

    fn lowerFnNode(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        const f = node.func(self.syntax_tree);
        const body = try self.lowerNode(f.body);

        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        for (f.params) |param_id| {
            try handle.push(self.allocator, try self.lowerPattern(param_id));
        }
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .@"fn",
            .a = range.start,
            .b = @intCast(f.params.len),
            .c = body,
        }, self.originForSyntaxNode(node_id));
    }

    /// A clause group is a multi-clause function: each clause lowers to an ordinary fn node
    /// carrying its column patterns; the group stores (clause, guard) pairs. The matching
    /// logic lives in the checker and the lowering match compiler.
    fn lowerClauseGroup(self: *Builder, clauses: []const syntax.NodeId) Error!core.NodeId {
        var fn_nodes: std.ArrayList(core.NodeId) = .empty;
        defer fn_nodes.deinit(self.allocator);
        var guards: std.ArrayList(core.NodeId) = .empty;
        defer guards.deinit(self.allocator);
        for (clauses) |clause_id| {
            const node = self.syntax_tree.node(clause_id);
            try fn_nodes.append(self.allocator, try self.lowerFnNode(clause_id, node));
            const f = node.func(self.syntax_tree);
            try guards.append(self.allocator, if (f.guard == syntax.missing_node)
                core.missing_node
            else
                try self.lowerNode(f.guard));
        }
        return self.wrapMultiFn(fn_nodes.items, guards.items, self.originForSyntaxNode(clauses[0]));
    }

    fn wrapMultiFn(
        self: *Builder,
        fn_nodes: []const core.NodeId,
        guards: []const core.NodeId,
        origin: Atom,
    ) Error!core.NodeId {
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        for (fn_nodes, guards) |fn_node, guard| {
            try handle.push(self.allocator, fn_node);
            try handle.push(self.allocator, guard);
        }
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .multi_fn,
            .a = range.start,
            .b = @intCast(range.len),
        }, origin);
    }

    fn lowerExpectValue(self: *Builder, node_id: syntax.NodeId) Error!core.NodeId {
        const node = self.syntax_tree.node(node_id);
        const exp = node.expectValue();
        if (node_id == self.hoist_expect) return self.lowerNode(exp.got);

        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        try handle.push(self.allocator, try self.lowerNode(exp.got));
        try handle.push(self.allocator, try self.lowerNode(exp.expected));
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .expect_value,
            .a = range.start,
            .b = range.len,
        }, self.originForSyntaxNode(node_id));
    }

    /// A clause column lowers to a pattern node: a bind (bare name, _ wildcard, or `:T
    /// name), a variant pattern (.tag [payload]`), a literal, or a record pattern. Inside a
    /// fn type, a bare name is kept as a bind so the checker can read it as a type.
    fn lowerPattern(self: *Builder, param_id: syntax.NodeId) Error!core.NodeId {
        const param = self.syntax_tree.node(param_id);
        const origin = self.originForSyntaxNode(param_id);
        switch (param.tag) {
            .name => return self.bindNode(try self.binderSymbol(param.name()), core.missing_node, origin),
            .bind_pattern => {
                const bp = param.bindPattern();
                var symbol: symbol_table.SymbolId = 0;
                if (bp.name != 0) {
                    symbol = try self.binderSymbol(bp.name);
                }
                const ty = if (bp.ty == syntax.missing_node) core.missing_node else try self.lowerType(bp.ty);
                return self.bindNode(symbol, ty, origin);
            },
            .typed_pattern => {
                const tp = param.typedPattern();
                return self.core_tree.addNode(.{
                    .tag = .typed_pattern,
                    .a = try self.lowerPattern(tp.pattern),
                    .b = try self.lowerType(tp.ty),
                }, origin);
            },
            .variant_pattern => {
                const vp = param.variantPattern();
                const payload = if (vp.payload == syntax.missing_node)
                    core.missing_node
                else
                    try self.lowerPattern(vp.payload);
                return self.core_tree.addNode(.{
                    .tag = .variant_pattern,
                    .a = try self.semanticSymbol(vp.tag),
                    .b = payload,
                }, origin);
            },
            .list_pattern => {
                const parts = param.listPattern(self.syntax_tree);
                const handle = self.core_tree.extra.begin();
                defer handle.drop();
                for (parts.elements) |element| {
                    try handle.push(self.allocator, try self.lowerPattern(element));
                }
                const range = try handle.commit(self.allocator);
                const tail = if (parts.tail == syntax.missing_node)
                    core.missing_node
                else
                    try self.lowerPattern(parts.tail);
                return self.core_tree.addNode(.{
                    .tag = .list_pattern,
                    .a = range.start,
                    .b = @intCast(parts.elements.len),
                    .c = tail,
                }, origin);
            },
            .record => {
                const handle = self.core_tree.extra.begin();
                defer handle.drop();
                for (self.syntax_tree.extras(param_id)) |child| {
                    const field_node = self.syntax_tree.node(child);
                    if (field_node.tag != .field) continue;
                    const field = field_node.field();
                    const value = if (field.value == syntax.missing_node)
                        core.missing_node
                    else
                        try self.lowerPattern(field.value);
                    try handle.push(self.allocator, try self.semanticSymbol(field.name));
                    try handle.push(self.allocator, value);
                }
                const range = try handle.commit(self.allocator);
                return self.core_tree.addNode(.{
                    .tag = .record,
                    .a = range.start,
                    .b = range.len,
                    .c = try self.lowerRowTail(param),
                }, origin);
            },
            else => return self.lowerNode(param_id),
        }
    }

    /// Wildcards arrive from the parser as symbol 0 and bind no name.
    fn binderSymbol(self: *Builder, parse_symbol: syntax.SymbolId) Error!symbol_table.SymbolId {
        return self.semanticSymbol(parse_symbol);
    }

    fn bindNode(self: *Builder, symbol: symbol_table.SymbolId, ty: core.NodeId, origin: Atom) Error!core.NodeId {
        return self.core_tree.addNode(.{
            .tag = .bind_pattern,
            .a = symbol,
            .b = ty,
        }, origin);
    }

    /// Prose carries its inline \( expr ) escapes as children; each lowers to an ordinary
    /// expression that later becomes its own cell, spliced into the prose at render time.
    fn lowerParagraph(self: *Builder, node_id: syntax.NodeId) Error!core.NodeId {
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        for (self.syntax_tree.extras(node_id)) |child| {
            if (self.syntax_tree.nodeTag(child) == .comment) continue;
            try handle.push(self.allocator, try self.lowerMaybeSection(child));
        }
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .paragraph,
            .a = range.start,
            .b = range.len,
        }, self.originForSyntaxNode(node_id));
    }

    /// A ~ ... template lowers to a piece list: the parser supplied the gap spans and the inline
    /// \( ) escapes as children, so each gap becomes a span piece (a start atom + byte length) and
    /// each escape lowers to an ordinary expression. Lower assembles the prose object from these.
    fn lowerProse(self: *Builder, node_id: syntax.NodeId) Error!core.NodeId {
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        for (self.syntax_tree.extras(node_id)) |child| {
            const span = self.syntax_tree.nodeSpan(child);
            if (self.syntax_tree.nodeTag(child) == .span) {
                try self.pushProseGap(handle, span.start, span.len);
            } else {
                const inner = if (self.syntax_tree.nodeTag(child) == .prose_escape)
                    self.syntax_tree.node(child).a
                else
                    child;
                try core.Node.ProsePieces.appendExpr(
                    self.allocator,
                    handle,
                    try self.lowerMaybeSection(inner),
                    self.originForSyntaxNode(child),
                    span.len,
                );
            }
        }
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .prose,
            .a = range.start,
            .b = range.len,
        }, self.originForSyntaxNode(node_id));
    }

    fn lowerString(self: *Builder, node_id: syntax.NodeId) Error!core.NodeId {
        const origin = self.originForSyntaxNode(node_id);
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        const children = self.syntax_tree.extras(node_id);
        if (children.len == 0) {
            try handle.push(self.allocator, try self.core_tree.addNode(.{
                .tag = .string_lit,
                .a = try self.symbols.intern(""),
            }, origin));
        }
        for (children) |child| {
            try handle.push(self.allocator, try self.lowerMaybeSection(child));
        }
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .string,
            .a = range.start,
            .b = range.len,
        }, self.originForSyntaxNode(node_id));
    }

    fn pushProseGap(self: *Builder, handle: anytype, abs_start: u32, len: usize) Error!void {
        if (len == 0) return;
        const atom = (self.source.posToAtom(abs_start) catch null) orelse return;
        const text = try self.source.copy(self.allocator, abs_start, abs_start + @as(u32, @intCast(len)));
        defer self.allocator.free(text);
        try core.Node.ProsePieces.appendSpan(
            self.allocator,
            handle,
            atom,
            @intCast(len),
            try self.symbols.intern(text),
        );
    }

    fn lowerDocument(self: *Builder, node_id: syntax.NodeId) Error!core.NodeId {
        const handle = self.core_tree.extra.begin();
        defer handle.drop();

        for (self.syntax_tree.extras(node_id)) |child| {
            const child_node = self.syntax_tree.node(child);
            if (child_node.tag == .context_set) {
                try self.applyContextPatch(child_node.contextSet());
                continue;
            }
            try handle.push(self.allocator, try self.lowerNode(child));
        }
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .document,

            .a = range.start,
            .b = range.len,
        }, self.originForSyntaxNode(node_id));
    }

    fn lowerContextWith(self: *Builder, node: syntax.Node) Error!core.NodeId {
        const parts = node.contextWith();
        const outer = self.context;
        defer self.context = outer;
        try self.applyContextPatch(parts.patch);
        return self.lowerNode(parts.body);
    }

    fn applyContextPatch(self: *Builder, patch_id: syntax.NodeId) Error!void {
        const patch = context_mod.patch(self.allocator, self.syntax_tree, self.source, patch_id) catch |err| {
            try self.addDiagnostic(switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.UnknownField => .unknown_context_field,
                else => .invalid_context_value,
            }, self.originForSyntaxNode(patch_id));
            return;
        };
        self.context.apply(patch);
    }

    fn lowerBlock(self: *Builder, node_id: syntax.NodeId) Error!core.NodeId {
        const children = self.syntax_tree.extras(node_id);
        if (blockExpectTail(self.syntax_tree, node_id)) |tail| {
            self.hoist_expect = tail.expect;
            defer self.hoist_expect = syntax.missing_node;
            const got = try self.lowerNode(children[0]);
            const expected = try self.lowerNode(self.syntax_tree.node(tail.expect).expectValue().expected);
            const handle = self.core_tree.extra.begin();
            defer handle.drop();
            try handle.pushSlice(self.allocator, &.{ got, expected });
            const range = try handle.commit(self.allocator);
            const expect_node = try self.core_tree.addNode(.{
                .tag = .expect_value,
                .a = range.start,
                .b = range.len,
            }, self.originForSyntaxNode(tail.expect));
            return self.core_tree.addNode(.{
                .tag = .block,
                .a = expect_node,
            }, self.originForSyntaxNode(node_id));
        }
        const first_child = if (children.len == 0) core.missing_node else try self.lowerNode(children[0]);
        return self.core_tree.addNode(.{
            .tag = .block,
            .a = first_child,
        }, self.originForSyntaxNode(node_id));
    }

    fn lowerBinding(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        _ = node_id;
        const bind = node.binding();
        const name_node = self.syntax_tree.node(bind.name);
        const value = try self.lowerMaybeSection(bind.value);
        return self.core_tree.addNode(.{
            .tag = .binding,
            .a = try self.semanticSymbol(name_node.name()),
            .b = value,
        }, self.originForSyntaxNode(bind.name));
    }

    fn lowerNameRef(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        return self.core_tree.addNode(.{
            .tag = .name_ref,
            .a = try self.semanticSymbol(node.name()),
        }, self.originForSyntaxNode(node_id));
    }

    fn lowerLiteral(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        const origin = self.originForSyntaxNode(node_id);
        switch (node.literalKind()) {
            .true => return self.core_tree.addNode(core.literalNode(.bool_lit, 1), origin),
            .false => return self.core_tree.addNode(core.literalNode(.bool_lit, 0), origin),
            .null => return self.core_tree.addNode(.{
                .tag = .null_lit,
            }, origin),
            .number => return self.lowerNumberLiteral(node_id, origin),
            .string => return self.lowerStringLiteral(node_id, origin),
            .email => return self.lowerRefinedLiteral(node_id, origin, .email_lit),
            .url => return self.lowerRefinedLiteral(node_id, origin, .url_lit),
            .effect => return self.lowerEffect(node_id, origin),
            .prose => return self.lowerVerbatimLiteral(node_id, origin, .prose_lit),
            .raw => return self.lowerVerbatimLiteral(node_id, origin, .string_lit),
            .gap => return self.lowerGap(node_id, origin),
        }
    }

    /// Keep raw source text on scalar literal cells so string columns can widen them without
    /// reformatting (e.g. `02134` stays `"02134"`).
    fn keepCellText(self: *Builder, cell_id: syntax.NodeId, lowered: core.NodeId) Error!void {
        switch (self.core_tree.node(lowered).tag) {
            .int_lit, .float_lit, .decimal_lit, .date_lit, .time_lit, .timestamp_lit, .duration_lit, .bool_lit, .email_lit, .url_lit => {},
            else => return,
        }
        const span = self.syntax_tree.nodeSpan(cell_id);
        const text = try self.source.copy(self.allocator, span.start, span.end());
        defer self.allocator.free(text);
        self.core_tree.nodes.items[lowered].c = try self.symbols.intern(text);
    }

    fn lowerGap(self: *Builder, node_id: syntax.NodeId, origin: Atom) Error!core.NodeId {
        const span = self.syntax_tree.nodeSpan(node_id);
        const raw = try self.source.copy(self.allocator, span.start, span.end());
        defer self.allocator.free(raw);
        return self.core_tree.addNode(.{
            .tag = .string_lit,
            .a = try self.internEscaped(raw),
        }, origin);
    }

    fn internEscaped(self: *Builder, raw: []const u8) Error!symbol_table.SymbolId {
        const decoded = try syntax.decodeStringEscapes(self.allocator, raw);
        defer self.allocator.free(decoded);
        return self.symbols.intern(decoded);
    }

    /// A prose/raw literal: the syntax node's span is already the exact body text (no delimiters),
    /// so the bytes are interned verbatim. prose_lit types :prose; string_lit (the
    /// raw form) types :string. A block `~~` carries its dedented body lines in the literal's
    /// extra range (the structural indent is not part of the value); they join with newlines.
    fn lowerVerbatimLiteral(self: *Builder, node_id: syntax.NodeId, origin: Atom, tag: core.NodeTag) Error!core.NodeId {
        const node = self.syntax_tree.node(node_id);
        if (node.literalKind() == .raw and node.literalLines().len > 0) {
            const line_ids = self.syntax_tree.extra.slice(node.literalLines());
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(self.allocator);
            for (line_ids, 0..) |line_id, index| {
                if (index > 0) try text.append(self.allocator, '\n');
                const span = self.syntax_tree.nodeSpan(line_id);
                const line = try self.source.copy(self.allocator, span.start, span.end());
                defer self.allocator.free(line);
                try text.appendSlice(self.allocator, line);
            }
            return self.core_tree.addNode(.{
                .tag = tag,
                .a = try self.symbols.intern(text.items),
            }, origin);
        }
        const span = self.syntax_tree.nodeSpan(node_id);
        const text = try self.source.copy(self.allocator, span.start, span.end());
        defer self.allocator.free(text);
        return self.core_tree.addNode(.{
            .tag = tag,
            .a = try self.symbols.intern(text),
        }, origin);
    }

    /// A bare alice@x.com / https://x.com: the token text is the value (no quotes); validate
    /// it and stash the interned text, parallel to a string literal.
    fn lowerRefinedLiteral(self: *Builder, node_id: syntax.NodeId, origin: Atom, tag: core.NodeTag) Error!core.NodeId {
        const span = self.syntax_tree.nodeSpan(node_id);
        const text = try self.source.copy(self.allocator, span.start, span.end());
        defer self.allocator.free(text);
        const ok = if (tag == .email_lit) refined.isValidEmail(text) else refined.isValidUrl(text);
        if (!ok) {
            try self.addDiagnostic(.invalid_refined_literal, origin);
            return self.core_tree.addNode(.{ .tag = .missing }, origin);
        }
        return self.core_tree.addNode(.{
            .tag = tag,
            .a = try self.symbols.intern(text),
        }, origin);
    }

    /// !tag spans the sigil and the name; the symbol is the bare name.
    fn lowerEffect(self: *Builder, node_id: syntax.NodeId, origin: Atom) Error!core.NodeId {
        const span = self.syntax_tree.nodeSpan(node_id);
        const text = try self.source.copy(self.allocator, span.start + 1, span.end());
        defer self.allocator.free(text);
        return self.core_tree.addNode(.{
            .tag = .effect,
            .a = try self.symbols.intern(text),
        }, origin);
    }

    /// Lowers a handle clause, with the handled computation supplied by tail: the items
    /// that follow it in the enclosing scope. A handle with no tail handles nothing.
    fn lowerHandleScoped(self: *Builder, node_id: syntax.NodeId, tail: []const syntax.NodeId) Error!core.NodeId {
        const parts = self.syntax_tree.node(node_id).handle(self.syntax_tree);
        const body = try self.lowerNode(parts.body);
        const rest = if (tail.len == 0)
            try self.core_tree.addNode(.{ .tag = .missing }, self.originForSyntaxNode(node_id))
        else
            try self.lowerScopeItems(tail, node_id);
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.allocator, &.{
            try self.semanticSymbol(parts.tag),
            try self.semanticSymbol(parts.param),
            sym.Symbol.@"resume".value(),
            body,
            rest,
        });
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .handle,
            .a = range.start,
            .b = range.len,
        }, self.originForSyntaxNode(node_id));
    }

    fn lowerStringLiteral(self: *Builder, node_id: syntax.NodeId, origin: Atom) Error!core.NodeId {
        const span = self.syntax_tree.nodeSpan(node_id);
        const text = try self.source.copy(self.allocator, span.start, span.end());
        defer self.allocator.free(text);
        var body = text;
        if (body.len > 0 and body[0] == '"') body = body[1..];
        if (body.len > 0 and body[body.len - 1] == '"') {
            var slashes: usize = 0;
            var i = body.len - 1;
            while (i > 0 and body[i - 1] == '\\') : (i -= 1) slashes += 1;
            if (slashes % 2 == 0) body = body[0 .. body.len - 1];
        }
        return self.core_tree.addNode(.{
            .tag = .string_lit,
            .a = try self.internEscaped(body),
        }, origin);
    }

    fn lowerList(self: *Builder, node_id: syntax.NodeId) Error!core.NodeId {
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        for (self.syntax_tree.extras(node_id)) |child| {
            if (self.syntax_tree.nodeTag(child) == .comment) continue;
            try handle.push(self.allocator, try self.lowerMaybeSection(child));
        }
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .list,
            .a = range.start,
            .b = range.len,
        }, self.originForSyntaxNode(node_id));
    }

    /// Record fields lower to (symbol, value) pairs; a pun field ({Age}) keeps its value
    /// missing and resolves in check (a binding read in a value, a positional type in a
    /// type); a positional value gets symbol 0.
    fn lowerRecord(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        for (self.syntax_tree.extras(node_id)) |child| {
            const field_node = self.syntax_tree.node(child);
            if (field_node.tag != .field) continue;
            const field = field_node.field();
            const value = if (field.value == syntax.missing_node)
                core.missing_node
            else
                try self.lowerMaybeSection(field.value);
            try handle.push(self.allocator, try self.semanticSymbol(field.name));
            try handle.push(self.allocator, value);
        }
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .record,
            .a = range.start,
            .b = range.len,
            .c = try self.lowerRowTail(node),
        }, self.originForSyntaxNode(node_id));
    }

    /// A query verb lowers to a core query node carrying the table and a verb-specific spec:
    /// a projection record for select/group (pun fields = column picks, computed fields =
    /// row-scoped exprs), the predicate for filter, the key exprs for sort (a descending key
    /// keeps its unary neg marker, which check/lower read as the sort direction). Spec exprs
    /// are lowered without section-lifting: bare names stay names and check binds them to
    /// columns of the row, not to $0 lambdas.
    fn lowerQuery(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        const q = node.query(self.syntax_tree);
        const verb: sym.Symbol = @fromBackingInt(q.verb);
        const origin = self.originForSyntaxNode(node_id);

        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        try handle.push(self.allocator, try self.lowerNode(q.table));
        const prev_in_spec = self.in_query_spec;
        self.in_query_spec = true;
        defer self.in_query_spec = prev_in_spec;
        if (verb == .group) {
            try handle.push(self.allocator, try self.lowerProjection(q.specs, origin));
            return self.lowerGroupPostStage(try handle.commit(self.allocator), origin);
        }
        switch (verb) {
            .filter, .map, .aggregate => {
                const spec = if (q.specs.len == 0) core.missing_node else try self.lowerNode(q.specs[0]);
                try handle.push(self.allocator, spec);
            },
            .sort, .board, .calendar, .@"drop-null" => for (q.specs) |key| {
                try handle.push(self.allocator, try self.lowerNode(key));
            },
            .flatten, .distinct, .reverse => {}, // no spec: just the table
            .embed, .lookup => { // [t2, key pairs..., optional lookup defaults]
                var default_fields: std.ArrayList(syntax.NodeId) = .empty;
                defer default_fields.deinit(self.allocator);
                for (q.specs) |s| {
                    if (verb == .lookup and self.syntax_tree.nodeTag(s) == .field) {
                        try default_fields.append(self.allocator, s);
                    } else {
                        try handle.push(self.allocator, try self.lowerNode(s));
                    }
                }
                if (default_fields.items.len > 0) {
                    const lookup_range = try handle.commit(self.allocator);
                    const lookup_node = try self.core_tree.addNode(.{
                        .tag = .query,
                        .a = lookup_range.start,
                        .b = lookup_range.len,
                        .c = q.verb,
                    }, origin);
                    var ext_fields: std.ArrayList(core.NodeId) = .empty;
                    defer ext_fields.deinit(self.allocator);
                    for (default_fields.items) |field_id| {
                        const field = self.syntax_tree.node(field_id).field();
                        const field_origin = self.originForSyntaxNode(field_id);
                        const symbol = try self.semanticSymbol(field.name);
                        const col_ref = try self.core_tree.addNode(.{ .tag = .name_ref, .a = symbol }, field_origin);
                        const fallback = try self.lowerNode(field.value);
                        const defaulted = try self.core_tree.addNode(.{
                            .tag = .binary,
                            .a = col_ref,
                            .b = @backingInt(syntax.Operator.or_else),
                            .c = fallback,
                        }, field_origin);
                        try ext_fields.append(self.allocator, symbol);
                        try ext_fields.append(self.allocator, defaulted);
                    }
                    return self.queryNode(.extend, lookup_node, try self.recordNode(ext_fields.items, origin), origin);
                }
            },
            .reshape => {
                try self.lowerReshapeSpecs(q.specs, &handle);
            },
            .compose => {
                try handle.push(self.allocator, try self.lowerComposeProjection(q.specs, origin));
            },
            .bar, .line, .point, .area, .histogram, .rule, .band, .box, .heatmap, .density, .pie => {
                try handle.push(self.allocator, try self.lowerProjection(q.specs, origin));
            },
            .table => {
                if (q.specs.len > 0) try handle.push(self.allocator, try self.lowerProjection(q.specs, origin));
            },
            else => { // select, group: a projection record
                try handle.push(self.allocator, try self.lowerProjection(q.specs, origin));
            },
        }
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .query,
            .a = range.start,
            .b = range.len,
            .c = q.verb,
        }, origin);
    }

    /// A group field may be an expression over reducers: `Paid = (sum Amount |> usd)`,
    /// `Day = (date.weekday (min Date))`, or `Mean = (sum Amount / count)`. The expression runs
    /// after the group, on the group's result, so the field desugars to its bare reducers in the
    /// group followed by a `select` that keeps every group column and computes this one. The
    /// first reducer keeps the field's name; further ones take hidden names the select drops.
    /// A field with no reducer inside is left for the checker to judge as written.
    fn lowerGroupPostStage(self: *Builder, group_range: extra_mod.Extra.Range, origin: Atom) Error!core.NodeId {
        // Splitting a field rebuilds its expression, which grows `extra`, so the group's table
        // and fields are copied out rather than held as slices into it.
        const group_items = self.core_tree.extra.slice(group_range);
        const table = group_items[0];
        const record: core.Node.Record = .{
            .fields = try self.allocator.dupe(core.NodeId, self.core_tree.node(group_items[1]).record(&self.core_tree).fields),
        };
        defer self.allocator.free(record.fields);
        var post_fields: std.ArrayList(core.NodeId) = .empty;
        defer post_fields.deinit(self.allocator);
        var group_fields: std.ArrayList(core.NodeId) = .empty;
        defer group_fields.deinit(self.allocator);
        var any_post = false;
        for (0..record.fields.len / 2) |i| {
            const field = record.get(i);
            var split: ReducerSplit = .{ .symbol = field.symbol, .group_fields = &group_fields };
            const post = if (self.core_tree.isPun(field.value) or field.symbol == 0 or self.isReducerForm(field.value))
                null
            else
                try self.replaceReducers(field.value, &split);
            try post_fields.append(self.allocator, field.symbol);
            if (post) |post_value| {
                any_post = true;
                try post_fields.append(self.allocator, post_value);
            } else {
                try group_fields.append(self.allocator, field.symbol);
                try group_fields.append(self.allocator, field.value);
                try post_fields.append(self.allocator, core.missing_node);
            }
        }
        if (!any_post) return self.core_tree.addNode(.{
            .tag = .query,
            .a = group_range.start,
            .b = group_range.len,
            .c = sym.Symbol.group.value(),
        }, origin);

        const group_query = try self.queryNode(.group, table, try self.recordNode(group_fields.items, origin), origin);
        return self.queryNode(.select, group_query, try self.recordNode(post_fields.items, origin), origin);
    }

    fn queryNode(self: *Builder, verb: sym.Symbol, table: core.NodeId, spec: core.NodeId, origin: Atom) Error!core.NodeId {
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        try handle.push(self.allocator, table);
        try handle.push(self.allocator, spec);
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .query,
            .a = range.start,
            .b = range.len,
            .c = verb.value(),
        }, origin);
    }

    fn recordNode(self: *Builder, fields: []const core.NodeId, origin: Atom) Error!core.NodeId {
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.allocator, fields);
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .record,
            .a = range.start,
            .b = range.len,
            .c = core.missing_node,
        }, origin);
    }

    /// A reducer form as the checker reads it: a bare reducer name (`count`) or a reducer
    /// applied to one operand (`sum Amount`).
    fn isReducerForm(self: *const Builder, node_id: core.NodeId) bool {
        const node = self.core_tree.node(node_id);
        switch (node.tag) {
            .name_ref => return sym.isReducer(node.nameRef()),
            .apply => {
                const parts = node.apply(&self.core_tree);
                const callee = self.core_tree.node(parts.callee);
                return callee.tag == .name_ref and parts.args.len == 1 and sym.isReducer(callee.nameRef());
            },
            else => return false,
        }
    }

    /// One group field being split: the reducers met so far become (name, reducer) pairs in
    /// `group_fields`, the first under the field's own name and the rest under hidden names.
    const ReducerSplit = struct {
        symbol: symbol_table.SymbolId,
        group_fields: *std.ArrayList(core.NodeId),
        count: u32 = 0,
    };

    /// The expression with each reducer leaf replaced by a reference to its group column,
    /// rebuilt along the path through applications and operators. Null when the expression
    /// holds no reducer.
    fn replaceReducers(self: *Builder, node_id: core.NodeId, split: *ReducerSplit) Error!?core.NodeId {
        const node = self.core_tree.node(node_id);
        const origin = self.core_tree.nodeOrigin(node_id);
        if (self.isReducerForm(node_id)) {
            const name = if (split.count == 0) split.symbol else blk: {
                const text = try std.fmt.allocPrint(self.allocator, "<{s}-{d}>", .{ self.symbols.name(split.symbol), split.count });
                defer self.allocator.free(text);
                break :blk try self.symbols.intern(text);
            };
            split.count += 1;
            try split.group_fields.append(self.allocator, name);
            try split.group_fields.append(self.allocator, node_id);
            return try self.nameRef(name, origin);
        }
        switch (node.tag) {
            .apply => {
                const parts = node.apply(&self.core_tree);
                const args = try self.allocator.dupe(core.NodeId, parts.args);
                defer self.allocator.free(args);
                const rebuilt_callee = try self.replaceReducers(parts.callee, split);
                var replaced = rebuilt_callee != null;
                for (args) |*arg| {
                    if (try self.replaceReducers(arg.*, split)) |rebuilt| {
                        arg.* = rebuilt;
                        replaced = true;
                    }
                }
                if (!replaced) return null;
                return try self.applyArgs(rebuilt_callee orelse parts.callee, args, origin);
            },
            .binary => {
                const bin = node.binary();
                const lhs = try self.replaceReducers(bin.lhs, split);
                const rhs = try self.replaceReducers(bin.rhs, split);
                if (lhs == null and rhs == null) return null;
                return try self.core_tree.addNode(.{
                    .tag = .binary,
                    .a = lhs orelse bin.lhs,
                    .b = @backingInt(bin.op),
                    .c = rhs orelse bin.rhs,
                }, origin);
            },
            .unary => {
                const pre = node.unary();
                const operand = (try self.replaceReducers(pre.operand, split)) orelse return null;
                return try self.core_tree.addNode(.{
                    .tag = .unary,
                    .a = @backingInt(pre.op),
                    .b = operand,
                }, origin);
            },
            else => return null,
        }
    }

    fn lowerReshapeSpecs(self: *Builder, specs: []const syntax.NodeId, handle: anytype) Error!void {
        for (specs) |field_id| {
            const field_node = self.syntax_tree.node(field_id);
            if (!field_node.isReshapeField()) continue;
            const origin = self.originForSyntaxNode(field_id);
            switch (field_node.reshapeField()) {
                .key => |key| {
                    try handle.push(self.allocator, try self.core_tree.addNode(.{
                        .tag = .name_ref,
                        .a = try self.semanticSymbol(key.name),
                    }, origin));
                },
                .spread => |spread| {
                    try handle.push(self.allocator, try self.core_tree.addNode(.{
                        .tag = .reshape_spread,
                        .a = try self.semanticSymbol(spread.axis),
                    }, origin));
                },
                .binding => |binding| {
                    try handle.push(self.allocator, try self.core_tree.addNode(.{
                        .tag = .binding,
                        .a = try self.semanticSymbol(binding.name),
                        .b = try self.lowerNode(binding.value),
                    }, origin));
                },
                .unpivot => |unp| {
                    const list_node = self.syntax_tree.node(unp.sources);
                    const items = self.syntax_tree.extra.slice(list_node.range());
                    var payload: std.ArrayList(u32) = .empty;
                    defer payload.deinit(self.allocator);
                    try payload.append(self.allocator, try self.semanticSymbol(unp.value));
                    for (items) |item| {
                        if (self.syntax_tree.nodeTag(item) == .comment) continue;
                        try payload.append(self.allocator, try self.lowerNode(item));
                    }
                    const range = try self.core_tree.extra.allocSlice(self.allocator, payload.items);
                    try handle.push(self.allocator, try self.core_tree.addNode(.{
                        .tag = .reshape_unpivot,
                        .a = range.start,
                        .b = range.len,
                        .c = try self.semanticSymbol(unp.axis),
                    }, origin));
                },
            }
        }
    }

    fn lowerProjectionFieldValue(self: *Builder, field_id: syntax.NodeId, field_node: syntax.Node, symbol: symbol_table.SymbolId) Error!core.NodeId {
        const field = field_node.field();
        return if (field_node.dropField())
            self.core_tree.addNode(.{ .tag = .column_drop, .a = symbol }, self.originForSyntaxNode(field_id))
        else if (field.value == syntax.missing_node)
            self.core_tree.addNode(.{ .tag = .pun, .a = symbol }, self.originForSyntaxNode(field_id))
        else if (field_node.inferredField())
            self.core_tree.addNode(.{ .tag = .column_seed, .a = try self.lowerNode(field.value) }, self.originForSyntaxNode(field_id))
        else
            self.lowerNode(field.value);
    }

    /// The projection record for select/group: each spec is a field whose value is a `.pun`
    /// (a column pick, at the name's own origin) or a row-scoped expression.
    fn lowerProjection(self: *Builder, specs: []const syntax.NodeId, origin: Atom) Error!core.NodeId {
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        for (specs) |field_id| {
            const field_node = self.syntax_tree.node(field_id);
            if (!field_node.isProjectionField()) continue;
            const symbol = try self.semanticSymbol(field_node.field().name);
            const value = try self.lowerProjectionFieldValue(field_id, field_node, symbol);
            try handle.push(self.allocator, symbol);
            try handle.push(self.allocator, value);
        }
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .record,
            .a = range.start,
            .b = range.len,
            .c = core.missing_node,
        }, origin);
    }

    /// Like `lowerProjection`, but allows repeated chart mark names (`line`, `rule`, `band`,
    /// `point`, etc.) inside `chart.compose` by suffixing subsequent occurrences `#2`, `#3`, ...
    /// while leaving chart options (`title`, `caption`, `height`, ...) untouched so duplicate
    /// options still report `duplicate_field`.
    fn lowerComposeProjection(self: *Builder, specs: []const syntax.NodeId, origin: Atom) Error!core.NodeId {
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        var seen: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer seen.deinit(self.allocator);
        for (specs) |field_id| {
            const field_node = self.syntax_tree.node(field_id);
            if (!field_node.isProjectionField()) continue;
            var symbol = try self.semanticSymbol(field_node.field().name);
            if (isComposeLayerMark(self.symbols.name(symbol))) {
                const entry = try seen.getOrPut(self.allocator, symbol);
                if (entry.found_existing) {
                    entry.value_ptr.* += 1;
                    const unique_name = try std.fmt.allocPrint(self.allocator, "{s}#{d}", .{ self.symbols.name(symbol), entry.value_ptr.* });
                    defer self.allocator.free(unique_name);
                    symbol = try self.symbols.intern(unique_name);
                } else {
                    entry.value_ptr.* = 1;
                }
            }
            const value = try self.lowerProjectionFieldValue(field_id, field_node, symbol);
            try handle.push(self.allocator, symbol);
            try handle.push(self.allocator, value);
        }
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .record,
            .a = range.start,
            .b = range.len,
            .c = core.missing_node,
        }, origin);
    }

    fn isComposeLayerMark(name: []const u8) bool {
        return chart_mod.chartEntryIsDataLayer(name);
    }

    fn lowerRowTail(self: *Builder, node: syntax.Node) Error!core.NodeId {
        if (node.rowTail() == syntax.missing_node) return core.missing_node;
        return self.lowerNode(node.rowTail());
    }

    /// Table extra layout mirrors the core accessor: column count, row counts and anchors with
    /// the header-line row count, (name, type node) pairs, then cells. Bareword cells lower to
    /// string literals; a :int prefix annotation captures the type node.
    fn lowerTable(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        const parts = node.table(self.syntax_tree);
        const origin = self.originForSyntaxNode(node_id);
        const table_handle = self.core_tree.extra.begin();
        defer table_handle.drop();

        try table_handle.push(self.allocator, parts.column_count);
        try table_handle.push(self.allocator, @intCast(parts.row_counts.len));
        try table_handle.push(self.allocator, parts.header_rows);
        try table_handle.pushSlice(self.allocator, parts.row_counts);
        try table_handle.pushSlice(self.allocator, parts.row_anchors);
        var has_presentation = false;
        for (parts.columns) |column_id| {
            const column = self.syntax_tree.node(column_id).column();
            has_presentation = has_presentation or column.presentation != syntax.missing_node;
            try table_handle.push(self.allocator, try self.semanticSymbol(column.name));
            try table_handle.push(self.allocator, try self.columnType(column.annotation));
            try table_handle.push(self.allocator, @intFromEnum(column.role));
        }
        for (parts.cells) |cell_id| {
            const cell_node = self.syntax_tree.node(cell_id);
            const lowered = if (cell_node.tag == .name)
                try self.core_tree.addNode(.{
                    .tag = .string_lit,
                    .a = try self.semanticSymbol(cell_node.name()),
                }, self.originForSyntaxNode(cell_id))
            else
                try self.lowerNode(cell_id);
            if (cell_node.tag == .literal) try self.keepCellText(cell_id, lowered);
            try table_handle.push(self.allocator, lowered);
        }

        const table_range = try table_handle.commit(self.allocator);
        const table = try self.core_tree.addNode(.{
            .tag = .table,
            .a = table_range.start,
            .b = table_range.len,
            .c = try self.lowerRowTail(node),
        }, origin);
        if (!has_presentation) return table;

        // A decorated literal header is the same presentation boundary as `select`: build the
        // typed source table first, then project every named column through its written decorator
        // expression. This keeps one checker/lowerer path for pipelines, nested calls, aliases,
        // and composed functions.
        const projection_handle = self.core_tree.extra.begin();
        defer projection_handle.drop();
        const prev_in_spec = self.in_query_spec;
        self.in_query_spec = true;
        defer self.in_query_spec = prev_in_spec;
        for (parts.columns) |column_id| {
            const column = self.syntax_tree.node(column_id).column();
            try projection_handle.push(self.allocator, try self.semanticSymbol(column.name));
            try projection_handle.push(
                self.allocator,
                if (column.presentation == syntax.missing_node)
                    core.missing_node
                else
                    try self.lowerNode(column.presentation),
            );
        }
        const projection_range = try projection_handle.commit(self.allocator);
        const projection = try self.core_tree.addNode(.{
            .tag = .record,
            .a = projection_range.start,
            .b = projection_range.len,
            .c = core.missing_node,
        }, origin);

        const query_handle = self.core_tree.extra.begin();
        defer query_handle.drop();
        try query_handle.push(self.allocator, table);
        try query_handle.push(self.allocator, projection);
        const query_range = try query_handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .query,
            .a = query_range.start,
            .b = query_range.len,
            .c = sym.Symbol.@"<present-table>".value(),
        }, origin);
    }

    fn lowerTypeExpr(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        return self.core_tree.addNode(.{
            .tag = .type_expr,
            .a = try self.lowerType(node.typeExpr()),
        }, self.originForSyntaxNode(node_id));
    }

    /// Lowers syntax in type context into dedicated `type_*` core nodes, avoiding value-level
    /// desugaring (section lifting, pattern/multi-fn lowering, table-literal cells).
    fn lowerType(self: *Builder, node_id: syntax.NodeId) Error!core.NodeId {
        const node = self.syntax_tree.node(node_id);
        const origin = self.originForSyntaxNode(node_id);
        return switch (node.tag) {
            .missing => try self.core_tree.addNode(.{ .tag = .missing }, origin),
            .name => try self.core_tree.addNode(.{
                .tag = .type_name,
                .a = try self.semanticSymbol(node.name()),
            }, origin),
            .field_access => blk: {
                const access = node.fieldAccess();
                break :blk try self.core_tree.addNode(.{
                    .tag = .type_member,
                    .a = try self.lowerType(access.receiver),
                    .b = try self.semanticSymbol(access.member),
                }, origin);
            },
            .optional => try self.lowerTypeOptional(node_id, node),
            .list => try self.lowerTypeList(node_id),
            .record => try self.lowerTypeRecord(node_id, node),
            .table => try self.lowerTypeTable(node_id, node),
            .one_of => try self.lowerTypeOneOf(node_id, node),
            .@"fn" => try self.lowerTypeFn(node_id, node),
            .type_lambda => try self.lowerTypeLambda(node_id, node),
            .group => try self.lowerTypeGroup(node_id),
            .scope => blk: {
                var items: std.ArrayList(syntax.NodeId) = .empty;
                defer items.deinit(self.allocator);
                for (self.syntax_tree.extras(node_id)) |child| {
                    if (self.syntax_tree.nodeTag(child) != .comment) try items.append(self.allocator, child);
                }
                if (items.items.len == 1) break :blk try self.lowerType(items.items[0]);
                break :blk try self.core_tree.addNode(.{ .tag = .type_invalid }, origin);
            },
            else => try self.core_tree.addNode(.{ .tag = .type_invalid }, origin),
        };
    }

    fn lowerTypeOptional(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        return self.core_tree.addNode(.{
            .tag = .type_optional,
            .a = try self.lowerType(node.optionalInner()),
        }, self.originForSyntaxNode(node_id));
    }

    fn lowerTypeList(self: *Builder, node_id: syntax.NodeId) Error!core.NodeId {
        const origin = self.originForSyntaxNode(node_id);
        var items: std.ArrayList(syntax.NodeId) = .empty;
        defer items.deinit(self.allocator);
        for (self.syntax_tree.extras(node_id)) |child| {
            if (self.syntax_tree.nodeTag(child) != .comment) try items.append(self.allocator, child);
        }
        if (items.items.len != 1) {
            return self.core_tree.addNode(.{ .tag = .type_invalid }, origin);
        }
        return self.core_tree.addNode(.{
            .tag = .type_list,
            .a = try self.lowerType(items.items[0]),
        }, origin);
    }

    fn lowerTypeRowTail(self: *Builder, node: syntax.Node) Error!core.NodeId {
        if (node.rowTail() == syntax.missing_node) return core.missing_node;
        return self.lowerType(node.rowTail());
    }

    fn lowerTypeRecord(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        for (self.syntax_tree.extras(node_id)) |child| {
            const field_node = self.syntax_tree.node(child);
            if (field_node.tag != .field) continue;
            const field = field_node.field();
            if (field.value == syntax.missing_node) {
                // A pun field ({int}) is a positional field of the named type.
                const ty_node = try self.core_tree.addNode(.{
                    .tag = .type_name,
                    .a = try self.semanticSymbol(field.name),
                }, self.originForSyntaxNode(child));
                try handle.push(self.allocator, 0);
                try handle.push(self.allocator, ty_node);
            } else {
                try handle.push(self.allocator, try self.semanticSymbol(field.name));
                try handle.push(self.allocator, try self.lowerType(field.value));
            }
        }
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .type_record,
            .a = range.start,
            .b = range.len,
            .c = try self.lowerTypeRowTail(node),
        }, self.originForSyntaxNode(node_id));
    }

    fn lowerTypeTable(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        const parts = node.table(self.syntax_tree);
        const origin = self.originForSyntaxNode(node_id);
        if (parts.cells.len != 0) {
            return self.core_tree.addNode(.{ .tag = .type_invalid }, origin);
        }
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        for (parts.columns) |column_id| {
            const column = self.syntax_tree.node(column_id).column();
            try handle.push(self.allocator, try self.semanticSymbol(column.name));
            try handle.push(self.allocator, try self.columnType(column.annotation));
        }
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .type_table,
            .a = range.start,
            .b = range.len,
            .c = try self.lowerTypeRowTail(node),
        }, origin);
    }

    fn lowerTypeOneOf(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        const parts = node.table(self.syntax_tree);
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        for (parts.columns) |column_id| {
            const column = self.syntax_tree.node(column_id).column();
            try handle.push(self.allocator, try self.semanticSymbol(column.name));
            try handle.push(self.allocator, try self.columnType(column.annotation));
        }
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .type_one_of,
            .a = range.start,
            .b = range.len,
            .c = try self.lowerTypeRowTail(node),
        }, self.originForSyntaxNode(node_id));
    }

    fn isEffectSyntax(self: *const Builder, node_id: syntax.NodeId) bool {
        const n = self.syntax_tree.node(node_id);
        return n.tag == .literal and n.literalKind() == .effect;
    }

    fn lowerTypeFn(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        const origin = self.originForSyntaxNode(node_id);
        const parts = node.func(self.syntax_tree);
        if (parts.guard != syntax.missing_node) {
            return self.core_tree.addNode(.{ .tag = .type_invalid }, origin);
        }
        const params = parts.params;
        const body_id = parts.body;

        var lowered_params: std.ArrayList(core.NodeId) = .empty;
        defer lowered_params.deinit(self.allocator);
        for (params) |param_id| {
            try lowered_params.append(self.allocator, try self.lowerType(param_id));
        }

        var effects: std.ArrayList(core.NodeId) = .empty;
        defer effects.deinit(self.allocator);
        var ret_node: core.NodeId = core.missing_node;

        // Trailing `!effect` tokens on a fn-type body form its effect row: `(fn int -> int !div-by-zero)`.
        if (self.syntax_tree.nodeTag(body_id) == .group) {
            var items: std.ArrayList(syntax.NodeId) = .empty;
            defer items.deinit(self.allocator);
            for (self.syntax_tree.extras(body_id)) |child| {
                if (self.syntax_tree.nodeTag(child) != .comment) try items.append(self.allocator, child);
            }
            var first_effect: ?usize = null;
            for (items.items, 0..) |item, i| {
                if (self.isEffectSyntax(item)) {
                    first_effect = i;
                    break;
                }
            }
            if (first_effect) |eff_idx| {
                if (eff_idx == 0) {
                    ret_node = try self.core_tree.addNode(.{ .tag = .type_invalid }, self.originForSyntaxNode(body_id));
                } else {
                    ret_node = try self.lowerTypeSequence(items.items[0..eff_idx], body_id);
                }
                for (items.items[eff_idx..]) |eff_item| {
                    const eff_origin = self.originForSyntaxNode(eff_item);
                    if (self.isEffectSyntax(eff_item)) {
                        try effects.append(self.allocator, try self.lowerEffect(eff_item, eff_origin));
                    } else {
                        try effects.append(self.allocator, try self.core_tree.addNode(.{ .tag = .type_invalid }, eff_origin));
                    }
                }
            } else {
                ret_node = try self.lowerTypeSequence(items.items, body_id);
            }
        } else {
            ret_node = try self.lowerType(body_id);
        }

        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        try handle.push(self.allocator, @intCast(lowered_params.items.len));
        try handle.pushSlice(self.allocator, lowered_params.items);
        try handle.pushSlice(self.allocator, effects.items);
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .type_fn,
            .a = range.start,
            .b = range.len,
            .c = ret_node,
        }, origin);
    }

    fn lowerTypeLambda(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        const tl = node.typeLambda(self.syntax_tree);
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        for (tl.params) |param_id| {
            try handle.push(self.allocator, try self.lowerType(param_id));
        }
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .type_lambda,
            .a = range.start,
            .b = range.len,
            .c = try self.lowerType(tl.body),
        }, self.originForSyntaxNode(node_id));
    }

    fn lowerTypeGroup(self: *Builder, node_id: syntax.NodeId) Error!core.NodeId {
        var items: std.ArrayList(syntax.NodeId) = .empty;
        defer items.deinit(self.allocator);
        for (self.syntax_tree.extras(node_id)) |child| {
            if (self.syntax_tree.nodeTag(child) != .comment) try items.append(self.allocator, child);
        }
        return self.lowerTypeSequence(items.items, node_id);
    }

    fn lowerTypeSequence(self: *Builder, items: []const syntax.NodeId, origin_node: syntax.NodeId) Error!core.NodeId {
        const origin = self.originForSyntaxNode(origin_node);
        if (items.len == 0) return self.core_tree.addNode(.{ .tag = .type_invalid }, origin);
        if (items.len == 1) return self.lowerType(items[0]);
        const callee = try self.lowerType(items[0]);
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        for (items[1..]) |arg| {
            try handle.push(self.allocator, try self.lowerType(arg));
        }
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .type_apply,
            .a = callee,
            .b = range.start,
            .c = range.len,
        }, origin);
    }

    /// A column type is a type expression, written either as a literal (= :int) or
    /// bare (= int).
    fn columnType(self: *Builder, type_expr: syntax.NodeId) Error!core.NodeId {
        if (type_expr == syntax.missing_node) return core.missing_node;
        const node = self.syntax_tree.node(type_expr);
        if (node.tag == .type_expr) return self.lowerType(node.typeExpr());
        return self.lowerType(type_expr);
    }

    fn lowerIndexAccess(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        const access = node.indexAccess();
        const receiver = try self.lowerNode(access.receiver);
        const span = self.syntax_tree.tokenSpan(access.index_token);
        const text = try self.source.copy(self.allocator, span.start, span.end());
        defer self.allocator.free(text);
        const origin = self.originForSyntaxNode(node_id);
        const index = std.fmt.parseInt(u32, text, 10) catch {
            try self.addLiteralDiagnostic(.invalid_int_literal, origin, text);
            return self.core_tree.addNode(.{ .tag = .missing }, origin);
        };
        return self.core_tree.addNode(.{
            .tag = .index_access,
            .a = receiver,
            .b = index,
        }, origin);
    }

    fn lowerSliceAccess(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        const slice = node.sliceAccess();
        const receiver = try self.lowerNode(slice.receiver);
        const origin = self.originForSyntaxNode(node_id);
        const start = (try self.sliceBound(slice.start_token, origin)) orelse return self.core_tree.addNode(.{ .tag = .missing }, origin);
        // Open end (no end token) is the sentinel 0xFFFFFFFF: the runtime clamps it to the length.
        const end: u32 = if (slice.end_token == 0)
            std.math.maxInt(u32)
        else
            (try self.sliceBound(slice.end_token, origin)) orelse return self.core_tree.addNode(.{ .tag = .missing }, origin);
        return self.core_tree.addNode(.{
            .tag = .slice_access,
            .a = receiver,
            .b = start,
            .c = end,
        }, origin);
    }

    fn sliceBound(self: *Builder, token: syntax.TokenId, origin: Atom) Error!?u32 {
        const span = self.syntax_tree.tokenSpan(token);
        const text = try self.source.copy(self.allocator, span.start, span.end());
        defer self.allocator.free(text);
        return std.fmt.parseInt(u32, text, 10) catch {
            try self.addLiteralDiagnostic(.invalid_int_literal, origin, text);
            return null;
        };
    }

    fn lowerNumberLiteral(self: *Builder, node_id: syntax.NodeId, origin: Atom) Error!core.NodeId {
        const span = self.syntax_tree.nodeSpan(node_id);
        const text = try self.source.copy(self.allocator, span.start, span.end());
        defer self.allocator.free(text);

        // Temporal literals (date/time/timestamp/duration) are recognized by shape before the
        // numeric forms, since e.g. a time carries a . that would otherwise read as decimal.
        if (temporal_mod.classify(text)) |kind| {
            const parsed = switch (kind) {
                .date => temporal_mod.parseDate(text),
                .time => temporal_mod.parseTime(text),
                .timestamp => temporal_mod.parseTimestamp(text),
                .duration => temporal_mod.parseDuration(text),
            };
            const value = parsed catch {
                try self.addLiteralDiagnostic(.invalid_temporal_literal, origin, text);
                return self.core_tree.addNode(.{ .tag = .missing }, origin);
            };
            const tag: core.NodeTag = switch (kind) {
                .date => .date_lit,
                .time => .time_lit,
                .timestamp => .timestamp_lit,
                .duration => .duration_lit,
            };
            return self.core_tree.addNode(core.literalNode(tag, @bitCast(value)), origin);
        }

        // A fractional literal with a decimal point and no exponent is decimal (exact, the
        // default for tabular data); scientific notation stays binary float.
        if (std.mem.findScalar(u8, text, '.') != null and
            std.mem.findAny(u8, text, "eE") == null)
        {
            const bits = decimal_mod.parse(text) catch {
                try self.addLiteralDiagnostic(.invalid_float_literal, origin, text);
                return self.core_tree.addNode(.{ .tag = .missing }, origin);
            };
            return self.core_tree.addNode(core.literalNode(.decimal_lit, bits), origin);
        }
        if (isFloatText(text)) {
            const value = std.fmt.parseFloat(f64, text) catch {
                try self.addLiteralDiagnostic(.invalid_float_literal, origin, text);
                return self.core_tree.addNode(.{ .tag = .missing }, origin);
            };
            return self.core_tree.addNode(core.literalNode(.float_lit, @bitCast(value)), origin);
        }
        const value = std.fmt.parseInt(i64, text, 10) catch {
            try self.addLiteralDiagnostic(.invalid_int_literal, origin, text);
            return self.core_tree.addNode(.{ .tag = .missing }, origin);
        };
        return self.core_tree.addNode(core.literalNode(.int_lit, @bitCast(value)), origin);
    }

    fn addDiagnostic(self: *Builder, code: diagnostic.Code, origin: Atom) Error!void {
        try self.diagnostics.append(self.allocator, .{
            .stage = .desugar,
            .severity = .@"error",
            .owner = .{ .module = self.module },
            .code = code,
            .location = .{ .module = self.module, .atom = origin },
        });
    }

    /// An invalid number token that is still a valid prefix of some literal (`2024-`, `1_`,
    /// `5m3`) records an extend_token repair: the text may simply be unfinished. A dead end
    /// like `2abc` keeps the code's revise default.
    fn addLiteralDiagnostic(self: *Builder, code: diagnostic.Code, origin: Atom, text: []const u8) Error!void {
        try self.diagnostics.append(self.allocator, .{
            .stage = .desugar,
            .severity = .@"error",
            .owner = .{ .module = self.module },
            .code = code,
            .location = .{ .module = self.module, .atom = origin },
            .repair = if (literalCouldExtend(text)) .extend_token else null,
        });
    }

    /// Re-interns a parse-tree symbol into the workspace symbol table.
    fn semanticSymbol(self: *Builder, parse_symbol: syntax.SymbolId) Error!symbol_table.SymbolId {
        if (parse_symbol == 0) return 0;
        return self.symbols.intern(self.syntax_tree.symbols.name(parse_symbol));
    }

    fn lowerBinary(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        const bin = node.binary();
        if (bin.op == .compose) return self.lowerCompose(node_id, bin.lhs, bin.rhs);
        const lhs = try self.lowerNode(bin.lhs);
        const rhs = try self.lowerNode(bin.rhs);
        const origin = self.originForSyntaxNode(node_id);
        // `a != b` is exactly `not (a == b)`: one equality rule, including its optional lifting.
        const op: syntax.Operator = if (bin.op == .ne) .eq else bin.op;
        const compared = try self.core_tree.addNode(.{
            .tag = .binary,
            .a = lhs,
            .b = @backingInt(op),
            .c = rhs,
        }, origin);
        if (bin.op != .ne) return compared;
        return self.core_tree.addNode(.{
            .tag = .unary,
            .a = @backingInt(syntax.Operator.not),
            .b = compared,
        }, origin);
    }

    /// `f . g` is exactly the function `x -> f (g x)`. Keeping the desugared root as a function
    /// matters: ordinary definition generalization then makes a named polymorphic composition
    /// reusable at each input type. The synthetic name is not a lexable Kiki identifier and
    /// therefore cannot capture source.
    fn lowerCompose(
        self: *Builder,
        node_id: syntax.NodeId,
        lhs_node: syntax.NodeId,
        rhs_node: syntax.NodeId,
    ) Error!core.NodeId {
        const origin = self.originForSyntaxNode(node_id);
        const x_symbol = try self.symbols.intern("<compose-x>");
        const lhs = try self.lowerNode(lhs_node);
        const rhs = try self.lowerNode(rhs_node);
        const x_ref = try self.nameRef(x_symbol, origin);
        const gx = try self.applyCall(rhs, x_ref, origin);
        const fgx = try self.applyCall(lhs, gx, origin);
        return self.functionNode(&.{x_symbol}, fgx, origin);
    }

    fn functionNode(
        self: *Builder,
        params: []const symbol_table.SymbolId,
        body: core.NodeId,
        origin: Atom,
    ) Error!core.NodeId {
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        for (params) |symbol| {
            try handle.push(self.allocator, try self.bindNode(symbol, core.missing_node, origin));
        }
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .@"fn",
            .a = range.start,
            .b = @intCast(params.len),
            .c = body,
        }, origin);
    }

    fn lowerUnary(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        const pre = node.unary();
        const operand = try self.lowerNode(pre.operand);
        return self.core_tree.addNode(.{
            .tag = .unary,
            .a = @backingInt(pre.op),
            .b = operand,
        }, self.originForSyntaxNode(node_id));
    }

    fn lowerFieldAccess(self: *Builder, node_id: syntax.NodeId, node: syntax.Node) Error!core.NodeId {
        const access = node.fieldAccess();
        if (self.syntax_tree.nodeTag(access.receiver) == .name and
            self.syntax_tree.node(access.receiver).name() == sym.Symbol.context.value())
        {
            const member = self.syntax_tree.symbols.name(access.member);
            if (context_mod.fieldVariant(self.context, member)) |value| {
                return self.core_tree.addNode(.{
                    .tag = .variant,
                    .a = try self.symbols.intern(value),
                }, self.originForSyntaxNode(node_id));
            }
            try self.addDiagnostic(.unknown_context_field, self.originForSyntaxNode(node_id));
            return self.core_tree.addNode(.{ .tag = .missing }, self.originForSyntaxNode(node_id));
        }
        const receiver = try self.lowerNode(access.receiver);
        return self.core_tree.addNode(.{
            .tag = .field_access,
            .a = receiver,
            .b = try self.semanticSymbol(access.member),
        }, self.originForSyntaxNode(node_id));
    }

    fn originForSyntaxNode(self: *Builder, node_id: syntax.NodeId) Atom {
        if (node_id == syntax.missing_node) return .root;
        return self.syntax_tree.nodeAtom(node_id);
    }

    const max_section_arity: u32 = 64;

    /// The positional-hole index of a $-prefixed name ($ ≡ $0), or null for any ordinary
    /// name. The $<digits> lexical class is reserved for holes, so this is purely syntactic.
    fn holeIndex(self: *Builder, symbol: syntax.SymbolId) ?u32 {
        if (symbol == 0) return null;
        const text = self.syntax_tree.symbols.name(symbol);
        if (text.len == 0 or text[0] != '$') return null;
        if (text.len == 1) return 0;
        const digits = text[1..];
        if (digits.len > 1 and digits[0] == '0') return null;
        return std.fmt.parseInt(u32, digits, 10) catch null;
    }

    /// Leading-dot selectors (`.age`, `.who.name`, `.0`) synthesize a `$0` hole anchored at the
    /// dot token. Distinguishing them lets an application call treat `.field` as its own tight
    /// section (`not (list.any xs .active)`) while letting bare `$` / `$.field` lift to enclosing
    /// parentheses (`list.any xs (string.starts-with $ "a")`).
    fn isLeadingSelector(self: *const Builder, node_id: syntax.NodeId) bool {
        var cur = node_id;
        while (cur != syntax.missing_node) {
            const node = self.syntax_tree.node(cur);
            switch (node.tag) {
                .field_access => cur = node.fieldAccess().receiver,
                .index_access => cur = node.indexAccess().receiver,
                .slice_access => cur = node.sliceAccess().receiver,
                .name => return self.syntax_tree.nodeSpan(cur).len == 0,
                else => return false,
            }
        }
        return false;
    }

    /// Sub-expressions that act as their own section boundary when they appear as an argument or
    /// collection element: parenthesized expressions, compound expressions that can only appear
    /// inside parentheses in operand position, collections, and leading-dot selectors.
    fn isClosedSectionSite(self: *const Builder, node_id: syntax.NodeId) bool {
        const node = self.syntax_tree.node(node_id);
        return switch (node.tag) {
            .group => node.groupParenthesized(),
            .binary, .pipe, .@"if", .query, .record, .list => true,
            else => self.isLeadingSelector(node_id),
        };
    }

    /// The largest positional-hole index left free in a subtree: holes not already captured by
    /// a nested lambda or by a closed inner section site (`(...)`, `{...}`, `[...]`, `.field`).
    /// Returns null when the subtree binds no section.
    fn freeHoleMax(self: *Builder, node_id: syntax.NodeId) ?u32 {
        if (node_id == syntax.missing_node) return null;
        const node = self.syntax_tree.node(node_id);
        return switch (node.tag) {
            .name => self.holeIndex(node.name()),
            .field_access => self.freeHoleMax(node.fieldAccess().receiver),
            .index_access => self.freeHoleMax(node.indexAccess().receiver),
            .slice_access => self.freeHoleMax(node.sliceAccess().receiver),
            .binary => maxHole(self.freeHoleMax(node.binary().lhs), self.freeHoleMax(node.binary().rhs)),
            .pipe => maxHole(self.freeHoleMax(node.pipe().input), self.freeHoleMax(node.pipe().step)),
            .unary => self.freeHoleMax(node.unary().operand),
            .optional => self.freeHoleMax(node.optionalInner()),
            .field, .inferred_field => self.freeHoleMax(node.field().value),
            .query => self.freeHoleMax(node.query(self.syntax_tree).table),
            .@"if" => blk: {
                var max: ?u32 = null;
                for (self.syntax_tree.extras(node_id)) |child| {
                    if (child == syntax.missing_node) continue;
                    max = maxHole(max, self.freeHoleMax(child));
                }
                break :blk max;
            },
            .string => blk: {
                var max: ?u32 = null;
                for (self.syntax_tree.extras(node_id)) |child| {
                    if (self.syntax_tree.nodeTag(child) == .span) continue;
                    if (self.isClosedSectionSite(child)) continue;
                    max = maxHole(max, self.freeHoleMax(child));
                }
                break :blk max;
            },
            .list => blk: {
                var max: ?u32 = null;
                for (self.syntax_tree.extras(node_id)) |child| {
                    if (self.syntax_tree.nodeTag(child) == .comment) continue;
                    if (self.isClosedSectionSite(child)) continue;
                    max = maxHole(max, self.freeHoleMax(child));
                }
                break :blk max;
            },
            .record => blk: {
                var max: ?u32 = null;
                for (self.syntax_tree.extras(node_id)) |child| {
                    const field_node = self.syntax_tree.node(child);
                    if (field_node.tag != .field) continue;
                    const value = field_node.field().value;
                    if (value == syntax.missing_node or self.isClosedSectionSite(value)) continue;
                    max = maxHole(max, self.freeHoleMax(value));
                }
                break :blk max;
            },
            .group => blk: {
                const children = self.syntax_tree.extras(node_id);
                if (children.len == 0) break :blk null;
                if (self.syntax_tree.nodeTag(children[0]) == .type_expr) {
                    break :blk if (children.len > 1) self.freeHoleMax(children[1]) else null;
                }
                var max = self.freeHoleMax(children[0]);
                for (children[1..]) |child| {
                    if (self.isClosedSectionSite(child)) continue;
                    max = maxHole(max, self.freeHoleMax(child));
                }
                break :blk max;
            },
            else => null,
        };
    }

    /// Lowers node_id, wrapping the result in a lambda over $0..$n when the subtree exposes
    /// free positional holes: the .field/$0 section sugar. Installed at every value position
    /// that can host a section: application arguments, binding values, and collection elements.
    fn lowerMaybeSection(self: *Builder, node_id: syntax.NodeId) Error!core.NodeId {
        // Inside a query spec a $ hole is the row element the verb binds, not a section site, so it
        // stays a bare name for check to resolve.
        if (self.in_query_spec) return self.lowerNode(node_id);
        // Inside a section body, unparenthesized non-selector holes belong to that enclosing
        // section; closed sites (`(...)`, `{...}`, `[...]`, `.field`) still host nested sections.
        if (self.in_section_body and !self.isClosedSectionSite(node_id)) {
            return self.lowerNode(node_id);
        }
        const prev_in_section = self.in_section_body;
        self.in_section_body = false;
        defer self.in_section_body = prev_in_section;
        const max = self.freeHoleMax(node_id);
        if (max) |index| {
            self.in_section_body = true;
            const body = try self.lowerNode(node_id);
            return self.buildSection(body, index, self.originForSyntaxNode(node_id));
        }
        return self.lowerNode(node_id);
    }

    fn buildSection(self: *Builder, body: core.NodeId, max_index: u32, origin: Atom) Error!core.NodeId {
        if (max_index >= max_section_arity) {
            try self.addDiagnostic(.arity_mismatch, origin);
            return self.core_tree.addNode(.{ .tag = .missing }, origin);
        }
        const handle = self.core_tree.extra.begin();
        defer handle.drop();
        var index: u32 = 0;
        while (index <= max_index) : (index += 1) {
            var buf: [16]u8 = undefined;
            const name = std.fmt.bufPrint(&buf, "${d}", .{index}) catch unreachable;
            const symbol = try self.symbols.intern(name);
            try handle.push(self.allocator, try self.bindNode(symbol, core.missing_node, origin));
        }
        const range = try handle.commit(self.allocator);
        return self.core_tree.addNode(.{
            .tag = .@"fn",
            .a = range.start,
            .b = max_index + 1,
            .c = body,
        }, origin);
    }
};

fn maxHole(a: ?u32, b: ?u32) ?u32 {
    if (a) |av| {
        if (b) |bv| return @max(av, bv);
        return av;
    }
    return b;
}

fn isFloatText(text: []const u8) bool {
    return std.mem.findAny(u8, text, ".eE") != null;
}

/// Whether `text` is a valid number-token literal in some form: the same temporal / decimal /
/// float / int cascade as lowerNumberLiteral, without building nodes.
fn numberTextValid(text: []const u8) bool {
    if (temporal_mod.classify(text)) |kind| {
        const parsed = switch (kind) {
            .date => temporal_mod.parseDate(text),
            .time => temporal_mod.parseTime(text),
            .timestamp => temporal_mod.parseTimestamp(text),
            .duration => temporal_mod.parseDuration(text),
        };
        _ = parsed catch return false;
        return true;
    }
    if (std.mem.findScalar(u8, text, '.') != null and
        std.mem.findAny(u8, text, "eE") == null)
    {
        _ = decimal_mod.parse(text) catch return false;
        return true;
    }
    if (isFloatText(text)) {
        _ = std.fmt.parseFloat(f64, text) catch return false;
        return true;
    }
    _ = std.fmt.parseInt(i64, text, 10) catch return false;
    return true;
}

/// Whether appending more characters could still turn an invalid number token into a valid
/// literal: i.e. the text is a proper prefix of one: `2024-` of a date, `1_` of an int, `2e`
/// of a float, `5m3` of a duration. Dead ends like `2abc` extend to nothing. Probes the real
/// literal parsers with canonical continuations (a digit field, date/time separators, a
/// duration unit), so the answer tracks the grammars by construction.
fn literalCouldExtend(text: []const u8) bool {
    const continuations = [_][]const u8{ "1", "-1", "1-1", ":1", "1:1", "s" };
    var buf: [64]u8 = undefined;
    if (text.len + 3 > buf.len) return false;
    for (continuations) |tail| {
        const candidate = std.mem.print(&buf, "{s}{s}", .{ text, tail }) catch return false;
        if (numberTextValid(candidate)) return true;
    }
    return false;
}

test "literalCouldExtend keeps prefixes and rejects dead ends" {
    const extendable = [_][]const u8{ "1_", "2e", "2e-", "2024-", "2024-1", "2024-01-", "2024-01-0", "10:", "10:30:", "2024-01-01T", "2024-01-01T10", "5m3" };
    for (extendable) |text| {
        try std.testing.expect(literalCouldExtend(text));
    }
    const dead = [_][]const u8{ "2abc", "2abc1", "1.2.3", "99999999999999999999" };
    for (dead) |text| {
        try std.testing.expect(!literalCouldExtend(text));
    }
}

/// A lone fn becomes a one-clause matcher when a column is unambiguously a value pattern:
/// a variant tag or a literal (neither can appear in a fn type). Names, :T name, and
/// records stay neutral so a fn type round-trips; a guard also forces matching.
fn paramNeedsMatch(tag: syntax.NodeTag) bool {
    return switch (tag) {
        .variant_pattern, .literal, .list_pattern => true,
        else => false,
    };
}
