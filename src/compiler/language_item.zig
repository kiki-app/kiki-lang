//! Catalog of compiler-owned language items (keywords, query verbs, chart/view marks, built-in
//! types) providing shared identity and hover/completion/doc metadata for IDE features.

const std = @import("std");
const sym = @import("../base/symbol.zig");

pub const Role = enum {
    expression_form,
    query_verb,
    chart_namespace,
    chart_mark,
    chart_entry,
    view_namespace,
    view_mark,
    builtin_type,
    type_form,
};

pub const Roles = packed struct(u16) {
    expression_form: bool = false,
    query_verb: bool = false,
    chart_namespace: bool = false,
    chart_mark: bool = false,
    chart_entry: bool = false,
    view_namespace: bool = false,
    view_mark: bool = false,
    builtin_type: bool = false,
    type_form: bool = false,
    _padding: u7 = 0,

    pub fn has(self: Roles, role: Role) bool {
        return switch (role) {
            .expression_form => self.expression_form,
            .query_verb => self.query_verb,
            .chart_namespace => self.chart_namespace,
            .chart_mark => self.chart_mark,
            .chart_entry => self.chart_entry,
            .view_namespace => self.view_namespace,
            .view_mark => self.view_mark,
            .builtin_type => self.builtin_type,
            .type_form => self.type_form,
        };
    }
};

pub const DocTarget = struct {
    path: []const u8,
    anchor: []const u8,
};

pub const Item = struct {
    /// Stable, fully-qualified identity. The inserted spelling may be shorter in a known context.
    canonical: []const u8,
    name: []const u8,
    symbol: sym.Symbol,
    roles: Roles,
    signature: []const u8,
    doc: DocTarget,
    completion: bool = true,
};

// Multiple forms may point to one shared doc section while keeping separate hover/completion
// signatures.
const dev_functions: DocTarget = .{ .path = "doc/dev-tour.ki", .anchor = "functions" };
const dev_modules: DocTarget = .{ .path = "doc/dev-tour.ki", .anchor = "modules" };
const document_context: DocTarget = .{ .path = "doc/ui.ki", .anchor = "document-context" };
const type_reading: DocTarget = .{ .path = "doc/type.ki", .anchor = "reading-types" };
const type_builtins: DocTarget = .{ .path = "doc/type.ki", .anchor = "built-in-types" };
const type_functions: DocTarget = .{ .path = "doc/type.ki", .anchor = "function-types" };
const type_one_of: DocTarget = .{ .path = "doc/type.ki", .anchor = "one-of-types" };
const type_task_state: DocTarget = .{ .path = "doc/type.ki", .anchor = "task-and-state-types" };

