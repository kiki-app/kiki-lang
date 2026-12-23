//! Tests for IDE queries: definition, hover, references, completions, symbols, and formatOnType.

const std = @import("std");
const source_mod = @import("../base/source.zig");
const cell_mod = @import("../compiler/cell.zig");
const ide = @import("ide.zig");
const workspace_mod = @import("../workspace/workspace.zig");

const Workspace = workspace_mod.Workspace;

fn addTestSource(workspace: *Workspace, text: []const u8) !source_mod.Source {
    const infos = try workspace.repo.listFiles(std.testing.allocator);
    defer std.testing.allocator.free(infos);
    var name_buf: [32]u8 = undefined;
    const name = if (infos.len == 0)
        "test.ki"
    else
        std.fmt.bufPrint(&name_buf, "test-{d}.ki", .{infos.len}) catch unreachable;
    const file = try workspace.repo.createFile(name, 0o100644);
    try file.insert(0, text);
    return file.asConst();
}

test "definition jumps from a use to its defining name" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> x = 1\n> y = x + 1\n");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    const use_atom = (try source.posToAtom(14)).?;
    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const range = (try idx.definition(ide.Position.at(use_atom, .after))).?;

    const start_pos = (try source.atomToPos(range.start.anchor)).?;
    const end_pos = (try source.atomToPos(range.end.anchor)).?;
    try std.testing.expectEqual(@as(u32, 2), start_pos);
    try std.testing.expectEqual(@as(u32, 3), end_pos);
}

test "definition probes the atom adjacent to either side of the cursor" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> x = 1\n> y = x + 1\n");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    const use_atom = (try source.posToAtom(14)).?;
    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();

    try std.testing.expect((try idx.definition(ide.Position.at(use_atom, .before))) != null);
    try std.testing.expect((try idx.definition(ide.Position.at(use_atom, .after))) != null);
}

test "definition returns null when the cursor is not on a name" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> x = 1\n");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    const space_atom = (try source.posToAtom(1)).?;
    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    try std.testing.expect((try idx.definition(ide.Position.at(space_atom, .after))) == null);
}

test "hover reports the type and docstring at a def and its reference" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "Doubles its input.\n> double = fn x -> x + x\n> y = double 1\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    const use_off: u32 = @intCast(std.mem.find(u8, text, "double 1").?);
    const use_atom = (try source.posToAtom(use_off)).?;
    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();

    var use_hover = (try idx.hover(std.testing.allocator, ide.Position.at(use_atom, .after))).?;
    defer use_hover.deinit(std.testing.allocator);

    try std.testing.expect(use_hover.type_text.len > 0);
    try std.testing.expectEqualStrings("Doubles its input.", use_hover.summary);
    try std.testing.expect(use_hover.definition != null);

    const def_off: u32 = @intCast(std.mem.find(u8, text, "double =").?);
    const def_atom = (try source.posToAtom(def_off)).?;
    var def_hover = (try idx.hover(std.testing.allocator, ide.Position.at(def_atom, .after))).?;
    defer def_hover.deinit(std.testing.allocator);

    try std.testing.expect(def_hover.type_text.len > 0);
    try std.testing.expectEqualStrings("Doubles its input.", def_hover.summary);
    try std.testing.expect(def_hover.definition != null);

    const before_def_atom = (try source.posToAtom(def_off - 1)).?;
    var boundary_hover = (try idx.hover(std.testing.allocator, ide.Position.at(before_def_atom, .after))).?;
    defer boundary_hover.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Doubles its input.", boundary_hover.summary);
}

test "hover reports docs for an imported module export" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const a = try workspace.repo.createFile("a.ki", 0o100644);
    try a.insert(0,
        \\Adds one across modules.
        \\More detail.
        \\> export inc = fn :int x -> x + 1
    );
    const b_text = "> a = import \"a\"\n> a.inc 41\n";
    const b = try workspace.repo.createFile("b.ki", 0o100644);
    try b.insert(0, b_text);
    const b_source = b.asConst();

    var artifact = try workspace.compileSource(&b_source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &b_source).?.index(std.testing.allocator);
    defer idx.deinit();
    const inc_off: u32 = @intCast(std.mem.find(u8, b_text, "inc").? + 1);
    const cursor = (try b_source.posToAtom(inc_off)).?;
    var h = (try idx.hover(std.testing.allocator, ide.Position.at(cursor, .after))).?;
    defer h.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.find(u8, h.type_text, "int -> int") != null);
    try std.testing.expectEqualStrings("Adds one across modules.", h.summary);
    try std.testing.expectEqualStrings("More detail.", h.body);
}

