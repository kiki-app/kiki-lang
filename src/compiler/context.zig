//! Statically-authored document context.
//!
//! Context is compiler metadata, not a runtime dictionary. `set` patches the context for following
//! document siblings and `with` derives it for one expression. Keeping the schema closed gives
//! authors diagnostics and lets renderers consume settings even when ordinary evaluation fails.

const std = @import("std");
const syntax = @import("../ir/syntax.zig");
const source_mod = @import("../base/source.zig");
const temporal = @import("../runtime/temporal.zig");
const parse_mod = @import("parse.zig");
const diagnostic = @import("diagnostic.zig");
const module_mod = @import("module.zig");

/// Where a page rests when it opens: `app` for a page to use (prose locked, controls and editable
/// tables live); `edit` for editing prose and code with every cell's code open. The default is
/// `edit`.
pub const View = enum(u8) {
    app,
    edit,
};

pub const Cell = enum(u8) {
    source,
    result,
    both,
};

/// Document metadata for publishing (page head, feeds, listings). Values are source spans of
/// literals (strings keep their authored escapes, dates and urls their exact text) so the
/// schema stays statically readable: a publisher resolves spans against the source without
/// evaluating the document.
pub const Meta = struct {
    title: ?syntax.Span = null,
    description: ?syntax.Span = null,
    author: ?syntax.Span = null,
    date: ?syntax.Span = null,
    image: ?syntax.Span = null,

    pub fn apply(self: *Meta, changes: Meta) void {
        if (changes.title) |value| self.title = value;
        if (changes.description) |value| self.description = value;
        if (changes.author) |value| self.author = value;
        if (changes.date) |value| self.date = value;
        if (changes.image) |value| self.image = value;
    }
};

/// The presentation time zone instants display in. Stored values stay UTC; this only decides
/// which wall clock a reader sees. `local` (the default) follows the host's zone; an authored
/// document can pin `'utc`, a fixed offset ("+08:00"), or an IANA name the host resolves
/// ("Asia/Tokyo": unresolvable names degrade to UTC).
pub const Timezone = union(enum) {
    local,
    utc,
    /// Signed minutes east of UTC.
    offset: i16,
    named: Name,

    pub const max_name_len = 48;

    pub const Name = struct {
        bytes: [max_name_len]u8 = @splat(0),
        len: u8 = 0,

        pub fn slice(self: *const Name) []const u8 {
            return self.bytes[0..self.len];
        }
    };

    pub fn parse(text: []const u8) ?Timezone {
        if (text.len == 0 or text.len > max_name_len) return null;
        if (text[0] == '+' or text[0] == '-') {
            const body = text[1..];
            const colon = std.mem.findScalar(u8, body, ':') orelse return null;
            const hour_text = body[0..colon];
            const minute_text = body[colon + 1 ..];
            if (!isAsciiDigits(hour_text) or !isAsciiDigits(minute_text)) return null;
            const hours = std.fmt.parseUnsigned(u8, hour_text, 10) catch return null;
            const minutes = std.fmt.parseUnsigned(u8, minute_text, 10) catch return null;
            if (hours > 18 or minutes > 59 or (hours == 18 and minutes > 0)) return null;
            const total: i16 = @as(i16, hours) * 60 + @as(i16, minutes);
            return .{ .offset = if (text[0] == '-') -total else total };
        }
        if (std.mem.eql(u8, text, "UTC")) return .utc;
        for (text) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '/' and byte != '_' and byte != '-' and byte != '+')
                return null;
        }
        var name: Name = .{ .len = @intCast(text.len) };
        @memcpy(name.bytes[0..text.len], text);
        return .{ .named = name };
    }

    fn isAsciiDigits(text: []const u8) bool {
        if (text.len == 0) return false;
        for (text) |byte| {
            if (!std.ascii.isDigit(byte)) return false;
        }
        return true;
    }
};

