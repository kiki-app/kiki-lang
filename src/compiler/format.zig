//! Canonical source formatter over `syntax.Tree`.
//! Re-derives indentation, normalizes spacing, aligns `=>` runs, and grids multi-line tables
//! while preserving author line breaks and emitting prose/examples verbatim.

const std = @import("std");

const syntax = @import("../ir/syntax.zig");
const sym = @import("../base/symbol.zig");
const identifier = @import("../base/identifier.zig");
const presentation_mod = @import("kiki_presentation");

const Tree = syntax.Tree;
const NodeId = syntax.NodeId;

/// A formatted region of the document: the canonical text for the source byte span [start, end).
/// The whitespace gaps between segments are not covered here: they are preserved from the source, so
/// a segment maps one-to-one to an editable unit (a prose/example node, one code cell, or a whole
/// => alignment run).
pub const Segment = struct { start: u32, end: u32, formatted: []const u8 };

pub fn formatSegments(
    allocator: std.mem.Allocator,
    tree: *const Tree,
    source: []const u8,
    out: *std.ArrayList(Segment),
) !void {
    var f: Formatter = .{ .allocator = allocator, .tree = tree, .source = source };
    try f.segments(out);
}

pub fn freeSegments(allocator: std.mem.Allocator, segs: *std.ArrayList(Segment)) void {
    for (segs.items) |seg| allocator.free(seg.formatted);
    segs.deinit(allocator);
}

pub fn formatDocument(
    allocator: std.mem.Allocator,
    tree: *const Tree,
    source: []const u8,
    writer: *std.Io.Writer,
) !void {
    var segs: std.ArrayList(Segment) = .empty;
    defer freeSegments(allocator, &segs);
    try formatSegments(allocator, tree, source, &segs);

    var pos: u32 = 0;
    for (segs.items) |seg| {
        try writer.writeAll(source[pos..seg.start]);
        try writer.writeAll(seg.formatted);
        pos = seg.end;
    }
    try writer.writeAll(source[pos..]);
}

const Buf = struct {
    allocator: std.mem.Allocator,
    list: std.ArrayList(u8) = .empty,

    fn str(self: *Buf, text: []const u8) !void {
        try self.list.appendSlice(self.allocator, text);
    }

    fn byte(self: *Buf, c: u8) !void {
        try self.list.append(self.allocator, c);
    }

    fn col(self: *const Buf) u32 {
        var i = self.list.items.len;
        while (i > 0 and self.list.items[i - 1] != '\n') i -= 1;
        return displayWidth(self.list.items[i..]);
    }

    fn lineIndent(self: *const Buf) u32 {
        var i = self.list.items.len;
        while (i > 0 and self.list.items[i - 1] != '\n') i -= 1;
        var indent: u32 = 0;
        while (i < self.list.items.len and self.list.items[i] == ' ') : (i += 1) indent += 1;
        return indent;
    }

    fn newlineTo(self: *Buf, target: u32) !void {
        try self.byte('\n');
        for (0..target) |_| try self.byte(' ');
    }
};

const Ctx = union(enum) {
    top,
    tight,
    postfix,
    optional_inner,
    infix_lhs: u8,
    infix_rhs: u8,
    /// Non-last `if` arm body; payload is true when the next `if`/`else` sits on the same line.
    if_arm: bool,
};

/// Whether the current expression sits right before a closer (`)`) or line end, so a trailing
/// prose argument (`f ~ text` / `f ~\n  ...`) can omit redundant parens safely.
const Tail = enum {
    none,
    enclosed,
    line_end,
};

const max_align_lhs: u32 = 80;