test "documentation entries expose public defs with attached docs" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text =
        \\Private helper.
        \\> helper = 1
        \\
        \\General prose.
        \\
        \\Adds one.
        \\More detail.
        \\> export inc = fn x -> x + 1
        \\> export undocumented = 2
        \\
    ;
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const entries = try idx.documentation(std.testing.allocator, true);
    defer ide.freeDocEntries(std.testing.allocator, entries);

    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("inc", entries[0].name);
    try std.testing.expectEqual(cell_mod.Visibility.public, entries[0].visibility);
    try std.testing.expect(entries[0].type_text.len > 0);
    try std.testing.expect(entries[0].doc_range != null);
    try std.testing.expectEqualStrings("Adds one.", entries[0].summary);
    try std.testing.expectEqualStrings("More detail.", entries[0].body);
    try std.testing.expectEqualStrings("undocumented", entries[1].name);
    try std.testing.expectEqualStrings("", entries[1].summary);
}

test "definition documentation must be directly adjacent" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text =
        \\This is n's doc.
        \\> n = 12
        \\
        \\This is ordinary prose.
        \\
        \\> m = 34
        \\
    ;
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const entries = try idx.documentation(std.testing.allocator, false);
    defer ide.freeDocEntries(std.testing.allocator, entries);

    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("n", entries[0].name);
    try std.testing.expectEqualStrings("This is n's doc.", entries[0].summary);
    try std.testing.expectEqualStrings("m", entries[1].name);
    try std.testing.expectEqualStrings("", entries[1].summary);
    try std.testing.expect(entries[1].doc_range == null);
}

test "references finds every use of a def but not its declaration" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> x = 1\n> y = x + 1\n> z = x + 2\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    const use_off: u32 = @intCast(std.mem.find(u8, text, "x + 1").?);
    const use_atom = (try source.posToAtom(use_off)).?;
    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();

    const refs = try idx.references(std.testing.allocator, ide.Position.at(use_atom, .after));
    defer std.testing.allocator.free(refs);

    try std.testing.expectEqual(@as(usize, 2), refs.len);
    for (refs) |ref| {
        const pos = (try source.atomToPos(ref.start.anchor)).?;
        try std.testing.expectEqual(@as(u8, 'x'), text[pos]);
    }
}

test "documentSymbols lists the named defs in the document" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> x = 1\n> y = 2\n");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const syms = try idx.documentSymbols(std.testing.allocator);
    defer std.testing.allocator.free(syms);

    try std.testing.expectEqual(@as(usize, 2), syms.len);
    try std.testing.expectEqualStrings("x", syms[0].name);
    try std.testing.expectEqualStrings("y", syms[1].name);
}

test "completions match a prefix and carry type and doc" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "Adds one.\n> increment = fn x -> x + 1\n> total = increment 5\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const cursor = (try source.posToAtom(@intCast(std.mem.find(u8, text, "total").?))).?;
    const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "incre");
    defer ide.freeCompletions(std.testing.allocator, items);

    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("increment", items[0].name);
    try std.testing.expectEqualStrings("Adds one.", items[0].summary);
    try std.testing.expect(items[0].type_text.len > 0);
}

test "hover on a query verb serves its form doc section" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> crew = |Name Age| Alice 30 Bob 25\n> grown = crew |> select Name\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const verb_off: u32 = @intCast(std.mem.find(u8, text, "select").? + 2);
    const cursor = (try source.posToAtom(verb_off)).?;
    var h = (try idx.hover(std.testing.allocator, ide.Position.at(cursor, .after))).?;
    defer h.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.startsWith(u8, h.summary, "Keeps named columns"));
    try std.testing.expectEqualStrings("doc/query.ki#select", h.doc_link);
    try std.testing.expect(h.type_text.len > 0);
    try std.testing.expect(h.definition == null);
}