pub const Context = struct {
    view: View = .edit,
    cell: ?Cell = null,
    meta: Meta = .{},
    timezone: Timezone = .local,
    /// The day (in days since the epoch) `io.today` reads in cells following
    /// `set today = 2026-03-01`, with `io.now` at the start of that day; null uses the host clock.
    today: ?i64 = null,

    pub fn apply(self: *Context, changes: Patch) void {
        if (changes.view) |value| self.view = value;
        if (changes.cell) |value| self.cell = value;
        if (changes.meta) |value| self.meta.apply(value);
        if (changes.timezone) |value| self.timezone = value;
        if (changes.today) |value| self.today = value;
    }
};

pub const Patch = struct {
    view: ?View = null,
    cell: ?Cell = null,
    meta: ?Meta = null,
    timezone: ?Timezone = null,
    today: ?i64 = null,
};

pub const Error = error{
    ExpectedRecord,
    ExpectedVariant,
    UnknownField,
    InvalidValue,
    OutOfMemory,
};

/// The context a document's `set` lines author, read from its parse alone: each readable `set`
/// applies in order, so a host knows a page's view (and its publisher its meta) before, or
/// without, a compile. `unreadable`, when given, collects the `set` records that did not parse;
/// the compile reports them.
pub fn authored(
    allocator: std.mem.Allocator,
    tree: *const syntax.Tree,
    source: *const source_mod.Source,
    unreadable: ?*std.ArrayList(syntax.NodeId),
) error{OutOfMemory}!Context {
    var context: Context = .{};
    if (tree.nodeTag(tree.root) != .document) return context;
    for (tree.extras(tree.root)) |child| {
        if (tree.nodeTag(child) != .context_set) continue;
        const record = tree.node(child).contextSet();
        if (patch(allocator, tree, source, record)) |changes| {
            context.apply(changes);
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => if (unreadable) |list| try list.append(allocator, record),
        }
    }
    return context;
}

pub fn patch(
    allocator: std.mem.Allocator,
    tree: *const syntax.Tree,
    source: *const source_mod.Source,
    node_id: syntax.NodeId,
) Error!Patch {
    if (tree.nodeTag(node_id) != .record) return error.ExpectedRecord;
    if (tree.node(node_id).c != syntax.missing_node) return error.ExpectedRecord;
    var out: Patch = .{};
    for (tree.extras(node_id)) |field_id| {
        const node = tree.node(field_id);
        if (node.tag != .field) return error.ExpectedRecord;
        const field = node.field();
        const name = tree.symbols.name(field.name);
        if (std.mem.eql(u8, name, "view")) {
            out.view = std.meta.stringToEnum(View, try variantName(tree, field.value)) orelse
                return error.InvalidValue;
        } else if (std.mem.eql(u8, name, "cell")) {
            out.cell = std.meta.stringToEnum(Cell, try variantName(tree, field.value)) orelse
                return error.InvalidValue;
        } else if (std.mem.eql(u8, name, "meta")) {
            out.meta = try metaPatch(allocator, tree, source, field.value);
        } else if (std.mem.eql(u8, name, "timezone")) {
            out.timezone = try timezoneValue(tree, source, field.value);
        } else if (std.mem.eql(u8, name, "today")) {
            out.today = try dateValue(allocator, tree, source, field.value);
        } else {
            return error.UnknownField;
        }
    }
    return out;
}

/// A date literal's value, in days since the epoch.
fn dateValue(
    allocator: std.mem.Allocator,
    tree: *const syntax.Tree,
    source: *const source_mod.Source,
    node_id: syntax.NodeId,
) Error!i64 {
    const span = try dateSpan(allocator, tree, source, node_id);
    const text = try copySpan(allocator, source, span);
    defer allocator.free(text);
    return temporal.parseDate(text) catch error.InvalidValue;
}

