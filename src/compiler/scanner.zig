//! Lexical scanner and indentation-sensitive token stream for Kiki source files.
//!
//! Lexing runs on demand behind `LayoutStream`, because offside continuation newlines depend
//! on the active block layout stack and `if`/`else` chain columns.

const std = @import("std");
const identifier = @import("../base/identifier.zig");
const source_mod = @import("../base/source.zig");
const sym = @import("../base/symbol.zig");
const syntax = @import("../ir/syntax.zig");
const diagnostic = @import("diagnostic.zig");
const module_mod = @import("module.zig");

pub const Source = source_mod.Source;
pub const Tree = syntax.Tree;
pub const Error = std.mem.Allocator.Error || source_mod.Error;

pub const Codepoint = struct {
    value: u21,
    len: u32,
};

pub const Layout = struct {
    column: u32,
    /// Set on a body that starts inline on its arrow's line, to the enclosing block's column.
    /// Such a body has no visible block of its own, so it wraps like the statement around
    /// it: a line indented past this floor but short of the body column that begins with an
    /// infix operator continues the body's expression (see LayoutStream.atInlineBodyWrap).
    wrap_floor: ?u32 = null,
};

/// Line geometry for offside `~` prose and `~~` raw blocks.
pub const OffsideLine = struct {
    line_end: u32,
    text_end: u32,
    indent: u32,
    blank: bool,
};

pub const EndGuard = struct {
    saved_end: u32,
};