test "hover and navigation resolve qualified chart marks through the language catalog" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> people = |Name Age| Alice 30 Bob 25\n> people |> chart.bar x = Name y = Age\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const mark_off: u32 = @intCast(std.mem.find(u8, text, "bar").? + 1);
    const mark_cursor = (try source.posToAtom(mark_off)).?;
    var hover = (try idx.hover(std.testing.allocator, ide.Position.at(mark_cursor, .after))).?;
    defer hover.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.startsWith(u8, hover.summary, "`chart.bar` plots"));
    try std.testing.expectEqualStrings("doc/chart.ki#bar", hover.doc_link);
    try std.testing.expectEqualStrings("table |> chart.bar x = C1 y = C2", hover.type_text);

    const target = (try idx.documentationTarget(std.testing.allocator, ide.Position.at(mark_cursor, .after))).?;
    defer std.testing.allocator.free(target);
    try std.testing.expectEqualStrings("doc/chart.ki#bar", target);
}

test "hover resolves expression forms, type forms, and built-in types by syntax role" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text =
        \\> identity = fn x -> x
        \\> classify = fn x ->
        \\    if x < 0 -> return "negative"
        \\    "non-negative"
        \\> identity-type = type-of identity
        \\> choice = :(one-of yes no)
        \\> n = :int 1
        \\
    ;
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const cases = [_]struct { needle: []const u8, link: []const u8, signature: []const u8 }{
        .{ .needle = "fn x", .link = "doc/dev-tour.ki#functions", .signature = "fn pattern... -> expression" },
        .{ .needle = "if x", .link = "doc/dev-tour.ki#functions", .signature = "if condition -> expression; else -> expression" },
        .{ .needle = "return", .link = "doc/dev-tour.ki#functions", .signature = "return expression" },
        .{ .needle = "type-of", .link = "doc/type.ki#reading-types", .signature = "type-of expression" },
        .{ .needle = "one-of", .link = "doc/type.ki#one-of-types", .signature = ":(one-of Tag Tag = payload)" },
        .{ .needle = "int 1", .link = "doc/type.ki#built-in-types", .signature = ":int" },
    };
    for (cases) |case| {
        const off: u32 = @intCast(std.mem.find(u8, text, case.needle).? + 1);
        const cursor = (try source.posToAtom(off)).?;
        var hover = (try idx.hover(std.testing.allocator, ide.Position.at(cursor, .after))).?;
        defer hover.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(case.link, hover.doc_link);
        try std.testing.expectEqualStrings(case.signature, hover.type_text);
    }
}

test "completions for a query verb carry the form doc and link" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> crew = |Name Age| Alice 30 Bob 25\n> grown = crew |> filter Age > 20\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const cursor = (try source.posToAtom(@intCast(std.mem.find(u8, text, "filter").?))).?;
    const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "sel");
    defer ide.freeCompletions(std.testing.allocator, items);

    for (items) |item| {
        if (!std.mem.eql(u8, item.name, "select")) continue;
        try std.testing.expect(std.mem.startsWith(u8, item.summary, "Keeps named columns"));
        try std.testing.expectEqualStrings("doc/query.ki#select", item.doc_link);
        try std.testing.expectEqualStrings("table/record |> select C1 C2 = expr", item.type_text);
        return;
    }
    return error.TestExpectedSelectCompletion;
}