/// A meta record holds only literals: a computed value would make the schema unreadable
/// without evaluation, so anything but a plain string, date, or url literal is invalid.
fn metaPatch(
    allocator: std.mem.Allocator,
    tree: *const syntax.Tree,
    source: *const source_mod.Source,
    node_id: syntax.NodeId,
) Error!Meta {
    if (node_id == syntax.missing_node or tree.nodeTag(node_id) != .record) return error.InvalidValue;
    if (tree.node(node_id).c != syntax.missing_node) return error.InvalidValue;
    var out: Meta = .{};
    for (tree.extras(node_id)) |field_id| {
        const node = tree.node(field_id);
        if (node.tag != .field) return error.InvalidValue;
        const field = node.field();
        const name = tree.symbols.name(field.name);
        if (std.mem.eql(u8, name, "title")) {
            out.title = try stringSpan(allocator, tree, source, field.value);
        } else if (std.mem.eql(u8, name, "description")) {
            out.description = try stringSpan(allocator, tree, source, field.value);
        } else if (std.mem.eql(u8, name, "author")) {
            out.author = try stringSpan(allocator, tree, source, field.value);
        } else if (std.mem.eql(u8, name, "date")) {
            out.date = try dateSpan(allocator, tree, source, field.value);
        } else if (std.mem.eql(u8, name, "image")) {
            out.image = try imageSpan(allocator, tree, source, field.value);
        } else {
            return error.UnknownField;
        }
    }
    return out;
}

/// The body span of a plain string literal (quotes trimmed): a string with splices is a
/// computed value, which the schema rejects.
fn stringSpan(
    allocator: std.mem.Allocator,
    tree: *const syntax.Tree,
    source: *const source_mod.Source,
    node_id: syntax.NodeId,
) Error!syntax.Span {
    if (node_id == syntax.missing_node or tree.nodeTag(node_id) != .literal) return error.InvalidValue;
    if (tree.node(node_id).literalKind() != .string) return error.InvalidValue;
    const span = tree.nodeSpan(node_id);
    const text = try copySpan(allocator, source, span);
    defer allocator.free(text);
    if (text.len != span.len) return error.InvalidValue;
    var start = span.start;
    var end_pos = span.end();
    if (text.len > 0 and text[0] == '"') start += 1;
    if (end_pos > start and text[text.len - 1] == '"') end_pos -= 1;
    return .{ .start = start, .len = end_pos - start };
}

fn dateSpan(
    allocator: std.mem.Allocator,
    tree: *const syntax.Tree,
    source: *const source_mod.Source,
    node_id: syntax.NodeId,
) Error!syntax.Span {
    if (node_id == syntax.missing_node or tree.nodeTag(node_id) != .literal) return error.InvalidValue;
    if (tree.node(node_id).literalKind() != .number) return error.InvalidValue;
    const span = tree.nodeSpan(node_id);
    const text = try copySpan(allocator, source, span);
    defer allocator.free(text);
    const kind = temporal.classify(text) orelse return error.InvalidValue;
    if (kind != .date) return error.InvalidValue;
    return span;
}

/// An image is a bare url literal or a plain string (for publisher-relative paths).
fn imageSpan(
    allocator: std.mem.Allocator,
    tree: *const syntax.Tree,
    source: *const source_mod.Source,
    node_id: syntax.NodeId,
) Error!syntax.Span {
    if (node_id == syntax.missing_node) return error.InvalidValue;
    if (tree.nodeTag(node_id) == .literal and tree.node(node_id).literalKind() == .url) {
        return tree.nodeSpan(node_id);
    }
    return stringSpan(allocator, tree, source, node_id);
}

fn copySpan(allocator: std.mem.Allocator, source: *const source_mod.Source, span: syntax.Span) Error![]u8 {
    return source.copy(allocator, span.start, span.end()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidValue,
    };
}

/// A timezone is `'utc`, `'local`, or a string: "UTC", "+08:00", "Asia/Tokyo".
fn timezoneValue(tree: *const syntax.Tree, source: *const source_mod.Source, node_id: syntax.NodeId) Error!Timezone {
    if (node_id == syntax.missing_node) return error.InvalidValue;
    switch (tree.nodeTag(node_id)) {
        .variant => {
            const name = tree.symbols.name(tree.node(node_id).variant());
            if (std.mem.eql(u8, name, "utc")) return .utc;
            if (std.mem.eql(u8, name, "local")) return .local;
            return error.InvalidValue;
        },
        .literal => {
            if (tree.node(node_id).literalKind() != .string) return error.InvalidValue;
            const span = tree.nodeSpan(node_id);
            var buffer: [Timezone.max_name_len + 2]u8 = undefined;
            const span_len = span.end() - span.start;
            if (span_len > buffer.len) return error.InvalidValue;
            const read = source.read(buffer[0..span_len], span.start) catch return error.InvalidValue;
            if (read != span_len) return error.InvalidValue;
            var text = buffer[0..read];
            if (text.len > 0 and text[0] == '"') text = text[1..];
            if (text.len > 0 and text[text.len - 1] == '"') text = text[0 .. text.len - 1];
            return Timezone.parse(text) orelse error.InvalidValue;
        },
        else => return error.InvalidValue,
    }
}