pub const items = [_]Item{
    // Query forms.
    .{ .canonical = "select", .name = "select", .symbol = .select, .roles = .{ .query_verb = true }, .signature = "table/record |> select C1 C2 = expr", .doc = .{ .path = "doc/query.ki", .anchor = "select" } },
    .{ .canonical = "extend", .name = "extend", .symbol = .extend, .roles = .{ .query_verb = true }, .signature = "table/record |> extend C1 = expr", .doc = .{ .path = "doc/query.ki", .anchor = "extend" } },
    .{ .canonical = "filter", .name = "filter", .symbol = .filter, .roles = .{ .query_verb = true }, .signature = "table |> filter condition", .doc = .{ .path = "doc/query.ki", .anchor = "filter" } },
    .{ .canonical = "drop-null", .name = "drop-null", .symbol = .@"drop-null", .roles = .{ .query_verb = true }, .signature = "table |> drop-null C1 C2", .doc = .{ .path = "doc/query.ki", .anchor = "drop-null" } },
    .{ .canonical = "map", .name = "map", .symbol = .map, .roles = .{ .query_verb = true }, .signature = "sequence |> map expression", .doc = .{ .path = "doc/query.ki", .anchor = "map" } },
    .{ .canonical = "sort", .name = "sort", .symbol = .sort, .roles = .{ .query_verb = true }, .signature = "table |> sort C1 -C2", .doc = .{ .path = "doc/query.ki", .anchor = "sort" } },
    .{ .canonical = "distinct", .name = "distinct", .symbol = .distinct, .roles = .{ .query_verb = true }, .signature = "sequence |> distinct", .doc = .{ .path = "doc/query.ki", .anchor = "distinct" } },
    .{ .canonical = "reverse", .name = "reverse", .symbol = .reverse, .roles = .{ .query_verb = true }, .signature = "sequence |> reverse", .doc = .{ .path = "doc/query.ki", .anchor = "reverse" } },
    .{ .canonical = "embed", .name = "embed", .symbol = .embed, .roles = .{ .query_verb = true }, .signature = "left |> embed right C1", .doc = .{ .path = "doc/query.ki", .anchor = "embed" } },
    .{ .canonical = "lookup", .name = "lookup", .symbol = .lookup, .roles = .{ .query_verb = true }, .signature = "left |> lookup right C1", .doc = .{ .path = "doc/query.ki", .anchor = "lookup" } },
    .{ .canonical = "group", .name = "group", .symbol = .group, .roles = .{ .query_verb = true }, .signature = "table |> group C1 n = count total = sum C2", .doc = .{ .path = "doc/query.ki", .anchor = "group" } },
    .{ .canonical = "aggregate", .name = "aggregate", .symbol = .aggregate, .roles = .{ .query_verb = true }, .signature = "table |> aggregate reducer C1", .doc = .{ .path = "doc/query.ki", .anchor = "aggregate" } },
    .{ .canonical = "flatten", .name = "flatten", .symbol = .flatten, .roles = .{ .query_verb = true }, .signature = "table |> flatten", .doc = .{ .path = "doc/query.ki", .anchor = "flatten" } },
    .{ .canonical = "reshape", .name = "reshape", .symbol = .reshape, .roles = .{ .query_verb = true }, .signature = "table |> reshape C1 C2.. Value = sum C3", .doc = .{ .path = "doc/query.ki", .anchor = "reshape" } },
    .{ .canonical = "running", .name = "running", .symbol = .running, .roles = .{ .query_verb = true }, .signature = "table |> running C1 total = sum C2", .doc = .{ .path = "doc/query.ki", .anchor = "running-totals" } },

    // Chart namespace, heads, and compose-body entries.
    .{ .canonical = "chart", .name = "chart", .symbol = .chart, .roles = .{ .chart_namespace = true }, .signature = "chart.<mark>", .doc = .{ .path = "doc/chart.ki", .anchor = "chart" } },
    .{ .canonical = "chart.compose", .name = "compose", .symbol = .compose, .roles = .{ .chart_mark = true }, .signature = "table |> chart.compose <layers and options>", .doc = .{ .path = "doc/chart.ki", .anchor = "compose" } },
    .{ .canonical = "chart.bar", .name = "bar", .symbol = .bar, .roles = .{ .chart_mark = true, .chart_entry = true }, .signature = "table |> chart.bar x = C1 y = C2", .doc = .{ .path = "doc/chart.ki", .anchor = "bar" } },
    .{ .canonical = "chart.line", .name = "line", .symbol = .line, .roles = .{ .chart_mark = true, .chart_entry = true }, .signature = "table |> chart.line x = C1 y = C2", .doc = .{ .path = "doc/chart.ki", .anchor = "line" } },
    .{ .canonical = "chart.point", .name = "point", .symbol = .point, .roles = .{ .chart_mark = true, .chart_entry = true }, .signature = "table |> chart.point x = C1 y = C2", .doc = .{ .path = "doc/chart.ki", .anchor = "point" } },
    .{ .canonical = "chart.area", .name = "area", .symbol = .area, .roles = .{ .chart_mark = true, .chart_entry = true }, .signature = "table |> chart.area x = C1 y = C2", .doc = .{ .path = "doc/chart.ki", .anchor = "area" } },
    .{ .canonical = "chart.histogram", .name = "histogram", .symbol = .histogram, .roles = .{ .chart_mark = true, .chart_entry = true }, .signature = "table |> chart.histogram x = C1 bins = n", .doc = .{ .path = "doc/chart.ki", .anchor = "histogram" } },
    .{ .canonical = "chart.rule", .name = "rule", .symbol = .rule, .roles = .{ .chart_mark = true, .chart_entry = true }, .signature = "table |> chart.rule x = value | y = value", .doc = .{ .path = "doc/chart.ki", .anchor = "rule" } },
    .{ .canonical = "chart.band", .name = "band", .symbol = .band, .roles = .{ .chart_mark = true, .chart_entry = true }, .signature = "table |> chart.band x = C1 y1 = Low y2 = High", .doc = .{ .path = "doc/chart.ki", .anchor = "band" } },
    .{ .canonical = "chart.box", .name = "box", .symbol = .box, .roles = .{ .chart_mark = true, .chart_entry = true }, .signature = "table |> chart.box x = Group y = Value", .doc = .{ .path = "doc/chart.ki", .anchor = "box" } },
    .{ .canonical = "chart.heatmap", .name = "heatmap", .symbol = .heatmap, .roles = .{ .chart_mark = true, .chart_entry = true }, .signature = "table |> chart.heatmap x = C1 y = C2 color = C3", .doc = .{ .path = "doc/chart.ki", .anchor = "heatmap" } },
    .{ .canonical = "chart.density", .name = "density", .symbol = .density, .roles = .{ .chart_mark = true, .chart_entry = true }, .signature = "table |> chart.density x = C1 color = C3", .doc = .{ .path = "doc/chart.ki", .anchor = "density" } },
    .{ .canonical = "chart.pie", .name = "pie", .symbol = .pie, .roles = .{ .chart_mark = true, .chart_entry = true }, .signature = "table |> chart.pie x = C1 y = C2", .doc = .{ .path = "doc/chart.ki", .anchor = "pie" } },
    .{ .canonical = "chart.caption", .name = "caption", .symbol = .caption, .roles = .{ .chart_entry = true }, .signature = "caption = text", .doc = .{ .path = "doc/chart.ki", .anchor = "caption" } },

    // View namespace and faces: presentation heads whose value stays the piped table.
    .{ .canonical = "view", .name = "view", .symbol = .view, .roles = .{ .view_namespace = true }, .signature = "view.<face>", .doc = .{ .path = "doc/table.ki", .anchor = "table-view" } },
    .{ .canonical = "view.table", .name = "table", .symbol = .table, .roles = .{ .view_mark = true }, .signature = "table |> view.table C1 C2 ...", .doc = .{ .path = "doc/table.ki", .anchor = "table-view" } },
    .{ .canonical = "view.board", .name = "board", .symbol = .board, .roles = .{ .view_mark = true }, .signature = "table |> view.board C1", .doc = .{ .path = "doc/table.ki", .anchor = "board-view" } },
    .{ .canonical = "view.calendar", .name = "calendar", .symbol = .calendar, .roles = .{ .view_mark = true }, .signature = "table |> view.calendar C1", .doc = .{ .path = "doc/table.ki", .anchor = "calendar-view" } },

    // Dedicated expression syntax.
    .{ .canonical = "fn", .name = "fn", .symbol = .@"fn", .roles = .{ .expression_form = true }, .signature = "fn pattern... -> expression", .doc = dev_functions },
    .{ .canonical = "type-of", .name = "type-of", .symbol = .@"type-of", .roles = .{ .expression_form = true }, .signature = "type-of expression", .doc = type_reading },
    .{ .canonical = "if", .name = "if", .symbol = .@"if", .roles = .{ .expression_form = true }, .signature = "if condition -> expression; else -> expression", .doc = dev_functions },
    .{ .canonical = "return", .name = "return", .symbol = .@"return", .roles = .{ .expression_form = true }, .signature = "return expression", .doc = dev_functions },
    .{ .canonical = "handle", .name = "handle", .symbol = .handle, .roles = .{ .expression_form = true }, .signature = "handle !effect [parameter] -> expression", .doc = .{ .path = "doc/effect.ki", .anchor = "handle-and-resume" } },
    .{ .canonical = "with", .name = "with", .symbol = .with, .roles = .{ .expression_form = true }, .signature = "with field = value; expression", .doc = document_context },
    .{ .canonical = "context", .name = "context", .symbol = .context, .roles = .{ .expression_form = true }, .signature = "context.field", .doc = document_context },
    .{ .canonical = "set", .name = "set", .symbol = .set, .roles = .{ .expression_form = true }, .signature = "set field = value", .doc = document_context, .completion = false },
    .{ .canonical = "import", .name = "import", .symbol = .import, .roles = .{ .expression_form = true }, .signature = "import \"path\"", .doc = dev_modules },

    // Type syntax. Structural list/record/table types use `:[T]`, `:{...}`, and `:|...|`
    // and therefore intentionally have no fictitious `list`, `record`, or `table` completion.
    .{ .canonical = "type.fn", .name = "fn", .symbol = .@"fn", .roles = .{ .type_form = true }, .signature = ":(fn parameter... -> result)", .doc = type_functions },
    .{ .canonical = "type.one-of", .name = "one-of", .symbol = .@"one-of", .roles = .{ .type_form = true }, .signature = ":(one-of Tag Tag = payload)", .doc = type_one_of },
    .{ .canonical = "type.task", .name = "task", .symbol = .task, .roles = .{ .type_form = true }, .signature = ":(task result)", .doc = type_task_state },
    .{ .canonical = "type.state", .name = "state", .symbol = .state, .roles = .{ .type_form = true }, .signature = ":(state value)", .doc = type_task_state },
    .{ .canonical = "type.face", .name = "face", .symbol = .face, .roles = .{ .type_form = true }, .signature = ":(face value)", .doc = type_task_state },
    .{ .canonical = "type.dict", .name = "dict", .symbol = .dict, .roles = .{ .type_form = true }, .signature = ":(dict key value)", .doc = .{ .path = "doc/type.ki", .anchor = "structural-types" } },

    .{ .canonical = "type.int", .name = "int", .symbol = .int, .roles = .{ .builtin_type = true }, .signature = ":int", .doc = type_builtins },
    .{ .canonical = "type.float", .name = "float", .symbol = .float, .roles = .{ .builtin_type = true }, .signature = ":float", .doc = type_builtins },
    .{ .canonical = "type.decimal", .name = "decimal", .symbol = .decimal, .roles = .{ .builtin_type = true }, .signature = ":decimal", .doc = type_builtins },
    .{ .canonical = "type.bool", .name = "bool", .symbol = .bool, .roles = .{ .builtin_type = true }, .signature = ":bool", .doc = type_builtins },
    .{ .canonical = "type.string", .name = "string", .symbol = .string, .roles = .{ .builtin_type = true }, .signature = ":string", .doc = type_builtins },
    .{ .canonical = "type.bytes", .name = "bytes", .symbol = .bytes, .roles = .{ .builtin_type = true }, .signature = ":bytes", .doc = type_builtins },
    .{ .canonical = "type.date", .name = "date", .symbol = .date, .roles = .{ .builtin_type = true }, .signature = ":date", .doc = type_builtins },
    .{ .canonical = "type.time", .name = "time", .symbol = .time, .roles = .{ .builtin_type = true }, .signature = ":time", .doc = type_builtins },
    .{ .canonical = "type.timestamp", .name = "timestamp", .symbol = .timestamp, .roles = .{ .builtin_type = true }, .signature = ":timestamp", .doc = type_builtins },
    .{ .canonical = "type.duration", .name = "duration", .symbol = .duration, .roles = .{ .builtin_type = true }, .signature = ":duration", .doc = type_builtins },
    .{ .canonical = "type.email", .name = "email", .symbol = .email, .roles = .{ .builtin_type = true }, .signature = ":email", .doc = type_builtins },
    .{ .canonical = "type.url", .name = "url", .symbol = .url, .roles = .{ .builtin_type = true }, .signature = ":url", .doc = type_builtins },
    .{ .canonical = "type.action", .name = "action", .symbol = .action, .roles = .{ .builtin_type = true }, .signature = ":action", .doc = type_builtins },
    .{ .canonical = "type.view", .name = "view", .symbol = .view, .roles = .{ .builtin_type = true }, .signature = ":view", .doc = type_builtins },
    .{ .canonical = "type.chart", .name = "chart", .symbol = .chart, .roles = .{ .builtin_type = true }, .signature = ":chart", .doc = type_builtins },
    .{ .canonical = "type.void", .name = "void", .symbol = .void, .roles = .{ .builtin_type = true }, .signature = ":void", .doc = type_builtins },
    .{ .canonical = "type.type", .name = "type", .symbol = .type, .roles = .{ .builtin_type = true }, .signature = ":type", .doc = type_builtins },
};