test "completion offers special forms and type-only items in their grammar contexts" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const expression_text = "> ty\n";
    const expression_source = try addTestSource(&workspace, expression_text);
    var expression_artifact = try workspace.compileSource(&expression_source);
    defer expression_artifact.deinit(std.testing.allocator);
    var expression_index = try ide.analyze(&workspace, &expression_artifact, &expression_source).?.index(std.testing.allocator);
    defer expression_index.deinit();
    const expression_cursor = (try expression_source.posToAtom(3)).?;
    const expression_items = try expression_index.completions(
        std.testing.allocator,
        ide.Position.at(expression_cursor, .after),
        "ty",
    );
    defer ide.freeCompletions(std.testing.allocator, expression_items);
    try std.testing.expectEqual(@as(usize, 1), expression_items.len);
    try std.testing.expectEqualStrings("type-of", expression_items[0].name);
    try std.testing.expectEqualStrings("doc/type.ki#reading-types", expression_items[0].doc_link);

    const type_text = "> amount = :int\n> value = :in 1\n";
    const type_source = try addTestSource(&workspace, type_text);
    var type_artifact = try workspace.compileSource(&type_source);
    defer type_artifact.deinit(std.testing.allocator);
    var type_index = try ide.analyze(&workspace, &type_artifact, &type_source).?.index(std.testing.allocator);
    defer type_index.deinit();
    const type_off: u32 = @intCast(std.mem.findLast(u8, type_text, "in").? + 1);
    const type_cursor = (try type_source.posToAtom(type_off)).?;
    const type_items = try type_index.completions(
        std.testing.allocator,
        ide.Position.at(type_cursor, .after),
        "in",
    );
    defer ide.freeCompletions(std.testing.allocator, type_items);
    try std.testing.expectEqual(@as(usize, 1), type_items.len);
    try std.testing.expectEqualStrings("int", type_items[0].name);
    try std.testing.expectEqualStrings("doc/type.ki#built-in-types", type_items[0].doc_link);

    const colon_off: u32 = @intCast(std.mem.findLast(u8, type_text, ":in").?);
    const colon_cursor = (try type_source.posToAtom(colon_off)).?;
    const all_type_items = try type_index.completionsWithOptions(
        std.testing.allocator,
        ide.Position.at(colon_cursor, .after),
        "",
        .{ .allow_empty_prefix = true },
    );
    defer ide.freeCompletions(std.testing.allocator, all_type_items);
    var saw_fn_type = false;
    var saw_one_of = false;
    var saw_select = false;
    for (all_type_items) |item| {
        if (std.mem.eql(u8, item.name, "fn")) saw_fn_type = true;
        if (std.mem.eql(u8, item.name, "one-of")) saw_one_of = true;
        if (std.mem.eql(u8, item.name, "select")) saw_select = true;
    }
    try std.testing.expect(saw_fn_type);
    try std.testing.expect(saw_one_of);
    try std.testing.expect(!saw_select);

    const named_items = try type_index.completions(
        std.testing.allocator,
        ide.Position.at(type_cursor, .after),
        "amo",
    );
    defer ide.freeCompletions(std.testing.allocator, named_items);
    try std.testing.expectEqual(@as(usize, 1), named_items.len);
    try std.testing.expectEqualStrings("amount", named_items[0].name);
}

test "completions offer the chart namespace and its marks after the dot" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> people = |Name Age| Alice 30 Bob 25\n> people |> cha\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const cursor = (try source.posToAtom(@intCast(std.mem.find(u8, text, "cha").? + 2))).?;
    const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "cha");
    defer ide.freeCompletions(std.testing.allocator, items);

    for (items) |item| {
        if (std.mem.eql(u8, item.name, "chart")) break;
    } else return error.TestExpectedChartNamespaceCompletion;

    // A mark still being typed does not resolve as a query head, so `chart.b` reads as a
    // field access: the shape chartMarkReceiver keys off. Marks complete bare there.
    const dotted = "> people = |Name Age| Alice 30 Bob 25\n> people |> chart.b\n";
    const dotted_source = try addTestSource(&workspace, dotted);
    var dotted_artifact = try workspace.compileSource(&dotted_source);
    defer dotted_artifact.deinit(std.testing.allocator);

    var dotted_idx = try ide.analyze(&workspace, &dotted_artifact, &dotted_source).?.index(std.testing.allocator);
    defer dotted_idx.deinit();
    const dot_cursor = (try dotted_source.posToAtom(@intCast(std.mem.find(u8, dotted, "chart.b").? + 6))).?;
    const marks = try dotted_idx.completions(std.testing.allocator, ide.Position.at(dot_cursor, .after), "b");
    defer ide.freeCompletions(std.testing.allocator, marks);

    var saw_bar = false;
    var saw_band = false;
    for (marks) |item| {
        if (std.mem.eql(u8, item.name, "bar")) {
            saw_bar = true;
            try std.testing.expect(std.mem.startsWith(u8, item.summary, "`chart.bar` plots"));
            try std.testing.expectEqualStrings("doc/chart.ki#bar", item.doc_link);
            try std.testing.expectEqualStrings("table |> chart.bar x = C1 y = C2", item.type_text);
        }
        if (std.mem.eql(u8, item.name, "band")) saw_band = true;
    }
    try std.testing.expect(saw_bar);
    try std.testing.expect(saw_band);
}