fn variantName(tree: *const syntax.Tree, node_id: syntax.NodeId) Error![]const u8 {
    if (node_id == syntax.missing_node or tree.nodeTag(node_id) != .variant) return error.ExpectedVariant;
    return tree.symbols.name(tree.node(node_id).variant());
}

pub fn fieldVariant(value: Context, name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "view")) return @tagName(value.view);
    if (std.mem.eql(u8, name, "cell")) {
        const cell = value.cell orelse return "result";
        return @tagName(cell);
    }
    // The readback is the zone's shape, not its detail: display owns offsets and names.
    if (std.mem.eql(u8, name, "timezone")) return @tagName(value.timezone);
    return null;
}

/// Returns the document with `set today` pins removed, or null when none are present.
/// Standalone `set today = ...` lines are removed whole; in record directives only the `today`
/// field is stripped. Parse-only, so documents with compile errors still work.
pub fn stripClockPin(allocator: std.mem.Allocator, source: []const u8) !?[]u8 {
    var repo = source_mod.MemStore.init(allocator);
    defer repo.deinit();
    const file = try repo.createFile("page.ki", 0o100644);
    if (source.len > 0) try file.insert(0, source);
    const source_file = file.asConst();

    var diagnostics: diagnostic.List = .empty;
    defer diagnostics.deinit(allocator);
    var tree = try parse_mod.parse(allocator, module_mod.none, &source_file, &diagnostics);
    defer tree.deinit();
    if (tree.nodeTag(tree.root) != .document) return null;

    var cuts: std.ArrayList(syntax.Span) = .empty;
    defer cuts.deinit(allocator);
    for (tree.extras(tree.root)) |child| {
        if (tree.nodeTag(child) != .context_set) continue;
        const record = tree.node(child).contextSet();
        if (record == syntax.missing_node or tree.nodeTag(record) != .record) continue;
        var today_count: usize = 0;
        var other_fields: usize = 0;
        for (tree.extras(record)) |field_id| {
            const node = tree.node(field_id);
            if (node.tag != .field) continue;
            if (std.mem.eql(u8, tree.symbols.name(node.field().name), "today")) {
                today_count += 1;
            } else {
                other_fields += 1;
            }
        }
        if (today_count == 0) continue;
        if (other_fields == 0) {
            try cuts.append(allocator, wholeLines(source, tree.nodeSpan(child)));
        } else {
            for (tree.extras(record)) |field_id| {
                const node = tree.node(field_id);
                if (node.tag != .field) continue;
                if (!std.mem.eql(u8, tree.symbols.name(node.field().name), "today")) continue;
                try cuts.append(allocator, withSpacing(source, tree.nodeSpan(field_id)));
            }
        }
    }
    if (cuts.items.len == 0) return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var at: u32 = 0;
    for (cuts.items) |cut| {
        if (cut.start < at) continue;
        try out.appendSlice(allocator, source[at..cut.start]);
        at = cut.end();
    }
    try out.appendSlice(allocator, source[at..]);
    return try out.toOwnedSlice(allocator);
}

/// The span widened to the lines it touches, trailing newline included.
fn wholeLines(source: []const u8, span: syntax.Span) syntax.Span {
    const start: u32 = @intCast(if (std.mem.lastIndexOfScalar(u8, source[0..span.start], '\n')) |nl| nl + 1 else 0);
    const end: u32 = @intCast(if (std.mem.indexOfScalarPos(u8, source, span.end(), '\n')) |nl| nl + 1 else source.len);
    return .{ .start = start, .len = end - start };
}

