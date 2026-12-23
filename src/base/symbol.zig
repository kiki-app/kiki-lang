//! Well-known symbols.

const std = @import("std");

pub const Symbol = enum(u32) {
    empty = 0,

    // Value
    true,
    false,
    null,
    native,
    builtin,

    // Logic
    @"and",
    @"or",
    @"or-else",
    not,
    in,

    // Special form
    where,
    @"error",
    case,
    match,
    @"if",
    @"else",
    @"return",
    @"type-of",
    @"break",
    use,
    get,
    check,
    import,
    @"export",
    handle,
    @"resume",

    // Builtin effect tags
    @"div-by-zero",
    @"assert-failed",
    @"parse-error",
    read,
    stdin,
    write,
    @"table-insert",
    @"table-delete",
    @"table-update",
    @"table-selection",
    @"reset-state",
    stdout,
    host,

    // Special type
    unknown,
    any,
    never,
    void,
    type,

    // Primitive type
    bool,
    int,
    float,
    decimal,
    string,
    bytes,
    task,
    action,
    view, // the presentational value: a marked tree
    date,
    time,
    timestamp,
    duration,
    period,
    url,
    email,

    // Type constructor
    @"fn",
    list,
    record,
    table,
    @"one-of",
    @"for-all",
    state,
    dict,
    face,

    // Query
    @"$row", // the implicit per-row binder a query verb's row lambda receives
    @"<present-table>", // compiler-internal select boundary for decorated literal headers
    @"<presentation-value>", // compiler-internal parameter for synthesized identity decorators
    select,
    extend,
    filter,
    @"drop-null",
    sort,
    embed,
    lookup,
    distinct,
    group,
    aggregate,
    reverse,
    flatten,
    reshape,
    running,

    // Aggregator
    count,
    @"count-distinct",
    sum,
    min,
    max,
    avg,
    product,
    all,
    stddev,
    variance,
    median,

    // Chart
    line,
    bar,
    point,
    area,
    histogram,
    chart,
    compose,
    rule,
    band,
    caption,
    box,
    heatmap,
    density,
    pie,

    // View faces
    board,
    calendar,

    // Io
    @"read-table",
    @"parse-table",
    @"write-file",

    map,

    @"list-files",
    @"search-files",
    @"host-table",
    args,
    env,
    resolve,
    today,
    now,
    @"new-key",
    concat,

    set,
    with,
    context,

    _,

    pub fn value(self: Symbol) u32 {
        return @backingInt(self);
    }

    pub fn wellKnownLen() u32 {
        return @typeInfo(Symbol).@"enum".field_names.len;
    }

    /// Whether `name` is a reserved keyword, literal, or query verb that cannot be used as an
    /// unquoted bareword in table cells.
    pub fn isReserved(name: []const u8) bool {
        return reserved_words.has(name);
    }

    const reserved_words = std.StaticStringMap(void).initComptime(.{
        // Literals
        .{ "true", {} },
        .{ "false", {} },
        .{ "null", {} },
        // Operators & keywords
        .{ "and", {} },
        .{ "or", {} },
        .{ "or-else", {} },
        .{ "not", {} },
        .{ "in", {} },
        .{ "do", {} },
        .{ "fn", {} },
        .{ "if", {} },
        .{ "else", {} },
        .{ "where", {} },
        .{ "return", {} },
        .{ "break", {} },
        .{ "case", {} },
        .{ "match", {} },
        .{ "handle", {} },
        .{ "resume", {} },
        .{ "import", {} },
        .{ "export", {} },
        .{ "set", {} },
        .{ "with", {} },
        .{ "use", {} },
        .{ "get", {} },
        .{ "check", {} },
        .{ "one-of", {} },
        .{ "for-all", {} },
        .{ "type-of", {} },
        // Query verbs (lexically reserved at expression/cell heads)
        .{ "select", {} },
        .{ "extend", {} },
        .{ "filter", {} },
        .{ "drop-null", {} },
        .{ "map", {} },
        .{ "sort", {} },
        .{ "group", {} },
        .{ "aggregate", {} },
        .{ "flatten", {} },
        .{ "reshape", {} },
        .{ "distinct", {} },
        .{ "reverse", {} },
        .{ "embed", {} },
        .{ "lookup", {} },
        .{ "running", {} },
    });

    // Keep `reserved_words` in sync with `query_verbs`.
    comptime {
        for (query_verbs) |verb| {
            std.debug.assert(reserved_words.has(@tagName(verb)));
        }
    }
};