test "completions include a fn parameter in scope inside its body" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> add = fn amount -> amount + 1\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const body_off: u32 = @intCast(std.mem.find(u8, text, "amount + 1").?);
    const cursor = (try source.posToAtom(body_off)).?;
    const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "amo");
    defer ide.freeCompletions(std.testing.allocator, items);

    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("amount", items[0].name);
    try std.testing.expect(items[0].kind == .local);
}

test "completions offer table columns inside a query verb" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> crew = |Name Age| Alice 30 Bob 25\n> grown = crew |> filter Age > 20\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const col_off: u32 = @intCast(std.mem.find(u8, text, "Age > 20").?);
    const cursor = (try source.posToAtom(col_off)).?;
    const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "A");
    defer ide.freeCompletions(std.testing.allocator, items);

    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("Age", items[0].name);
    try std.testing.expect(items[0].kind == .column);
    try std.testing.expect(std.mem.find(u8, items[0].type_text, "int") != null);
}

test "completions offer query verbs in expression position" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> f\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const cursor = (try source.posToAtom(@intCast(std.mem.findLast(u8, text, "f").?))).?;
    const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "f");
    defer ide.freeCompletions(std.testing.allocator, items);

    var found_filter = false;
    var found_flatten = false;
    for (items) |item| {
        if (std.mem.eql(u8, item.name, "filter")) {
            found_filter = true;
            try std.testing.expect(std.mem.startsWith(u8, item.summary, "Keeps rows"));
            try std.testing.expectEqualStrings("doc/query.ki#filter", item.doc_link);
        }
        if (std.mem.eql(u8, item.name, "flatten")) found_flatten = true;
    }
    try std.testing.expect(found_filter);
    try std.testing.expect(found_flatten);
}

test "completions offer query verbs in inline prose escapes" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "hi \\(f) hi\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const cursor = (try source.posToAtom(@intCast(std.mem.findLast(u8, text, "f").?))).?;
    const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "f");
    defer ide.freeCompletions(std.testing.allocator, items);

    var found_filter = false;
    for (items) |item| {
        if (std.mem.eql(u8, item.name, "filter")) found_filter = true;
    }
    try std.testing.expect(found_filter);
}

test "completions return no items in prose text" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "plain prose\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const cursor = (try source.posToAtom(@intCast(std.mem.findLast(u8, text, "p").?))).?;
    const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "p");
    defer ide.freeCompletions(std.testing.allocator, items);

    try std.testing.expectEqual(@as(usize, 0), items.len);
}

test "completions stay quiet in table headers and bare cells" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    // Bare header items author fresh column names and bare cells are data (a bareword lowers
    // to a string): neither is a reference position. Parenthesized space stays expression
    // space: a decorated header's pipeline and a computed cell keep their candidates.
    const text = "> paste = 1\n" ++
        "> t = |Pasta (Cost |> pas)|\n" ++
        "       pastel (paste + 1)\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();

    const probe = struct {
        fn count(index: *ide.Index, src: *const source_mod.Source, offset: usize, prefix: []const u8) !usize {
            const cursor = (try src.posToAtom(@intCast(offset))).?;
            const items = try index.completions(std.testing.allocator, ide.Position.at(cursor, .after), prefix);
            defer ide.freeCompletions(std.testing.allocator, items);
            return items.len;
        }
    }.count;

    // Position anchors follow the caret convention of the other completion tests: the
    // anchor is the character the caret sits after.
    const header = std.mem.find(u8, text, "Pasta").? + 2;
    try std.testing.expectEqual(@as(usize, 0), try probe(&idx, &source, header, "Pas"));

    const cell = std.mem.find(u8, text, "pastel").? + 2;
    try std.testing.expectEqual(@as(usize, 0), try probe(&idx, &source, cell, "pas"));

    const pipeline = std.mem.find(u8, text, "pas)").? + 2;
    try std.testing.expect(try probe(&idx, &source, pipeline, "pas") > 0);

    const computed = std.mem.find(u8, text, "paste + 1").? + 2;
    try std.testing.expect(try probe(&idx, &source, computed, "pas") > 0);
}