const Formatter = struct {
    allocator: std.mem.Allocator,
    tree: *const Tree,
    source: []const u8,
    in_type: bool = false,
    layout_col: u32 = 2,

    fn segments(self: *Formatter, out_segs: *std.ArrayList(Segment)) !void {
        const children = self.tree.extras(self.tree.root);
        var i: usize = 0;
        while (i < children.len) {
            if (self.tree.nodeTag(children[i]) == .context_set) {
                const s = self.tree.nodeStart(children[i]);
                const e = self.tree.nodeEnd(children[i]);
                const patch = self.tree.node(children[i]).contextSet();
                var buf: Buf = .{ .allocator = self.allocator };
                errdefer buf.list.deinit(self.allocator);
                const can_format = !self.tree.hasErrorInRange(s, e) and self.spanTailClean(patch, children[i]) and self.supported(patch);
                var seg_end = e;
                if (can_format) {
                    try buf.str("> set ");
                    const patch_start = self.tree.nodeStart(patch);
                    if (patch_start < self.source.len and self.source[patch_start] == '{') {
                        try self.renderRecord(&buf, patch, 2);
                        seg_end = self.extendTrailingSpaces(e);
                    } else if (self.tree.extras(patch).len == 1) {
                        try self.renderField(&buf, self.tree.extras(patch)[0], 2);
                        seg_end = self.extendTrailingSpaces(e);
                    } else {
                        buf.list.clearRetainingCapacity();
                        try self.verbatim(&buf, s, e);
                    }
                } else {
                    try self.verbatim(&buf, s, e);
                }
                try self.pushSegment(out_segs, s, seg_end, try buf.list.toOwnedSlice(self.allocator));
                i += 1;
                continue;
            }
            if (self.tree.nodeTag(children[i]) != .block) {
                const s = self.tree.nodeStart(children[i]);
                const e = self.tree.nodeEnd(children[i]);
                try self.pushSegment(out_segs, s, e, try self.ownedVerbatim(s, e));
                i += 1;
                continue;
            }
            if (try self.alignableWidth(children[i])) |first_width| {
                var width = first_width;
                var j = i;
                while (j + 1 < children.len and
                    self.tree.nodeTag(children[j + 1]) == .block and
                    newlineCount(self.source[self.tree.nodeEnd(children[j])..self.tree.nodeStart(children[j + 1])]) < 2)
                {
                    const next_width = (try self.alignableWidth(children[j + 1])) orelse break;
                    width = @max(width, next_width);
                    j += 1;
                }
                var buf: Buf = .{ .allocator = self.allocator };
                errdefer buf.list.deinit(self.allocator);
                var k = i;
                while (k <= j) : (k += 1) {
                    if (k > i) {
                        try self.verbatim(&buf, self.tree.nodeEnd(children[k - 1]), self.tree.nodeStart(children[k]));
                    }
                    try self.renderAligned(&buf, children[k], width);
                }
                const run_end = self.extendTrailingSpaces(self.tree.nodeEnd(children[j]));
                try self.pushSegment(out_segs, self.tree.nodeStart(children[i]), run_end, try buf.list.toOwnedSlice(self.allocator));
                i = j + 1;
            } else {
                var buf: Buf = .{ .allocator = self.allocator };
                errdefer buf.list.deinit(self.allocator);
                const s = self.tree.nodeStart(children[i]);
                const e = self.tree.nodeEnd(children[i]);
                var seg_end = e;
                if (!self.tree.hasErrorInRange(s, e) and self.blockFullyCovered(children[i]) and self.supportedBlock(children[i])) {
                    try buf.str("> ");
                    try self.renderWithTail(&buf, self.blockExpr(children[i]), .top, 2, .line_end);
                    seg_end = self.extendTrailingSpaces(e);
                } else {
                    try self.verbatim(&buf, s, e);
                }
                try self.pushSegment(out_segs, s, seg_end, try buf.list.toOwnedSlice(self.allocator));
                i += 1;
            }
        }
    }

    fn extendTrailingSpaces(self: *Formatter, end: u32) u32 {
        var i = end;
        while (i < self.source.len and (self.source[i] == ' ' or self.source[i] == '\t')) : (i += 1) {}
        return if (i == self.source.len or self.source[i] == '\n') i else end;
    }

    fn supportedBlock(self: *Formatter, block: NodeId) bool {
        const expr = self.blockExpr(block);
        if (self.tree.nodeTag(expr) == .comment) return true;
        return self.supported(expr);
    }

    fn pushSegment(self: *Formatter, out_segs: *std.ArrayList(Segment), start: u32, end: u32, text: []u8) !void {
        errdefer self.allocator.free(text);
        try out_segs.append(self.allocator, .{ .start = start, .end = end, .formatted = text });
    }

    fn ownedVerbatim(self: *Formatter, from: u32, to: u32) ![]u8 {
        var buf: Buf = .{ .allocator = self.allocator };
        errdefer buf.list.deinit(self.allocator);
        try self.verbatim(&buf, from, to);
        return buf.list.toOwnedSlice(self.allocator);
    }

    /// The pad width of a single-line, fully-supported `=>` test/expect cell that is compact
    /// enough to join an alignment run (outliers above `max_align_lhs` stay single-spaced so
    /// one long assertion does not push short neighbors across the page).
    fn alignableWidth(self: *Formatter, block: NodeId) std.mem.Allocator.Error!?u32 {
        const s = self.tree.nodeStart(block);
        const e = self.tree.nodeEnd(block);
        if (self.tree.hasErrorInRange(s, e)) return null;
        if (!self.blockFullyCovered(block)) return null;
        const expr = self.blockExpr(block);
        if (!self.singleLine(expr)) return null;
        const lhs = self.alignLhs(expr) orelse return null;
        if (!self.supported(expr)) return null;
        var tmp: Buf = .{ .allocator = self.allocator };
        defer tmp.list.deinit(self.allocator);
        try self.render(&tmp, lhs, .{ .infix_lhs = syntax.Precedence.pipe }, 2);
        const w = tmp.col();
        return if (w <= max_align_lhs) w else null;
    }

    fn renderAligned(self: *Formatter, out: *Buf, block: NodeId, width: u32) !void {
        const expr = self.blockExpr(block);
        try out.str("> ");
        var lhs_buf: Buf = .{ .allocator = self.allocator };
        defer lhs_buf.list.deinit(self.allocator);
        try self.render(&lhs_buf, self.alignLhs(expr).?, .{ .infix_lhs = syntax.Precedence.pipe }, 2);
        try out.str(lhs_buf.list.items);
        for (lhs_buf.col()..width) |_| try out.byte(' ');
        try out.str(" => ");
        try self.renderTestRhs(out, expr);
    }

    fn blockExpr(self: *Formatter, block: NodeId) NodeId {
        const children = self.tree.extras(block);
        return if (children.len == 0) syntax.missing_node else children[0];
    }

    fn blockFullyCovered(self: *Formatter, block: NodeId) bool {
        if (self.tree.extras(block).len == 0) return false;
        return self.spanTailClean(self.blockExpr(block), block);
    }

    fn spanTailClean(self: *Formatter, inner: NodeId, outer: NodeId) bool {
        const inner_end = self.tree.nodeEnd(inner);
        const outer_end = self.tree.nodeEnd(outer);
        if (inner_end > outer_end or outer_end > self.source.len) return false;
        const tail = self.source[inner_end..outer_end];
        return std.mem.trim(u8, tail, " \t\r\n)]}").len == 0;
    }

    fn singleLine(self: *Formatter, node: NodeId) bool {
        const span = self.tree.nodeSpan(node);
        if (span.end() > self.source.len) return false;
        return newlineCount(self.source[span.start..span.end()]) == 0;
    }

    fn alignLhs(self: *Formatter, expr: NodeId) ?NodeId {
        const node = self.tree.node(expr);
        return switch (node.tag) {
            .expect_value => node.expectValue().got,
            .expect_error => node.expectError().got,
            .expect_effect => node.expectEffect().got,
            else => null,
        };
    }

    fn renderTestRhs(self: *Formatter, out: *Buf, expr: NodeId) !void {
        const node = self.tree.node(expr);
        switch (node.tag) {
            .expect_value => try self.renderInfix1Value(out, node.expectValue().expected, 2),
            .expect_error => {
                try out.str("error ");
                try out.str(self.tree.symbols.name(node.expectError().code));
            },
            .expect_effect => {
                try out.byte('!');
                try out.str(self.tree.symbols.name(node.expectEffect().effect));
            },
            else => unreachable,
        }
    }

    /// Renders an operand parsed by `parseInfix(1, true)` (expect RHS, `return` value):
    /// expressions that start with `parsePrimary` (`fn`, `if`, `do`, `pipe`, ...) stay bare,
    /// while looser statement/expect forms keep parentheses.
    fn renderInfix1Value(self: *Formatter, out: *Buf, id: NodeId, base: u32) !void {
        const wrap = switch (self.tree.nodeTag(id)) {
            .expect_value, .expect_error, .expect_effect, .binding, .scope, .@"export" => true,
            else => false,
        };
        if (wrap) try out.byte('(');
        try self.render(out, id, .top, base);
        if (wrap) try out.byte(')');
    }

    fn verbatim(self: *Formatter, out: *Buf, from: u32, to: u32) !void {
        var line_start = from;
        var i = from;
        while (i < to) : (i += 1) {
            if (self.source[i] == '\n') {
                try out.str(std.mem.trimEnd(u8, self.source[line_start..i], " \t"));
                try out.byte('\n');
                line_start = i + 1;
            }
        }
        try out.str(std.mem.trimEnd(u8, self.source[line_start..to], " \t"));
    }

    fn gapNewline(self: *Formatter, from: u32, to: u32) bool {
        if (from >= to or to > self.source.len) return false;
        return newlineCount(self.source[from..to]) > 0;
    }

    fn delimitedCloseAt(self: *Formatter, id: NodeId, close_byte: u8) u32 {
        const start = self.tree.nodeStart(id);
        const end = self.tree.nodeEnd(id);
        if (end > start and end <= self.source.len and self.source[end - 1] == close_byte) return end - 1;
        return end;
    }

    fn render(self: *Formatter, out: *Buf, id: NodeId, ctx: Ctx, base: u32) std.mem.Allocator.Error!void {
        try self.renderWithTail(out, id, ctx, base, .none);
    }

    fn renderWithTail(self: *Formatter, out: *Buf, id: NodeId, ctx: Ctx, base: u32, tail: Tail) std.mem.Allocator.Error!void {
        const node = self.tree.node(id);
        const paren = self.needsParens(id, ctx);
        if (paren) try out.byte('(');
        try self.renderInner(out, id, node, base, if (paren) .enclosed else tail);
        if (paren) {
            if (self.needsNewlineBeforeCloseParen(id)) try out.newlineTo(base);
            try out.byte(')');
        }
    }

    fn needsNewlineBeforeCloseParen(self: *Formatter, id: NodeId) bool {
        const node = self.tree.node(id);
        return switch (node.tag) {
            .comment => true,
            .prose => node.c != 0,
            .scope => blk: {
                const items = self.tree.extras(id);
                break :blk items.len > 0 and self.needsNewlineBeforeCloseParen(items[items.len - 1]);
            },
            .do => self.needsNewlineBeforeCloseParen(node.do()),
            else => false,
        };
    }

    /// Leftmost source byte of an expression (for piped queries, pipes, and chained postfix
    /// accesses, the receiver/input can start earlier than the outer node's own span).
    fn leftmostStart(self: *Formatter, id: NodeId) u32 {
        var cur = id;
        while (true) {
            const node = self.tree.node(cur);
            switch (node.tag) {
                .query => {
                    const q = node.query(self.tree);
                    if (self.tree.nodeStart(q.table) < self.tree.nodeStart(cur)) {
                        cur = q.table;
                        continue;
                    }
                },
                .pipe => {
                    cur = node.pipe().input;
                    continue;
                },
                .binary => {
                    cur = node.binary().lhs;
                    continue;
                },
                .field_access => {
                    const receiver = node.fieldAccess().receiver;
                    if (!self.isHole(receiver)) {
                        cur = receiver;
                        continue;
                    }
                },
                .index_access => {
                    const receiver = node.indexAccess().receiver;
                    if (!self.isHole(receiver)) {
                        cur = receiver;
                        continue;
                    }
                },
                .slice_access => {
                    cur = node.sliceAccess().receiver;
                    continue;
                },
                .optional => {
                    cur = node.optionalInner();
                    continue;
                },
                .group => {
                    const items = self.tree.extras(cur);
                    if (items.len > 0) {
                        cur = items[0];
                        continue;
                    }
                },
                .prose => {
                    // `.prose` spans its body text (on the next line for block prose `~\n  ...`),
                    // so step back to the `~` sigil itself when checking leading line breaks.
                    var pos = @min(self.tree.nodeStart(cur), @as(u32, @intCast(self.source.len)));
                    while (pos > 0) {
                        pos -= 1;
                        if (self.source[pos] == '~') return pos;
                    }
                },
                else => {},
            }
            return self.tree.nodeStart(cur);
        }
    }

    fn renderInner(self: *Formatter, out: *Buf, id: NodeId, node: syntax.Node, base: u32, tail: Tail) std.mem.Allocator.Error!void {
        switch (node.tag) {
            .name => {
                const text = self.tree.nodeText(self.source, id);
                if (text.len == 0) try out.str(self.tree.symbols.name(node.name())) else try out.str(text);
            },
            .literal => try out.str(self.tree.nodeText(self.source, id)),
            .variant => {
                try out.byte('\'');
                try out.str(self.tree.symbols.name(node.variant()));
            },
            .binary => {
                const bin = node.binary();
                const p = bin.op.precedence();
                const lhs_is_pipe_in_or = (bin.op == .@"or" or bin.op == .or_else) and
                    (self.tree.nodeTag(bin.lhs) == .pipe or self.tree.nodeTag(bin.lhs) == .query);
                const lhs_ctx: Ctx = if (lhs_is_pipe_in_or)
                    .{ .infix_rhs = p }
                else if (bin.op.rightAssociative())
                    .{ .infix_rhs = p }
                else
                    .{ .infix_lhs = p };
                const rhs_ctx: Ctx = if (bin.op.rightAssociative())
                    .{ .infix_lhs = p }
                else
                    .{ .infix_rhs = p };
                try self.render(out, bin.lhs, lhs_ctx, base);
                const lhs_end = self.tree.nodeEnd(bin.lhs);
                const rhs_start = self.leftmostStart(bin.rhs);
                const op_text = bin.op.text();
                if (self.gapNewline(lhs_end, rhs_start)) {
                    const gap = self.source[lhs_end..rhs_start];
                    const nl_pos = std.mem.indexOfScalar(u8, gap, '\n').?;
                    const op_pos = std.mem.indexOf(u8, gap, op_text);
                    const cont_col = base + 2;
                    if (op_pos != null and nl_pos < op_pos.?) {
                        try out.newlineTo(cont_col);
                        try out.str(op_text);
                        try out.byte(' ');
                    } else {
                        try out.byte(' ');
                        try out.str(op_text);
                        try out.newlineTo(cont_col);
                    }
                } else {
                    try out.byte(' ');
                    try out.str(op_text);
                    try out.byte(' ');
                }
                try self.renderWithTail(out, bin.rhs, rhs_ctx, base, tail);
            },
            .pipe => {
                const pp = node.pipe();
                try self.render(out, pp.input, .{ .infix_lhs = 1 }, base);
                if (self.gapNewline(self.tree.nodeEnd(pp.input), self.leftmostStart(pp.step))) {
                    try out.newlineTo(base + 2);
                    try out.str("|> ");
                } else {
                    try out.str(" |> ");
                }
                const step_is_clauses = self.isBareClauseChain(pp.step);
                const step_ctx: Ctx = if (step_is_clauses)
                    .top
                else if (self.tree.nodeTag(pp.step) == .group and self.tree.node(pp.step).groupParenthesized())
                    .tight
                else
                    .{ .infix_rhs = 1 };
                try self.renderWithTail(out, pp.step, step_ctx, base, tail);
            },
            .unary => {
                const pre = node.unary();
                if (pre.op == .not) {
                    try out.str("not ");
                } else {
                    try out.str(pre.op.text());
                }
                try self.render(out, pre.operand, .tight, base);
            },
            .type_of => {
                try out.str("type-of ");
                try self.render(out, node.typeOf(), .tight, base);
            },
            .optional => {
                try self.render(out, node.optionalInner(), .optional_inner, base);
                try out.byte('?');
            },
            .type_expr => {
                try out.byte(':');
                const prev = self.in_type;
                self.in_type = true;
                defer self.in_type = prev;
                try self.renderTypeOperand(out, node.typeExpr(), base);
            },
            .bind_pattern => {
                const bp = node.bindPattern();
                try out.byte(':');
                {
                    const prev = self.in_type;
                    self.in_type = true;
                    defer self.in_type = prev;
                    try self.renderTypeOperand(out, bp.ty, base);
                }
                if (bp.name != 0) {
                    try out.byte(' ');
                    try self.writeName(out, bp.name);
                } else if (bp.explicit_wildcard) {
                    try out.str(" _");
                }
            },
            .typed_pattern => {
                const tp = node.typedPattern();
                try out.byte(':');
                {
                    const prev = self.in_type;
                    self.in_type = true;
                    defer self.in_type = prev;
                    try self.renderTypeOperand(out, tp.ty, base);
                }
                try out.byte(' ');
                try self.renderPatternChild(out, tp.pattern, base);
            },
            .field_access => {
                const fa = node.fieldAccess();
                if (!self.isHole(fa.receiver)) try self.render(out, fa.receiver, .postfix, base);
                try out.byte('.');
                try self.writeName(out, fa.member);
            },
            .index_access => {
                const ia = node.indexAccess();
                if (!self.isHole(ia.receiver)) try self.render(out, ia.receiver, .postfix, base);
                try out.byte('.');
                try out.str(self.tree.tokenText(self.source, ia.index_token));
            },
            .slice_access => {
                const sa = node.sliceAccess();
                try self.render(out, sa.receiver, .postfix, base);
                try out.byte('.');
                try out.str(self.tree.tokenText(self.source, sa.start_token));
                try out.str("..");
                if (sa.end_token != 0) try out.str(self.tree.tokenText(self.source, sa.end_token));
            },
            .group => try self.renderGroup(out, id, base, tail),
            .@"fn" => try self.renderFn(out, id, base, null, tail),
            .type_lambda => {
                const tl = node.typeLambda(self.tree);
                try out.str("type");
                for (tl.params) |param| {
                    try out.byte(' ');
                    try self.render(out, param, .tight, base);
                }
                try out.str(" -> ");
                try self.render(out, tl.body, .top, base);
            },
            .@"if" => try self.renderIf(out, id, base, out.col(), tail),
            .@"return" => {
                try out.str("return ");
                try self.renderInfix1Value(out, node.returnValue(), base);
            },
            .handle => try self.renderHandle(out, id, base),
            .context_with => try self.renderContextWith(out, id, base, tail),
            .scope => try self.renderScope(out, id, base, tail),
            .do => try self.renderDo(out, id, base, tail),
            .string => {
                try out.byte('"');
                for (self.tree.extras(id)) |child| {
                    const child_node = self.tree.node(child);
                    if (child_node.tag == .literal and child_node.literalKind() == .gap) {
                        try out.str(self.tree.nodeText(self.source, child));
                    } else {
                        try out.str("\\(");
                        try self.renderWithTail(out, child, .top, base, .enclosed);
                        try out.byte(')');
                    }
                }
                try out.byte('"');
            },
            .prose => {
                try out.byte('~');
                const pieces = self.tree.extras(id);
                if (node.c != 0) {
                    // Block prose (`~\n  ...`): the parser strips `blockBodyColumn` (the enclosing
                    // layout column), so re-indenting at `layout_col` preserves the exact text and
                    // stays idempotent.
                    if (pieces.len > 0) {
                        const body_col = self.layout_col;
                        try out.newlineTo(body_col);
                        for (pieces, 0..) |child, pi| {
                            if (self.tree.nodeTag(child) == .span) {
                                const text = self.tree.nodeText(self.source, child);
                                if (std.mem.eql(u8, text, "\n")) {
                                    const next_is_break = pi + 1 < pieces.len and
                                        self.tree.nodeTag(pieces[pi + 1]) == .span and
                                        std.mem.eql(u8, self.tree.nodeText(self.source, pieces[pi + 1]), "\n");
                                    if (next_is_break) {
                                        try out.byte('\n');
                                    } else {
                                        try out.newlineTo(body_col);
                                    }
                                } else {
                                    try out.str(text);
                                }
                            } else {
                                try out.str("\\(");
                                try self.renderWithTail(out, self.tree.node(child).a, .top, body_col, .enclosed);
                                try out.byte(')');
                            }
                        }
                        // `parseBlockProse` advances `body_end` over trailing blank lines before
                        // the next top-level block; preserve them so paragraph separation survives.
                        const last_end = self.tree.nodeEnd(pieces[pieces.len - 1]);
                        const node_end = self.tree.nodeEnd(id);
                        if (last_end < node_end and node_end <= self.source.len) {
                            const trailing = newlineCount(self.source[last_end..node_end]);
                            for (0..trailing) |_| try out.byte('\n');
                        }
                    }
                } else {
                    if (pieces.len > 0) try out.byte(' ');
                    for (pieces) |child| {
                        if (self.tree.nodeTag(child) == .span) {
                            try out.str(self.tree.nodeText(self.source, child));
                        } else {
                            try out.str("\\(");
                            try self.renderWithTail(out, self.tree.node(child).a, .top, base, .enclosed);
                            try out.byte(')');
                        }
                    }
                }
            },
            .one_of => {
                const parts = node.table(self.tree);
                try out.str("one-of");
                const variant_col = @max(base, out.lineIndent()) + 2;
                var prev_end = self.tree.nodeStart(id) + 6;
                for (parts.columns) |col_id| {
                    if (self.gapNewline(prev_end, self.tree.nodeStart(col_id))) {
                        try out.newlineTo(variant_col);
                    } else {
                        try out.byte(' ');
                    }
                    const col = self.tree.node(col_id).column();
                    try self.writeName(out, col.name);
                    if (col.annotation != syntax.missing_node) {
                        try out.str(" = ");
                        try self.render(out, col.annotation, .tight, variant_col);
                    }
                    prev_end = self.tree.nodeEnd(col_id);
                }
                if (node.rowTail() != syntax.missing_node) {
                    if (self.gapNewline(prev_end, self.tree.nodeStart(node.rowTail()))) {
                        try out.newlineTo(variant_col);
                        try out.str("| ");
                    } else {
                        try out.str(" | ");
                    }
                    try self.render(out, node.rowTail(), .tight, variant_col);
                }
            },
            .binding => {
                const b = node.binding();
                try self.render(out, b.name, .top, base);
                const val_start = self.leftmostStart(b.value);
                if (self.gapNewline(self.tree.nodeEnd(b.name), val_start)) {
                    try out.str(" =");
                    const val_col = base + 2;
                    try out.newlineTo(val_col);
                    try self.renderWithTail(out, b.value, .top, val_col, tail);
                } else {
                    try out.str(" = ");
                    try self.renderWithTail(out, b.value, .top, base, tail);
                }
            },
            .@"export" => {
                try out.str("export ");
                try self.renderWithTail(out, node.@"export"(), .top, base, tail);
            },
            .import => {
                try out.str("import ");
                try self.render(out, node.import(), .top, base);
            },
            .list => {
                try self.renderList(out, id, base);
            },
            .comment => try self.renderComment(out, id),
            .record => try self.renderRecord(out, id, base),
            .field, .drop_field, .inferred_field => try self.renderField(out, id, base),
            .reshape_spread => {
                try self.writeName(out, node.a);
                try out.str("..");
            },
            .reshape_unpivot => {
                try self.writeName(out, node.a);
                try out.str(" = ");
                try self.render(out, node.b, .tight, base);
                try out.byte(' ');
                try self.writeName(out, node.c);
            },
            .table => try self.renderTable(out, id, base),
            .expect_value => {
                try self.render(out, node.expectValue().got, .{ .infix_lhs = syntax.Precedence.pipe }, base);
                try out.str(" => ");
                try self.renderTestRhs(out, id);
            },
            .expect_error => {
                try self.render(out, node.expectError().got, .{ .infix_lhs = syntax.Precedence.pipe }, base);
                try out.str(" => ");
                try self.renderTestRhs(out, id);
            },
            .expect_effect => {
                try self.render(out, node.expectEffect().got, .{ .infix_lhs = syntax.Precedence.pipe }, base);
                try out.str(" => ");
                try self.renderTestRhs(out, id);
            },
            .variant_pattern => {
                const vp = node.variantPattern();
                try out.byte('\'');
                try out.str(self.tree.symbols.name(vp.tag));
                if (vp.payload != syntax.missing_node) {
                    try out.byte(' ');
                    try self.renderPatternChild(out, vp.payload, base);
                }
            },
            .list_pattern => try self.renderListPattern(out, id, base),
            .query => try self.renderQuery(out, id, base),
            else => try self.verbatim(out, self.tree.nodeStart(id), self.tree.nodeEnd(id)),
        }
    }

    fn renderGroup(self: *Formatter, out: *Buf, id: NodeId, base: u32, tail: Tail) !void {
        const children = self.tree.extras(id);
        if (children.len == 0) {
            try out.str("()");
            return;
        }
        if (self.isClauseChain(children)) {
            const clause_col = out.col();
            const arrow_col: ?u32 = if (self.clauseChainHasNewline(children))
                try self.fnArrowColumn(children, clause_col, base)
            else
                null;
            for (children, 0..) |child, i| {
                if (i > 0) {
                    const gap_from = self.tree.nodeEnd(children[i - 1]);
                    if (self.gapNewline(gap_from, self.tree.nodeStart(child))) {
                        try out.newlineTo(clause_col);
                    } else {
                        try out.byte(' ');
                    }
                }
                const is_last = i + 1 == children.len;
                try self.renderFn(out, child, base, arrow_col, if (is_last) tail else .none);
            }
            return;
        }
        const arg_col = @max(base, out.lineIndent()) + 2;
        for (children, 0..) |child, i| {
            const child_node = self.tree.node(child);
            const bare_prose = i + 1 == children.len and children.len >= 2 and child_node.tag == .prose and
                ((child_node.c == 0 and tail != .none) or (child_node.c != 0 and tail == .line_end));
            const child_ctx: Ctx = if (bare_prose) .top else .tight;
            if (i > 0) {
                if (self.gapNewline(self.tree.nodeEnd(children[i - 1]), self.leftmostStart(child))) {
                    try out.newlineTo(arg_col);
                    try self.renderWithTail(out, child, child_ctx, arg_col, if (bare_prose) tail else .none);
                    continue;
                }
                try out.byte(' ');
            }
            try self.renderWithTail(out, child, child_ctx, base, if (bare_prose) tail else .none);
        }
    }

    fn isClauseChain(self: *Formatter, children: []const NodeId) bool {
        if (children.len < 2) return false;
        for (children) |child| {
            if (self.tree.nodeTag(child) != .@"fn") return false;
        }
        return true;
    }

    fn isBareClauseChain(self: *Formatter, id: NodeId) bool {
        return self.tree.nodeTag(id) == .group and
            !self.tree.node(id).groupParenthesized() and
            self.isClauseChain(self.tree.extras(id));
    }

    fn clauseChainHasNewline(self: *Formatter, children: []const NodeId) bool {
        var i: usize = 1;
        while (i < children.len) : (i += 1) {
            if (self.gapNewline(self.tree.nodeEnd(children[i - 1]), self.tree.nodeStart(children[i]))) return true;
        }
        return false;
    }

    fn fnArrowColumn(self: *Formatter, children: []const NodeId, clause_col: u32, base: u32) !?u32 {
        var width: u32 = 0;
        var inline_count: usize = 0;
        for (children) |child| {
            const f = self.tree.node(child).func(self.tree);
            if (self.bodyBreaks(f.body, self.tree.nodeStart(child))) continue;
            var tmp: Buf = .{ .allocator = self.allocator };
            defer tmp.list.deinit(self.allocator);
            try self.renderFnHead(&tmp, child, base);
            width = @max(width, tmp.col());
            inline_count += 1;
        }
        return if (inline_count >= 2) clause_col + width else null;
    }

    fn renderFn(self: *Formatter, out: *Buf, id: NodeId, base: u32, arrow_col: ?u32, tail: Tail) !void {
        const f = self.tree.node(id).func(self.tree);
        const breaks = self.bodyBreaks(f.body, self.tree.nodeStart(id));
        try self.renderFnHead(out, id, base);
        try self.renderArrow(out, if (breaks) null else arrow_col);
        try self.renderBodyCtx(out, f.body, self.tree.nodeStart(id), base, .top, tail);
    }

    fn renderFnHead(self: *Formatter, out: *Buf, id: NodeId, base: u32) !void {
        const node = self.tree.node(id);
        const f = node.func(self.tree);
        try out.str("fn");
        for (f.params, 0..) |param, i| {
            try out.byte(' ');
            const has_next = i + 1 < f.params.len;
            const pnode = self.tree.node(param);
            const wrap_ambiguous = has_next and switch (pnode.tag) {
                .variant_pattern => pnode.variantPattern().payload == syntax.missing_node,
                .bind_pattern => blk: {
                    const bp = pnode.bindPattern();
                    break :blk bp.name == 0 and !bp.explicit_wildcard;
                },
                .typed_pattern => blk: {
                    const inner = self.tree.node(pnode.typedPattern().pattern);
                    break :blk inner.tag == .variant_pattern and inner.variantPattern().payload == syntax.missing_node;
                },
                else => false,
            };
            if (wrap_ambiguous) {
                try out.byte('(');
                try self.render(out, param, .top, base);
                try out.byte(')');
            } else {
                try self.renderTypeOperand(out, param, base);
            }
        }
        if (f.guard != syntax.missing_node) {
            try out.str(" if ");
            try self.render(out, f.guard, .top, base);
        }
    }

    fn renderIf(self: *Formatter, out: *Buf, id: NodeId, base: u32, clause_col: u32, tail: Tail) !void {
        const children = self.tree.extras(id);
        const arrow_col: ?u32 = if (!self.singleLine(id)) try self.ifArrowColumn(id, children, clause_col, base) else null;
        var k: usize = 0;
        while (k < children.len) : (k += 2) {
            const floor = if (k > 0) self.tree.nodeEnd(children[k - 1]) else self.tree.nodeStart(id);
            if (k > 0) {
                const clause_start = if (children[k] == syntax.missing_node)
                    self.bodyArrowGap(children[k + 1], floor)
                else
                    self.tree.nodeStart(children[k]);
                if (self.gapNewline(floor, clause_start)) {
                    try out.newlineTo(clause_col);
                } else {
                    try out.byte(' ');
                }
            }
            const body_floor = if (children[k] != syntax.missing_node) self.tree.nodeEnd(children[k]) else floor;
            const breaks = self.bodyBreaks(children[k + 1], body_floor);
            try self.renderIfHead(out, children[k], base);
            try self.renderArrow(out, if (breaks) null else arrow_col);
            const last = k + 2 >= children.len;
            const next_same_line = if (last) false else blk: {
                const next_floor = self.tree.nodeEnd(children[k + 1]);
                const next_start = if (children[k + 2] == syntax.missing_node)
                    self.bodyArrowGap(children[k + 3], next_floor)
                else
                    self.tree.nodeStart(children[k + 2]);
                break :blk !self.gapNewline(next_floor, next_start);
            };
            const arm_ctx: Ctx = if (last) .top else .{ .if_arm = next_same_line };
            const arm_tail: Tail = if (last) tail else if (next_same_line) .none else .line_end;
            try self.renderBodyCtx(out, children[k + 1], body_floor, clause_col, arm_ctx, arm_tail);
        }
    }

    fn ifArrowColumn(self: *Formatter, id: NodeId, children: []const NodeId, clause_col: u32, base: u32) !?u32 {
        var width: u32 = 0;
        var inline_count: usize = 0;
        var k: usize = 0;
        while (k < children.len) : (k += 2) {
            const floor = if (k > 0) self.tree.nodeEnd(children[k - 1]) else self.tree.nodeStart(id);
            const body_floor = if (children[k] != syntax.missing_node) self.tree.nodeEnd(children[k]) else floor;
            if (self.bodyBreaks(children[k + 1], body_floor)) continue;
            var tmp: Buf = .{ .allocator = self.allocator };
            defer tmp.list.deinit(self.allocator);
            try self.renderIfHead(&tmp, children[k], base);
            width = @max(width, tmp.col());
            inline_count += 1;
        }
        return if (inline_count >= 2) clause_col + width else null;
    }

    fn renderIfHead(self: *Formatter, out: *Buf, condition: NodeId, base: u32) !void {
        if (condition == syntax.missing_node) {
            try out.str("else");
        } else {
            try out.str("if ");
            try self.render(out, condition, .top, base);
        }
    }

    fn renderArrow(self: *Formatter, out: *Buf, arrow_col: ?u32) !void {
        _ = self;
        // A clause head can render wider than the memoized alignment column (the widths are
        // measured from column zero, the heads render mid-line); alignment is best-effort,
        // never an overflow.
        const target = arrow_col orelse out.col();
        if (target > out.col()) {
            for (out.col()..target) |_| try out.byte(' ');
        }
        try out.str(" ->");
    }

    /// A -> body: inline after one space, or broken onto fresh lines at base + 2.
    fn renderBody(self: *Formatter, out: *Buf, body: NodeId, floor: u32, base: u32) !void {
        try self.renderBodyCtx(out, body, floor, base, .top, .none);
    }

    fn bodyBreaks(self: *Formatter, body: NodeId, floor: u32) bool {
        const body_start = self.leftmostStart(body);
        const arrow_end = self.bodyArrowGap(body, floor);
        return self.gapNewline(arrow_end, body_start) or self.multilineDo(body);
    }

    fn renderBodyCtx(self: *Formatter, out: *Buf, body: NodeId, floor: u32, base: u32, ctx: Ctx, tail: Tail) !void {
        if (self.bodyBreaks(body, floor)) {
            const prev_layout = self.layout_col;
            self.layout_col = base + 2;
            defer self.layout_col = prev_layout;
            try out.newlineTo(base + 2);
            try self.renderWithTail(out, body, ctx, base + 2, tail);
        } else {
            try out.byte(' ');
            try self.renderWithTail(out, body, ctx, base, tail);
        }
    }

    fn multilineDo(self: *Formatter, id: NodeId) bool {
        const node = self.tree.node(id);
        return node.tag == .do and self.gapNewline(self.tree.nodeStart(id) + 2, self.leftmostStart(node.do()));
    }

    fn bodyArrowGap(self: *Formatter, body: NodeId, floor: u32) u32 {
        const start = @min(self.leftmostStart(body), @as(u32, @intCast(self.source.len)));
        const min_pos = @min(floor, start);
        var i = start;
        while (i > min_pos) : (i -= 1) {
            if (self.source[i - 1] == '>' and i >= min_pos + 2 and self.source[i - 2] == '-') return i;
        }
        return start;
    }

    fn renderHandle(self: *Formatter, out: *Buf, id: NodeId, base: u32) !void {
        const node = self.tree.node(id);
        const parts = node.handle(self.tree);
        const handle_col = out.col();
        try out.str("handle");
        const node_start = self.tree.nodeStart(id);
        const clause_start = self.handleClauseStart(node_start, parts.body);
        if (clause_start) |cs| {
            if (self.gapNewline(node_start + 6, cs)) {
                try out.newlineTo(handle_col + 2);
            } else {
                try out.byte(' ');
            }
        }
        if (parts.tag != 0) {
            try out.byte('!');
            try out.str(self.tree.symbols.name(parts.tag));
        }
        if (parts.param != 0) {
            try out.byte(' ');
            try out.str(self.tree.symbols.name(parts.param));
        }
        try out.str(" ->");
        try self.renderBody(out, parts.body, node_start, base);
    }

    fn handleClauseStart(self: *Formatter, handle_start: u32, body: NodeId) ?u32 {
        const limit = @min(self.tree.nodeStart(body), @as(u32, @intCast(self.source.len)));
        var i = handle_start + 6;
        while (i < limit) : (i += 1) {
            switch (self.source[i]) {
                ' ', '\t', '\r', '\n' => {},
                else => return i,
            }
        }
        return limit;
    }

    fn renderContextWith(self: *Formatter, out: *Buf, id: NodeId, base: u32, tail: Tail) !void {
        const node = self.tree.node(id);
        const cw = node.contextWith();
        const with_col = out.col();
        try out.str("with ");
        const patch_start = self.tree.nodeStart(cw.patch);
        const patch_explicit_record = patch_start < self.source.len and self.source[patch_start] == '{';
        if (patch_explicit_record) {
            try self.renderRecord(out, cw.patch, base);
        } else {
            const fields = self.tree.extras(cw.patch);
            for (fields, 0..) |field_id, i| {
                if (i > 0) try out.byte(' ');
                try self.renderField(out, field_id, base);
            }
        }
        if (self.gapNewline(self.tree.nodeEnd(cw.patch), self.leftmostStart(cw.body))) {
            const prev_layout = self.layout_col;
            self.layout_col = with_col + 2;
            defer self.layout_col = prev_layout;
            try out.newlineTo(with_col + 2);
            try self.renderWithTail(out, cw.body, .top, with_col + 2, tail);
        } else {
            try out.str("; ");
            try self.renderWithTail(out, cw.body, .top, base, tail);
        }
    }

    fn renderScope(self: *Formatter, out: *Buf, id: NodeId, base: u32, tail: Tail) !void {
        const children = self.tree.extras(id);
        const scope_col = out.col();
        const prev_layout = self.layout_col;
        self.layout_col = scope_col;
        defer self.layout_col = prev_layout;
        for (children, 0..) |child, i| {
            const node = self.tree.node(child);
            if (i > 0) {
                const gap_from = self.tree.nodeEnd(children[i - 1]);
                const previous_is_comment = self.tree.nodeTag(children[i - 1]) == .comment;
                if (node.tag == .comment and !self.gapNewline(gap_from, self.tree.nodeStart(child))) {
                    try out.byte(' ');
                } else if (previous_is_comment or self.gapNewline(gap_from, self.leftmostStart(child))) {
                    // An authored paragraph break survives formatting as exactly one blank line.
                    if (newlineCount(self.source[gap_from..self.leftmostStart(child)]) > 1) try out.byte('\n');
                    try out.newlineTo(scope_col);
                } else {
                    try out.str("; ");
                }
            }
            const item_tail: Tail = if (i + 1 == children.len)
                tail
            else if (self.gapNewline(self.tree.nodeEnd(child), self.leftmostStart(children[i + 1])))
                .line_end
            else
                .none;
            if (node.tag == .comment) try self.renderComment(out, child) else try self.renderWithTail(out, child, .top, scope_col, item_tail);
        }
        _ = base;
    }

    fn renderDo(self: *Formatter, out: *Buf, id: NodeId, base: u32, tail: Tail) !void {
        const node = self.tree.node(id);
        const body = node.do();
        try out.str("do");
        if (self.gapNewline(self.tree.nodeStart(id) + 2, self.leftmostStart(body))) {
            const prev_layout = self.layout_col;
            self.layout_col = base + 2;
            defer self.layout_col = prev_layout;
            try out.newlineTo(base + 2);
            try self.renderWithTail(out, body, .top, base + 2, tail);
        } else {
            try out.byte(' ');
            try self.renderWithTail(out, body, .top, base, tail);
        }
    }

    fn renderSequence(self: *Formatter, out: *Buf, children: []const NodeId, base: u32) !void {
        for (children, 0..) |child, i| {
            if (i > 0) try out.byte(' ');
            try self.render(out, child, .tight, base);
        }
    }

    fn renderList(self: *Formatter, out: *Buf, id: NodeId, base: u32) !void {
        const children = self.tree.extras(id);
        const start = self.tree.nodeStart(id);
        // Sibling `~` prose lines parse as a `.list` of `.prose` nodes without `[` / `]`.
        if (start < self.source.len and self.source[start] != '[') {
            const col = out.col();
            for (children, 0..) |child, i| {
                if (i > 0) try out.newlineTo(col);
                try self.render(out, child, .top, col);
            }
            return;
        }
        try out.byte('[');
        if (!self.hasComment(children) and !self.delimitedHasGapNewline(id, children, ']')) {
            try self.renderSequence(out, children, base);
            try out.byte(']');
            return;
        }

        const line_base = @max(base, out.lineIndent());
        const item_col = line_base + 2;
        const open_after = self.tree.nodeStart(id) + 1;
        const close_at = self.delimitedCloseAt(id, ']');
        for (children, 0..) |child, i| {
            const node = self.tree.node(child);
            if (i == 0) {
                if (self.hasComment(children) or self.gapNewline(open_after, self.tree.nodeStart(child))) {
                    try out.newlineTo(item_col);
                }
            } else if (node.tag == .comment and !self.gapNewline(self.tree.nodeEnd(children[i - 1]), self.tree.nodeStart(child))) {
                try out.byte(' ');
                try self.renderComment(out, child);
                continue;
            } else if (self.tree.nodeTag(children[i - 1]) == .comment or self.gapNewline(self.tree.nodeEnd(children[i - 1]), self.tree.nodeStart(child))) {
                try out.newlineTo(item_col);
            } else {
                try out.byte(' ');
            }
            if (node.tag == .comment) try self.renderComment(out, child) else try self.render(out, child, .tight, item_col);
        }
        if (children.len > 0 and (self.tree.nodeTag(children[children.len - 1]) == .comment or self.gapNewline(self.tree.nodeEnd(children[children.len - 1]), close_at))) {
            try out.newlineTo(line_base);
        }
        try out.byte(']');
    }

    fn renderComment(self: *Formatter, out: *Buf, id: NodeId) !void {
        try out.str(self.tree.nodeText(self.source, id));
    }

    fn hasComment(self: *Formatter, children: []const NodeId) bool {
        for (children) |child| if (self.tree.nodeTag(child) == .comment) return true;
        return false;
    }

    fn delimitedHasGapNewline(self: *Formatter, id: NodeId, children: []const NodeId, close_byte: u8) bool {
        if (children.len == 0) return false;
        const open_after = self.tree.nodeStart(id) + 1;
        const close_at = self.delimitedCloseAt(id, close_byte);
        if (self.gapNewline(open_after, self.tree.nodeStart(children[0]))) return true;
        var i: usize = 1;
        while (i < children.len) : (i += 1) {
            if (self.gapNewline(self.tree.nodeEnd(children[i - 1]), self.tree.nodeStart(children[i]))) return true;
        }
        return self.gapNewline(self.tree.nodeEnd(children[children.len - 1]), close_at);
    }

    fn renderRecord(self: *Formatter, out: *Buf, id: NodeId, base: u32) !void {
        const node = self.tree.node(id);
        try out.byte('{');
        const fields = self.tree.extras(id);
        const tail = node.rowTail();
        if (self.hasComment(fields) or (tail == syntax.missing_node and self.delimitedHasGapNewline(id, fields, '}'))) {
            const line_base = @max(base, out.lineIndent());
            const field_col = line_base + 2;
            const open_after = self.tree.nodeStart(id) + 1;
            const close_at = self.delimitedCloseAt(id, '}');
            for (fields, 0..) |child, i| {
                const child_node = self.tree.node(child);
                if (i == 0) {
                    if (self.hasComment(fields) or self.gapNewline(open_after, self.tree.nodeStart(child))) {
                        try out.newlineTo(field_col);
                    }
                } else if (child_node.tag == .comment and !self.gapNewline(self.tree.nodeEnd(fields[i - 1]), self.tree.nodeStart(child))) {
                    try out.byte(' ');
                    try self.renderComment(out, child);
                    continue;
                } else if (self.tree.nodeTag(fields[i - 1]) == .comment or self.gapNewline(self.tree.nodeEnd(fields[i - 1]), self.tree.nodeStart(child))) {
                    try out.newlineTo(field_col);
                } else {
                    try out.byte(' ');
                }
                if (child_node.tag == .comment) try self.renderComment(out, child) else try self.render(out, child, .top, field_col);
            }
            if (fields.len > 0 and (self.tree.nodeTag(fields[fields.len - 1]) == .comment or self.gapNewline(self.tree.nodeEnd(fields[fields.len - 1]), close_at))) {
                try out.newlineTo(line_base);
            }
        } else {
            try self.renderFieldList(out, fields, base);
        }
        if (tail != syntax.missing_node) {
            try out.str(" | ");
            try self.render(out, tail, .tight, base);
        }
        try out.byte('}');
    }

    fn renderFieldList(self: *Formatter, out: *Buf, children: []const NodeId, base: u32) !void {
        for (children, 0..) |child, i| {
            if (i > 0) try out.byte(' ');
            try self.render(out, child, .top, base);
        }
    }

    /// A name position re-quotes with backticks when the name does not scan as a plain
    /// identifier (a multi-word column, say); expressions keep their source text instead.
    fn writeName(self: *Formatter, out: *Buf, symbol: u32) !void {
        const name = self.tree.symbols.name(symbol);
        const plain = identifier.isPlain(name);
        if (!plain) try out.byte('`');
        try out.str(name);
        if (!plain) try out.byte('`');
    }

    fn renderField(self: *Formatter, out: *Buf, id: NodeId, base: u32) !void {
        const node = self.tree.node(id);
        const f = node.field();
        if (node.inferredField()) {
            try out.byte('(');
            try self.renderWithTail(out, f.value, .top, base, .enclosed);
            try out.byte(')');
            return;
        }
        if (f.name == 0) {
            try self.render(out, f.value, .tight, base);
            return;
        }
        if (node.dropField()) try out.byte('-');
        try self.writeName(out, f.name);
        if (f.value != syntax.missing_node) {
            try out.str(" = ");
            try self.render(out, f.value, .tight, base);
        }
    }

    /// A query head is one bare word, except for a chart mark or view face, spelled with its
    /// namespace: `chart.bar`, `view.board`.
    fn renderQueryHead(self: *Formatter, out: *Buf, verb: syntax.SymbolId) !void {
        if (queryHeadNamespace(@fromBackingInt(verb))) |namespace| {
            try out.str(self.tree.symbols.name(namespace.value()));
            try out.byte('.');
        }
        try out.str(self.tree.symbols.name(verb));
    }

    /// The source width of a query head, used to locate where its spec begins.
    fn queryHeadLen(self: *Formatter, verb: syntax.SymbolId) u32 {
        const name_len: u32 = @intCast(self.tree.symbols.name(verb).len);
        const namespace = queryHeadNamespace(@fromBackingInt(verb)) orelse return name_len;
        return name_len + @as(u32, @intCast(self.tree.symbols.name(namespace.value()).len)) + 1;
    }

    fn queryHeadNamespace(verb: sym.Symbol) ?sym.Symbol {
        if (sym.isChartMark(verb)) return sym.chart_namespace;
        if (sym.isViewMark(verb)) return sym.view_namespace;
        return null;
    }

    fn renderQuery(self: *Formatter, out: *Buf, id: NodeId, base: u32) !void {
        const node = self.tree.node(id);
        const q = node.query(self.tree);
        const verb: sym.Symbol = @fromBackingInt(q.verb);
        const piped = self.tree.nodeStart(q.table) < self.tree.nodeStart(id);
        if (piped) {
            try self.render(out, q.table, .{ .infix_lhs = 1 }, base);
            if (self.gapNewline(self.tree.nodeEnd(q.table), self.tree.nodeStart(id))) {
                try out.newlineTo(base + 2);
                try out.str("|> ");
            } else {
                try out.str(" |> ");
            }
            try self.renderQueryHead(out, q.verb);
        } else {
            try self.renderQueryHead(out, q.verb);
            try out.byte(' ');
            try self.render(out, q.table, .tight, base);
        }
        const head_end = if (piped)
            self.tree.nodeStart(id) + self.queryHeadLen(q.verb)
        else
            self.tree.nodeEnd(q.table);
        switch (verb) {
            .compose => {
                if (q.specs.len == 0) return;
                const multiline = self.gapNewline(head_end, self.tree.nodeStart(q.specs[0]));
                if (multiline) {
                    const body_col = @max(base, out.lineIndent()) + 2;
                    for (q.specs) |spec| {
                        try out.newlineTo(body_col);
                        try self.renderChartEntry(out, spec, false, base);
                    }
                } else {
                    for (q.specs) |spec| {
                        try out.byte(' ');
                        try self.renderChartEntry(out, spec, true, base);
                    }
                }
            },
            .filter, .map, .aggregate => {
                const spec = q.specs[0];
                const s = self.tree.node(spec);
                const folded_or = s.tag == .binary and switch (s.binary().op) {
                    .@"or", .or_else => true,
                    else => false,
                };
                const spec_ctx: Ctx = if (folded_or) .top else .{ .infix_rhs = 1 };
                const spec_start = self.leftmostStart(spec);
                if (self.gapNewline(head_end, spec_start)) {
                    const spec_col = if (out.lineIndent() > 0) out.lineIndent() + 4 else base + 2;
                    try out.newlineTo(spec_col);
                    try self.render(out, spec, spec_ctx, spec_col - 2);
                } else {
                    const spec_base = if (out.lineIndent() > 0) out.lineIndent() + 2 else base;
                    try out.byte(' ');
                    try self.render(out, spec, spec_ctx, spec_base);
                }
            },
            .embed, .lookup => {
                try out.byte(' ');
                try self.render(out, q.specs[0], .tight, base);
                var i: usize = 1;
                while (i < q.specs.len) {
                    if (verb == .lookup and self.tree.nodeTag(q.specs[i]) == .field) {
                        try out.byte(' ');
                        try self.render(out, q.specs[i], .top, base);
                        i += 1;
                        continue;
                    }
                    if (i + 1 >= q.specs.len) break;
                    try out.byte(' ');
                    try self.render(out, q.specs[i], .tight, base);
                    if (q.specs[i] != q.specs[i + 1]) {
                        try out.str(" == ");
                        try self.render(out, q.specs[i + 1], .tight, base);
                    }
                    i += 2;
                }
            },
            .sort => for (q.specs) |key| {
                try out.byte(' ');
                try self.render(out, key, .tight, base);
            },
            else => {
                const spec_col = if (out.lineIndent() > 0) out.lineIndent() + 4 else base + 2;
                var prev_end = head_end;
                for (q.specs) |spec| {
                    if (self.gapNewline(prev_end, self.tree.nodeStart(spec))) {
                        try out.newlineTo(spec_col);
                        try self.render(out, spec, .top, spec_col);
                    } else {
                        try out.byte(' ');
                        try self.render(out, spec, .top, base);
                    }
                    prev_end = self.tree.nodeEnd(spec);
                }
            },
        }
    }

    fn renderChartEntry(self: *Formatter, out: *Buf, id: NodeId, inline_form: bool, base: u32) !void {
        const field = self.tree.node(id).field();
        const is_explicit_record = field.value != syntax.missing_node and
            self.tree.nodeStart(field.value) < self.source.len and
            self.source[self.tree.nodeStart(field.value)] == '{';
        const layer = field.value != syntax.missing_node and
            self.tree.nodeTag(field.value) == .record and
            !is_explicit_record;
        const parens = inline_form or !layer;
        if (parens) try out.byte('(');
        try self.writeName(out, field.name);
        if (layer) {
            for (self.tree.extras(field.value)) |channel| {
                try out.byte(' ');
                try self.renderField(out, channel, base);
            }
        } else if (field.value != syntax.missing_node) {
            try out.str(" = ");
            try self.render(out, field.value, .tight, base);
        }
        if (parens) try out.byte(')');
    }

    fn renderListPattern(self: *Formatter, out: *Buf, id: NodeId, base: u32) !void {
        const node = self.tree.node(id);
        const parts = node.listPattern(self.tree);
        try out.byte('[');
        const open_after = self.tree.nodeStart(id) + 1;
        const close_at = self.delimitedCloseAt(id, ']');
        const line_base = @max(base, out.lineIndent());
        const item_col = line_base + 2;
        var prev_end = open_after;
        for (parts.elements, 0..) |el, i| {
            if (self.gapNewline(prev_end, self.tree.nodeStart(el))) {
                try out.newlineTo(item_col);
            } else if (i > 0) {
                try out.byte(' ');
            }
            try self.renderPatternChild(out, el, item_col);
            prev_end = self.tree.nodeEnd(el);
        }
        if (parts.tail != syntax.missing_node) {
            if (self.gapNewline(prev_end, self.tree.nodeStart(parts.tail))) {
                try out.newlineTo(line_base);
                try out.str("| ");
            } else {
                try out.str(" | ");
            }
            try self.render(out, parts.tail, .tight, item_col);
            prev_end = self.tree.nodeEnd(parts.tail);
        }
        if ((parts.elements.len > 0 or parts.tail != syntax.missing_node) and self.gapNewline(prev_end, close_at)) {
            try out.newlineTo(line_base);
        }
        try out.byte(']');
    }

    fn renderPatternChild(self: *Formatter, out: *Buf, id: NodeId, base: u32) !void {
        const node = self.tree.node(id);
        const wrap = node.tag == .variant_pattern and node.variantPattern().payload != syntax.missing_node;
        if (wrap) try out.byte('(');
        try self.render(out, id, .top, base);
        if (wrap) try out.byte(')');
    }

    fn renderTable(self: *Formatter, out: *Buf, id: NodeId, base: u32) !void {
        const node = self.tree.node(id);
        const tbl = node.table(self.tree);
        const tail = node.rowTail();
        const start = self.tree.nodeStart(id);

        if (tbl.column_count == 0 and tail == syntax.missing_node and
            start < self.source.len and self.source[start] == '(')
        {
            try out.byte('(');
            try self.renderTableSequence(out, tbl.cells, base);
            try out.byte(')');
            return;
        }

        if (tbl.cells.len == 0 and tail == syntax.missing_node and self.delimitedHasGapNewline(id, tbl.columns, '|')) {
            const line_base = @max(base, out.lineIndent());
            const col_indent = line_base + 2;
            const open_after = start + 1;
            const close_at = self.delimitedCloseAt(id, '|');
            try out.byte('|');
            for (tbl.columns, 0..) |coln, i| {
                if (i == 0) {
                    if (self.gapNewline(open_after, self.tree.nodeStart(coln))) {
                        try out.newlineTo(col_indent);
                    }
                } else if (self.gapNewline(self.tree.nodeEnd(tbl.columns[i - 1]), self.tree.nodeStart(coln))) {
                    try out.newlineTo(col_indent);
                } else {
                    try out.byte(' ');
                }
                try self.renderColumn(out, coln, col_indent);
            }
            if (tbl.columns.len > 0 and self.gapNewline(self.tree.nodeEnd(tbl.columns[tbl.columns.len - 1]), close_at)) {
                try out.newlineTo(line_base);
            }
            try out.byte('|');
            return;
        }

        const grid = !self.singleLine(id);
        if (!grid) {
            try out.byte('|');
            for (tbl.columns) |coln| {
                if (coln != tbl.columns[0]) try out.byte(' ');
                try self.renderColumn(out, coln, base);
            }
            try out.byte('|');
            for (tbl.cells) |cell| {
                try out.byte(' ');
                try self.renderTableCell(out, cell, base);
            }
            return;
        }

        try self.renderTableGrid(out, id, tbl, base);
    }

    fn renderTableSequence(self: *Formatter, out: *Buf, cells: []const NodeId, base: u32) !void {
        for (cells, 0..) |cell, index| {
            if (index > 0) try out.byte(' ');
            try self.renderTableCell(out, cell, base);
        }
    }

    fn renderTableCell(self: *Formatter, out: *Buf, id: NodeId, base: u32) !void {
        const node = self.tree.node(id);
        if (node.tag == .literal and node.literalKind() == .null) {
            try out.byte('_');
            return;
        }
        // parseTableCell wraps every parenthesized cell `(expr)` in a 1-child .group; unwrap
        // once here so `(1 + 2)` renders with one pair of parens rather than `((1 + 2))`.
        if (node.tag == .group and self.tree.extras(id).len == 1) {
            const inner = self.tree.extras(id)[0];
            if (self.tree.nodeTag(inner) == .group and self.tree.extras(inner).len == 0) {
                try out.str("()");
                return;
            }
            try out.byte('(');
            try self.renderWithTail(out, inner, .top, base, .enclosed);
            try out.byte(')');
            return;
        }
        try self.render(out, id, .tight, base);
    }

    fn renderTableGrid(
        self: *Formatter,
        out: *Buf,
        id: NodeId,
        tbl: anytype,
        base: u32,
    ) !void {
        const count = tbl.column_count;
        const indent = out.col() + 1;

        var headers: std.ArrayList([]u8) = .empty;
        defer {
            for (headers.items) |h| self.allocator.free(h);
            headers.deinit(self.allocator);
        }
        try headers.ensureTotalCapacity(self.allocator, tbl.columns.len);
        for (tbl.columns) |coln| {
            headers.appendAssumeCapacity(try self.renderToOwned(coln, .column, base));
        }

        var cells: std.ArrayList([]u8) = .empty;
        defer {
            for (cells.items) |c| self.allocator.free(c);
            cells.deinit(self.allocator);
        }
        try cells.ensureTotalCapacity(self.allocator, tbl.cells.len);
        for (tbl.cells) |cell| {
            cells.appendAssumeCapacity(try self.renderToOwned(cell, .value, base));
        }

        // Multiline headers or cells cannot be aligned into single-line grid rows safely;
        // preserve the table verbatim instead of breaking row alignment.
        for (headers.items) |h| {
            if (newlineCount(h) > 0) return self.verbatim(out, self.tree.nodeStart(id), self.tree.nodeEnd(id));
        }
        for (cells.items) |c| {
            if (newlineCount(c) > 0) return self.verbatim(out, self.tree.nodeStart(id), self.tree.nodeEnd(id));
        }

        const widths = try self.allocator.alloc(u32, count);
        defer self.allocator.free(widths);
        for (0..count) |c| widths[c] = displayWidth(headers.items[c]);
        var row_off: usize = 0;
        for (tbl.row_counts) |rc| {
            const row_len: usize = @intCast(rc);
            for (0..@min(row_len, count)) |c| {
                widths[c] = @max(widths[c], displayWidth(cells.items[row_off + c]));
            }
            row_off += row_len;
        }

        try out.byte('|');
        try self.gridRow(out, headers.items, widths);
        try out.byte('|');
        // Each source row keeps its own cell count (syntax.Table.row_counts), so a short or
        // overlong row neither borrows from nor spills into the rows after it.
        var start: usize = 0;
        for (tbl.row_counts) |rc| {
            const row_len: usize = @intCast(rc);
            try out.newlineTo(indent);
            try self.gridRow(out, cells.items[start .. start + row_len], widths);
            start += row_len;
        }
    }

    fn gridRow(self: *Formatter, out: *Buf, items: []const []u8, widths: []const u32) !void {
        _ = self;
        for (items, 0..) |item, c| {
            if (c > 0) try out.str("  ");
            try out.str(item);
            if (c + 1 < items.len and c < widths.len) {
                const w = displayWidth(item);
                if (w < widths[c]) {
                    for (w..widths[c]) |_| try out.byte(' ');
                }
            }
        }
    }

    const RenderKind = enum { column, value };

    fn renderToOwned(self: *Formatter, id: NodeId, kind: RenderKind, base: u32) ![]u8 {
        var tmp: Buf = .{ .allocator = self.allocator };
        errdefer tmp.list.deinit(self.allocator);
        switch (kind) {
            .column => try self.renderColumn(&tmp, id, base),
            .value => try self.renderTableCell(&tmp, id, base),
        }
        return tmp.list.toOwnedSlice(self.allocator);
    }

    fn renderColumn(self: *Formatter, out: *Buf, id: NodeId, base: u32) !void {
        const node = self.tree.node(id);
        const col = node.column();
        switch (col.role) {
            .none => {},
            .key => try out.str("@key "),
            .owner => try out.str("@owner "),
        }
        if (col.presentation != syntax.missing_node) {
            try out.byte('(');
            try self.render(out, col.presentation, .top, base);
            try out.byte(')');
            return;
        }
        if (col.annotation != syntax.missing_node) {
            // A value-context annotation is a prefix :type (a .type_expr, rendered with its
            // colon); a type-context one keeps the name = type form.
            if (self.tree.nodeTag(col.annotation) == .type_expr) {
                try self.render(out, col.annotation, .top, base);
                try out.byte(' ');
            } else {
                try self.writeName(out, col.name);
                try out.str(" = ");
                const prev = self.in_type;
                self.in_type = true;
                defer self.in_type = prev;
                try self.renderTypeOperand(out, col.annotation, base);
                return;
            }
        }
        try self.writeName(out, col.name);
    }

    fn renderTypeOperand(self: *Formatter, out: *Buf, ty: NodeId, base: u32) std.mem.Allocator.Error!void {
        const wrap = switch (self.tree.nodeTag(ty)) {
            .@"fn", .type_lambda, .one_of, .handle, .context_with, .prose, .binary, .pipe, .query, .@"if", .do, .scope, .binding, .unary, .type_of, .type_expr => true,
            .group => self.tree.extras(ty).len != 0,
            else => false,
        };
        if (wrap) try out.byte('(');
        if (self.tree.nodeTag(ty) == .@"fn") {
            try self.renderTypeFn(out, ty, base);
        } else {
            try self.render(out, ty, .top, base);
        }
        if (wrap) try out.byte(')');
    }

    fn renderTypeFn(self: *Formatter, out: *Buf, id: NodeId, base: u32) std.mem.Allocator.Error!void {
        try self.renderFnHead(out, id, base);
        try out.str(" -> ");
        const ret = self.tree.node(id).func(self.tree).body;
        if (self.typeReturnNeedsParens(ret)) {
            try self.renderTypeOperand(out, ret, base);
        } else {
            try self.render(out, ret, .top, base);
        }
    }

    fn typeReturnNeedsParens(self: *Formatter, id: NodeId) bool {
        return switch (self.tree.nodeTag(id)) {
            .@"fn", .type_lambda, .one_of, .handle, .context_with, .prose => true,
            .group => blk: {
                const items = self.tree.extras(id);
                if (items.len == 0) break :blk false;
                for (items) |item| {
                    const n = self.tree.node(item);
                    if (n.tag == .literal and n.literalKind() == .effect) break :blk false;
                }
                break :blk true;
            },
            else => false,
        };
    }

    fn isHole(self: *Formatter, id: NodeId) bool {
        const node = self.tree.node(id);
        return node.tag == .name and self.tree.nodeSpan(id).len == 0;
    }

    fn needsParens(self: *Formatter, id: NodeId, ctx: Ctx) bool {
        const p = self.prec(id);
        return switch (ctx) {
            .top => false,
            .tight => p <= prec_app,
            .postfix => p < prec_postfix,
            .optional_inner => p < prec_atom and self.tree.nodeTag(id) != .optional and self.tree.nodeTag(id) != .table,
            .infix_lhs => |limit| p < limit or self.endsOpen(id),
            .infix_rhs => |limit| p <= limit,
            .if_arm => |next_same_line| self.ifArmNeedsParens(id, next_same_line),
        };
    }

    /// True when rendering `id` unparenthesized ends in an open-ended body (a bare `fn` clause
    /// chain or statement/control form) that would capture a following infix operator such as `=>`.
    fn endsOpen(self: *Formatter, id: NodeId) bool {
        const node = self.tree.node(id);
        return switch (node.tag) {
            .@"fn", .@"if", .handle, .context_with, .do, .scope, .prose, .@"return", .binding, .@"export", .import, .expect_value, .expect_error, .expect_effect => true,
            .group => self.isClauseChain(self.tree.extras(id)),
            .pipe => self.isBareClauseChain(node.pipe().step),
            else => false,
        };
    }

    fn ifArmNeedsParens(self: *Formatter, id: NodeId, next_same_line: bool) bool {
        const node = self.tree.node(id);
        return switch (node.tag) {
            .@"if", .@"fn", .handle, .context_with, .do, .scope, .binding, .@"export", .import, .@"return", .expect_value, .expect_error, .expect_effect => true,
            .group => self.isClauseChain(self.tree.extras(id)),
            .prose, .query => next_same_line,
            .table => next_same_line and !self.isRowTuple(id),
            .pipe => self.ifArmNeedsParens(node.pipe().step, next_same_line),
            .binary => self.ifArmNeedsParens(node.binary().rhs, next_same_line),
            else => false,
        };
    }

    fn isRowTuple(self: *Formatter, id: NodeId) bool {
        const node = self.tree.node(id);
        const tbl = node.table(self.tree);
        const start = self.tree.nodeStart(id);
        return tbl.column_count == 0 and node.rowTail() == syntax.missing_node and
            start < self.source.len and self.source[start] == '(';
    }

    fn prec(self: *Formatter, id: NodeId) u8 {
        const node = self.tree.node(id);
        return switch (node.tag) {
            .binary => node.binary().op.precedence(),
            .pipe, .query => syntax.Precedence.pipe,
            .table => if (self.in_type or self.isRowTuple(id)) prec_atom else syntax.Precedence.pipe,
            .expect_value, .expect_error, .expect_effect => syntax.Precedence.expect,
            .@"if", .@"return", .handle, .context_with, .prose, .@"fn", .type_lambda, .do, .scope, .binding, .@"export", .import, .field, .drop_field, .inferred_field, .reshape_spread, .reshape_unpivot => prec_low,
            .group => if (self.isClauseChain(self.tree.extras(id))) prec_low else prec_app,
            .type_of => prec_app,
            .unary, .type_expr, .bind_pattern, .typed_pattern => prec_unary,
            .field_access, .index_access, .slice_access, .optional => prec_postfix,
            else => prec_atom,
        };
    }

    fn supported(self: *Formatter, id: NodeId) bool {
        return supportedNode(self.tree, id);
    }
};