/// The bare verbs the parser recognizes at a query head. These are the only names a user
/// binding cannot shadow, because verb-hood is decided lexically, before scope exists. The
/// parser, completion, and the form-doc index all read this one list so they cannot drift.
pub const query_verbs = [_]Symbol{
    .select,
    .extend,
    .filter,
    .@"drop-null",
    .map,
    .sort,
    .group,
    .aggregate,
    .flatten,
    .reshape,
    .distinct,
    .reverse,
    .embed,
    .lookup,
    .running,
};

/// The chart namespace. `chart` is reserved so that `chart.<mark>` resolves without scope
/// info; the marks themselves are not, so `area`, `line`, `point`, and the rest stay
/// available as ordinary user names.
pub const chart_namespace = Symbol.chart;

/// The marks the parser recognizes after `chart.`. `compose` is the layered form and takes a
/// body of entries rather than a channel spec; the rest are single-mark heads.
pub const chart_marks = [_]Symbol{
    .compose,
    .bar,
    .line,
    .point,
    .area,
    .histogram,
    .rule,
    .band,
    .box,
    .heatmap,
    .density,
    .pie,
};

/// Whether a query verb is spelled `chart.<name>` rather than as a bare word. The parser,
/// the formatter, and completion all key off this so the two spellings cannot drift.
pub fn isChartMark(symbol: Symbol) bool {
    inline for (chart_marks) |mark| {
        if (symbol == mark) return true;
    }
    return false;
}

/// The view namespace. Like `chart`, `view` is reserved so `view.<face>` resolves without
/// scope info. A view face (`table`, `board`, `calendar`) presents the piped table without
/// changing its value, so the table remains a normal query input downstream.
pub const view_namespace = Symbol.view;

/// The faces the parser recognizes after `view.`.
pub const view_marks = [_]Symbol{
    .table,
    .board,
    .calendar,
};

/// Whether a query verb is spelled `view.<name>`. The parser, the formatter, and completion
/// all key off this so the two spellings cannot drift.
pub fn isViewMark(symbol: Symbol) bool {
    inline for (view_marks) |mark| {
        if (symbol == mark) return true;
    }
    return false;
}

/// The entries a `chart.compose` body accepts, spelled bare: every mark except `compose`
/// itself (a head, not an entry), plus `caption` (an entry, never a head). A body's
/// entry-head position is a closed grammar: only a mark or a `(option = ...)` can appear;
/// so these names need no namespace there and stay free for user bindings everywhere else.
pub const chart_body_entries = blk: {
    var entries: [chart_marks.len]Symbol = undefined;
    var len: usize = 0;
    for (chart_marks) |mark| {
        if (mark == .compose) continue;
        entries[len] = mark;
        len += 1;
    }
    entries[len] = .caption;
    len += 1;
    break :blk entries[0..len].*;
};

/// Built-in trap effects serviced by batch kernels (`VM.rowEffectError`) rather than fiber loops.
pub const trap_effects = [_]Symbol{
    .@"div-by-zero",
    .@"assert-failed",
    .null,
};

pub fn isTrapEffect(symbol: u32) bool {
    inline for (trap_effects) |eff| {
        if (symbol == eff.value()) return true;
    }
    return false;
}

pub fn isTrapEffectName(name: []const u8) bool {
    inline for (trap_effects) |eff| {
        if (std.mem.eql(u8, name, @tagName(eff))) return true;
    }
    return false;
}

/// Built-in effects whose handlers can only abort (never resume) because raising sites have no
/// single shared reply type.
pub const abort_only_effects = [_]Symbol{
    .@"div-by-zero",
    .null,
    .@"parse-error",
};

pub fn isAbortOnlyEffect(symbol: u32) bool {
    inline for (abort_only_effects) |eff| {
        if (symbol == eff.value()) return true;
    }
    return false;
}

pub const reducer_symbols = [_]Symbol{
    .count,
    .@"count-distinct",
    .sum,
    .min,
    .max,
    .avg,
    .product,
    .all,
    .any,
    .stddev,
    .variance,
    .median,
};

/// Whether a well-known symbol names a query reducer (`count`, `sum`, `avg`, ...).
pub fn isReducer(symbol: u32) bool {
    inline for (reducer_symbols) |r| {
        if (symbol == r.value()) return true;
    }
    return false;
}