/// Raw byte cursor, UTF-8/line geometry helpers, and on-demand token lexer.
pub const Scanner = struct {
    allocator: std.mem.Allocator,
    module: module_mod.ModuleId,
    source: *const Source,
    source_cursor: source_mod.Cursor,
    tree: *Tree,
    diagnostics: *diagnostic.List,
    scan_index: u32 = 0,
    lex_depth: u32 = 0,
    no_email_before: u32 = 0,

    const max_lex_depth: u32 = 64;

    pub fn init(
        allocator: std.mem.Allocator,
        module: module_mod.ModuleId,
        source: *const Source,
        source_len: u32,
        tree: *Tree,
        diagnostics: *diagnostic.List,
    ) Error!Scanner {
        return .{
            .allocator = allocator,
            .module = module,
            .source = source,
            .source_cursor = try source_mod.Cursor.init(source, 0, source_len),
            .tree = tree,
            .diagnostics = diagnostics,
        };
    }

    pub fn end(self: *const Scanner) u32 {
        return self.source_cursor.end();
    }

    pub fn byteAt(self: *Scanner, pos: u32) Error!?u8 {
        return self.source_cursor.byteAt(pos);
    }

    pub fn matchAt(self: *Scanner, pos: u32, text: []const u8) Error!bool {
        return self.source_cursor.matchAt(pos, text);
    }

    pub fn atomAt(self: *const Scanner, pos: u32) Error!source_mod.Atom {
        return (try self.source.posToAtom(pos)) orelse source_mod.Atom.root;
    }

    /// Byte offset where the line holding `offset` starts. Two tree descents in the source's
    /// line index; never a byte scan, which made table parsing quadratic in the file.
    pub fn lineStartOf(self: *const Scanner, offset: u32) Error!u32 {
        const line = try self.source.posToLine(offset);
        return (try self.source.lineToPos(line)).?;
    }

    /// The absolute column (bytes since the line start) of a source position.
    pub fn columnOf(self: *const Scanner, pos: u32) Error!u32 {
        return pos - try self.lineStartOf(pos);
    }

    pub fn lineIndentAt(self: *Scanner, source_pos: u32) Error!u32 {
        const line_start = try self.lineStartOf(source_pos);
        var indent: u32 = 0;
        while (line_start + indent < source_pos) : (indent += 1) {
            switch ((try self.source_cursor.byteAt(line_start + indent)).?) {
                ' ', '\t', '\r' => {},
                else => return indent,
            }
        }
        return indent;
    }

    pub fn crossedNewline(self: *Scanner, from: u32, to: u32) Error!bool {
        var index = from;
        while (index < to) : (index += 1) {
            if ((try self.source_cursor.byteAt(index)) == '\n') return true;
        }
        return false;
    }

    pub fn atBlockStart(self: *Scanner) Error!bool {
        if (self.scan_index >= self.source_cursor.end()) return false;
        if (try self.source_cursor.byteAt(self.scan_index) != '>') return false;
        return self.scan_index == 0 or try self.source_cursor.byteAt(self.scan_index - 1) == '\n';
    }

    /// A > example block captures an indented body verbatim: the input doc, a => divider,
    /// and the expected rendering. The body is never tokenized; the evaluator re-renders it.
    pub fn atExampleStart(self: *Scanner) Error!bool {
        var index = self.scan_index + 1;
        while (try self.source_cursor.byteAt(index)) |byte| : (index += 1) {
            if (byte != ' ' and byte != '\t') break;
        }
        if (!try self.source_cursor.matchAt(index, "example")) return false;
        if (try self.source_cursor.byteAt(index + 7)) |byte| {
            return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
        }
        return true;
    }

    /// From a blank line, whether the next non-blank line is indented (space/tab): i.e. the blank
    /// is interior to an indented block rather than the separator that ends it.
    pub fn blankLineHasIndentedSequel(self: *Scanner) Error!bool {
        var index = self.scan_index;
        const limit = self.source_cursor.end();
        while (index < limit) {
            const byte = (try self.source_cursor.byteAt(index)).?;
            if (byte == '\n' or byte == '\r') {
                index += 1;
                continue;
            }
            return byte == ' ' or byte == '\t';
        }
        return false;
    }

    pub fn consumeLine(self: *Scanner) Error!void {
        while (self.scan_index < self.source_cursor.end()) {
            const byte = (try self.source_cursor.byteAt(self.scan_index)).?;
            self.scan_index += 1;
            if (byte == '\n') break;
        }
    }

    pub fn scanOffsideLine(self: *Scanner, line_start: u32, limit: u32) Error!OffsideLine {
        var line_end = line_start;
        while (line_end < limit and (try self.source_cursor.byteAt(line_end)).? != '\n') line_end += 1;
        const text_end = if (line_end > line_start and (try self.source_cursor.byteAt(line_end - 1)).? == '\r') line_end - 1 else line_end;
        var content_start = line_start;
        var indent: u32 = 0;
        while (content_start < text_end) {
            const byte = (try self.source_cursor.byteAt(content_start)).?;
            if (byte != ' ' and byte != '\t') break;
            indent += 1;
            content_start += 1;
        }
        return .{ .line_end = line_end, .text_end = text_end, .indent = indent, .blank = content_start == text_end };
    }

    /// The source position of a sibling `~` for the fragment list: the parse stopped at a
    /// newline, the next line's first content byte is a lone `~` at exactly the opening sigil's
    /// column, followed by a space or the line end. Blank lines between fragments are allowed.
    pub fn siblingTilde(self: *Scanner, sigil_col: u32) Error!?u32 {
        const limit = self.source_cursor.end();
        var pos = self.scan_index;
        if (pos < limit and (try self.source_cursor.byteAt(pos)).? == '\r') pos += 1;
        if (pos >= limit or (try self.source_cursor.byteAt(pos)).? != '\n') return null;
        while (pos < limit and (try self.source_cursor.byteAt(pos)).? == '\n') {
            pos += 1;
            var col: u32 = 0;
            var content = pos;
            while (content < limit) {
                const byte = (try self.source_cursor.byteAt(content)).?;
                if (byte != ' ' and byte != '\t') break;
                col += 1;
                content += 1;
            }
            if (content >= limit) return null;
            const byte = (try self.source_cursor.byteAt(content)).?;
            if (byte == '\r' and content + 1 < limit and (try self.source_cursor.byteAt(content + 1)).? == '\n') {
                pos = content + 1;
                continue;
            }
            if (byte == '\n') {
                pos = content;
                continue;
            }
            if (byte != '~' or col != sigil_col) return null;
            if (content + 1 < limit) {
                const after = (try self.source_cursor.byteAt(content + 1)).?;
                if (after == '~') return null;
                if (after != ' ' and after != '\n' and after != '\r') return null;
            }
            return content;
        }
        return null;
    }

    /// A chart's line-form entries are a real nested layout block. The first entry must sit
    /// deeper than both the enclosing code block and the physical line containing
    /// `chart.compose` (which may itself be a continued pipeline stage).
    pub fn chartBodyColumn(self: *Scanner, head_tok: syntax.TokenId, enclosing: u32) Error!?u32 {
        const span = self.tree.tokenSpan(head_tok);
        var pos = span.end();
        while (pos < self.source_cursor.end()) : (pos += 1) {
            switch ((try self.source_cursor.byteAt(pos)).?) {
                ' ', '\t', '\r' => {},
                '\n' => break,
                else => return null,
            }
        }
        if (pos >= self.source_cursor.end()) return null;

        pos += 1;
        var body_column: u32 = 0;
        while (pos < self.source_cursor.end()) : (pos += 1) {
            switch ((try self.source_cursor.byteAt(pos)).?) {
                ' ', '\t', '\r' => body_column += 1,
                '\n' => return null,
                else => break,
            }
        }
        if (pos >= self.source_cursor.end()) return null;

        const line_indent = try self.lineIndentAt(span.start);
        if (body_column <= @max(enclosing, line_indent)) return null;
        return body_column;
    }

    pub fn stringHasInterp(self: *Scanner, str_tok: syntax.TokenId) Error!bool {
        const body_start = self.tree.tokenSpan(str_tok).start + 1;
        const body_end = try self.stringBodyEnd(str_tok);
        var i = body_start;
        while (i + 1 < body_end) {
            if ((try self.source_cursor.byteAt(i)).? == '\\') {
                const next = (try self.source_cursor.byteAt(i + 1)).?;
                if (next == '(') return true;
                if (next == '\\') {
                    i += 2;
                    continue;
                }
            }
            i += 1;
        }
        return false;
    }

    pub fn stringBodyEnd(self: *Scanner, str_tok: syntax.TokenId) Error!u32 {
        const span = self.tree.tokenSpan(str_tok);
        const start = span.start;
        const tok_end = span.end();
        if (tok_end > start + 1 and (try self.source_cursor.byteAt(tok_end - 1)).? == '"') return tok_end - 1;
        return tok_end;
    }

    /// A dot is composition only when horizontal whitespace separates it from both operands.
    /// Tight/leading dots remain member access and selector sections, including `f .field`.
    pub fn spacedDot(self: *Scanner, token: syntax.TokenId) Error!bool {
        const span = self.tree.tokenSpan(token);
        const start = span.start;
        const tok_end = span.end();
        if (start == 0 or tok_end >= self.source_cursor.end()) return false;
        const before = (try self.source_cursor.byteAt(start - 1)).?;
        const after = (try self.source_cursor.byteAt(tok_end)).?;
        return isHorizontalSpace(before) and isHorizontalSpace(after);
    }

    /// Indentation of the line following the newline at scan_index; a blank line or EOF
    /// reports 0 so it closes the open blocks rather than continuing them.
    pub fn nextLineIndent(self: *Scanner) Error!u32 {
        var index = self.scan_index + 1;
        var indent: u32 = 0;
        while (index < self.source_cursor.end()) : (index += 1) {
            switch ((try self.source_cursor.byteAt(index)).?) {
                ' ', '\t', '\r' => indent += 1,
                '\n' => return 0,
                else => return indent,
            }
        }
        return 0;
    }

    /// The indent of the next line with content, reading through blank lines. Used where blank
    /// lines are transparent to layout; a block still closes when that content line dedents to
    /// or past its column.
    pub fn nextContentLineIndent(self: *Scanner) Error!u32 {
        var index = self.scan_index + 1;
        var indent: u32 = 0;
        while (index < self.source_cursor.end()) : (index += 1) {
            switch ((try self.source_cursor.byteAt(index)).?) {
                ' ', '\t', '\r' => indent += 1,
                '\n' => indent = 0,
                else => return indent,
            }
        }
        return 0;
    }

    pub fn sourceKeywordAt(self: *Scanner, start: u32, keyword: []const u8) Error!bool {
        if (!try self.source_cursor.matchAt(start, keyword)) return false;
        const after = start + @as(u32, @intCast(keyword.len));
        const next = try self.codepointAt(after) orelse return true;
        return !identifier.isContinue(next.value);
    }

    pub fn codepointAt(self: *Scanner, pos: u32) Error!?Codepoint {
        const first = (try self.source_cursor.byteAt(pos)) orelse return null;
        if (first < 0x80) return .{ .value = first, .len = 1 };

        const len = std.unicode.utf8ByteSequenceLength(first) catch return null;
        const len_u32: u32 = @intCast(len);
        if (pos + len_u32 > self.source_cursor.end()) return null;

        var bytes: [4]u8 = undefined;
        bytes[0] = first;
        for (1..len) |i| {
            bytes[i] = (try self.source_cursor.byteAt(pos + @as(u32, @intCast(i)))) orelse return null;
        }

        const value = std.unicode.utf8Decode(bytes[0..len]) catch return null;
        return .{ .value = value, .len = len_u32 };
    }

    pub fn scanToken(
        self: *Scanner,
        layout_top: ?u32,
        blank_transparent: bool,
        if_chain_columns: []const u32,
    ) Error!syntax.TokenId {
        while (self.scan_index < self.source_cursor.end()) {
            const byte = (try self.source_cursor.byteAt(self.scan_index)).?;
            switch (byte) {
                ' ', '\t', '\r' => self.scan_index += 1,
                '\n' => {
                    const top = layout_top orelse break;
                    const indent = if (blank_transparent) try self.nextContentLineIndent() else try self.nextLineIndent();
                    if (indent <= top or try self.nextLineStartsIfChain(indent, if_chain_columns)) break;
                    self.scan_index += 1;
                },
                else => {
                    if (byte < 0x80) break;
                    const cp = (try self.codepointAt(self.scan_index)) orelse break;
                    if (!identifier.isUnicodeWhitespace(cp.value)) break;
                    self.scan_index += cp.len;
                },
            }
        }

        const start = self.scan_index;
        if (start >= self.source_cursor.end()) {
            return self.tree.addTokenParts(.eof, self.source_cursor.end(), 0, 0);
        }

        const c = (try self.source_cursor.byteAt(start)).?;
        switch (c) {
            '\n' => {
                if (!blank_transparent) return self.multi(.newline, 1, try self.nextLineIndent());
                // Inside a nested body a run of blank lines is one layout break: the separator
                // token spans the whole run and carries the next content line's indent, so
                // block-item parsing sees a single newline wherever an author wrote a
                // paragraph break.
                const indent = try self.nextContentLineIndent();
                var len: u32 = 1;
                var i = start + 1;
                while (i < self.source_cursor.end()) : (i += 1) {
                    switch ((try self.source_cursor.byteAt(i)).?) {
                        ' ', '\t', '\r' => {},
                        '\n' => len = i - start + 1,
                        else => break,
                    }
                }
                return self.multi(.newline, len, indent);
            },
            '(' => return self.single(.l_paren),
            ')' => return self.single(.r_paren),
            '[' => return self.single(.l_bracket),
            ']' => return self.single(.r_bracket),
            '{' => return self.single(.l_brace),
            '}' => return self.single(.r_brace),
            ':' => return self.single(.colon),
            '=' => {
                if (try self.matchAhead("==")) return self.multi(.equal_equal, 2, 0);
                if (try self.matchAhead("=>")) return self.multi(.fat_arrow, 2, 0);
                return self.single(.equal);
            },
            '?' => return self.single(.question),
            ',' => return self.single(.comma),
            ';' => return self.single(.semicolon),
            '$' => return self.scanHole(),
            '+' => return self.single(.plus),
            '*' => return self.single(.star),
            '/' => {
                if (try self.matchAhead("//")) return self.scanComment();
                return self.single(.slash);
            },
            '%' => return self.single(.percent),
            '~' => {
                if (try self.matchAhead("~~")) return self.multi(.tilde_tilde, 2, 0);
                return self.single(.tilde);
            },
            '`' => return self.scanQuotedIdentifier(),
            '"' => return self.scanString(),
            '\'' => {
                if (try self.tagHasName(start, 1)) {
                    return self.scanTagged(.variant, 1);
                }
                return self.invalidToken(1);
            },
            '@' => {
                if (try self.tagHasName(start, 1)) {
                    return self.scanTagged(.attr, 1);
                }
                return self.invalidToken(1);
            },
            '-' => {
                if (try self.matchAhead("->")) return self.multi(.arrow, 2, 0);
                return self.single(.minus);
            },
            '.' => {
                if (try self.matchAhead("..")) return self.multi(.dot_dot, 2, 0);
                return self.single(.dot);
            },
            '|' => {
                if (try self.matchAhead("|>")) return self.multi(.pipe, 2, 0);
                return self.single(.bar);
            },
            '!' => {
                if (try self.matchAhead("!=")) return self.multi(.bang_equal, 2, 0);
                if (try self.tagHasName(start, 1)) {
                    return self.scanTagged(.effect, 1);
                }
                return self.invalidToken(1);
            },
            '<' => {
                if (try self.matchAhead("<=")) return self.multi(.less_equal, 2, 0);
                return self.single(.less);
            },
            '>' => {
                if (try self.matchAhead(">=")) return self.multi(.greater_equal, 2, 0);
                return self.single(.greater);
            },
            else => {
                if (isDigit(c)) return self.scanNumber();
                const cp = (try self.codepointAt(start)) orelse return self.invalidToken(1);
                if (identifier.isStart(cp.value)) return self.scanIdentifier();
                return self.invalidToken(cp.len);
            },
        }
    }

    fn nextLineStartsIfChain(self: *Scanner, indent: u32, if_chain_columns: []const u32) Error!bool {
        for (if_chain_columns) |chain_col| {
            if (indent != chain_col) continue;

            // Blank lines are transparent to layout, so the keyword probe reads through them to
            // the same content line nextLineIndent measured.
            var start = self.scan_index + 1;
            while (try self.source_cursor.byteAt(start)) |byte| {
                if (byte != ' ' and byte != '\t' and byte != '\r' and byte != '\n') break;
                start += 1;
            }
            return try self.sourceKeywordAt(start, "if") or try self.sourceKeywordAt(start, "else");
        }
        return false;
    }

    fn single(self: *Scanner, tag: syntax.TokenTag) Error!syntax.TokenId {
        return self.multi(tag, 1, 0);
    }

    fn multi(self: *Scanner, tag: syntax.TokenTag, len: u32, symbol: syntax.SymbolId) Error!syntax.TokenId {
        const start = self.scan_index;
        self.scan_index += len;
        return self.tree.addTokenParts(tag, start, len, symbol);
    }

    fn invalidToken(self: *Scanner, len: u32) Error!syntax.TokenId {
        const tok = try self.multi(.invalid, len, 0);
        try self.addSpanDiagnostic(.invalid_token, self.tree.tokenSpan(tok), .none);
        return tok;
    }

    fn addSpanDiagnostic(
        self: *Scanner,
        code: diagnostic.Code,
        span: syntax.Span,
        args: diagnostic.Args,
    ) Error!void {
        try self.diagnostics.append(self.allocator, .{
            .stage = .parse,
            .severity = .@"error",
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

    fn scanComment(self: *Scanner) Error!syntax.TokenId {
        const start = self.scan_index;
        self.scan_index += 2;
        while (try self.source_cursor.byteAt(self.scan_index)) |byte| {
            if (byte == '\n') break;
            self.scan_index += 1;
        }
        return self.tree.addTokenParts(.comment, start, self.scan_index - start, 0);
    }

    fn scanIdentifier(self: *Scanner) Error!syntax.TokenId {
        const start = self.scan_index;
        const limit = self.source_cursor.end();

        // Email: the local part may carry ./+/% (which a plain identifier stops at), so look
        // ahead over the local set for an @ with a domain before committing to an email token.
        if (start >= self.no_email_before) {
            var probe = start;
            while (probe < limit and isEmailLocalChar((try self.source_cursor.byteAt(probe)).?)) probe += 1;
            if (probe < limit and (try self.source_cursor.byteAt(probe)).? == '@') {
                var i = probe + 1;
                while (i < limit and isEmailDomainChar((try self.source_cursor.byteAt(i)).?)) i += 1;
                if (i > probe + 1) {
                    self.scan_index = i;
                    return self.internedToken(.email, start, i);
                }
            }
            self.no_email_before = probe;
        }

        while (try self.codepointAt(self.scan_index)) |cp| {
            if (self.scan_index == start) {
                if (!identifier.isStart(cp.value)) break;
            } else if (!identifier.isContinue(cp.value)) {
                break;
            }
            self.scan_index += cp.len;
        }
        const run_end = self.scan_index;

        // URL: <scheme>://<rest>. :// appears in no other construct, so it is unambiguous.
        if (run_end + 2 < limit and
            (try self.source_cursor.byteAt(run_end)).? == ':' and
            (try self.source_cursor.byteAt(run_end + 1)).? == '/' and
            (try self.source_cursor.byteAt(run_end + 2)).? == '/')
        {
            var i = run_end + 3;
            while (i < limit and isUrlChar((try self.source_cursor.byteAt(i)).?)) i += 1;
            self.scan_index = i;
            return self.internedToken(.url, start, i);
        }

        if (run_end == start + 1 and (try self.source_cursor.byteAt(start)).? == '_') {
            return self.tree.addTokenParts(.underscore, start, 1, 0);
        }
        return self.internedToken(.identifier, start, run_end);
    }

    fn internedToken(self: *Scanner, tag: syntax.TokenTag, start: u32, scan_end: u32) Error!syntax.TokenId {
        const text = try self.source.copy(self.tree.allocator, start, scan_end);
        defer self.tree.allocator.free(text);
        const id = try self.tree.symbols.intern(text);
        return self.tree.addTokenParts(tag, start, scan_end - start, id);
    }

    fn scanTagged(self: *Scanner, tag: syntax.TokenTag, prefix_len: u32) Error!syntax.TokenId {
        const start = self.scan_index;
        self.scan_index += prefix_len;
        while (try self.codepointAt(self.scan_index)) |cp| {
            if (!identifier.isContinue(cp.value)) break;
            self.scan_index += cp.len;
        }
        const name_start = start + prefix_len;
        const text = try self.source.copy(self.tree.allocator, name_start, self.scan_index);
        defer self.tree.allocator.free(text);
        const id = try self.tree.symbols.intern(text);
        return self.tree.addTokenParts(tag, start, self.scan_index - start, id);
    }

    fn scanQuotedIdentifier(self: *Scanner) Error!syntax.TokenId {
        const start = self.scan_index;
        self.scan_index += 1;
        const content_start = self.scan_index;
        while (self.scan_index < self.source_cursor.end()) {
            const c = (try self.source_cursor.byteAt(self.scan_index)).?;
            if (c == '`' or c == '\n') break;
            self.scan_index += 1;
        }

        var closed = false;
        if (self.scan_index < self.source_cursor.end() and (try self.source_cursor.byteAt(self.scan_index)).? == '`') {
            closed = true;
            self.scan_index += 1;
        }

        const content_end = if (closed) self.scan_index - 1 else self.scan_index;
        const text = try self.source.copy(self.tree.allocator, content_start, content_end);
        defer self.tree.allocator.free(text);
        const id = try self.tree.symbols.intern(text);
        const tok = try self.tree.addTokenParts(.quoted_identifier, start, self.scan_index - start, id);
        if (!closed) {
            try self.addSpanDiagnostic(.unterminated_identifier_quote, self.tree.tokenSpan(tok), .none);
        }
        return tok;
    }

    fn scanString(self: *Scanner) Error!syntax.TokenId {
        const start = self.scan_index;
        self.scan_index += 1;

        var closed = false;
        while (self.scan_index < self.source_cursor.end()) {
            const c = (try self.source_cursor.byteAt(self.scan_index)).?;
            // Strings are single-line. Leave the newline for the layout scanner so the string
            // token and its diagnostic stay on the authored row.
            if (c == '\n') break;
            self.scan_index += 1;
            if (c == '\\' and self.scan_index < self.source_cursor.end()) {
                const escaped = (try self.source_cursor.byteAt(self.scan_index)).?;
                if (escaped == '\n') continue;
                if (escaped == '(') {
                    self.scan_index += 1;
                    try self.skipBalancedParens();
                    continue;
                }
                self.scan_index += 1;
                continue;
            }
            if (c == '"') {
                closed = true;
                break;
            }
        }

        const tok = try self.tree.addTokenParts(.string, start, self.scan_index - start, 0);
        if (!closed) {
            try self.addSpanDiagnostic(.unterminated_string, self.tree.tokenSpan(tok), .none);
        }
        return tok;
    }

    fn skipBalancedParens(self: *Scanner) Error!void {
        if (self.lex_depth >= max_lex_depth) return;
        self.lex_depth += 1;
        defer self.lex_depth -= 1;
        const limit = self.source_cursor.end();
        var depth: usize = 1;
        while (self.scan_index < limit and depth > 0) {
            const c = (try self.source_cursor.byteAt(self.scan_index)).?;
            self.scan_index += 1;
            switch (c) {
                '(' => depth += 1,
                ')' => depth -= 1,
                '"' => try self.skipNestedStringBody(),
                '\n' => {
                    self.scan_index -= 1;
                    return;
                },
                else => {},
            }
        }
    }

    fn skipNestedStringBody(self: *Scanner) Error!void {
        if (self.lex_depth >= max_lex_depth) return;
        self.lex_depth += 1;
        defer self.lex_depth -= 1;
        const limit = self.source_cursor.end();
        while (self.scan_index < limit) {
            const c = (try self.source_cursor.byteAt(self.scan_index)).?;
            self.scan_index += 1;
            if (c == '\\' and self.scan_index < limit) {
                const escaped = (try self.source_cursor.byteAt(self.scan_index)).?;
                if (escaped == '(') {
                    self.scan_index += 1;
                    try self.skipBalancedParens();
                    continue;
                }
                if (escaped == '\n') continue;
                self.scan_index += 1;
                continue;
            }
            if (c == '"') return;
            if (c == '\n') {
                self.scan_index -= 1;
                return;
            }
        }
    }

    /// $0, $1, ... are positional holes; bare $ is a shorthand for $0. Each lexes to an
    /// identifier token so it flows through name parsing and resolution unchanged; the hole-ness
    /// is read back from the $-prefixed symbol when sections are lifted in desugar.
    fn scanHole(self: *Scanner) Error!syntax.TokenId {
        const start = self.scan_index;
        self.scan_index += 1;
        while (self.scan_index < self.source_cursor.end() and
            isDigit((try self.source_cursor.byteAt(self.scan_index)).?)) : (self.scan_index += 1)
        {}
        const len = self.scan_index - start;
        const symbol = if (len == 1)
            try self.tree.symbols.intern("$0")
        else blk: {
            const text = try self.source.copy(self.tree.allocator, start, self.scan_index);
            defer self.tree.allocator.free(text);
            break :blk try self.tree.symbols.intern(text);
        };
        return self.tree.addTokenParts(.identifier, start, len, symbol);
    }

    fn scanNumber(self: *Scanner) Error!syntax.TokenId {
        const start = self.scan_index;
        self.scan_index += 1;

        while (self.scan_index < self.source_cursor.end()) {
            const c = (try self.source_cursor.byteAt(self.scan_index)).?;
            if (isDigit(c) or isAsciiAlpha(c) or c == '_' or c == ':' or c == '-') {
                self.scan_index += 1;
                continue;
            }
            if (c == '.') {
                if (self.scan_index + 1 >= self.source_cursor.end()) break;
                const after = (try self.source_cursor.byteAt(self.scan_index + 1)).?;
                if (!isDigit(after)) break;
                self.scan_index += 1;
                continue;
            }
            break;
        }

        return self.tree.addTokenParts(.number, start, self.scan_index - start, 0);
    }

    fn matchAhead(self: *Scanner, text: []const u8) Error!bool {
        const len: u32 = @intCast(text.len);
        return self.scan_index + len <= self.source_cursor.end() and
            try self.source_cursor.matchAt(self.scan_index, text);
    }

    fn tagHasName(self: *Scanner, start: u32, prefix_len: u32) Error!bool {
        const cp = (try self.codepointAt(start + prefix_len)) orelse return false;
        return identifier.isStart(cp.value);
    }
};

/// Buffered lookahead token stream driven by a layout stack and active `if`-chain columns.
pub const LayoutStream = struct {
    scanner: Scanner,
    cursor: u32 = 0,
    eof_token: ?syntax.TokenId = null,
    // One frame per open block. A newline whose next line is indented deeper than the top
    // frame's column is an invisible continuation; otherwise it surfaces as a .newline
    // separator carrying that next line's indent, and a block ends when the indent drops
    // below its column.
    layout: std.ArrayList(Layout) = .empty,
    // Active if-chain columns keep an aligned `if`/`else` visible through a nested layout body.
    // Otherwise an arm deeper than that body's current column is swallowed as an offside
    // continuation before parseIf can claim it.
    if_chain_columns: std.ArrayList(u32) = .empty,

    pub fn init(
        allocator: std.mem.Allocator,
        module: module_mod.ModuleId,
        source: *const Source,
        source_len: u32,
        tree: *Tree,
        diagnostics: *diagnostic.List,
    ) Error!LayoutStream {
        return .{
            .scanner = try Scanner.init(allocator, module, source, source_len, tree, diagnostics),
        };
    }

    pub fn deinit(self: *LayoutStream) void {
        self.layout.deinit(self.scanner.allocator);
        self.if_chain_columns.deinit(self.scanner.allocator);
    }

    pub fn beginBoundedEnd(self: *LayoutStream, body_end: u32) EndGuard {
        const guard = EndGuard{ .saved_end = self.scanner.source_cursor.end_pos };
        self.scanner.source_cursor.end_pos = body_end;
        return guard;
    }

    pub fn endBoundedEnd(self: *LayoutStream, guard: EndGuard) void {
        self.scanner.source_cursor.end_pos = guard.saved_end;
        self.scanner.source_cursor.current = null;
        self.scanner.source_cursor.exhausted = true;
        self.eof_token = null;
    }

    pub fn syncDocumentBoundary(self: *LayoutStream) void {
        const tree = self.scanner.tree;
        while (self.cursor < tree.tokens.items.len) {
            const tok: syntax.TokenId = @intCast(self.cursor);
            if (tree.tokenTag(tok) == .eof) break;
            const span = tree.tokenSpan(tok);
            if (tree.tokenTag(tok) == .newline and span.end() <= self.scanner.scan_index) {
                self.cursor += 1;
                continue;
            }
            if (span.start < self.scanner.scan_index) {
                self.scanner.scan_index = span.start;
                self.eof_token = null;
            }
            break;
        }
    }

    pub fn resetScan(self: *LayoutStream, pos: u32) void {
        self.scanner.scan_index = pos;
        self.cursor = @intCast(self.scanner.tree.tokens.items.len);
        self.eof_token = null;
    }

    /// Synchronizes the token cursor past any tokens scanned before a raw-byte mode (paragraphs,
    /// examples, inline prose) finishes advancing `scanner.scan_index`.
    pub fn commitRawCursor(self: *LayoutStream) void {
        self.cursor = @intCast(self.scanner.tree.tokens.items.len);
    }

    pub fn pushLayout(self: *LayoutStream, column: u32) Error!void {
        try self.layout.append(self.scanner.allocator, .{ .column = column });
    }

    pub fn pushLayoutFrame(self: *LayoutStream, frame: Layout) Error!void {
        try self.layout.append(self.scanner.allocator, frame);
    }

    pub fn popLayout(self: *LayoutStream) void {
        _ = self.layout.pop();
    }

    pub fn layoutTop(self: *const LayoutStream) ?u32 {
        const frame = self.layout.last() orelse return null;
        return frame.column;
    }

    /// Whether blank lines are paragraph breaks rather than block ends at the current position.
    /// Inside a nested layout body (a fn/do/handler body within a cell) a blank line groups
    /// statements; at the outermost cell level it stays the document boundary that ends the
    /// cell, so indented prose after a code cell is never captured as code.
    pub fn blankTransparent(self: *const LayoutStream) bool {
        return self.layout.items.len > 1;
    }

    /// The column a block `~` / `~~` body is read from: the content column of the block that
    /// holds the sigil's line. A layout opened further along that line (an inline `fn x -> ~`
    /// body lays out at the sigil itself) cannot be it, since the body starts on a fresh line.
    pub fn blockBodyColumn(self: *LayoutStream, sigil: syntax.TokenId) Error!u32 {
        const layouts = self.layout.items;
        const span = self.scanner.tree.tokenSpan(sigil);
        if (layouts.len == 0) return self.scanner.columnOf(span.end());
        const line_column = @max(layouts[0].column, try self.scanner.lineIndentAt(span.start));
        var index = layouts.len;
        while (index > 1 and layouts[index - 1].column > line_column) index -= 1;
        return layouts[index - 1].column;
    }

    pub fn pushIfChainColumn(self: *LayoutStream, col: u32) Error!void {
        try self.if_chain_columns.append(self.scanner.allocator, col);
    }

    pub fn popIfChainColumn(self: *LayoutStream) void {
        _ = self.if_chain_columns.pop();
    }

    pub fn peek(self: *LayoutStream, offset: u32) Error!syntax.TokenId {
        const target = self.cursor + offset;
        const target_index: usize = @intCast(target);
        while (target_index >= self.scanner.tree.tokens.items.len) {
            if (self.eof_token) |eof| return eof;
            const tok = try self.scanner.scanToken(
                self.layoutTop(),
                self.blankTransparent(),
                self.if_chain_columns.items,
            );
            if (self.scanner.tree.tokenTag(tok) == .eof) self.eof_token = tok;
        }
        return target;
    }

    pub fn peekTag(self: *LayoutStream, offset: u32) Error!syntax.TokenTag {
        return self.scanner.tree.tokenTag(try self.peek(offset));
    }

    pub fn at(self: *LayoutStream, tag: syntax.TokenTag) Error!bool {
        return try self.peekTag(0) == tag;
    }

    pub fn atStatementEnd(self: *LayoutStream) Error!bool {
        const tag = try self.peekTag(0);
        return tag == .newline or tag == .eof or tag == .r_paren or tag == .r_bracket or tag == .r_brace;
    }

    pub fn take(self: *LayoutStream) Error!syntax.TokenId {
        const tok = try self.peek(0);
        if (self.scanner.tree.tokenTag(tok) != .eof) {
            self.cursor += 1;
            self.scanner.scan_index = @max(self.scanner.scan_index, self.scanner.tree.tokenSpan(tok).end());
        }
        return tok;
    }

    /// Expression nodes returned by parseParen do not cover the closing paren, so the block
    /// extent comes from the last consumed token rather than the expression node.
    pub fn lastConsumedEnd(self: *const LayoutStream, fallback: u32) u32 {
        if (self.cursor == 0) return fallback;
        return @max(fallback, self.scanner.tree.tokenSpan(self.cursor - 1).end());
    }

    pub fn tokenIs(self: *const LayoutStream, tok: syntax.TokenId, symbol: sym.Symbol) bool {
        if (self.scanner.tree.tokenTag(tok) != .identifier) return false;
        return self.scanner.tree.tokenSymbol(tok) == symbol.value();
    }

    /// Syntax-only keywords do not enter the semantic well-known-symbol table: keeping that
    /// table stable is essential because all other names are interned immediately after it.
    pub fn tokenTextIs(self: *const LayoutStream, tok: syntax.TokenId, text: []const u8) bool {
        if (self.scanner.tree.tokenTag(tok) != .identifier) return false;
        return std.mem.eql(u8, self.scanner.tree.symbols.name(self.scanner.tree.tokenSymbol(tok)), text);
    }

    /// Drops newline tokens whose next line is indented deeper than the enclosing block: they
    /// are continuations of the current expression that an inner layout block already emitted.
    pub fn skipContinuationNewlines(self: *LayoutStream) Error!void {
        const top = self.layoutTop() orelse return;
        while (try self.at(.newline) and
            self.scanner.tree.tokenSymbol(try self.peek(0)) > top and
            !try self.isIfChainContinuation(try self.peek(0)))
        {
            _ = try self.take();
        }
    }

    pub fn isIfChainContinuation(self: *LayoutStream, newline: syntax.TokenId) Error!bool {
        if (self.scanner.tree.tokenTag(newline) != .newline) return false;
        const col = self.scanner.tree.tokenSymbol(newline);
        for (self.if_chain_columns.items) |chain_col| {
            if (col != chain_col) continue;
            const next = try self.peek(1);
            return self.tokenIs(next, sym.Symbol.@"if") or self.tokenIs(next, sym.Symbol.@"else");
        }
        return false;
    }

    /// Like skipContinuationNewlines, but also continues across a newline whose next line begins
    /// with an if/else at the chain's own column: so a multi-line if chain as a fn/block body, whose
    /// arms align at the body's statement column, parses as one chain rather than stray statements.
    pub fn skipIfContinuation(self: *LayoutStream, chain_col: u32) Error!void {
        const top = self.layoutTop() orelse 0;
        while (try self.at(.newline)) {
            const next_col = self.scanner.tree.tokenSymbol(try self.peek(0));
            // The keyword is read only when the next line sits at the chain's column: a newline
            // that ends the block may be followed by prose, which is not the parser's to lex.
            const continues = next_col > top or (next_col == chain_col and blk: {
                const next = try self.peek(1);
                break :blk self.tokenIs(next, sym.Symbol.@"if") or self.tokenIs(next, sym.Symbol.@"else");
            });
            if (!continues) break;
            _ = try self.take();
        }
    }

    /// Whether the next token is a line break inside an inline-started body (Layout.wrap_floor)
    /// onto a line indented past the enclosing block but short of the body column.
    pub fn atInlineBodyWrap(self: *LayoutStream) Error!bool {
        const frame = self.layout.last() orelse return false;
        const floor = frame.wrap_floor orelse return false;
        const newline = try self.peek(0);
        if (self.scanner.tree.tokenTag(newline) != .newline) return false;
        const indent = self.scanner.tree.tokenSymbol(newline);
        return indent > floor and indent < frame.column;
    }

    /// Deeper-indented collection contents already cross newlines through the layout scanner.
    /// A closing delimiter or row-tail bar may dedent to the containing expression's column,
    /// which surfaces those newlines. The open collection owns that boundary, so consume it.
    pub fn skipCollectionBoundaryNewlines(
        self: *LayoutStream,
        close: syntax.TokenTag,
        allow_tail: bool,
    ) Error!void {
        if (try self.peekTag(0) != .newline) return;
        const first_nl = try self.peek(0);
        // Inspect raw source bytes past the newline(s) before lexing further: a dedented
        // newline may end the block and be followed by prose or `> ...`, which is not ours to lex.
        const close_byte: u8 = switch (close) {
            .r_bracket => ']',
            .r_brace => '}',
            .r_paren => ')',
            else => return,
        };
        const limit = self.scanner.end();
        var pos = self.scanner.tree.tokenSpan(first_nl).end();
        while (pos < limit) : (pos += 1) {
            switch ((try self.scanner.byteAt(pos)).?) {
                ' ', '\t', '\r', '\n' => {},
                else => break,
            }
        }
        if (pos >= limit) return;
        const next_byte = (try self.scanner.byteAt(pos)).?;
        const matches_close = next_byte == close_byte;
        const matches_tail = allow_tail and next_byte == '|' and
            (pos + 1 >= limit or (try self.scanner.byteAt(pos + 1)).? != '>');
        if (!matches_close and !matches_tail) return;
        while (try self.at(.newline)) _ = try self.take();
    }
};

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isHorizontalSpace(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn isEmailLocalChar(c: u8) bool {
    return identifier.isAsciiContinue(c) or c == '.' or c == '+' or c == '%';
}

fn isEmailDomainChar(c: u8) bool {
    return isAsciiAlpha(c) or isDigit(c) or c == '.' or c == '-';
}

fn isUrlChar(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', '\r', '"', '<', '>', '`', '|' => false,
        else => c > 0x20 and c < 0x7f,
    };
}

fn isAsciiAlpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}