test "completions return no items for an empty ordinary prefix" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> paste = 1\n> pa\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const cursor = (try source.posToAtom(@intCast(std.mem.findLast(u8, text, "> pa").? + 2))).?;
    const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "");
    defer ide.freeCompletions(std.testing.allocator, items);

    try std.testing.expectEqual(@as(usize, 0), items.len);
}

test "completions can list expression candidates for an allowed empty prefix" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> paste = 1\n> \n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const cursor = (try source.posToAtom(@intCast(std.mem.findLast(u8, text, "> ").? + 1))).?;
    const items = try idx.completionsWithOptions(std.testing.allocator, ide.Position.at(cursor, .after), "", .{ .allow_empty_prefix = true });
    defer ide.freeCompletions(std.testing.allocator, items);

    var found_paste = false;
    var found_filter = false;
    for (items) |item| {
        if (std.mem.eql(u8, item.name, "paste")) found_paste = true;
        if (std.mem.eql(u8, item.name, "filter")) found_filter = true;
    }
    try std.testing.expect(found_paste);
    try std.testing.expect(found_filter);
}

test "completions show the value type for def cells" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> abc = 1\n> a\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const cursor = (try source.posToAtom(@intCast(std.mem.findLast(u8, text, "a").?))).?;
    const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "a");
    defer ide.freeCompletions(std.testing.allocator, items);

    try std.testing.expect(items.len > 0);
    try std.testing.expectEqualStrings("abc", items[0].name);
    try std.testing.expect(std.mem.find(u8, items[0].type_text, "int") != null);
    try std.testing.expect(std.mem.find(u8, items[0].type_text, "void") == null);
}

test "completions offer unqualified ui aliases" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> b\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const cursor = (try source.posToAtom(@intCast(std.mem.findLast(u8, text, "b").?))).?;
    const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "b");
    defer ide.freeCompletions(std.testing.allocator, items);

    for (items) |item| {
        if (std.mem.eql(u8, item.name, "bold")) {
            try std.testing.expectEqualStrings(
                "Mark a view as bold.",
                item.summary,
            );
            return;
        }
    }
    return error.MissingBoldCompletion;
}

test "completions offer std module aliases as namespaces without loading modules" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> str\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), workspace.modules.stdModuleLoadCount());

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const cursor = (try source.posToAtom(@intCast(std.mem.find(u8, text, "str").? + 2))).?;
    const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "str");
    defer ide.freeCompletions(std.testing.allocator, items);

    try std.testing.expectEqual(@as(usize, 2), items.len);
    var saw_string = false;
    var saw_strikethrough = false;
    for (items) |item| {
        if (std.mem.eql(u8, item.name, "string")) {
            saw_string = true;
            try std.testing.expectEqualStrings("std/string", item.summary);
            try std.testing.expect(item.kind == .namespace);
        } else if (std.mem.eql(u8, item.name, "strikethrough")) {
            saw_strikethrough = true;
        }
    }
    try std.testing.expect(saw_string);
    try std.testing.expect(saw_strikethrough);
    try std.testing.expectEqual(@as(usize, 0), workspace.modules.stdModuleLoadCount());
}

test "completions suppress std namespace aliases shadowed by local bindings" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> string = 1\n> str\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const last_str = std.mem.findLast(u8, text, "str").?;
    const cursor = (try source.posToAtom(@intCast(last_str + 2))).?;
    const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "str");
    defer ide.freeCompletions(std.testing.allocator, items);

    for (items) |item| {
        try std.testing.expect(item.kind != .namespace);
    }
}