/// The span widened to take the blank space before it, or after it when it is first in its
/// record, so the fields around it stay separated by exactly what separated them.
fn withSpacing(source: []const u8, span: syntax.Span) syntax.Span {
    var start = span.start;
    while (start > 0 and isRecordWhitespace(source[start - 1])) start -= 1;
    if (start < span.start) return .{ .start = start, .len = span.end() - start };
    var end = span.end();
    while (end < source.len and isRecordWhitespace(source[end])) end += 1;
    return .{ .start = span.start, .len = end - span.start };
}

fn isRecordWhitespace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

fn expectStripped(expected: ?[]const u8, source: []const u8) !void {
    const stripped = try stripClockPin(std.testing.allocator, source);
    defer if (stripped) |bytes| std.testing.allocator.free(bytes);
    if (expected) |want| {
        try std.testing.expectEqualStrings(want, stripped orelse return error.TestExpectedStrip);
    } else {
        try std.testing.expect(stripped == null);
    }
}

test "a pin on its own directive goes with its line" {
    try expectStripped(
        "# Page\n\n> set view = 'app\n> x = io.today\n",
        "# Page\n\n> set view = 'app\n> set today = 2026-10-30\n> x = io.today\n",
    );
    try expectStripped("> x = 1\n", "> set today = 2026-10-30\n> x = 1\n");
    try expectStripped("> x = 1\n", "> x = 1\n> set today = 2026-10-30");
}

test "a pin inside a record directive leaves the other fields" {
    try expectStripped("> set {view = 'app}\n", "> set {view = 'app today = 2026-10-30}\n");
    try expectStripped("> set {view = 'app}\n", "> set {today = 2026-10-30 view = 'app}\n");
}

test "a page without a pin is left alone" {
    try expectStripped(null, "> set view = 'app\n> today = io.today\n");
    try expectStripped(null, "");
}

test "stripClockPin removes repeated today fields and handles tabs and CRLF" {
    try expectStripped(
        "> set {view = 'app}\r\n",
        "> set {today = 2026-10-30\tview = 'app\r\n    today = 2026-10-31}\r\n",
    );
}

test "Timezone.parse rejects malformed signed offsets and out-of-range bounds" {
    try std.testing.expectEqual(@as(?Timezone, .{ .offset = 8 * 60 }), Timezone.parse("+08:00"));
    try std.testing.expectEqual(@as(?Timezone, .{ .offset = -18 * 60 }), Timezone.parse("-18:00"));
    try std.testing.expectEqual(@as(?Timezone, null), Timezone.parse("+-32768:00"));
    try std.testing.expectEqual(@as(?Timezone, null), Timezone.parse("+08:-1"));
    try std.testing.expectEqual(@as(?Timezone, null), Timezone.parse("+18:01"));
    try std.testing.expectEqual(@as(?Timezone, null), Timezone.parse("-18:30"));
    try std.testing.expectEqual(@as(?Timezone, null), Timezone.parse("+08:"));
}

test "patch rejects invalid cell variant and row-tail records" {
    var repo = source_mod.MemStore.init(std.testing.allocator);
    defer repo.deinit();
    const f1 = try repo.createFile("bad_cell.ki", 0o100644);
    try f1.insert(0, "> set cell = 'source-result\n");
    const s1 = f1.asConst();
    var d1: diagnostic.List = .empty;
    defer d1.deinit(std.testing.allocator);
    var t1 = try parse_mod.parse(std.testing.allocator, module_mod.none, &s1, &d1);
    defer t1.deinit();
    const rec1 = t1.node(t1.extras(t1.root)[0]).contextSet();
    try std.testing.expectError(error.InvalidValue, patch(std.testing.allocator, &t1, &s1, rec1));

    const f2 = try repo.createFile("tail.ki", 0o100644);
    try f2.insert(0, "> set {view = 'app | rest}\n");
    const s2 = f2.asConst();
    var d2: diagnostic.List = .empty;
    defer d2.deinit(std.testing.allocator);
    var t2 = try parse_mod.parse(std.testing.allocator, module_mod.none, &s2, &d2);
    defer t2.deinit();
    const rec2 = t2.node(t2.extras(t2.root)[0]).contextSet();
    try std.testing.expectError(error.ExpectedRecord, patch(std.testing.allocator, &t2, &s2, rec2));
}
