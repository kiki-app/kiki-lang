//! Parse text to syntax tree.
//!
//! Parsing and lexing in one pass to deal with indentation.

const std = @import("std");

const syntax = @import("../ir/syntax.zig");
const row_text = @import("row_text.zig");
const scanner_mod = @import("scanner.zig");
const source_mod = @import("../base/source.zig");
const sym = @import("../base/symbol.zig");
const diagnostic = @import("diagnostic.zig");
const module_mod = @import("module.zig");

pub const Tree = syntax.Tree;
pub const Source = source_mod.Source;
pub const ParseError = scanner_mod.Error;
pub const Scanner = scanner_mod.Scanner;
pub const LayoutStream = scanner_mod.LayoutStream;

pub const Input = struct {
    allocator: std.mem.Allocator,
    module: module_mod.ModuleId = module_mod.none,
    source: *const Source,
};

pub const Output = struct {
    tree: Tree,
    diagnostics: diagnostic.List = .empty,

    pub fn deinit(self: *Output) void {
        self.diagnostics.deinit(self.tree.allocator);
        self.tree.deinit();
        self.* = undefined;
    }
};

fn isTerminator(tag: syntax.TokenTag) bool {
    return switch (tag) {
        .eof, .newline, .semicolon, .comment, .r_paren, .r_bracket, .r_brace, .invalid => true,
        else => false,
    };
}

/// A structural token owned by an enclosing parser. A .newline token has already passed
/// layout filtering: scanToken discards physical newlines whose next line is indented deeper,
/// so only a surfaced statement/block boundary reaches here. When a boundary appears where a
/// primary expression is required, synthesize a missing node without consuming it so the owner
/// can still close the construct or end the statement. Consuming one here loses the recovery
/// boundary and lets the malformed expression absorb the following statement.
fn isExpressionBoundary(tag: syntax.TokenTag) bool {
    return switch (tag) {
        .eof, .newline, .semicolon, .comment, .r_paren, .r_bracket, .r_brace => true,
        else => false,
    };
}

pub fn run(input: Input) ParseError!Output {
    var diagnostics: diagnostic.List = .empty;
    errdefer diagnostics.deinit(input.allocator);

    var tree = try parse(input.allocator, input.module, input.source, &diagnostics);
    errdefer tree.deinit();

    return .{
        .tree = tree,
        .diagnostics = diagnostics,
    };
}

/// Convenience entrypoint for tests and batch parsing.
pub fn parseRaw(allocator: std.mem.Allocator, source: []const u8, diagnostics: *diagnostic.List) ParseError!Tree {
    var repo = source_mod.MemStore.init(allocator);
    defer repo.deinit();

    const file = try repo.createFile("parse.ki", 0o100644);
    try file.insert(0, source);
    const source_file = file.asConst();

    return parse(allocator, module_mod.none, &source_file, diagnostics);
}

pub fn parse(
    allocator: std.mem.Allocator,
    module_val: module_mod.ModuleId,
    source: *const Source,
    diagnostics: *diagnostic.List,
) ParseError!Tree {
    const source_len = try source.len();
    var tree = try Tree.init(allocator);
    errdefer tree.deinit();
    tree.source_len = source_len;

    var stream = try LayoutStream.init(allocator, module_val, source, source_len, &tree, diagnostics);
    defer stream.deinit();

    var parser = Parser{
        .allocator = allocator,
        .tree = &tree,
        .module = module_val,
        .source = source,
        .diagnostics = diagnostics,
        .stream = &stream,
    };

    tree.root = try parser.parseDocument();
    return tree;
}

const Infix = struct {
    precedence: u8,
    tag: syntax.NodeTag = .binary,
    op: ?syntax.Operator = null,
};