test "completions offer source-backed prelude items before native fallback" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> show\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), workspace.modules.stdModuleLoadCount());

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const cursor = (try source.posToAtom(@intCast(std.mem.find(u8, text, "show").? + 1))).?;
    const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "show");
    defer ide.freeCompletions(std.testing.allocator, items);

    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("show", items[0].name);
    try std.testing.expect(items[0].kind == .std);
    try std.testing.expectEqualStrings("Render any value to its string form.", items[0].summary);
}

test "completions offer parse module members after a qualified prefix" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> parse.in\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const cursor = (try source.posToAtom(@intCast(std.mem.find(u8, text, "parse.in").? + 7))).?;
    const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "in");
    defer ide.freeCompletions(std.testing.allocator, items);

    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("int", items[0].name);
    try std.testing.expect(items[0].kind == .std);
    try std.testing.expect(items[0].summary.len > 0);
}

test "completions do not advertise source-owned std natives as globals" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> tri\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const cursor = (try source.posToAtom(@intCast(std.mem.find(u8, text, "tri").? + 2))).?;
    const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "tri");
    defer ide.freeCompletions(std.testing.allocator, items);

    try std.testing.expectEqual(@as(usize, 0), items.len);
}

test "completions offer loaded std module members after a qualified prefix" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> string.tr\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), workspace.modules.stdModuleLoadCount());

    const analysis = ide.analyze(&workspace, &artifact, &source).?;
    try std.testing.expectEqual(@as(usize, 1), analysis.std_modules.len);
    var idx = try analysis.index(std.testing.allocator);
    defer idx.deinit();
    const cursor = (try source.posToAtom(@intCast(std.mem.find(u8, text, "tr").? + 1))).?;
    const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "tr");
    defer ide.freeCompletions(std.testing.allocator, items);

    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expectEqualStrings("trim", items[0].name);
    try std.testing.expectEqualStrings("trim-start", items[1].name);
    try std.testing.expectEqualStrings("trim-end", items[2].name);
    try std.testing.expectEqualStrings("Remove leading and trailing whitespace.", items[0].summary);
    try std.testing.expect(items[0].kind == .std);
    try std.testing.expect(std.mem.find(u8, items[0].type_text, "string -> string") != null);
}

test "completions offer loaded std module members after a trailing dot" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> string.\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), workspace.modules.stdModuleLoadCount());

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const cursor = (try source.posToAtom(@intCast(std.mem.find(u8, text, ".").?))).?;
    const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "");
    defer ide.freeCompletions(std.testing.allocator, items);

    try std.testing.expect(items.len > 1);
    var found_trim = false;
    for (items) |item| {
        try std.testing.expect(item.kind == .std);
        if (std.mem.eql(u8, item.name, "trim")) found_trim = true;
    }
    try std.testing.expect(found_trim);
}

test "completions respect local bindings that shadow std module aliases" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> string = {trim = \"local\"}\n> string.tr\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const last_tr = std.mem.findLast(u8, text, "tr").?;
    const cursor = (try source.posToAtom(@intCast(last_tr + 1))).?;
    const items = try idx.completions(std.testing.allocator, ide.Position.at(cursor, .after), "tr");
    defer ide.freeCompletions(std.testing.allocator, items);

    for (items) |item| {
        try std.testing.expect(item.kind != .std);
    }
}

test "rename ranges use editor-compatible boundary positions" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> x = 1\n> y = x + 1\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();

    const decl_atom = (try source.posToAtom(2)).?;
    const edits = try idx.rename(std.testing.allocator, ide.Position.at(decl_atom, .after));
    defer std.testing.allocator.free(edits);

    try std.testing.expect(edits.len > 0);
    const start = edits[0].start;
    const end = edits[0].end;
    try std.testing.expectEqual(ide.Affinity.before, start.affinity);
    try std.testing.expectEqual(@as(u32, 2), (try source.atomToPos(start.anchor)).?);
    try std.testing.expectEqual(ide.Affinity.before, end.affinity);
    try std.testing.expectEqual(@as(u32, 3), (try source.atomToPos(end.anchor)).?);
}