/// Whether the renderer fully handles the subtree at id (otherwise it falls back to verbatim).
/// Also guarantees the subtree is free of `.missing` parse-error nodes.
pub fn supportedNode(tree: *const Tree, id: NodeId) bool {
    const node = tree.node(id);
    switch (node.tag) {
        .name, .variant, .span => return true,
        // Comments are only valid inside scopes, lists, and records (or as a lone block item);
        // a comment sitting in an expression slot (e.g. `fn x -> // comment`) stays verbatim.
        .comment => return false,
        .literal => return switch (node.literalKind()) {
            .prose, .raw => false,
            else => true,
        },
        .prose => if (node.c != 0 and tree.extras(id).len == 0) return false,
        .query => {
            const q = node.query(tree);
            const verb: sym.Symbol = @fromBackingInt(q.verb);
            switch (verb) {
                .filter, .map, .aggregate => if (q.specs.len != 1) return false,
                .embed, .lookup => {
                    if (q.specs.len == 0) return false;
                    var key_specs: usize = 0;
                    for (q.specs[1..]) |spec| {
                        if (verb == .lookup and tree.nodeTag(spec) == .field) continue;
                        key_specs += 1;
                    }
                    if (key_specs == 0 or key_specs % 2 != 0) return false;
                },
                else => {},
            }
        },
        .field_access => if (node.fieldAccess().member == 0) return false,
        .handle => if (node.handle(tree).tag == 0) return false,
        .expect_error => if (node.expectError().code == 0) return false,
        .expect_effect => if (node.expectEffect().effect == 0) return false,
        .scope, .list, .record => {
            const Checker = struct {
                tree: *const Tree,
                ok: bool = true,
                fn visit(self: *@This(), child: NodeId) void {
                    if (!self.ok) return;
                    if (self.tree.nodeTag(child) == .comment) return;
                    if (!supportedNode(self.tree, child)) self.ok = false;
                }
            };
            var checker = Checker{ .tree = tree };
            tree.forEachChild(id, &checker, Checker.visit);
            return checker.ok;
        },
        .variant_pattern, .binding, .@"export", .import, .type_of, .optional, .unary, .@"return", .type_expr, .type_lambda, .bind_pattern, .typed_pattern, .binary, .pipe, .index_access, .slice_access, .@"fn", .@"if", .field, .drop_field, .inferred_field, .reshape_spread, .reshape_unpivot, .column, .list_pattern, .table, .expect_value, .do, .group, .string, .prose_escape, .one_of, .context_with => {},
        else => return false,
    }
    const Checker = struct {
        tree: *const Tree,
        ok: bool = true,
        fn visit(self: *@This(), child: NodeId) void {
            if (self.ok and !supportedNode(self.tree, child)) self.ok = false;
        }
    };
    var checker = Checker{ .tree = tree };
    tree.forEachChild(id, &checker, Checker.visit);
    return checker.ok;
}

const prec_low: u8 = syntax.Precedence.expect;
const prec_app: u8 = syntax.Precedence.app;
const prec_unary: u8 = syntax.Precedence.unary;
const prec_postfix: u8 = syntax.Precedence.postfix;
const prec_atom: u8 = syntax.Precedence.atom;

pub fn displayWidth(text: []const u8) u32 {
    return @intCast(presentation_mod.displayWidth(text));
}

fn newlineCount(text: []const u8) u32 {
    var n: u32 = 0;
    for (text) |c| {
        if (c == '\n') n += 1;
    }
    return n;
}