pub fn find(name: []const u8, role: Role) ?*const Item {
    for (&items) |*item| {
        if (item.roles.has(role) and std.mem.eql(u8, item.name, name)) return item;
    }
    return null;
}

pub fn findSymbol(symbol: sym.Symbol, role: Role) ?*const Item {
    for (&items) |*item| {
        if (item.symbol == symbol and item.roles.has(role)) return item;
    }
    return null;
}

/// Documentation references prefer canonical identities (`chart.bar`, `type.int`) but retain
/// bare-name lookup for prose such as `select` and `fn`.
pub fn findReference(name: []const u8) ?*const Item {
    for (&items) |*item| {
        if (std.mem.eql(u8, item.canonical, name)) return item;
    }
    for (&items) |*item| {
        if (std.mem.eql(u8, item.name, name)) return item;
    }
    return null;
}

test "catalog covers every parser-owned query and chart head" {
    inline for (sym.query_verbs) |verb| {
        const item = findSymbol(verb, .query_verb) orelse return error.MissingQueryItem;
        try std.testing.expect(item.signature.len != 0);
    }
    inline for (sym.chart_marks) |mark| {
        const item = findSymbol(mark, .chart_mark) orelse return error.MissingChartItem;
        try std.testing.expect(item.signature.len != 0);
    }
    inline for (sym.chart_body_entries) |entry| {
        const item = findSymbol(entry, .chart_entry) orelse return error.MissingChartEntryItem;
        try std.testing.expect(item.signature.len != 0);
    }
    inline for (sym.view_marks) |mark| {
        const item = findSymbol(mark, .view_mark) orelse return error.MissingViewItem;
        try std.testing.expect(item.signature.len != 0);
    }
}

test "catalog identities are unique within a role" {
    for (&items, 0..) |*item, index| {
        for (items[index + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, item.canonical, other.canonical));
            if (!std.mem.eql(u8, item.name, other.name)) continue;
            for (std.enums.values(Role)) |role| {
                try std.testing.expect(!(item.roles.has(role) and other.roles.has(role)));
            }
        }
    }
}