test "rename collects the declaration and every use" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> x = 1\n> y = x + 1\n> z = x + 2\n";
    const source = try addTestSource(&workspace, text);
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();

    const decl_atom = (try source.posToAtom(2)).?;
    const edits = try idx.rename(std.testing.allocator, ide.Position.at(decl_atom, .after));
    defer std.testing.allocator.free(edits);

    try std.testing.expectEqual(@as(usize, 3), edits.len);
    for (edits) |edit| {
        const pos = (try source.atomToPos(edit.start.anchor)).?;
        try std.testing.expectEqual(@as(u8, 'x'), text[pos]);
    }
}

test "formatAll yields no edits on already-formatted source" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> x = 1 + 2\n");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();

    const edits = try idx.formatAll(std.testing.allocator);
    defer ide.freeEdits(std.testing.allocator, edits);
    try std.testing.expectEqual(@as(usize, 0), edits.len);
}

test "formatAll rewrites an unformatted cell" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> 1+2 => 3\n");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();

    const edits = try idx.formatAll(std.testing.allocator);
    defer ide.freeEdits(std.testing.allocator, edits);
    try std.testing.expectEqual(@as(usize, 1), edits.len);
    try std.testing.expectEqualStrings("> 1 + 2 => 3", edits[0].new_text);
}

test "formatRange edits only the selected cell" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> x = 1+2\n> y = 3+4\n");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();

    const start = ide.Position.at((try source.posToAtom(0)).?, .after);
    const end = ide.Position.at((try source.posToAtom(9)).?, .after);
    const edits = try idx.formatRange(std.testing.allocator, .{ .start = start, .end = end });
    defer ide.freeEdits(std.testing.allocator, edits);

    try std.testing.expectEqual(@as(usize, 1), edits.len);
    try std.testing.expectEqualStrings("> x = 1 + 2", edits[0].new_text);
}

test "formatOnType edits a clean unformatted cell" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> 1+2 => 3\n");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();

    const at = ide.Position.at((try source.posToAtom(3)).?, .after);
    var edit = (try idx.formatOnType(std.testing.allocator, at)).?;
    defer edit.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("> 1 + 2 => 3", edit.new_text);
}

test "formatOnType returns null when the cell is already clean" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> 1 + 2 => 3\n");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();

    const at = ide.Position.at((try source.posToAtom(3)).?, .after);
    try std.testing.expect((try idx.formatOnType(std.testing.allocator, at)) == null);
}

test "formatOnType leaves a half-typed cell alone" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> (1 +\n");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var idx = try ide.analyze(&workspace, &artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();

    const at = ide.Position.at((try source.posToAtom(3)).?, .after);
    try std.testing.expect((try idx.formatOnType(std.testing.allocator, at)) == null);
}

test "compile job runs the frontend first, then one backend stage per step" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const text = "> x = 1\n> y = x + 1\n";
    const source = try addTestSource(&workspace, text);

    var job = try workspace.beginCompile(&source);
    defer job.deinit();

    // The first step runs the whole frontend: the artifact now type-checks and answers IDE
    // queries, while no backend stage has run yet.
    try std.testing.expect(try job.step());
    try std.testing.expect(job.frontendReady());
    try std.testing.expect(job.artifact.check != null);
    try std.testing.expect(job.artifact.lower == null);
    try std.testing.expect(job.artifact.emit == null);

    const use_off: u32 = @intCast(std.mem.find(u8, text, "x + 1").?);
    const use_atom = (try source.posToAtom(use_off)).?;
    var idx = try ide.analyze(&workspace, &job.artifact, &source).?.index(std.testing.allocator);
    defer idx.deinit();
    const definition = (try idx.definition(ide.Position.at(use_atom, .after))).?;
    const definition_start = (try source.atomToPos(definition.start.anchor)).?;
    try std.testing.expectEqual(@as(u32, 2), definition_start);

    // Each later step advances exactly one backend stage.
    try std.testing.expect(try job.step());
    try std.testing.expect(job.artifact.lower != null);
    try std.testing.expect(job.artifact.relational == null);
    try std.testing.expect(try job.step());
    try std.testing.expect(job.artifact.relational != null);
    try std.testing.expect(job.artifact.emit == null);
    try std.testing.expect(!try job.step());
    try std.testing.expect(job.artifact.emit != null);
    // Past the end is idempotent.
    try std.testing.expect(!try job.step());
}