const Parser = struct {
    allocator: std.mem.Allocator,
    tree: *Tree,
    module: module_mod.ModuleId,
    source: *const Source,
    diagnostics: *diagnostic.List,
    stream: *LayoutStream,
    type_context_depth: u32 = 0,
    nesting_depth: u32 = 0,

    const max_nesting_depth: u32 = 256;

    fn parseDocument(self: *Parser) ParseError!syntax.NodeId {
        const handle = self.tree.extra.begin();
        defer handle.drop();

        // Track a trailing table literal so a following paragraph at column 0 or after a
        // blank line can warn if it looks like detached table rows.
        var after_table: ?TrailingTable = null;
        var blank_since_table = false;
        while (self.stream.scanner.scan_index < self.stream.scanner.end()) {
            self.stream.syncDocumentBoundary();
            if (try self.stream.scanner.byteAt(self.stream.scanner.scan_index) == '\n') {
                self.stream.scanner.scan_index += 1;
                self.stream.syncDocumentBoundary();
                blank_since_table = true;
                continue;
            }

            if (try self.stream.scanner.atBlockStart()) {
                const child = if (try self.stream.scanner.atExampleStart()) try self.parseExample() else try self.parseBlock();
                after_table = self.trailingTable(child);
                blank_since_table = false;
                try handle.push(self.tree.allocator, child);
                continue;
            }
            if (after_table) |table| try self.warnRowsOutsideTable(table, blank_since_table);
            after_table = null;
            try handle.push(self.tree.allocator, try self.parseParagraph());
        }

        const range = try handle.commit(self.tree.allocator);
        return self.addNodeAtom(.document, range.start, range.len, 0, 0, self.stream.scanner.end(), source_mod.Atom.root);
    }

    const TrailingTable = struct {
        column_count: u32,
        has_rows: bool,
        /// The block's layout column; a row must be indented past it to belong to the table.
        block_column: u32,
    };

    /// The table literal a block ends with, when its last item is one, possibly behind a
    /// binding or export. A table consumed by a pipe or assertion is not trailing: lines
    /// after it are not its rows.
    fn trailingTable(self: *Parser, block_id: syntax.NodeId) ?TrailingTable {
        if (self.tree.nodeTag(block_id) != .block) return null;
        const items = self.tree.extras(block_id);
        if (items.len == 0) return null;
        const block_column = self.columnOf(self.tree.nodeStart(items[0])) catch return null;
        var node_id = items[items.len - 1];
        while (true) {
            const node = self.tree.node(node_id);
            switch (node.tag) {
                .@"export" => node_id = node.a,
                .binding => node_id = node.binding().value,
                .table => {
                    const table = node.table(self.tree);
                    return .{
                        .column_count = @intCast(table.column_count),
                        .has_rows = table.cells.len != 0,
                        .block_column = block_column,
                    };
                },
                else => return null,
            }
        }
    }

    /// Warns when the paragraph starting at scan_index reads as rows of the table that ends
    /// the block above: after a blank line, lines indented like rows; without one, lines at
    /// the block's column or shallower under a header that got no rows. Both are judged by
    /// the first line having exactly one cell per column, so ordinary prose stays quiet.
    fn warnRowsOutsideTable(self: *Parser, table: TrailingTable, after_blank: bool) ParseError!void {
        var first = self.stream.scanner.scan_index;
        while (first < self.stream.scanner.end()) : (first += 1) {
            switch ((try self.stream.scanner.byteAt(first)).?) {
                ' ', '\t', '\r' => {},
                else => break,
            }
        }
        const indent = try self.columnOf(first);
        const placed_like_rows = if (after_blank)
            indent > table.block_column
        else
            !table.has_rows and indent <= table.block_column;
        if (!placed_like_rows) return;
        const line_end = try self.lineCellCount(first, table.column_count) orelse return;
        try self.addSpanDiagnosticWithSeverity(
            .table_rows_outside_body,
            .{ .start = first, .len = line_end - first },
            .none,
            .warning,
        );
    }

    /// The end of the line at `pos` when the line holds exactly `expected` cells (a quoted
    /// string or a parenthesized group is one cell); null otherwise.
    fn lineCellCount(self: *Parser, pos: u32, expected: u32) ParseError!?u32 {
        var end = pos;
        while (end < self.stream.scanner.end() and (try self.stream.scanner.byteAt(end)).? != '\n') end += 1;
        const line = try self.source.copy(self.tree.allocator, pos, end);
        defer self.tree.allocator.free(line);
        return if (row_text.cellCount(line) == expected) end else null;
    }

    fn nameSymbol(self: *const Parser, tok: syntax.TokenId) syntax.SymbolId {
        return switch (self.tree.tokenTag(tok)) {
            .identifier, .quoted_identifier => self.tree.tokenSymbol(tok),
            else => 0,
        };
    }

    fn nameEnd(self: *Parser, tok: syntax.TokenId, fallback: u32) u32 {
        return switch (self.tree.tokenTag(tok)) {
            .identifier, .quoted_identifier => self.tokenEnd(tok),
            else => fallback,
        };
    }

    fn parseBlock(self: *Parser) ParseError!syntax.NodeId {
        const marker = try self.expect(.greater);
        const first = try self.peek(0);
        if (try self.atStatementEnd()) {
            try self.addTokenDiagnostic(.expected_expression, marker, .none);
            const pos = self.tokenStart(first);
            const expr = try self.addNode(.missing, 0, 0, 0, pos, pos, first);
            const end = if (self.tree.tokenTag(first) == .newline) pos else self.stream.scanner.end();
            const block = try self.addNodeWithChildren(.block, &.{expr}, self.tokenStart(marker), end, marker);
            if (try self.at(.newline)) _ = try self.take();
            return block;
        }
        if (try self.tokenIs(first, sym.Symbol.set)) {
            return self.parseContextSet(marker);
        }
        try self.pushLayout(try self.columnOf(self.tokenStart(first)));
        const expr = try self.parseCodeExpression();
        const end = try self.recoverBlockTail(self.lastConsumedEnd(self.tree.nodeEnd(expr)));
        self.popLayout();
        const block = try self.addNodeWithChildren(.block, &.{expr}, self.tokenStart(marker), end, marker);
        if (try self.at(.newline)) _ = try self.take();
        return block;
    }

    fn parseContextSet(self: *Parser, marker: syntax.TokenId) ParseError!syntax.NodeId {
        const set_tok = try self.take();
        try self.pushLayout(try self.columnOf(self.tokenStart(set_tok)));
        const patch = try self.parseContextPatch();
        const end = try self.recoverBlockTail(self.lastConsumedEnd(self.tree.nodeEnd(patch)));
        self.popLayout();
        const node = try self.addNode(
            .context_set,
            patch,
            0,
            0,
            self.tokenStart(marker),
            end,
            set_tok,
        );
        if (try self.at(.newline)) _ = try self.take();
        return node;
    }

    /// Context patches have a record form and a one-field sugar. Their values parse
    /// as one postfix value: presentation must be statically available before ordinary evaluation,
    /// and this boundary leaves the following indented `with` body unambiguous.
    fn parseContextPatch(self: *Parser) ParseError!syntax.NodeId {
        if (try self.at(.l_brace)) return self.parseRecord();

        const name_tok = try self.peek(0);
        if (self.tree.tokenTag(name_tok) != .identifier and self.tree.tokenTag(name_tok) != .quoted_identifier) {
            try self.addTokenDiagnostic(.expected_identifier, name_tok, .none);
            return self.addNodeForToken(.missing, name_tok, 0, 0, 0);
        }
        _ = try self.take();
        _ = try self.expect(.equal);
        const value = try self.parsePostfix();
        const field = try self.addNode(
            .field,
            self.tree.tokenSymbol(name_tok),
            value,
            0,
            self.tokenStart(name_tok),
            self.tree.nodeEnd(value),
            name_tok,
        );
        const handle = self.tree.extra.begin();
        defer handle.drop();
        try handle.push(self.tree.allocator, field);
        const fields = try handle.commit(self.tree.allocator);
        return self.addNode(
            .record,
            fields.start,
            fields.len,
            syntax.missing_node,
            self.tokenStart(name_tok),
            self.tree.nodeEnd(value),
            name_tok,
        );
    }

    fn parseContextWith(self: *Parser) ParseError!syntax.NodeId {
        const with_tok = try self.take();
        const patch = try self.parseContextPatch();
        var body: syntax.NodeId = syntax.missing_node;
        if (try self.at(.semicolon)) {
            _ = try self.take();
            if (!try self.atItemEnd()) body = try self.parseInlineItems();
        } else {
            var has_layout_body = false;
            if (try self.at(.newline) and self.tree.tokenSymbol(try self.peek(0)) >= (self.layoutTop() orelse 0)) {
                _ = try self.take();
                has_layout_body = !try self.atItemEnd();
            }
            const first = try self.peek(0);
            if (has_layout_body or try self.crossedNewline(self.tree.nodeEnd(patch), self.tokenStart(first))) {
                const column = try self.columnOf(self.tokenStart(first));
                try self.pushLayout(column);
                body = try self.parseItems(column);
                self.popLayout();
                try self.skipContinuationNewlines();
            }
        }
        if (body == syntax.missing_node) {
            const body_tok = try self.peek(0);
            try self.addTokenDiagnostic(.expected_expression, body_tok, .none);
        }
        return self.addNode(
            .context_with,
            patch,
            body,
            0,
            self.tokenStart(with_tok),
            if (body == syntax.missing_node) self.tree.nodeEnd(patch) else self.tree.nodeEnd(body),
            with_tok,
        );
    }

    /// do introduces an expression-local sequence. Its body follows the same offside and inline
    /// layout rules as a function body, but it does not introduce parameters or a callable value.
    fn parseDo(self: *Parser) ParseError!syntax.NodeId {
        const do_tok = try self.take();
        const body = try self.parseBody(self.tokenEnd(do_tok), .layout);
        return self.addNode(
            .do,
            body,
            0,
            0,
            self.tokenStart(do_tok),
            self.tree.nodeEnd(body),
            do_tok,
        );
    }

    fn recoverBlockTail(self: *Parser, initial_end: u32) ParseError!u32 {
        var end = initial_end;
        while (true) {
            const tok = try self.peek(0);
            switch (self.tree.tokenTag(tok)) {
                .newline, .eof => return end,
                .invalid => {
                    _ = try self.take();
                    end = self.tokenEnd(tok);
                },
                else => {
                    _ = try self.take();
                    end = self.tokenEnd(tok);
                    try self.addTokenDiagnostic(.unexpected_token, tok, .none);
                },
            }
        }
    }

    fn parseParagraph(self: *Parser) ParseError!syntax.NodeId {
        const scanner = &self.stream.scanner;
        const start = scanner.scan_index;
        const end = scanner.end();
        const handle = self.tree.extra.begin();
        defer handle.drop();
        while (scanner.scan_index < end) {
            if (try scanner.atBlockStart()) break;
            const byte = (try scanner.byteAt(scanner.scan_index)).?;
            if (byte == '\\' and scanner.scan_index + 1 < end) {
                const next = (try scanner.byteAt(scanner.scan_index + 1)).?;
                if (next == '(') {
                    const escape = try self.parseProseEscape();
                    try handle.push(self.tree.allocator, escape.expr);
                    continue;
                }
                // Only `\\(` escapes the inline-code opener. Bare backslashes remain prose.
                if (next == '\\' and scanner.scan_index + 2 < end and (try scanner.byteAt(scanner.scan_index + 2)).? == '(') {
                    scanner.scan_index += 2;
                    continue;
                }
            }
            scanner.scan_index += 1;
        }
        const range = try handle.commit(self.tree.allocator);
        self.stream.commitRawCursor();
        return self.addNodeAtom(.paragraph, range.start, range.len, 0, start, scanner.scan_index, try self.atomAt(start));
    }

    const ProseEscape = struct {
        expr: syntax.NodeId,
        start: u32,
        end: u32,
        sigil: source_mod.Atom,
    };

    /// An inline \( expr ) in prose: the sigil switches back into code mode. The expression is
    /// parsed normally, the closing paren consumed, and the node plus outer \( ... ) bounds are
    /// returned to splice into prose or strings without re-lexing later.
    fn parseProseEscape(self: *Parser) ParseError!ProseEscape {
        const start = self.stream.scanner.scan_index;
        const sigil = try self.atomAt(start);
        self.stream.resetScan(start + 2); // past \(
        try self.pushLayout(try self.columnOf(self.stream.scanner.scan_index));
        const expr = try self.parseExpression(0);
        self.popLayout();
        const close = try self.expectClose(.r_paren, sigil);
        const consumed = switch (self.tree.tokenTag(close)) {
            .r_paren => true,
            .newline, .semicolon, .r_bracket, .r_brace, .pipe, .eof => false,
            else => true,
        };
        const end = if (consumed) self.tokenEnd(close) else self.tokenStart(close);
        self.stream.resetScan(end);
        return .{ .expr = expr, .start = start, .end = end, .sigil = sigil };
    }

    fn parseProseEscapeNode(self: *Parser) ParseError!syntax.NodeId {
        const escape = try self.parseProseEscape();
        return self.addNodeAtom(.prose_escape, escape.expr, 0, 0, escape.start, escape.end, escape.sigil);
    }

    fn parseExample(self: *Parser) ParseError!syntax.NodeId {
        const scanner = &self.stream.scanner;
        const start = scanner.scan_index;
        const atom = try self.atomAt(start);
        try scanner.consumeLine();
        while (scanner.scan_index < scanner.end()) {
            const byte = (try scanner.byteAt(scanner.scan_index)).?;
            if (byte == ' ' or byte == '\t') {
                try scanner.consumeLine();
            } else if (byte == '\n' and try scanner.blankLineHasIndentedSequel()) {
                // A blank line stays in the example body when indented content follows it, so an
                // example can contain blank-separated paragraphs and lists.
                try scanner.consumeLine();
            } else break;
        }
        self.stream.commitRawCursor();
        return self.addNodeAtom(.example, 0, 0, 0, start, scanner.scan_index, atom);
    }

    fn parseBinding(self: *Parser) ParseError!syntax.NodeId {
        const name = if (try self.at(.underscore))
            try self.parseMisplacedUnderscore()
        else
            try self.parseName();
        const equal_tok = try self.expect(.equal);
        const value = try self.parseExpression(0);
        return self.addNode(.binding, name, value, 0, self.tree.nodeStart(name), self.tree.nodeEnd(value), equal_tok);
    }

    fn parseExport(self: *Parser) ParseError!syntax.NodeId {
        const export_tok = try self.take();
        const binding = try self.parseBinding();
        return self.addNode(.@"export", binding, 0, 0, self.tokenStart(export_tok), self.tree.nodeEnd(binding), export_tok);
    }

    fn parseImport(self: *Parser) ParseError!syntax.NodeId {
        const import_tok = try self.take();
        const path_tok = try self.peek(0);
        if (self.tree.tokenTag(path_tok) != .string) {
            try self.addTokenDiagnostic(.expected_string, path_tok, .none);
            return self.addNode(.import, syntax.missing_node, 0, 0, self.tokenStart(import_tok), self.tokenEnd(import_tok), import_tok);
        }
        _ = try self.take();
        const path = try self.addNodeForToken(.literal, path_tok, @backingInt(syntax.LiteralKind.string), 0, 0);
        return self.addNode(.import, path, 0, 0, self.tokenStart(import_tok), self.tokenEnd(path_tok), import_tok);
    }

    /// The content of a > block: a sequence of items at the block's layout column. A lone
    /// name = value is a module binding; anything longer is a local-scope expression whose
    /// value is its last item.
    fn parseCodeExpression(self: *Parser) ParseError!syntax.NodeId {
        const first = try self.peek(0);
        if (try self.tokenIs(first, sym.Symbol.@"export")) {
            return self.parseExport();
        }
        return self.parseItems(self.layoutTop().?);
    }

    /// One item of a block: a name = value binding or an expression.
    fn parseItem(self: *Parser) ParseError!syntax.NodeId {
        if ((try self.peekTag(0) == .identifier or try self.peekTag(0) == .underscore) and
            try self.peekTag(1) == .equal)
        {
            return self.parseBinding();
        }
        return self.parseExpression(0);
    }

    fn parseComment(self: *Parser) ParseError!syntax.NodeId {
        const tok = try self.take();
        return self.addNodeForToken(.comment, tok, 0, 0, 0);
    }

    /// Parses items separated by layout breaks at column or by ;, then folds them into a
    /// scope (or returns the single item unwrapped).
    fn parseItems(self: *Parser, column: u32) ParseError!syntax.NodeId {
        var items: std.ArrayList(syntax.NodeId) = .empty;
        defer items.deinit(self.tree.allocator);
        while (true) {
            const item = if (try self.at(.comment)) try self.parseComment() else try self.parseItem();
            try items.append(self.tree.allocator, item);
            if (try self.at(.comment)) continue;
            if (try self.at(.invalid)) break;
            if (!try self.atBlockSeparator(column)) break;
        }
        return self.wrapItems(items.items);
    }

    /// Consumes a separator between block items: ;, or a newline whose next line sits at
    /// the block column: and reports whether another item follows. A newline that dedents
    /// below the column is left in place to close the block.
    fn atBlockSeparator(self: *Parser, column: u32) ParseError!bool {
        while (try self.at(.semicolon)) {
            _ = try self.take();
            if (try self.at(.comment)) return true;
            if (!try self.atItemEnd()) return true;
            // A line-ending semicolon (authored, or left behind by expression recovery) does
            // not close the block: keep looping past consecutive semicolons, then fall through
            // to the newline check under the ordinary column rule.
        }
        if (try self.at(.newline)) {
            if (try self.stream.isIfChainContinuation(try self.peek(0))) return false;
            if (self.tree.tokenSymbol(try self.peek(0)) < column) return false;
            _ = try self.take();
            // A comment ends an item's expression, but a comment line is itself a block item:
            // parseItems renders it: so it counts as "another item follows" here.
            return try self.at(.comment) or !try self.atItemEnd();
        }
        return false;
    }

    fn atItemEnd(self: *Parser) ParseError!bool {
        return switch (try self.peekTag(0)) {
            .eof, .newline, .semicolon, .comment, .r_paren, .r_bracket, .r_brace, .invalid => true,
            else => false,
        };
    }

    fn wrapItems(self: *Parser, items: []const syntax.NodeId) ParseError!syntax.NodeId {
        if (items.len == 1) return items[0];
        const handle = self.tree.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.tree.allocator, items);
        const range = try handle.commit(self.tree.allocator);
        const start = self.tree.nodeStart(items[0]);
        const end = self.tree.nodeEnd(items[items.len - 1]);
        return self.addNodeAtom(.scope, range.start, range.len, 0, start, end, try self.atomAt(start));
    }

    const BodyMode = enum {
        /// Function and handler bodies may start inline and continue with same-column statements.
        layout,
        /// Inline if-arm bodies stop at the line; multiline arms use an indented body.
        arm,
    };

    /// A ->-introduced body: a block laid out on the following lines, or an inline sequence
    /// on the same line. The caller has already consumed the arrow arrow_end.
    fn parseBody(self: *Parser, arrow_end: u32, mode: BodyMode) ParseError!syntax.NodeId {
        const first = try self.peek(0);
        if (mode == .arm and !try self.crossedNewline(arrow_end, self.tokenStart(first))) {
            return self.parseInlineItems();
        }
        // The body lays out at its first token's column, whether that token sits on the arrow's line
        // or a fresh one: so an inline -> a = 1 picks up its continuation statements at that
        // column just as a body opened on the next line does. A multi-line if chain body aligns its
        // arms under that first if (the documented rule).
        const column = try self.columnOf(self.tokenStart(first));
        const starts_inline = !try self.crossedNewline(arrow_end, self.tokenStart(first));
        try self.stream.pushLayoutFrame(.{
            .column = column,
            .wrap_floor = if (starts_inline) self.layoutTop() orelse 0 else null,
        });
        const body = try self.parseItems(column);
        self.popLayout();
        // A dedent that still sits deeper than the enclosing block continues that outer expression
        // (e.g. the next if/fn clause), so re-absorb its break.
        try self.skipContinuationNewlines();
        return body;
    }

    /// An inline body whose items are separated only by ; (a newline ends it).
    fn parseInlineItems(self: *Parser) ParseError!syntax.NodeId {
        var items: std.ArrayList(syntax.NodeId) = .empty;
        defer items.deinit(self.tree.allocator);
        while (true) {
            const item = if (try self.at(.comment)) try self.parseComment() else try self.parseInlineArmItem();
            try items.append(self.tree.allocator, item);
            if (try self.at(.comment)) continue;
            if (!try self.at(.semicolon)) break;
            _ = try self.take();
            if (try self.atItemEnd()) break;
            if (try self.at(.fat_arrow) or try self.atIf() or try self.atElse()) break;
        }
        return self.wrapItems(items.items);
    }

    fn parseInlineArmItem(self: *Parser) ParseError!syntax.NodeId {
        if ((try self.peekTag(0) == .identifier or try self.peekTag(0) == .underscore) and
            try self.peekTag(1) == .equal)
        {
            return self.parseBinding();
        }
        return self.parseExpression(1);
    }

    fn parseExpression(self: *Parser, min_precedence: u8) ParseError!syntax.NodeId {
        return self.parseInfix(min_precedence, true);
    }

    fn parseOperand(self: *Parser) ParseError!syntax.NodeId {
        return self.parseInfix(0, false);
    }

    fn parseInfix(self: *Parser, min_precedence: u8, apps: bool) ParseError!syntax.NodeId {
        var lhs = if (apps) try self.parseApplication() else try self.parseUnary();

        while (true) {
            const wrapped = try self.atInlineBodyWrap();
            const op_tok = try self.peek(@intFromBool(wrapped));
            const infix = (try self.infixFor(op_tok)) orelse break;
            if (infix.precedence < min_precedence) break;
            // An expectation checks the whole statement, never the tail of an inline body.
            if (wrapped and infix.tag == .expect_value) break;

            if (wrapped) _ = try self.take();
            _ = try self.take();
            if (self.tree.tokenTag(op_tok) == .fat_arrow) {
                lhs = try self.parseExpectRhs(lhs, op_tok, apps);
                continue;
            }
            // t |> select ... pipes the left table into a query verb: the verb absorbs its own
            // spec, so it is built directly with lhs as the table rather than as a pipe node.
            if (self.tree.tokenTag(op_tok) == .pipe) {
                const next = try self.peek(0);
                if (try self.queryVerb(next)) |head| {
                    const head_end = try self.takeQueryHead(head);
                    lhs = try self.parseQueryBody(head.verb, next, head_end, lhs);
                    continue;
                }
            }
            const rhs = if (try self.atItemEnd()) blk: {
                try self.addTokenDiagnostic(.expected_expression, op_tok, .none);
                break :blk try self.addNodeForToken(.missing, op_tok, 0, 0, 0);
            } else try self.parseInfix(
                infix.precedence + @intFromBool(infix.op == null or !infix.op.?.rightAssociative()),
                apps,
            );
            if (infix.tag == .pipe) {
                lhs = try self.addNode(.pipe, lhs, rhs, 0, self.tree.nodeStart(lhs), self.tree.nodeEnd(rhs), op_tok);
            } else {
                lhs = try self.addNode(infix.tag, lhs, @backingInt(infix.op.?), rhs, self.tree.nodeStart(lhs), self.tree.nodeEnd(rhs), op_tok);
            }
        }

        return lhs;
    }

    /// The right side of =>: error <code> expects a compile diagnostic, !effect expects an
    /// unhandled effect, anything else is a value compared against the left.
    fn parseExpectRhs(self: *Parser, got: syntax.NodeId, op_tok: syntax.TokenId, apps: bool) ParseError!syntax.NodeId {
        const next = try self.peek(0);
        if (try self.tokenIs(next, sym.Symbol.@"error")) {
            _ = try self.take();
            const code_tok = try self.peek(0);
            var code_sym: u32 = 0;
            if (self.tree.tokenTag(code_tok) == .identifier) {
                _ = try self.take();
                code_sym = self.tree.tokenSymbol(code_tok);
            } else {
                try self.addTokenDiagnostic(.expected_identifier, code_tok, .none);
            }
            const end = self.lastConsumedEnd(self.tree.nodeEnd(got));
            return self.addNode(.expect_error, got, code_sym, 0, self.tree.nodeStart(got), end, op_tok);
        }
        if (self.tree.tokenTag(next) == .effect) {
            _ = try self.take();
            return self.addNode(.expect_effect, got, self.tree.tokenSymbol(next), 0, self.tree.nodeStart(got), self.tokenEnd(next), op_tok);
        }
        const rhs = try self.parseInfix(1, apps);
        return self.addNode(.expect_value, got, rhs, 0, self.tree.nodeStart(got), self.tree.nodeEnd(rhs), op_tok);
    }

    fn parseApplication(self: *Parser) ParseError!syntax.NodeId {
        const first = try self.parseUnary();
        if (!try self.atApplicationOperand(first)) return first;

        var children: std.ArrayList(syntax.NodeId) = .empty;
        defer children.deinit(self.tree.allocator);
        try children.append(self.tree.allocator, first);
        while (try self.atApplicationOperand(first)) {
            try children.append(self.tree.allocator, try self.parseUnary());
        }
        return self.addGroup(children.items);
    }

    fn atApplicationOperand(self: *Parser, first: syntax.NodeId) ParseError!bool {
        if (try self.atStatementEnd()) return false;
        const tok = try self.peek(0);
        switch (self.tree.tokenTag(tok)) {
            .invalid, .arrow, .equal, .comma, .semicolon, .comment => return false,
            else => {},
        }
        if ((try self.infixFor(tok)) != null and !try self.atTightUnaryMinus(first, tok)) return false;
        if (try self.peekTag(0) == .identifier and try self.peekTag(1) == .equal) return false;
        // A trailing fn is a clause of a clause group, or the value a type literal annotates.
        if (try self.tokenIs(tok, sym.Symbol.@"fn")) {
            return self.tree.nodeTag(first) == .@"fn" or self.tree.nodeTag(first) == .type_expr;
        }
        if (try self.tokenIs(tok, sym.Symbol.@"if")) return false;
        if (try self.tokenIs(tok, sym.Symbol.@"else")) return false;
        if (try self.tokenTextIs(tok, "do")) return false;
        if (try self.tokenIs(tok, sym.Symbol.@"return")) return false;
        if (try self.tokenIs(tok, sym.Symbol.handle)) return false;
        return true;
    }

    fn atTightUnaryMinus(self: *Parser, first: syntax.NodeId, tok: syntax.TokenId) ParseError!bool {
        if (self.tree.tokenTag(tok) != .minus) return false;
        if (self.tokenStart(tok) <= self.lastConsumedEnd(self.tree.nodeEnd(first))) return false;
        const next = try self.peek(1);
        if (isTerminator(self.tree.tokenTag(next))) return false;
        return self.tokenStart(next) == self.tokenEnd(tok);
    }

    fn addGroup(self: *Parser, child_ids: []const syntax.NodeId) ParseError!syntax.NodeId {
        const first = child_ids[0];
        const last = child_ids[child_ids.len - 1];
        const handle = self.tree.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.tree.allocator, child_ids);
        const range = try handle.commit(self.tree.allocator);
        return self.addNodeAtom(
            .group,
            range.start,
            range.len,
            0,
            self.tree.nodeStart(first),
            self.tree.nodeEnd(last),
            try self.atomAt(self.tree.nodeEnd(first)),
        );
    }

    fn parseUnary(self: *Parser) ParseError!syntax.NodeId {
        const tok = try self.peek(0);
        if (self.tree.tokenTag(tok) == .minus or try self.tokenIs(tok, sym.Symbol.not)) {
            const op: syntax.Operator = if (self.tree.tokenTag(tok) == .minus) .neg else .not;
            _ = try self.take();
            if (self.nesting_depth >= max_nesting_depth) {
                try self.addTokenDiagnostic(.expected_expression, tok, .none);
                return self.addNodeForToken(.missing, tok, 0, 0, 0);
            }
            self.nesting_depth += 1;
            defer self.nesting_depth -= 1;
            const rhs = try self.parseUnary();
            return self.addNode(.unary, @backingInt(op), rhs, 0, self.tokenStart(tok), self.tree.nodeEnd(rhs), tok);
        }
        if (self.tree.tokenTag(tok) == .colon) return self.parseAnnotation();
        return self.parsePostfix();
    }

    fn parsePostfix(self: *Parser) ParseError!syntax.NodeId {
        var lhs = try self.parsePrimary();
        lhs = try self.parseOptionalSuffix(lhs);

        while (try self.at(.dot)) {
            // A dot is member access only when it hugs its receiver; a dot after whitespace
            // ends the postfix chain. A parenthesized receiver's node span excludes the
            // consumed `)`, so measure the hug from the last consumed token.
            if (self.tokenStart(try self.peek(0)) > self.lastConsumedEnd(self.tree.nodeEnd(lhs))) break;
            const dot_tok = try self.take();
            const member = try self.peek(0);
            switch (self.tree.tokenTag(member)) {
                .identifier, .quoted_identifier => {
                    _ = try self.take();
                    lhs = try self.addNode(.field_access, lhs, self.tree.tokenSymbol(member), 0, self.tree.nodeStart(lhs), self.tokenEnd(member), dot_tok);
                },
                .number => {
                    _ = try self.take();
                    if (try self.at(.dot_dot)) {
                        const range_tok = try self.take();
                        // An end bound is an optional integer literal; its absence (xs.3..) is an
                        // open range to the sequence's end, marked by end_token == 0.
                        var end_tok: syntax.TokenId = 0;
                        var slice_end = self.tokenEnd(range_tok);
                        if (try self.at(.number)) {
                            end_tok = try self.take();
                            slice_end = self.tokenEnd(end_tok);
                        }
                        lhs = try self.addNode(.slice_access, lhs, member, end_tok, self.tree.nodeStart(lhs), slice_end, range_tok);
                    } else {
                        lhs = try self.addNode(.index_access, lhs, member, 0, self.tree.nodeStart(lhs), self.tokenEnd(member), dot_tok);
                    }
                },
                else => {
                    if (isTerminator(self.tree.tokenTag(member))) {
                        lhs = try self.addNode(.field_access, lhs, sym.Symbol.empty.value(), 0, self.tree.nodeStart(lhs), self.tokenEnd(dot_tok), dot_tok);
                        break;
                    }
                    _ = try self.take();
                    try self.addTokenDiagnostic(.expected_identifier, member, .none);
                    return lhs;
                },
            }
        }

        return lhs;
    }

    fn parsePrimary(self: *Parser) ParseError!syntax.NodeId {
        const tok = try self.peek(0);
        if (self.nesting_depth >= max_nesting_depth) {
            const boundary = isExpressionBoundary(self.tree.tokenTag(tok));
            try self.addSpanDiagnostic(.expected_expression, if (boundary) syntax.Span{ .start = self.tokenStart(tok), .len = 0 } else self.tree.tokenSpan(tok), .none);
            if (boundary) {
                const start = self.tokenStart(tok);
                return self.addNode(.missing, 0, 0, 0, start, start, tok);
            }
            _ = try self.take();
            return self.addNodeForToken(.missing, tok, 0, 0, 0);
        }
        self.nesting_depth += 1;
        defer self.nesting_depth -= 1;
        switch (self.tree.tokenTag(tok)) {
            .identifier, .quoted_identifier => {
                if (try self.tokenIs(tok, sym.Symbol.@"one-of")) return self.parseOneOf();
                if (try self.tokenIs(tok, sym.Symbol.import)) {
                    return self.parseImport();
                }
                if (try self.tokenTextIs(tok, "do")) {
                    return self.parseDo();
                }
                if (try self.tokenIs(tok, sym.Symbol.@"fn")) {
                    return self.parseFn();
                }
                if (try self.tokenIs(tok, sym.Symbol.@"if")) {
                    return self.parseIf();
                }
                if (try self.tokenIs(tok, sym.Symbol.@"return")) {
                    return self.parseReturn();
                }
                if (try self.tokenIs(tok, sym.Symbol.handle)) {
                    return self.parseHandle();
                }
                if (try self.tokenIs(tok, sym.Symbol.with)) {
                    return self.parseContextWith();
                }
                if (try self.tokenIs(tok, sym.Symbol.@"type-of")) {
                    return self.parseTypeOf();
                }
                if (self.type_context_depth > 0 and try self.tokenIs(tok, sym.Symbol.type) and try self.isTypeLambdaStart()) {
                    return self.parseTypeLambda();
                }
                if (self.type_context_depth == 0) {
                    if (try self.queryVerb(tok)) |head| {
                        return self.parseQuery(head);
                    }
                }
                if (try self.tokenIs(tok, sym.Symbol.true) or try self.tokenIs(tok, sym.Symbol.false)) {
                    const kind: syntax.LiteralKind = if (try self.tokenIs(tok, sym.Symbol.true)) .true else .false;
                    _ = try self.take();
                    return self.addNodeForToken(.literal, tok, @backingInt(kind), 0, 0);
                }
                if (try self.tokenIs(tok, sym.Symbol.null)) {
                    _ = try self.take();
                    return self.addNodeForToken(.literal, tok, @backingInt(syntax.LiteralKind.null), 0, 0);
                }
                return self.parseName();
            },
            .underscore => return self.parseMisplacedUnderscore(),
            .string => {
                if (try self.stringHasInterp(tok)) return self.parseStringTemplate(tok);
                _ = try self.take();
                return self.addNodeForToken(.literal, tok, @backingInt(syntax.LiteralKind.string), 0, 0);
            },
            .number, .email, .url, .effect => {
                _ = try self.take();
                return self.addNodeForToken(.literal, tok, @backingInt(literalKindFor(self.tree.tokenTag(tok))), 0, 0);
            },
            .tilde => return self.parseProse(),
            .tilde_tilde => return self.parseProseLiteral(.raw),
            .variant => return self.parseVariant(),
            .dot => return self.parseLeadingSelector(),
            .l_paren => return self.parseParen(),
            .l_bracket => return self.parseList(),
            .l_brace => return self.parseRecord(),
            .bar => return self.parseTable(),
            else => {
                const boundary = isExpressionBoundary(self.tree.tokenTag(tok));
                const diagnostic_span = if (boundary)
                    syntax.Span{ .start = self.tokenStart(tok), .len = 0 }
                else
                    self.tree.tokenSpan(tok);
                try self.addSpanDiagnostic(.expected_expression, diagnostic_span, .none);
                if (boundary) {
                    const start = self.tokenStart(tok);
                    return self.addNode(.missing, 0, 0, 0, start, start, tok);
                }
                _ = try self.take();
                return self.addNodeForToken(.missing, tok, 0, 0, 0);
            },
        }
    }

    /// A leading-dot selector .field is the degenerate section $0.field: it parses as a
    /// member access whose receiver is a synthesized $0 hole. The hole anchors at the dot and
    /// the access at its member token so both keep unique atoms; further .chain is picked up by
    /// the ordinary postfix loop.
    fn parseLeadingSelector(self: *Parser) ParseError!syntax.NodeId {
        const dot_tok = try self.take();
        const dot_start = self.tokenStart(dot_tok);
        const sym0 = try self.tree.symbols.intern("$0");
        const hole = try self.addNode(.name, sym0, 0, 0, dot_start, dot_start, dot_tok);
        const member = try self.peek(0);
        switch (self.tree.tokenTag(member)) {
            .identifier, .quoted_identifier => {
                _ = try self.take();
                return self.addNode(.field_access, hole, self.tree.tokenSymbol(member), 0, dot_start, self.tokenEnd(member), member);
            },
            .number => {
                _ = try self.take();
                return self.addNode(.index_access, hole, member, 0, dot_start, self.tokenEnd(member), member);
            },
            else => {
                if (!isTerminator(self.tree.tokenTag(member))) _ = try self.take();
                try self.addTokenDiagnostic(.expected_identifier, member, .none);
                return hole;
            },
        }
    }

    /// A prose template ~ body: the sigil switches the rest of the form into prose mode. The body
    /// runs to the form boundary (an unmatched close bracket or a newline); inline \( ) escapes are
    /// parsed as children, and the body text span is kept for the spans between them.
    ///
    /// Aligned fragments: a `~` on the next
    /// line at the same column as this sigil is a sibling fragment; the aligned bodies collect
    /// into one list node: the container's `[view]` argument.
    fn parseProse(self: *Parser) ParseError!syntax.NodeId {
        const first_sigil = try self.take();
        const sigil_col = try self.columnOf(self.tokenStart(first_sigil));
        const first = try self.parseProseFragment(first_sigil);
        if (try self.siblingTilde(sigil_col) == null) return first;

        var fragments: std.ArrayList(syntax.NodeId) = .empty;
        defer fragments.deinit(self.tree.allocator);
        try fragments.append(self.tree.allocator, first);
        while (try self.siblingTilde(sigil_col)) |next_sigil| {
            const taken = try self.takeSiblingTilde(next_sigil);
            try fragments.append(self.tree.allocator, try self.parseProseFragment(taken));
        }
        const handle = self.tree.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.tree.allocator, fragments.items);
        const range = try handle.commit(self.tree.allocator);
        const last = fragments.items[fragments.items.len - 1];
        return self.addNode(
            .list,
            range.start,
            @intCast(range.len),
            0,
            self.tokenStart(first_sigil),
            self.tree.nodeEnd(last),
            first_sigil,
        );
    }

    /// Re-tokenizes from a sibling `~` found by raw scanning and takes its tilde token.
    fn takeSiblingTilde(self: *Parser, tilde_pos: u32) ParseError!syntax.TokenId {
        self.stream.resetScan(tilde_pos);
        return self.take();
    }

    fn parseProseFragment(self: *Parser, sigil: syntax.TokenId) ParseError!syntax.NodeId {
        const scanner = &self.stream.scanner;
        const atom = try self.atomAt(self.tokenStart(sigil));
        const end = scanner.end();
        var start = self.tokenEnd(sigil);
        if (start < end and (try scanner.byteAt(start)).? == ' ') start += 1;
        var header_end = start;
        while (header_end < end) : (header_end += 1) {
            const byte = (try scanner.byteAt(header_end)).?;
            if (byte != ' ' and byte != '\t' and byte != '\r') break;
        }
        if (header_end < end and (try scanner.byteAt(header_end)).? == '\n') {
            return self.parseBlockProse(sigil, header_end, atom);
        }
        self.stream.resetScan(start);
        const handle = self.tree.extra.begin();
        defer handle.drop();
        var gap_start = start;
        var depth: u32 = 0;
        while (scanner.scan_index < end) {
            const byte = (try scanner.byteAt(scanner.scan_index)).?;
            if (byte == '\n') break;
            if (byte == '\\' and scanner.scan_index + 1 < end) {
                const next = (try scanner.byteAt(scanner.scan_index + 1)).?;
                if (next == '(') {
                    try self.pushProseSpanNode(handle, gap_start, scanner.scan_index, atom);
                    try handle.push(self.tree.allocator, try self.parseProseEscapeNode());
                    gap_start = scanner.scan_index;
                    continue;
                }
                if (next == '\\' and scanner.scan_index + 2 < end and (try scanner.byteAt(scanner.scan_index + 2)).? == '(') {
                    scanner.scan_index += 2;
                    continue;
                }
            }
            switch (byte) {
                '(', '[', '{' => depth += 1,
                ')', ']', '}' => {
                    if (depth == 0) break;
                    depth -= 1;
                },
                else => {},
            }
            scanner.scan_index += 1;
        }
        const text_end = scanner.scan_index;
        try self.pushProseSpanNode(handle, gap_start, text_end, atom);
        self.stream.commitRawCursor();
        const range = try handle.commit(self.tree.allocator);
        return self.addNodeAtom(.prose, range.start, range.len, 0, start, text_end, atom);
    }

    fn parseBlockProse(self: *Parser, sigil: syntax.TokenId, header_newline: u32, atom: source_mod.Atom) ParseError!syntax.NodeId {
        const scanner = &self.stream.scanner;
        const end = scanner.end();
        const body_col = try self.stream.blockBodyColumn(sigil);
        const handle = self.tree.extra.begin();
        defer handle.drop();
        // Line ends since the last content line: their breaks join the value only once another
        // content line follows.
        var pending_breaks: std.ArrayList(u32) = .empty;
        defer pending_breaks.deinit(self.allocator);
        var saw_content = false;

        var line_start = header_newline + 1;
        var body_start = line_start;
        var body_end = line_start;
        var previous_line_end: ?u32 = null;
        while (line_start < end) {
            const line = try scanner.scanOffsideLine(line_start, end);
            if (!line.blank and line.indent < body_col) {
                self.stream.resetScan(line_start - 1);
                break;
            }
            var line_end = line.line_end;
            if (previous_line_end) |prev| {
                if (saw_content) try pending_breaks.append(self.allocator, prev);
            } else {
                body_start = line_start;
            }
            if (!line.blank) {
                for (pending_breaks.items) |line_break| try self.pushProseSpanNode(handle, line_break, line_break + 1, try self.atomAt(line_break));
                pending_breaks.clearRetainingCapacity();
                saw_content = true;
                const display_start = @min(line_start + body_col, line.text_end);
                try self.pushProseLine(handle, display_start, &line_end, try self.atomAt(display_start));
            }
            body_end = line_end;
            previous_line_end = line_end;
            scanner.scan_index = line_end;

            if (line_end >= end) break;
            line_start = line_end + 1;
        }

        if (previous_line_end == null) {
            self.stream.resetScan(header_newline);
            body_start = header_newline;
            body_end = header_newline;
        } else {
            self.stream.resetScan(scanner.scan_index);
        }
        const range = try handle.commit(self.tree.allocator);
        return self.addNodeAtom(.prose, range.start, range.len, 1, body_start, body_end, atom);
    }

    fn pushProseLine(self: *Parser, handle: anytype, start: u32, line_end: *u32, atom: source_mod.Atom) ParseError!void {
        const scanner = &self.stream.scanner;
        self.stream.resetScan(start);
        var end = line_end.*;
        if (end > start and (try scanner.byteAt(end - 1)).? == '\r') end -= 1;
        var gap_start = start;
        while (scanner.scan_index < end) {
            const byte = (try scanner.byteAt(scanner.scan_index)).?;
            if (byte == '\\' and scanner.scan_index + 1 < end) {
                const next = (try scanner.byteAt(scanner.scan_index + 1)).?;
                if (next == '(') {
                    try self.pushProseSpanNode(handle, gap_start, scanner.scan_index, atom);
                    try handle.push(self.tree.allocator, try self.parseProseEscapeNode());
                    if (scanner.scan_index > line_end.*) {
                        const source_end = scanner.end();
                        var new_end = scanner.scan_index;
                        while (new_end < source_end and (try scanner.byteAt(new_end)).? != '\n') new_end += 1;
                        line_end.* = new_end;
                        end = if (new_end > scanner.scan_index and (try scanner.byteAt(new_end - 1)).? == '\r') new_end - 1 else new_end;
                    }
                    gap_start = scanner.scan_index;
                    continue;
                }
                if (next == '\\' and scanner.scan_index + 2 < end and (try scanner.byteAt(scanner.scan_index + 2)).? == '(') {
                    scanner.scan_index += 2;
                    continue;
                }
            }
            scanner.scan_index += 1;
        }
        try self.pushProseSpanNode(handle, gap_start, end, atom);
    }

    fn pushProseSpanNode(self: *Parser, handle: anytype, start: u32, end: u32, atom: source_mod.Atom) ParseError!void {
        if (end <= start) return;
        const gap = try self.addNodeAtom(.span, 0, 0, 0, start, end, atom);
        try handle.push(self.tree.allocator, gap);
    }

    /// A prose literal ~ text / raw literal ~~ text: the sigil switches the rest of the form
    /// into prose/raw mode. The body runs to the end of the physical line; its bytes are captured
    /// verbatim (one leading space after the sigil is dropped) and the span is the captured text,
    /// parallel to a string literal but without quotes.
    ///
    /// A raw literal whose `~~` ends the line captures the following offside body instead: the
    /// multiline string form, mirroring block prose but without markup or escapes. Each body
    /// line is one span child (blank lines are empty spans); the value joins them with newlines.
    fn parseProseLiteral(self: *Parser, kind: syntax.LiteralKind) ParseError!syntax.NodeId {
        const scanner = &self.stream.scanner;
        const sigil = try self.take();
        const end = scanner.end();
        var start = self.tokenEnd(sigil);
        if (start < end and (try scanner.byteAt(start)).? == ' ') start += 1;
        if (kind == .raw) {
            var header_end = start;
            while (header_end < end) : (header_end += 1) {
                const byte = (try scanner.byteAt(header_end)).?;
                if (byte != ' ' and byte != '\t' and byte != '\r') break;
            }
            if (header_end < end and (try scanner.byteAt(header_end)).? == '\n') {
                return self.parseRawBlock(sigil, header_end);
            }
        }
        self.stream.resetScan(start);
        var depth: u32 = 0;
        while (scanner.scan_index < end) {
            const byte = (try scanner.byteAt(scanner.scan_index)).?;
            if (byte == '\n') break;
            switch (byte) {
                '(', '[', '{' => depth += 1,
                ')', ']', '}' => {
                    if (depth == 0) break;
                    depth -= 1;
                },
                else => {},
            }
            scanner.scan_index += 1;
        }
        const text_end = scanner.scan_index;
        self.stream.commitRawCursor();
        return self.addNodeAtom(.literal, @backingInt(kind), 0, 0, start, text_end, try self.atomAt(self.tokenStart(sigil)));
    }

    /// The offside body of a block `~~`: the enclosing block's content column is structural
    /// indentation, exactly as in block prose. Lines land in the literal's extra range as one
    /// span node each: no escape or markup parsing, the raw form stays raw. Interior blank
    /// lines are content; a trailing blank run is the separator before whatever dedents next,
    /// so it stays out of the value.
    fn parseRawBlock(self: *Parser, sigil: syntax.TokenId, header_newline: u32) ParseError!syntax.NodeId {
        const scanner = &self.stream.scanner;
        const end = scanner.end();
        const body_col = try self.stream.blockBodyColumn(sigil);
        var lines: std.ArrayList(syntax.NodeId) = .empty;
        defer lines.deinit(self.tree.allocator);

        var line_start = header_newline + 1;
        var body_start = header_newline;
        var body_end = header_newline;
        var content_lines: usize = 0;
        var saw_line = false;
        while (line_start < end) {
            const line = try scanner.scanOffsideLine(line_start, end);
            if (!line.blank and line.indent < body_col) {
                self.stream.resetScan(line_start - 1);
                break;
            }

            if (!saw_line) body_start = line_start;
            saw_line = true;
            const display_start = @min(line_start + body_col, line.text_end);
            const span_node = try self.addNodeAtom(.span, 0, 0, 0, display_start, line.text_end, try self.atomAt(display_start));
            try lines.append(self.tree.allocator, span_node);
            if (!line.blank) content_lines = lines.items.len;
            body_end = line.line_end;
            // The enclosing form resumes at the body's edge: leave the cursor on each consumed
            // line's end so falling off the input never re-parses body lines as code.
            scanner.scan_index = line.line_end;

            if (line.line_end >= end) break;
            line_start = line.line_end + 1;
        }

        if (!saw_line) scanner.scan_index = header_newline;
        self.stream.resetScan(scanner.scan_index);
        const handle = self.tree.extra.begin();
        defer handle.drop();
        if (content_lines > 0) {
            try handle.pushSlice(self.tree.allocator, lines.items[0..content_lines]);
        } else {
            // Keep one empty span so desugar knows this is an empty block literal rather than
            // an inline `~~` literal whose body lives in the node's own span.
            const empty_line = try self.addNodeAtom(.span, 0, 0, 0, header_newline, header_newline, try self.atomAt(header_newline));
            try handle.push(self.tree.allocator, empty_line);
        }
        const range = try handle.commit(self.tree.allocator);
        return self.addNodeAtom(
            .literal,
            @backingInt(syntax.LiteralKind.raw),
            range.start,
            @intCast(range.len),
            body_start,
            body_end,
            try self.atomAt(self.tokenStart(sigil)),
        );
    }

    fn parseStringTemplate(self: *Parser, str_tok: syntax.TokenId) ParseError!syntax.NodeId {
        _ = try self.take();
        const scanner = &self.stream.scanner;
        const atom = try self.atomAt(self.tokenStart(str_tok));
        const body_start = self.tokenStart(str_tok) + 1;
        const body_end = try scanner.stringBodyEnd(str_tok);
        const guard = self.stream.beginBoundedEnd(body_end);
        defer self.stream.endBoundedEnd(guard);
        self.stream.resetScan(body_start);
        const handle = self.tree.extra.begin();
        defer handle.drop();
        var gap_start = body_start;
        while (scanner.scan_index < body_end) {
            const byte = (try scanner.byteAt(scanner.scan_index)).?;
            if (byte == '\\' and scanner.scan_index + 1 < body_end) {
                const next = (try scanner.byteAt(scanner.scan_index + 1)).?;
                if (next == '(') {
                    try self.pushGapNode(handle, gap_start, scanner.scan_index, atom);
                    try handle.push(self.tree.allocator, (try self.parseProseEscape()).expr);
                    gap_start = scanner.scan_index;
                    continue;
                }
                if (next == '\\') {
                    scanner.scan_index += 2;
                    continue;
                }
            }
            scanner.scan_index += 1;
        }
        try self.pushGapNode(handle, gap_start, body_end, atom);
        const range = try handle.commit(self.tree.allocator);
        self.stream.resetScan(self.tokenEnd(str_tok));
        return self.addNodeAtom(.string, range.start, range.len, 0, self.tokenStart(str_tok), self.tokenEnd(str_tok), atom);
    }

    fn pushGapNode(self: *Parser, handle: anytype, start: u32, end: u32, atom: source_mod.Atom) ParseError!void {
        if (end <= start) return;
        const gap = try self.addNodeAtom(.literal, @backingInt(syntax.LiteralKind.gap), 0, 0, start, end, atom);
        try handle.push(self.tree.allocator, gap);
    }

    fn parseVariant(self: *Parser) ParseError!syntax.NodeId {
        const tag_tok = try self.take();
        return self.addNode(
            .variant,
            self.tree.tokenSymbol(tag_tok),
            0,
            0,
            self.tokenStart(tag_tok),
            self.tokenEnd(tag_tok),
            tag_tok,
        );
    }

    /// 'tag or 'tag <payload> in clause position: matches one variant tag, optionally
    /// binding or further matching its payload. The payload is a single tight pattern, so a
    /// nested variant payload must be parenthesized ('some ('some x)).
    fn parseVariantPattern(self: *Parser) ParseError!syntax.NodeId {
        const tag_tok = try self.take();
        var payload: syntax.NodeId = syntax.missing_node;
        var end = self.tokenEnd(tag_tok);
        if (try self.atPayload()) {
            payload = if (try self.at(.colon)) try self.parsePattern() else try self.parsePatternPrimary();
            end = self.tree.nodeEnd(payload);
        }
        return self.addNode(
            .variant_pattern,
            self.tree.tokenSymbol(tag_tok),
            payload,
            0,
            self.tokenStart(tag_tok),
            end,
            tag_tok,
        );
    }

    /// A variant tag is followed by a payload pattern when the next token starts a tight
    /// pattern and is not the arrow, a guard, or the start of the next column.
    fn atPayload(self: *Parser) ParseError!bool {
        if (try self.atItemEnd() or try self.at(.arrow) or try self.atIf()) return false;
        return switch (self.tree.tokenTag(try self.peek(0))) {
            .identifier, .quoted_identifier, .underscore, .number, .string, .email, .url, .l_paren, .l_brace, .colon => true,
            else => false,
        };
    }

    /// A record pattern {f... [| rest]}: a field is name (pun binder) or name = pattern;
    /// | rest binds the remaining fields.
    fn parseRecordPattern(self: *Parser) ParseError!syntax.NodeId {
        const left = try self.expect(.l_brace);
        var fields: std.ArrayList(syntax.NodeId) = .empty;
        defer fields.deinit(self.tree.allocator);

        var end = self.tokenEnd(left);
        try self.skipCollectionBoundaryNewlines(.r_brace, true);
        while (!try self.at(.r_brace) and !try self.at(.bar) and !try self.atItemEnd()) {
            const field = try self.parseRecordPatternField();
            try fields.append(self.tree.allocator, field);
            end = self.tree.nodeEnd(field);
            try self.skipCollectionBoundaryNewlines(.r_brace, true);
        }
        const tail = try self.parsePatternRowTail(&end);
        try self.skipCollectionBoundaryNewlines(.r_brace, false);
        end = try self.takeClosingEnd(.r_brace, end, left);

        const handle = self.tree.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.tree.allocator, fields.items);
        const range = try handle.commit(self.tree.allocator);
        return self.addNode(.record, range.start, range.len, tail, self.tokenStart(left), end, left);
    }

    fn parseRecordPatternField(self: *Parser) ParseError!syntax.NodeId {
        const name_tok = try self.peek(0);
        switch (self.tree.tokenTag(name_tok)) {
            .identifier, .quoted_identifier => {},
            else => {
                try self.addTokenDiagnostic(.expected_identifier, name_tok, .none);
                _ = try self.take();
                return self.addNodeForToken(.missing, name_tok, 0, 0, 0);
            },
        }
        _ = try self.take();
        const symbol = self.tree.tokenSymbol(name_tok);
        if (try self.at(.equal)) {
            _ = try self.take();
            const value = try self.parsePattern();
            return self.addNode(.field, symbol, value, 0, self.tokenStart(name_tok), self.tree.nodeEnd(value), name_tok);
        }
        return self.addNode(.field, symbol, syntax.missing_node, 0, self.tokenStart(name_tok), self.tokenEnd(name_tok), name_tok);
    }

    fn parseName(self: *Parser) ParseError!syntax.NodeId {
        const tok = try self.take();
        switch (self.tree.tokenTag(tok)) {
            .identifier, .quoted_identifier => {
                const symbol = self.tree.tokenSymbol(tok);
                return self.addNodeForToken(.name, tok, symbol, 0, 0);
            },
            else => {
                try self.addTokenDiagnostic(.expected_identifier, tok, .none);
                return self.addNodeForToken(.missing, tok, 0, 0, 0);
            },
        }
    }

    fn parseMisplacedUnderscore(self: *Parser) ParseError!syntax.NodeId {
        const tok = try self.take();
        try self.addTokenDiagnostic(.misplaced_underscore, tok, .none);
        return self.addNodeForToken(.missing, tok, 0, 0, 0);
    }

    fn parseWildcard(self: *Parser) ParseError!syntax.NodeId {
        const tok = try self.take();
        return self.addNodeForToken(.name, tok, 0, 0, 0);
    }

    /// :T is a bare type literal whose body is ordinary expression syntax; annotating a
    /// value is application of the literal (:T expr groups like any juxtaposition).
    fn parseAnnotation(self: *Parser) ParseError!syntax.NodeId {
        const colon_tok = try self.take();
        self.type_context_depth += 1;
        defer self.type_context_depth -= 1;
        const type_node = try self.parseTypePrimary();
        return self.addNode(
            .type_expr,
            type_node,
            0,
            0,
            self.tokenStart(colon_tok),
            self.tree.nodeEnd(type_node),
            colon_tok,
        );
    }

    /// Parses one tight type atom: a primary, optional adjacent `.member` qualification
    /// (`mod.type`), and trailing `?` optional suffixes.
    fn parseTypePrimary(self: *Parser) ParseError!syntax.NodeId {
        var lhs = try self.parsePrimary();
        while (self.tree.nodeTag(lhs) == .name or self.tree.nodeTag(lhs) == .field_access) {
            if (!try self.at(.dot)) break;
            if (self.tokenStart(try self.peek(0)) > self.lastConsumedEnd(self.tree.nodeEnd(lhs))) break;
            const dot_tok = try self.take();
            const member = try self.peek(0);
            switch (self.tree.tokenTag(member)) {
                .identifier, .quoted_identifier => {
                    _ = try self.take();
                    lhs = try self.addNode(.field_access, lhs, self.tree.tokenSymbol(member), 0, self.tree.nodeStart(lhs), self.tokenEnd(member), dot_tok);
                },
                else => {
                    if (isTerminator(self.tree.tokenTag(member))) {
                        lhs = try self.addNode(.field_access, lhs, sym.Symbol.empty.value(), 0, self.tree.nodeStart(lhs), self.tokenEnd(dot_tok), dot_tok);
                        break;
                    }
                    _ = try self.take();
                    try self.addTokenDiagnostic(.expected_identifier, member, .none);
                    break;
                },
            }
        }
        return self.parseOptionalSuffix(lhs);
    }

    /// T? marks an optional type; the suffix may repeat though nesting is rejected later.
    fn parseOptionalSuffix(self: *Parser, operand: syntax.NodeId) ParseError!syntax.NodeId {
        var lhs = operand;
        while (try self.at(.question)) {
            const question_tok = try self.take();
            lhs = try self.addNode(
                .optional,
                lhs,
                0,
                0,
                self.tree.nodeStart(lhs),
                self.tokenEnd(question_tok),
                question_tok,
            );
        }
        return lhs;
    }

    /// True when `type` in type context is followed by parameter names and `->`, distinguishing
    /// `:(type a b -> ...)` from the bare `:type` primitive.
    fn isTypeLambdaStart(self: *Parser) ParseError!bool {
        var offset: u32 = 1;
        while (true) : (offset += 1) {
            const tag = try self.peekTag(offset);
            switch (tag) {
                .identifier, .quoted_identifier => {},
                .arrow => return offset > 1,
                else => return false,
            }
        }
    }

    fn parseTypeLambda(self: *Parser) ParseError!syntax.NodeId {
        const type_tok = try self.take();
        var params: std.ArrayList(syntax.NodeId) = .empty;
        defer params.deinit(self.tree.allocator);
        while (!try self.at(.arrow) and !try self.atItemEnd() and !try self.atIncompleteArrow()) {
            try params.append(self.tree.allocator, try self.parseTypePrimary());
        }
        _ = try self.expectFnArrow();
        const body = try self.parseExpression(0);

        const handle = self.tree.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.tree.allocator, params.items);
        const range = try handle.commit(self.tree.allocator);
        return self.addNode(
            .type_lambda,
            range.start,
            @intCast(range.len),
            body,
            self.tokenStart(type_tok),
            self.tree.nodeEnd(body),
            type_tok,
        );
    }

    /// A clause is fn <pattern>... [if <guard>] -> <body>. The guard is stored as the
    /// extra slot just past the params, so b stays the param count and fnGuard reads it.
    fn parseFn(self: *Parser) ParseError!syntax.NodeId {
        const fn_tok = try self.take();

        var params: std.ArrayList(syntax.NodeId) = .empty;
        defer params.deinit(self.tree.allocator);
        while (!try self.at(.arrow) and !try self.atItemEnd() and !try self.atIf() and !try self.atIncompleteArrow()) {
            const param = if (self.type_context_depth > 0)
                try self.parseTypePrimary()
            else
                try self.parsePattern();
            try params.append(self.tree.allocator, param);
        }
        var guard: syntax.NodeId = syntax.missing_node;
        if (try self.atIf()) {
            _ = try self.take();
            guard = try self.parseExpression(0);
        }
        const arrow = try self.expectFnArrow();
        const body = try self.parseBody(self.tokenEnd(arrow), .layout);

        const handle = self.tree.extra.begin();
        defer handle.drop();
        try handle.push(self.tree.allocator, guard);
        try handle.pushSlice(self.tree.allocator, params.items);
        const range = try handle.commit(self.tree.allocator);
        return self.addNode(
            .@"fn",
            range.start,
            @intCast(range.len),
            body,
            self.tokenStart(fn_tok),
            self.tree.nodeEnd(body),
            fn_tok,
        );
    }

    fn atIncompleteArrow(self: *Parser) ParseError!bool {
        if (!try self.at(.minus)) return false;
        return switch (try self.peekTag(1)) {
            .eof, .newline, .semicolon, .r_paren, .r_bracket, .r_brace, .invalid => true,
            else => false,
        };
    }

    fn expectFnArrow(self: *Parser) ParseError!syntax.TokenId {
        if (try self.atIncompleteArrow()) {
            const tok = try self.take();
            try self.addTokenDiagnostic(.expected_token, tok, .{ .token_tag = .arrow });
            return tok;
        }
        return self.expect(.arrow);
    }

    fn atIf(self: *Parser) ParseError!bool {
        return self.tokenIs(try self.peek(0), sym.Symbol.@"if");
    }

    fn atElse(self: *Parser) ParseError!bool {
        return self.tokenIs(try self.peek(0), sym.Symbol.@"else");
    }

    /// A type-constructor keyword (table/fn/one-of) that leads a type expression rather
    /// than a value pattern, so a parenthesized parameter holding one parses as a type.
    fn atTypeFormKeyword(self: *Parser) ParseError!bool {
        const tok = try self.peek(0);
        return (try self.tokenIs(tok, sym.Symbol.table)) or
            (try self.tokenIs(tok, sym.Symbol.@"one-of")) or
            (try self.tokenIs(tok, sym.Symbol.@"fn"));
    }

    /// A parametric type application ((task a), (state a), (dict k v), (face a)) leading a
    /// parenthesized fn-type parameter: an ordinary application expression the checker reads as a type.
    fn atTypeApplicationKeyword(self: *Parser) ParseError!bool {
        const tok = try self.peek(0);
        return (try self.tokenIs(tok, sym.Symbol.task)) or
            (try self.tokenIs(tok, sym.Symbol.state)) or
            (try self.tokenIs(tok, sym.Symbol.dict)) or
            (try self.tokenIs(tok, sym.Symbol.face));
    }

    /// A clause column: :T name typed bind, a 'tag [payload] variant pattern, or a bare
    /// pattern (name binder / wildcard, literal, parenthesized pattern, record).
    fn parsePattern(self: *Parser) ParseError!syntax.NodeId {
        if (try self.at(.colon)) {
            const colon_tok = try self.take();
            const type_node = blk: {
                self.type_context_depth += 1;
                defer self.type_context_depth -= 1;
                break :blk try self.parseTypePrimary();
            };
            var end = self.tree.nodeEnd(type_node);
            var name_symbol: syntax.SymbolId = 0;
            var explicit_wildcard = false;
            const next = try self.peek(0);
            switch (self.tree.tokenTag(next)) {
                .identifier, .quoted_identifier => {
                    if (try self.tokenIs(next, sym.Symbol.true) or
                        try self.tokenIs(next, sym.Symbol.false) or
                        try self.tokenIs(next, sym.Symbol.null))
                    {
                        const inner = try self.parsePatternPrimary();
                        return self.addNode(.typed_pattern, inner, type_node, 0, self.tokenStart(colon_tok), self.tree.nodeEnd(inner), colon_tok);
                    }
                    name_symbol = self.tree.tokenSymbol(next);
                    _ = try self.take();
                    end = self.tokenEnd(next);
                },
                .underscore => {
                    explicit_wildcard = true;
                    _ = try self.take();
                    end = self.tokenEnd(next);
                },
                .l_paren, .l_brace, .l_bracket, .number, .string, .email, .url => {
                    const inner = try self.parsePatternPrimary();
                    return self.addNode(.typed_pattern, inner, type_node, 0, self.tokenStart(colon_tok), self.tree.nodeEnd(inner), colon_tok);
                },
                .variant => {
                    const inner = try self.parseVariantPattern();
                    return self.addNode(.typed_pattern, inner, type_node, 0, self.tokenStart(colon_tok), self.tree.nodeEnd(inner), colon_tok);
                },
                else => {},
            }
            return self.addNode(.bind_pattern, name_symbol, type_node, @intFromBool(explicit_wildcard), self.tokenStart(colon_tok), end, colon_tok);
        }
        if (try self.at(.variant)) return self.parseVariantPattern();
        return self.parsePatternPrimary();
    }

    /// A single tight pattern: a binder name (or _ wildcard), a literal, a record pattern,
    /// or a parenthesized pattern.
    fn parsePatternPrimary(self: *Parser) ParseError!syntax.NodeId {
        const tok = try self.peek(0);
        if (self.nesting_depth >= max_nesting_depth) {
            const boundary = isExpressionBoundary(self.tree.tokenTag(tok));
            try self.addSpanDiagnostic(.expected_expression, if (boundary) syntax.Span{ .start = self.tokenStart(tok), .len = 0 } else self.tree.tokenSpan(tok), .none);
            if (boundary) {
                const start = self.tokenStart(tok);
                return self.addNode(.missing, 0, 0, 0, start, start, tok);
            }
            _ = try self.take();
            return self.addNodeForToken(.missing, tok, 0, 0, 0);
        }
        self.nesting_depth += 1;
        defer self.nesting_depth -= 1;
        switch (self.tree.tokenTag(tok)) {
            .identifier, .quoted_identifier => {
                if (try self.tokenIs(tok, sym.Symbol.true) or try self.tokenIs(tok, sym.Symbol.false)) {
                    const kind: syntax.LiteralKind = if (try self.tokenIs(tok, sym.Symbol.true)) .true else .false;
                    _ = try self.take();
                    return self.addNodeForToken(.literal, tok, @backingInt(kind), 0, 0);
                }
                if (try self.tokenIs(tok, sym.Symbol.null)) {
                    _ = try self.take();
                    return self.addNodeForToken(.literal, tok, @backingInt(syntax.LiteralKind.null), 0, 0);
                }
                return self.parseName();
            },
            .underscore => return self.parseWildcard(),
            .number, .string, .email, .url => {
                _ = try self.take();
                return self.addNodeForToken(.literal, tok, @backingInt(literalKindFor(self.tree.tokenTag(tok))), 0, 0);
            },
            .l_paren => {
                _ = try self.take();
                // A parenthesized type form ((table ...), (fn ...), (one-of ...)) appears in a
                // fn type's parameter or result; it is not a value pattern, so parse it as the
                // type expression it is. Everything else is a grouped pattern.
                const inner = if (try self.atTypeFormKeyword())
                    try self.parseOptionalSuffix(try self.parsePrimary())
                else if (try self.atTypeApplicationKeyword())
                    try self.parseOptionalSuffix(try self.parseExpression(0))
                else
                    try self.parsePattern();
                _ = try self.takeClosingEnd(.r_paren, self.tree.nodeEnd(inner), tok);
                return inner;
            },
            .l_brace => return self.parseRecordPattern(),
            .l_bracket => return self.parseListPattern(),
            .bar => return self.parseTable(),
            else => {
                _ = try self.take();
                try self.addTokenDiagnostic(.expected_expression, tok, .none);
                return self.addNodeForToken(.missing, tok, 0, 0, 0);
            },
        }
    }

    /// A list pattern [e0 e1 ...] (exact length) or [e0 e1 | tail] (a prefix and the rest):
    /// elements are full patterns; tail binds the remaining list (a name or _).
    fn parseListPattern(self: *Parser) ParseError!syntax.NodeId {
        const left = try self.expect(.l_bracket);
        var elements: std.ArrayList(syntax.NodeId) = .empty;
        defer elements.deinit(self.tree.allocator);

        var end = self.tokenEnd(left);
        try self.skipCollectionBoundaryNewlines(.r_bracket, true);
        while (!try self.at(.r_bracket) and !try self.at(.bar) and !try self.atItemEnd()) {
            const element = if (try self.at(.colon))
                try self.parsePattern()
            else
                try self.parsePatternPrimary();
            try elements.append(self.tree.allocator, element);
            end = self.tree.nodeEnd(element);
            try self.skipCollectionBoundaryNewlines(.r_bracket, true);
        }
        var tail: syntax.NodeId = syntax.missing_node;
        if (try self.at(.bar)) {
            _ = try self.take();
            tail = try self.parsePatternPrimary();
            end = self.tree.nodeEnd(tail);
            try self.skipCollectionBoundaryNewlines(.r_bracket, false);
        }
        end = try self.takeClosingEnd(.r_bracket, end, left);

        const handle = self.tree.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.tree.allocator, elements.items);
        const range = try handle.commit(self.tree.allocator);
        return self.addNode(.list_pattern, range.start, range.len, tail, self.tokenStart(left), end, left);
    }

    /// An if chain is a flat list of if cond -> body arms followed by an optional else -> body
    /// fallback. The condition and body are full expressions, both delimited by the arrow and the
    /// next if/else keyword.
    fn parseIf(self: *Parser) ParseError!syntax.NodeId {
        const if_tok = try self.peek(0);
        const chain_col = try self.columnOf(self.tokenStart(if_tok));
        try self.stream.pushIfChainColumn(chain_col);
        defer self.stream.popIfChainColumn();
        var end = self.tokenEnd(if_tok);

        var arms: std.ArrayList(syntax.NodeId) = .empty;
        defer arms.deinit(self.tree.allocator);
        while (true) {
            try self.skipIfContinuation(chain_col);
            const arm_tok = try self.peek(0);
            const cond = if (try self.tokenIs(arm_tok, sym.Symbol.@"if")) cond: {
                _ = try self.take();
                break :cond try self.parseExpression(0);
            } else if (try self.tokenIs(arm_tok, sym.Symbol.@"else")) cond: {
                _ = try self.take();
                break :cond syntax.missing_node;
            } else break;
            const arrow = try self.expect(.arrow);
            const body = try self.parseBody(self.tokenEnd(arrow), .arm);
            try arms.append(self.tree.allocator, cond);
            try arms.append(self.tree.allocator, body);
            end = self.tree.nodeEnd(body);
        }

        return self.addNodeWithChildren(.@"if", arms.items, self.tokenStart(if_tok), end, if_tok);
    }

    fn parseReturn(self: *Parser) ParseError!syntax.NodeId {
        const tok = try self.take();
        const value = if (try self.atItemEnd()) blk: {
            try self.addTokenDiagnostic(.expected_expression, tok, .none);
            break :blk try self.addNodeForToken(.missing, tok, 0, 0, 0);
        } else try self.parseInfix(1, true);
        return self.addNode(.@"return", value, 0, 0, self.tokenStart(tok), self.tree.nodeEnd(value), tok);
    }

    /// handle !tag [param] -> body installs a handler that scopes over the rest of the
    /// enclosing block (Koka with): the remaining block items are its handled computation,
    /// supplied by the scope at desugar. The handle node itself carries only the clause.
    fn parseHandle(self: *Parser) ParseError!syntax.NodeId {
        const handle_tok = try self.take();

        var tag_symbol: syntax.SymbolId = 0;
        const tag_tok = try self.peek(0);
        if (self.tree.tokenTag(tag_tok) == .effect) {
            _ = try self.take();
            tag_symbol = self.tree.tokenSymbol(tag_tok);
        } else {
            try self.addTokenDiagnostic(.expected_expression, tag_tok, .none);
        }

        var param_symbol: syntax.SymbolId = 0;
        if (try self.at(.underscore)) {
            _ = try self.take();
        } else if (try self.peekTag(0) == .identifier and !try self.atStatementEnd()) {
            const param_tok = try self.take();
            param_symbol = self.tree.tokenSymbol(param_tok);
        }
        const arrow = try self.expect(.arrow);
        const body = try self.parseBody(self.tokenEnd(arrow), .layout);

        const handle = self.tree.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.tree.allocator, &.{ tag_symbol, param_symbol, body, syntax.missing_node });
        const range = try handle.commit(self.tree.allocator);
        return self.addNode(
            .handle,
            range.start,
            range.len,
            0,
            self.tokenStart(handle_tok),
            self.tree.nodeEnd(body),
            handle_tok,
        );
    }

    fn parseTypeOf(self: *Parser) ParseError!syntax.NodeId {
        const tok = try self.take();
        const operand = try self.parseUnary();
        return self.addNode(.type_of, operand, 0, 0, self.tokenStart(tok), self.tree.nodeEnd(operand), tok);
    }

    fn parseParen(self: *Parser) ParseError!syntax.NodeId {
        const left = try self.expect(.l_paren);

        if (try self.at(.r_paren)) {
            const right = try self.take();
            return self.addNodeWithChildren(.group, &.{}, self.tokenStart(left), self.tokenEnd(right), left);
        }

        if (try self.peekTag(0) == .identifier and try self.peekTag(1) == .equal) {
            const field = try self.parseField();
            _ = try self.takeClosingEnd(.r_paren, self.tree.nodeEnd(field), left);
            return field;
        }

        const inner = try self.parseExpression(0);
        _ = try self.takeClosingEnd(.r_paren, self.tree.nodeEnd(inner), left);
        self.tree.markGroupParenthesized(inner);
        return inner;
    }

    fn parseList(self: *Parser) ParseError!syntax.NodeId {
        const left = try self.expect(.l_bracket);
        var items: std.ArrayList(syntax.NodeId) = .empty;
        defer items.deinit(self.tree.allocator);

        var end = self.tokenEnd(left);
        // An item is a unary operand: whitespace separates items, so infix does not flow
        // ([1 -5] is two items) and a computed item opts back in with parens.
        try self.skipCollectionBoundaryNewlines(.r_bracket, false);
        while (!try self.at(.r_bracket) and !(try self.atItemEnd() and !try self.at(.comment))) {
            const item = if (try self.at(.comment)) try self.parseComment() else try self.parseUnary();
            try items.append(self.tree.allocator, item);
            end = self.tree.nodeEnd(item);
            try self.skipCollectionBoundaryNewlines(.r_bracket, false);
        }
        end = try self.takeClosingEnd(.r_bracket, end, left);

        return self.addNodeWithChildren(.list, items.items, self.tokenStart(left), end, left);
    }

    fn parseRecord(self: *Parser) ParseError!syntax.NodeId {
        const left = try self.expect(.l_brace);
        var fields: std.ArrayList(syntax.NodeId) = .empty;
        defer fields.deinit(self.tree.allocator);

        var end = self.tokenEnd(left);
        try self.skipCollectionBoundaryNewlines(.r_brace, true);
        while (!try self.at(.r_brace) and !try self.at(.bar) and !(try self.atItemEnd() and !try self.at(.comment))) {
            const field = if (try self.at(.comment)) try self.parseComment() else try self.parseField();
            try fields.append(self.tree.allocator, field);
            end = self.tree.nodeEnd(field);
            try self.skipCollectionBoundaryNewlines(.r_brace, true);
        }
        const tail = try self.parseRowTail(&end);
        try self.skipCollectionBoundaryNewlines(.r_brace, false);
        end = try self.takeClosingEnd(.r_brace, end, left);

        const handle = self.tree.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.tree.allocator, fields.items);
        const range = try handle.commit(self.tree.allocator);
        return self.addNode(.record, range.start, range.len, tail, self.tokenStart(left), end, left);
    }

    /// A pattern row tail binds the unmatched fields; `_` explicitly discards them.
    fn parsePatternRowTail(self: *Parser, end: *u32) ParseError!syntax.NodeId {
        if (!try self.at(.bar)) return syntax.missing_node;
        _ = try self.take();
        const tail = try self.parsePatternPrimary();
        end.* = self.tree.nodeEnd(tail);
        return tail;
    }

    /// | t after the fields leaves the row open with tail t.
    fn parseRowTail(self: *Parser, end: *u32) ParseError!syntax.NodeId {
        if (!try self.at(.bar)) return syntax.missing_node;
        _ = try self.take();
        const tail = try self.parseOperand();
        end.* = self.tree.nodeEnd(tail);
        return tail;
    }

    /// A field is name = value, a bare name pun, or a positional value (symbol 0).
    fn parseField(self: *Parser) ParseError!syntax.NodeId {
        const first_tok = try self.peek(0);
        switch (self.tree.tokenTag(first_tok)) {
            .identifier, .quoted_identifier => {},
            else => {
                const value = try self.parseOperand();
                return self.addNode(
                    .field,
                    0,
                    value,
                    0,
                    self.tree.nodeStart(value),
                    self.tree.nodeEnd(value),
                    first_tok,
                );
            },
        }

        const name_tok = try self.take();
        const symbol = self.tree.tokenSymbol(name_tok);
        if (try self.at(.equal)) {
            _ = try self.take();
            const value = try self.parseOperand();
            return self.addNode(.field, symbol, value, 0, self.tokenStart(name_tok), self.tree.nodeEnd(value), name_tok);
        }

        return self.addNode(.field, symbol, syntax.missing_node, 0, self.tokenStart(name_tok), self.tokenEnd(name_tok), name_tok);
    }

    /// A resolved query head: the verb it names and how many tokens spell it. A bare verb is
    /// one token; a chart mark is three (`chart` `.` `bar`).
    const QueryHead = struct {
        verb: sym.Symbol,
        tokens: u8,
    };

    /// The query verb at the head position, or null. `tok` must be the token at peek(0), since
    /// a chart mark's spelling continues past it. select/filter/sort/group are special forms;
    /// the parser switches into a verb-specific spec grammar after them.
    fn queryVerb(self: *Parser, tok: syntax.TokenId) ParseError!?QueryHead {
        switch (self.tree.tokenTag(tok)) {
            .identifier, .quoted_identifier => {},
            else => return null,
        }
        inline for (sym.query_verbs) |verb| {
            if (try self.tokenIs(tok, verb)) return .{ .verb = verb, .tokens = 1 };
        }
        if (try self.tokenIs(tok, sym.chart_namespace)) return self.namespacedMarkHead(&sym.chart_marks);
        if (try self.tokenIs(tok, sym.view_namespace)) return self.namespacedMarkHead(&sym.view_marks);
        return null;
    }

    /// `chart` and `view` at a query head are namespaces whose mark/face follows a dot, resolved
    /// lexically so the member names stay free for user bindings. A bare `chart` or `view` is an
    /// ordinary name.
    fn namespacedMarkHead(self: *Parser, comptime marks: []const sym.Symbol) ParseError!?QueryHead {
        if (try self.peekTag(1) != .dot) return null;
        const mark_tok = try self.peek(2);
        switch (self.tree.tokenTag(mark_tok)) {
            .identifier, .quoted_identifier => {},
            else => return null,
        }
        inline for (marks) |mark| {
            if (try self.tokenIs(mark_tok, mark)) return .{ .verb = mark, .tokens = 3 };
        }
        return null;
    }

    /// Consumes the tokens spelling a query head and returns its last one: the verb itself,
    /// or the mark in `chart.bar`. Callers keep peek(0) for the head's start and atom.
    fn takeQueryHead(self: *Parser, head: QueryHead) ParseError!syntax.TokenId {
        var last = try self.take();
        var taken: u8 = 1;
        while (taken < head.tokens) : (taken += 1) last = try self.take();
        return last;
    }

    /// A query verb in expression position: the verb keyword, then a single table operand
    /// (atom + suffixes, no application), then the verb-specific spec.
    fn parseQuery(self: *Parser, head: QueryHead) ParseError!syntax.NodeId {
        const verb_tok = try self.peek(0);
        const head_end = try self.takeQueryHead(head);
        const table = try self.parsePostfix();
        return self.parseQueryBody(head.verb, verb_tok, head_end, table);
    }

    /// Builds the query node from a verb, the token range spelling its head, and an
    /// already-parsed table (the leading operand, or the value piped in via |>). The spec runs
    /// to the next |> or statement terminator. `verb_tok` starts the head and anchors the
    /// node's atom; `head_end` is its last token, which differs only for `chart.<mark>`.
    fn parseQueryBody(
        self: *Parser,
        verb: sym.Symbol,
        verb_tok: syntax.TokenId,
        head_end: syntax.TokenId,
        table: syntax.NodeId,
    ) ParseError!syntax.NodeId {
        const handle = self.tree.extra.begin();
        defer handle.drop();
        try handle.push(self.tree.allocator, table);

        var end = @max(self.tree.nodeEnd(table), self.tokenEnd(head_end));
        switch (verb) {
            .filter, .map, .aggregate => {
                const spec = try self.parseQueryExpr(true);
                try handle.push(self.tree.allocator, spec);
                end = self.tree.nodeEnd(spec);
            },
            .sort => {
                while (!try self.atQueryEnd()) {
                    const key = try self.parseSortKey();
                    try handle.push(self.tree.allocator, key);
                    end = self.tree.nodeEnd(key);
                }
            },
            .flatten, .distinct, .reverse => end = @max(end, self.tokenEnd(head_end)), // no spec; a piped table sits left of the verb
            .board, .calendar, .@"drop-null" => { // bare columns like sort keys
                while (!try self.atQueryEnd()) {
                    const column = try self.parsePostfix();
                    try handle.push(self.tree.allocator, column);
                    end = self.tree.nodeEnd(column);
                }
            },
            .reshape => {
                while (!try self.atQueryEnd()) {
                    const field = try self.parseReshapeField();
                    try handle.push(self.tree.allocator, field);
                    end = self.tree.nodeEnd(field);
                }
            },
            .compose => {
                const body_column = try self.chartBodyColumn(head_end);
                if (body_column) |column| try self.pushLayout(column);
                defer if (body_column != null) self.popLayout();
                while (true) {
                    while (try self.atChartLayerSeparator()) _ = try self.take();
                    if (try self.atQueryEnd()) break;
                    const layer = try self.parseChartLayer();
                    try handle.push(self.tree.allocator, layer);
                    end = self.tree.nodeEnd(layer);
                }
            },
            .embed, .lookup => { // second table, then join-key specs: L (≡ L == L) or L == R, parens optional; lookup also accepts trailing Col = default fields
                const t2 = try self.parsePostfix();
                try handle.push(self.tree.allocator, t2);
                end = @max(self.tree.nodeEnd(t2), self.tokenEnd(head_end));
                while (!try self.atQueryEnd()) {
                    const paren = try self.at(.l_paren);
                    if (verb == .lookup and !paren and
                        (try self.peekTag(0) == .identifier or try self.peekTag(0) == .quoted_identifier) and
                        try self.peekTag(1) == .equal)
                    {
                        const field = try self.parseProjectionField();
                        end = self.tree.nodeEnd(field);
                        try handle.push(self.tree.allocator, field);
                        continue;
                    }
                    const open_tok = if (paren) try self.take() else syntax.missing_node;
                    const lhs = try self.parsePostfix();
                    var rhs = lhs;
                    if (try self.at(.equal_equal)) {
                        _ = try self.take();
                        rhs = try self.parsePostfix();
                    }
                    end = if (paren) try self.takeClosingEnd(.r_paren, self.tree.nodeEnd(rhs), open_tok) else self.tree.nodeEnd(rhs);
                    try handle.push(self.tree.allocator, lhs);
                    try handle.push(self.tree.allocator, rhs);
                }
            },
            .select, .extend, .table => {
                while (!try self.atQueryEnd()) {
                    const field = try self.parseProjectionField();
                    try handle.push(self.tree.allocator, field);
                    end = self.tree.nodeEnd(field);
                }
            },
            else => { // group, running, or single-mark chart sugar
                while (!try self.atQueryEnd()) {
                    const field = try self.parseQueryField();
                    try handle.push(self.tree.allocator, field);
                    end = self.tree.nodeEnd(field);
                }
            },
        }
        const range = try handle.commit(self.tree.allocator);
        return self.addNode(.query, range.start, range.len, verb.value(), self.tokenStart(verb_tok), end, verb_tok);
    }

    /// A reshape spec:
    ///   Key          keep/key column
    ///   Month..      pivot spread axis
    ///   V = sum X    pivot cell aggregate
    ///   Month = [Jan Feb] Amount  unpivot source columns into axis/value columns
    fn parseReshapeField(self: *Parser) ParseError!syntax.NodeId {
        const name_tok = try self.expectName();
        const symbol = self.nameSymbol(name_tok);
        const name_end = self.nameEnd(name_tok, self.tokenStart(name_tok));
        if (try self.at(.dot_dot)) {
            const dots = try self.take();
            return self.addNode(.reshape_spread, symbol, syntax.missing_node, 0, self.tokenStart(name_tok), self.tokenEnd(dots), name_tok);
        }
        if (try self.at(.equal)) {
            _ = try self.take();
            if (try self.at(.l_bracket)) {
                const columns = try self.parseList();
                const value_tok = try self.expectName();
                const value_sym = self.nameSymbol(value_tok);
                const end = self.nameEnd(value_tok, self.tree.nodeEnd(columns));
                return self.addNode(.reshape_unpivot, symbol, columns, value_sym, self.tokenStart(name_tok), end, name_tok);
            }
            const value = try self.parseQueryExpr(true);
            return self.addNode(.field, symbol, value, 0, self.tokenStart(name_tok), self.tree.nodeEnd(value), name_tok);
        }
        return self.addNode(.field, symbol, syntax.missing_node, 0, self.tokenStart(name_tok), name_end, name_tok);
    }

    fn chartBodyColumn(self: *Parser, head_tok: syntax.TokenId) ParseError!?u32 {
        return self.stream.scanner.chartBodyColumn(head_tok, self.layoutTop() orelse 0);
    }

    fn atChartLayerSeparator(self: *Parser) ParseError!bool {
        if (!try self.at(.newline)) return false;
        const top = self.layoutTop() orelse 0;
        if (self.tree.tokenSymbol(try self.peek(0)) < top) return false;
        if (try self.peekTag(1) == .l_paren) return true;
        if (try self.peekTag(2) == .equal) return false;
        return try self.atChartLayerStart(try self.peek(1));
    }

    fn atChartLayerStart(self: *Parser, tok: syntax.TokenId) ParseError!bool {
        if (self.tree.tokenTag(tok) != .identifier) return false;
        inline for (sym.chart_body_entries) |mark| {
            if (try self.tokenIs(tok, mark)) return true;
        }
        return false;
    }

    /// A chart entry is a data layer like (bar x=... y=...) or an option field like
    /// (height = 320); on its own line an option keeps the parens so the line does not read
    /// as a scope binding, while line-form layers need none.
    fn parseChartLayer(self: *Parser) ParseError!syntax.NodeId {
        const paren = try self.at(.l_paren);
        const start_tok = if (paren) try self.take() else syntax.missing_node;
        const mark_tok = try self.expect(.identifier);
        const mark = self.nameSymbol(mark_tok);
        const mark_end = self.nameEnd(mark_tok, self.tokenStart(mark_tok));

        if (try self.at(.equal)) {
            _ = try self.take();
            const value = try self.parseQueryExpr(false);
            const end = if (paren) try self.takeClosingEnd(.r_paren, self.tree.nodeEnd(value), start_tok) else self.tree.nodeEnd(value);
            return self.addNode(.field, mark, value, 0, self.tokenStart(mark_tok), end, mark_tok);
        }

        const handle = self.tree.extra.begin();
        defer handle.drop();
        var end = mark_end;
        while (!try self.atQueryEnd()) {
            const field = try self.parseQueryField();
            try handle.push(self.tree.allocator, field);
            end = self.tree.nodeEnd(field);
        }
        if (paren) end = try self.takeClosingEnd(.r_paren, end, start_tok);
        const range = try handle.commit(self.tree.allocator);
        const record = try self.addNode(.record, range.start, range.len, syntax.missing_node, self.tokenStart(mark_tok), end, mark_tok);
        return self.addNode(.field, mark, record, 0, self.tokenStart(mark_tok), end, mark_tok);
    }

    /// A verb spec ends at a statement terminator, a |> (next stage), or a => (an assertion
    /// or example operator absorbing the whole verb expression).
    fn atQueryEnd(self: *Parser) ParseError!bool {
        return try self.atItemEnd() or try self.at(.pipe) or try self.at(.fat_arrow);
    }

    /// A row-scoped expression in a verb spec. Parsed at precedence 2 so it stops at |> and =>
    /// (both precedence <=1) rather than swallowing the rest of the pipeline: but `or` and
    /// `or-else` share |>'s precedence, so they are folded in explicitly here.
    fn parseQueryExpr(self: *Parser, apps: bool) ParseError!syntax.NodeId {
        var lhs = try self.parseInfix(syntax.Precedence.@"and", apps);
        while (true) {
            const peeked = try self.peek(0);
            const op: syntax.Operator = if (try self.tokenIs(peeked, sym.Symbol.@"or"))
                .@"or"
            else if (try self.tokenIs(peeked, sym.Symbol.@"or-else"))
                .or_else
            else
                break;
            const op_tok = try self.take();
            const rhs = try self.parseInfix(syntax.Precedence.@"and", apps);
            lhs = try self.addNode(.binary, lhs, @backingInt(op), rhs, self.tree.nodeStart(lhs), self.tree.nodeEnd(rhs), op_tok);
        }
        return lhs;
    }

    /// A select or extend field: everything parseQueryField accepts, plus a parenthesized
    /// column expression `(Price |> usd)` or `(bold Name)` whose output column name comes from
    /// the same column seed as a decorated table header.
    fn parseProjectionField(self: *Parser) ParseError!syntax.NodeId {
        if (try self.at(.l_paren)) {
            const first_tok = try self.peek(0);
            const value = try self.parseParen();
            const end = self.lastConsumedEnd(self.tree.nodeEnd(value));
            const seed = self.columnPresentationSeed(value) orelse {
                try self.addTokenDiagnostic(.expected_identifier, first_tok, .none);
                return self.addNode(.missing, 0, 0, 0, self.tokenStart(first_tok), end, first_tok);
            };
            if (seed.annotation != syntax.missing_node) {
                try self.addTokenDiagnostic(.expected_identifier, first_tok, .none);
                return self.addNode(.missing, 0, 0, 0, self.tokenStart(first_tok), end, first_tok);
            }
            return self.addNode(
                .inferred_field,
                seed.name,
                value,
                0,
                self.tokenStart(first_tok),
                end,
                first_tok,
            );
        }
        return self.parseQueryField();
    }

    /// A select/group field follows the record-field grammar, bounded by the pipeline: a bare
    /// name picks a column (the record pun), and name = value parses the value exactly as a
    /// record field does: operators flow, bare application is disabled, so a call takes
    /// parens and the next bare name always starts a new field.
    fn parseQueryField(self: *Parser) ParseError!syntax.NodeId {
        if (try self.at(.minus)) { // -Name: drop the column (select only; check judges the context)
            const minus = try self.take();
            const dropped = try self.expectName();
            const end = self.nameEnd(dropped, self.tokenEnd(minus));
            return self.addNode(.drop_field, self.nameSymbol(dropped), syntax.missing_node, 0, self.tokenStart(minus), end, minus);
        }
        const name_tok = try self.expectName();
        const symbol = self.nameSymbol(name_tok);
        const name_end = self.nameEnd(name_tok, self.tokenStart(name_tok));
        if (try self.at(.equal)) {
            _ = try self.take();
            const value = try self.parseQueryExpr(false);
            return self.addNode(.field, symbol, value, 0, self.tokenStart(name_tok), self.tree.nodeEnd(value), name_tok);
        }
        return self.addNode(.field, symbol, syntax.missing_node, 0, self.tokenStart(name_tok), name_end, name_tok);
    }

    /// A sort key: an optional leading - (descending, kept as a unary neg marker that
    /// desugar peels) then a single key operand. Computed keys need parentheses (-(count x)).
    fn parseSortKey(self: *Parser) ParseError!syntax.NodeId {
        if (try self.at(.minus)) {
            const minus = try self.take();
            const key = try self.parsePostfix();
            return self.addNode(.unary, @backingInt(syntax.Operator.neg), key, 0, self.tokenStart(minus), self.tree.nodeEnd(key), minus);
        }
        return self.parsePostfix();
    }

    fn parseOneOf(self: *Parser) ParseError!syntax.NodeId {
        const one_of_tok = try self.take();
        var end = self.tokenEnd(one_of_tok);

        var columns: std.ArrayList(syntax.NodeId) = .empty;
        defer columns.deinit(self.tree.allocator);
        while (!try self.at(.bar) and !try self.atItemEnd()) {
            const name_tok = try self.take();
            switch (self.tree.tokenTag(name_tok)) {
                .identifier, .quoted_identifier => {},
                else => {
                    try self.addTokenDiagnostic(.expected_identifier, name_tok, .none);
                    break;
                },
            }

            var annotation: syntax.NodeId = syntax.missing_node;
            if (try self.at(.equal)) {
                _ = try self.take();
                annotation = try self.parseOperand();
            }
            const column_end = if (annotation == syntax.missing_node) self.tokenEnd(name_tok) else self.tree.nodeEnd(annotation);
            const column = try self.addNode(.column, self.tree.tokenSymbol(name_tok), annotation, 0, self.tokenStart(name_tok), column_end, name_tok);
            try columns.append(self.tree.allocator, column);
            end = column_end;
        }

        const tail = try self.parseRowTail(&end);

        const payload = self.tree.extra.begin();
        defer payload.drop();
        // A one-of shares the table payload layout: columns, no rows, none on the header line.
        try payload.push(self.tree.allocator, @intCast(columns.items.len));
        try payload.push(self.tree.allocator, 0);
        try payload.push(self.tree.allocator, 0);
        for (columns.items) |column| {
            try payload.push(self.tree.allocator, column);
        }
        const range = try payload.commit(self.tree.allocator);
        return self.addNode(.one_of, range.start, range.len, tail, self.tokenStart(one_of_tok), end, one_of_tok);
    }

    /// A value-context header item is [:type] name (prefix annotation like a fn parameter); a
    /// type-context header keeps name [= type] (after : the header is type-land, matching record
    /// types). Value tables are always row literals.
    fn parseTable(self: *Parser) ParseError!syntax.NodeId {
        const open_tok = try self.take();
        var end = self.tokenEnd(open_tok);

        var columns: std.ArrayList(syntax.NodeId) = .empty;
        defer columns.deinit(self.tree.allocator);
        while (!try self.at(.bar) and !try self.atItemEnd()) {
            var role: syntax.ColumnRole = .none;
            var attr_start: ?u32 = null;
            var attr_tok: ?syntax.TokenId = null;
            if (self.type_context_depth == 0 and try self.at(.attr)) {
                const tok = try self.take();
                attr_start = self.tokenStart(tok);
                attr_tok = tok;
                const attr_name = self.tree.symbols.name(self.tree.tokenSymbol(tok));
                if (std.mem.eql(u8, attr_name, "key")) {
                    role = .key;
                } else if (std.mem.eql(u8, attr_name, "owner")) {
                    role = .owner;
                } else {
                    try self.addTokenDiagnostic(.invalid_column_attribute, tok, .none);
                }
            }
            if (self.type_context_depth == 0 and try self.at(.l_paren)) {
                const first_tok = try self.peek(0);
                const presentation = try self.parseOperand();
                const seed = self.columnPresentationSeed(presentation) orelse {
                    try self.addTokenDiagnostic(.expected_identifier, first_tok, .none);
                    break;
                };
                const col_end = self.lastConsumedEnd(self.tree.nodeEnd(presentation));
                const column = try self.addNode(
                    .column,
                    seed.name,
                    seed.annotation,
                    presentation,
                    attr_start orelse self.tokenStart(first_tok),
                    col_end,
                    attr_tok orelse first_tok,
                );
                self.tree.nodes.items[column].flags = @intFromEnum(role);
                try columns.append(self.tree.allocator, column);
                end = col_end;
                continue;
            }
            var annotation: syntax.NodeId = syntax.missing_node;
            var column_start: u32 = attr_start orelse 0;
            if (self.type_context_depth == 0 and try self.at(.colon)) {
                const colon_tok = try self.peek(0);
                if (attr_start == null) column_start = self.tokenStart(colon_tok);
                annotation = try self.parseAnnotation();
            }
            const name_tok = try self.take();
            switch (self.tree.tokenTag(name_tok)) {
                .identifier, .quoted_identifier => {},
                else => {
                    try self.addTokenDiagnostic(.expected_identifier, name_tok, .none);
                    break;
                },
            }
            if (attr_start == null and annotation == syntax.missing_node) column_start = self.tokenStart(name_tok);

            var column_end = if (annotation == syntax.missing_node) self.tokenEnd(name_tok) else @max(self.tokenEnd(name_tok), self.tree.nodeEnd(annotation));
            if (self.type_context_depth != 0 and try self.at(.equal)) {
                _ = try self.take();
                annotation = try self.parseOperand();
                column_end = self.tree.nodeEnd(annotation);
            }
            const column = try self.addNode(.column, self.tree.tokenSymbol(name_tok), annotation, 0, column_start, column_end, attr_tok orelse name_tok);
            self.tree.nodes.items[column].flags = @intFromEnum(role);
            try columns.append(self.tree.allocator, column);
            end = column_end;
        }

        end = try self.takeClosingEnd(.bar, end, open_tok);

        const payload = self.tree.extra.begin();
        defer payload.drop();

        const column_count = columns.items.len;
        // The row model of syntax.Node.Table: a row is the cells starting on one line, except
        // on the header line, where they flow in groups of column_count. Each row gets one
        // handle (rowAnchor): the atom of the line break before it, or on the header line its
        // first cell. Runtime row keys and the mutation planner meet on it.
        var row_counts: std.ArrayList(u32) = .empty;
        defer row_counts.deinit(self.tree.allocator);
        var header_rows: u32 = 0;
        var row_anchors: std.ArrayList(u32) = .empty;
        defer row_anchors.deinit(self.tree.allocator);
        var cells: std.ArrayList(syntax.NodeId) = .empty;
        defer cells.deinit(self.tree.allocator);

        if (self.type_context_depth == 0) {
            const header_line = try self.lineStartOf(self.tokenStart(open_tok));
            var cell_index: usize = 0;
            var current_row_start: u32 = header_line;
            var current_row_count: u32 = 0;
            // Cells run to the statement end, or to a |>/=> that consumes the table as a whole: so a
            // table literal can sit on the left of a pipe or an assertion.
            while (true) {
                if (try self.at(.comment) and try self.commentHidesRows()) {
                    // A comment ends the cells, and the rows below it would otherwise be lost one
                    // unexpected token at a time. Say so once, at the comment, and skip them.
                    try self.addTokenDiagnostic(.table_comment_in_body, try self.take(), .none);
                    while (true) switch (try self.peekTag(0)) {
                        .newline, .eof, .invalid, .r_paren, .r_bracket, .r_brace, .semicolon => break,
                        else => _ = try self.take(),
                    };
                    break;
                }
                if (try self.atItemEnd() or try self.at(.bar) or try self.at(.pipe) or try self.at(.arrow) or try self.at(.fat_arrow)) break;
                const cell_start = self.tokenStart(try self.peek(0));
                const cell_row_start = try self.lineStartOf(cell_start);
                const on_header_line = cell_row_start == header_line;
                const starts_row = cell_index == 0 or cell_row_start != current_row_start or
                    (on_header_line and column_count > 0 and current_row_count == column_count);
                if (starts_row) {
                    if (cell_index > 0) try row_counts.append(self.tree.allocator, current_row_count);
                    current_row_start = cell_row_start;
                    current_row_count = 0;
                    if (on_header_line) {
                        header_rows += 1;
                    } else {
                        try pushAtom(&row_anchors, self.tree.allocator, try self.atomAt(cell_row_start - 1));
                    }
                }

                // A ( ... ) cell of a table-annotated column is a nested sub-table (its schema comes
                // from the annotation), parsed flat so single-value (x) and empty () are preserved;
                // any other cell is a unary operand: whitespace separates cells, so infix does not
                // flow (1 -5 is two cells and a trailing |>/=> reaches the loop checks above);
                // a computed cell opts back in with parens. This is where nested-vs-computed is decided.
                const cell = cell: {
                    if (current_row_count < column_count and try self.at(.l_paren)) {
                        const col = self.tree.node(columns.items[current_row_count]).column();
                        if (self.tableAnnotation(col.annotation)) |sub_type| break :cell try self.parseNestedCell(sub_type);
                    }
                    break :cell try self.parseTableCell();
                };
                try cells.append(self.tree.allocator, cell);
                end = self.tree.nodeEnd(cell);
                if (starts_row and on_header_line) {
                    try pushAtom(&row_anchors, self.tree.allocator, self.tree.nodeAtom(cell));
                }
                cell_index += 1;
                current_row_count += 1;
            }
            if (cell_index > 0) try row_counts.append(self.tree.allocator, current_row_count);
        }

        try payload.push(self.tree.allocator, @intCast(columns.items.len));
        try payload.push(self.tree.allocator, @intCast(row_counts.items.len));
        try payload.push(self.tree.allocator, header_rows);
        try payload.pushSlice(self.tree.allocator, row_counts.items);
        try payload.pushSlice(self.tree.allocator, row_anchors.items);
        try payload.pushSlice(self.tree.allocator, columns.items);
        try payload.pushSlice(self.tree.allocator, cells.items);

        const range = try payload.commit(self.tree.allocator);
        return self.addNode(.table, range.start, range.len, syntax.missing_node, self.tokenStart(open_tok), end, open_tok);
    }

    fn pushAtom(list: *std.ArrayList(u32), allocator: std.mem.Allocator, atom: source_mod.Atom) !void {
        const bits: u64 = @bitCast(atom);
        try list.append(allocator, @truncate(bits));
        try list.append(allocator, @intCast(bits >> 32));
    }

    /// Whether the comment at the cursor has tokens after it inside the same item: rows the
    /// table would lose. A trailing comment with nothing after it is harmless.
    fn commentHidesRows(self: *Parser) ParseError!bool {
        return switch (try self.peekTag(1)) {
            .newline, .eof => false,
            else => true,
        };
    }

    /// Finds the one logical column seed inside a parenthesized presentation expression. Pipes
    /// keep it on the input side; nested unary calls keep it as their final argument. Semantic
    /// checking later proves that the surrounding calls preserve the seed's logical type.
    fn columnPresentationSeed(
        self: *const Parser,
        node_id: syntax.NodeId,
    ) ?struct { name: syntax.SymbolId, annotation: syntax.NodeId } {
        const node = self.tree.node(node_id);
        return switch (node.tag) {
            .name => .{ .name = node.name(), .annotation = syntax.missing_node },
            .pipe => self.columnPresentationSeed(node.pipe().input),
            .binary => if (node.binary().op == .or_else) self.columnPresentationSeed(node.binary().lhs) else null,
            .group => blk: {
                const items = self.tree.extras(node_id);
                if (items.len == 2 and self.tree.nodeTag(items[0]) == .type_expr and
                    self.tree.nodeTag(items[1]) == .name)
                {
                    break :blk .{
                        .name = self.tree.node(items[1]).name(),
                        .annotation = items[0],
                    };
                }
                if (items.len < 2) break :blk null;
                break :blk self.columnPresentationSeed(items[items.len - 1]);
            },
            else => null,
        };
    }

    /// The table type node of a nested table column annotation, or null when the column has no fixed
    /// table type. A value-context annotation arrives as a type_expr (`:|A B| inner`), a
    /// type-context one as a bare table node (`inner = |A B|` after `:`); both shape here.
    fn tableAnnotation(self: *Parser, annotation_id: syntax.NodeId) ?syntax.NodeId {
        if (annotation_id == syntax.missing_node) return null;
        const node = self.tree.node(annotation_id);
        if (node.tag == .table) return annotation_id;
        if (node.tag == .type_expr) {
            const inner = node.typeExpr();
            if (self.tree.node(inner).tag == .table) return inner;
        }
        return null;
    }

    /// A nested sub-table cell: a parenthesized flat sequence of values shaped by sub_type's
    /// sub-schema. A child whose own sub-column is table-typed recurses; barewords become string
    /// cells in check. Built as a headerless .table node (no columns; check supplies them).
    fn parseNestedCell(self: *Parser, sub_type: syntax.NodeId) ParseError!syntax.NodeId {
        const lp = try self.take(); // l_paren
        var end = self.tokenEnd(lp);
        if (self.nesting_depth >= max_nesting_depth) {
            try self.addTokenDiagnostic(.expected_expression, lp, .none);
            return self.addNodeForToken(.missing, lp, 0, 0, 0);
        }
        self.nesting_depth += 1;
        defer self.nesting_depth -= 1;

        const payload = self.tree.extra.begin();
        defer payload.drop();
        try payload.push(self.tree.allocator, 0); // headerless
        try payload.push(self.tree.allocator, 0); // no rows
        try payload.push(self.tree.allocator, 0); // none on the header line

        var idx: usize = 0;
        while (!try self.at(.r_paren) and !try self.atItemEnd()) {
            const child = child: {
                if (try self.at(.l_paren)) {
                    // Re-fetch columns on each iteration: parsing a child can grow tree.extra.buffer.
                    const sub_cols = self.tree.node(sub_type).table(self.tree).columns;
                    if (sub_cols.len > 0) {
                        const sub_col = self.tree.node(sub_cols[idx % sub_cols.len]).column();
                        if (self.tableAnnotation(sub_col.annotation)) |deeper| break :child try self.parseNestedCell(deeper);
                    }
                }
                break :child try self.parseTableCell();
            };
            try payload.push(self.tree.allocator, child);
            end = self.tree.nodeEnd(child);
            idx += 1;
        }
        end = try self.takeClosingEnd(.r_paren, end, lp);

        const range = try payload.commit(self.tree.allocator);
        return self.addNode(.table, range.start, range.len, syntax.missing_node, self.tokenStart(lp), end, lp);
    }

    /// `_` is the compact missing-value literal only in a direct table cell. Parenthesized
    /// expressions use the ordinary expression grammar, where `_` is not a value.
    fn parseTableCell(self: *Parser) ParseError!syntax.NodeId {
        if (try self.at(.underscore)) {
            const tok = try self.take();
            return self.addNodeForToken(.literal, tok, @backingInt(syntax.LiteralKind.null), 0, 0);
        }
        if (!try self.at(.l_paren)) return self.parseUnary();
        // A parenthesised cell is an expression, held by a group that spans its parentheses:
        // `(n)` reads the binding n rather than the word "n", and the cell's span is all of its
        // text, which projections and record writes copy by that span.
        const left = try self.peek(0);
        const start = self.tokenStart(left);
        const inner = try self.parseUnary();
        const group = try self.addNodeWithChildren(.group, &.{inner}, start, self.lastConsumedEnd(self.tree.nodeEnd(inner)), left);
        self.tree.markGroupParenthesized(group);
        return group;
    }

    /// Adds a node whose CRDT identity is pinned to the first char of its anchor token: the
    /// operator, dot, delimiter, or name token that the node exists because of.
    fn addNode(
        self: *Parser,
        tag: syntax.NodeTag,
        a: u32,
        b: u32,
        c: u32,
        start: u32,
        end: u32,
        anchor: syntax.TokenId,
    ) ParseError!syntax.NodeId {
        return self.addNodeAtom(tag, a, b, c, start, end, try self.atomAt(self.tokenStart(anchor)));
    }

    fn addNodeAtom(
        self: *Parser,
        tag: syntax.NodeTag,
        a: u32,
        b: u32,
        c: u32,
        start: u32,
        end: u32,
        atom: source_mod.Atom,
    ) ParseError!syntax.NodeId {
        return self.tree.addNodeFull(
            tag,
            .{ .start = start, .len = end - start },
            atom,
            a,
            b,
            c,
        );
    }

    fn addNodeForToken(
        self: *Parser,
        tag: syntax.NodeTag,
        token: syntax.TokenId,
        a: u32,
        b: u32,
        c: u32,
    ) ParseError!syntax.NodeId {
        const span = self.tree.tokenSpan(token);
        return self.addNode(tag, a, b, c, span.start, span.end(), token);
    }

    fn addNodeWithChildren(
        self: *Parser,
        tag: syntax.NodeTag,
        child_ids: []const syntax.NodeId,
        start: u32,
        end: u32,
        anchor: syntax.TokenId,
    ) ParseError!syntax.NodeId {
        const handle = self.tree.extra.begin();
        defer handle.drop();
        try handle.pushSlice(self.tree.allocator, child_ids);
        const range = try handle.commit(self.tree.allocator);
        return self.addNode(tag, range.start, range.len, 0, start, end, anchor);
    }

    fn atomAt(self: *Parser, pos: u32) ParseError!source_mod.Atom {
        return (try self.source.posToAtom(pos)) orelse source_mod.Atom.root;
    }

    fn tokenStart(self: *Parser, token: syntax.TokenId) u32 {
        return self.tree.tokenSpan(token).start;
    }

    fn tokenEnd(self: *Parser, token: syntax.TokenId) u32 {
        return self.tree.tokenSpan(token).end();
    }

    fn skipContinuationNewlines(self: *Parser) ParseError!void {
        return self.stream.skipContinuationNewlines();
    }

    fn skipIfContinuation(self: *Parser, chain_col: u32) ParseError!void {
        return self.stream.skipIfContinuation(chain_col);
    }

    fn pushLayout(self: *Parser, column: u32) ParseError!void {
        return self.stream.pushLayout(column);
    }

    fn popLayout(self: *Parser) void {
        self.stream.popLayout();
    }

    fn layoutTop(self: *const Parser) ?u32 {
        return self.stream.layoutTop();
    }

    fn atInlineBodyWrap(self: *Parser) ParseError!bool {
        return self.stream.atInlineBodyWrap();
    }

    fn columnOf(self: *Parser, pos: u32) ParseError!u32 {
        return self.stream.scanner.columnOf(pos);
    }

    fn lineStartOf(self: *Parser, offset: u32) ParseError!u32 {
        return self.stream.scanner.lineStartOf(offset);
    }

    fn crossedNewline(self: *Parser, from: u32, to: u32) ParseError!bool {
        return self.stream.scanner.crossedNewline(from, to);
    }

    fn siblingTilde(self: *Parser, sigil_col: u32) ParseError!?u32 {
        return self.stream.scanner.siblingTilde(sigil_col);
    }

    fn stringHasInterp(self: *Parser, str_tok: syntax.TokenId) ParseError!bool {
        return self.stream.scanner.stringHasInterp(str_tok);
    }

    fn lastConsumedEnd(self: *const Parser, fallback: u32) u32 {
        return self.stream.lastConsumedEnd(fallback);
    }

    fn atStatementEnd(self: *Parser) ParseError!bool {
        return self.stream.atStatementEnd();
    }

    fn at(self: *Parser, tag: syntax.TokenTag) ParseError!bool {
        return self.stream.at(tag);
    }

    fn peekTag(self: *Parser, offset: u32) ParseError!syntax.TokenTag {
        return self.stream.peekTag(offset);
    }

    fn expect(self: *Parser, tag: syntax.TokenTag) ParseError!syntax.TokenId {
        const tok = try self.peek(0);
        if (self.tree.tokenTag(tok) == tag) return self.take();
        try self.addTokenDiagnostic(.expected_token, tok, .{ .token_tag = tag });
        return switch (self.tree.tokenTag(tok)) {
            .newline, .semicolon, .comment, .r_paren, .r_bracket, .r_brace, .pipe, .eof => tok,
            else => try self.take(),
        };
    }

    /// A name position accepts a bare or backtick-quoted identifier, like record fields
    /// and table headers do.
    fn expectName(self: *Parser) ParseError!syntax.TokenId {
        if (try self.at(.quoted_identifier)) return self.take();
        return self.expect(.identifier);
    }

    /// Like expect for a closing delimiter: the diagnostic records the unclosed opener so
    /// consumers know the whole construct is still open.
    fn expectClose(self: *Parser, tag: syntax.TokenTag, opener: source_mod.Atom) ParseError!syntax.TokenId {
        const tok = try self.peek(0);
        if (self.tree.tokenTag(tok) == tag) return self.take();
        try self.addCloseDiagnostic(tok, tag, opener);
        return switch (self.tree.tokenTag(tok)) {
            .newline, .semicolon, .r_paren, .r_bracket, .r_brace, .pipe, .eof => tok,
            else => try self.take(),
        };
    }

    fn takeClosingEnd(self: *Parser, tag: syntax.TokenTag, fallback_end: u32, opener: syntax.TokenId) ParseError!u32 {
        if (try self.at(tag)) {
            const tok = try self.take();
            return self.tokenEnd(tok);
        }
        const tok = try self.peek(0);
        try self.addCloseDiagnostic(tok, tag, try self.atomAt(self.tokenStart(opener)));
        return fallback_end;
    }

    fn skipCollectionBoundaryNewlines(
        self: *Parser,
        close: syntax.TokenTag,
        allow_tail: bool,
    ) ParseError!void {
        return self.stream.skipCollectionBoundaryNewlines(close, allow_tail);
    }

    fn peek(self: *Parser, offset: u32) ParseError!syntax.TokenId {
        return self.stream.peek(offset);
    }

    fn take(self: *Parser) ParseError!syntax.TokenId {
        return self.stream.take();
    }

    fn tokenIs(self: *Parser, tok: syntax.TokenId, symbol: sym.Symbol) ParseError!bool {
        return self.stream.tokenIs(tok, symbol);
    }

    fn tokenTextIs(self: *Parser, tok: syntax.TokenId, text: []const u8) ParseError!bool {
        return self.stream.tokenTextIs(tok, text);
    }

    fn addTokenDiagnostic(
        self: *Parser,
        code: diagnostic.Code,
        token: syntax.TokenId,
        args: diagnostic.Args,
    ) ParseError!void {
        try self.addSpanDiagnostic(code, self.tree.tokenSpan(token), args);
    }

    fn addSpanDiagnostic(
        self: *Parser,
        code: diagnostic.Code,
        span: syntax.Span,
        args: diagnostic.Args,
    ) ParseError!void {
        try self.addSpanDiagnosticWithSeverity(code, span, args, .@"error");
    }

    fn addSpanDiagnosticWithSeverity(
        self: *Parser,
        code: diagnostic.Code,
        span: syntax.Span,
        args: diagnostic.Args,
        severity: diagnostic.Severity,
    ) ParseError!void {
        if (severity == .@"error") try self.tree.addErrorOffset(span.start);
        try self.diagnostics.append(self.allocator, .{
            .stage = .parse,
            .severity = severity,
            .owner = .{ .module = self.module },
            .code = code,
            .args = args,
            .location = .{
                .module = self.module,
                .atom = try self.atomAt(span.start),
                .point = span.len == 0,
            },
        });
    }

    fn addCloseDiagnostic(
        self: *Parser,
        token: syntax.TokenId,
        tag: syntax.TokenTag,
        opener: source_mod.Atom,
    ) ParseError!void {
        try self.tree.addErrorOffset(self.tokenStart(token));
        try self.diagnostics.append(self.allocator, .{
            .stage = .parse,
            .severity = .@"error",
            .owner = .{ .module = self.module },
            .code = .expected_token,
            .args = .{ .token_tag = tag },
            .location = .{ .module = self.module, .atom = try self.atomAt(self.tokenStart(token)) },
            .repair = .close_construct,
            .opener = .{ .module = self.module, .atom = opener },
        });
    }

    fn infixFor(self: *Parser, token: syntax.TokenId) ParseError!?Infix {
        return switch (self.tree.tokenTag(token)) {
            .fat_arrow => .{ .precedence = syntax.Precedence.expect, .tag = .expect_value },
            .pipe => infixOp(.pipe),
            .dot => if (try self.stream.scanner.spacedDot(token)) infixOp(.compose) else null,
            .identifier => {
                const symbol = self.tree.tokenSymbol(token);
                if (symbol == sym.Symbol.@"or".value()) return infixOp(.@"or");
                if (symbol == sym.Symbol.@"or-else".value()) return infixOp(.or_else);
                if (symbol == sym.Symbol.@"and".value()) return infixOp(.@"and");
                if (symbol == sym.Symbol.in.value()) return infixOp(.in);
                return null;
            },
            .equal_equal => infixOp(.eq),
            .bang_equal => infixOp(.ne),
            .less => infixOp(.lt),
            .less_equal => infixOp(.le),
            .greater => infixOp(.gt),
            .greater_equal => infixOp(.ge),
            .plus => infixOp(.add),
            .minus => infixOp(.sub),
            .star => infixOp(.mul),
            .slash => infixOp(.div),
            .percent => infixOp(.mod),
            else => null,
        };
    }

    fn infixOp(op: syntax.Operator) Infix {
        return .{
            .precedence = op.precedence(),
            .tag = if (op == .pipe) .pipe else .binary,
            .op = op,
        };
    }
};

fn literalKindFor(tag: syntax.TokenTag) syntax.LiteralKind {
    return switch (tag) {
        .number => .number,
        .string => .string,
        .email => .email,
        .url => .url,
        .effect => .effect,
        else => unreachable,
    };
}
