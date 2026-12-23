//! Tests for parser edge cases, layout rules, and formatter idempotence.

const std = @import("std");
const main = @import("../main.zig");
const render = @import("../render/render.zig");
const workspace_mod = @import("../workspace/workspace.zig");
const parse = @import("../compiler/parse.zig");
const format = @import("../compiler/format.zig");
const diagnostic = @import("../compiler/diagnostic.zig");
const syntax = @import("../ir/syntax.zig");
const helpers = @import("helpers.zig");

const expectRender = helpers.expectRender;
const expectFormat = helpers.expectFormat;

test "underscore is reserved outside patterns and literal tables" {
    const source =
        \\> _
        \\> _ = 1
        \\> |A| _
    ;
    var diagnostics: diagnostic.List = .empty;
    defer diagnostics.deinit(std.testing.allocator);
    var tree = try parse.parseRaw(std.testing.allocator, source, &diagnostics);
    defer tree.deinit();

    try std.testing.expectEqual(@as(usize, 2), diagnostics.items.len);
    for (diagnostics.items) |item| {
        try std.testing.expectEqual(diagnostic.Code.misplaced_underscore, item.code);
    }
}

// A `=>` at a block's tail asserts the whole cell's result: desugar hoists it out of the
// scope, so a never-resuming handler cannot discard the check with the continuation, and the
// harness counts and reports it like any top-level expect.
test "assertion at a handle block's tail checks the handle result" {
    try expectRender(
        \\> handle !oops -> 99
        \\  !oops 1 => 42
    ,
        \\> handle !oops -> 99
        \\  !oops 1 => 42
        \\error test failed: expected 42, got 99
    );
    try expectRender(
        \\> handle !ask p -> resume (p + 1)
        \\  !ask 10 + !ask 20 => 32
    ,
        \\> handle !ask p -> resume (p + 1)
        \\  !ask 10 + !ask 20 => 32
    );
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var report: std.Io.Writer.Allocating = .init(gpa);
    const failures = try render.testSource(gpa, null,
        \\> handle !ask p -> resume (p + 1)
        \\  !ask 10 + !ask 20 => 31415
    , &report.writer);
    try std.testing.expectEqual(@as(usize, 1), failures);
    try std.testing.expect(std.mem.endsWith(u8, report.written(), "fail: 1 failures, 1 assertions\n"));
}

// Bootstrap anchor: the suites above trust example blocks to report mismatches, so the
// harness's own failure output is pinned here in Zig rather than self-hosted.
test "example block reports mismatch" {
    try expectRender(
        \\> example
        \\  > 1 + 2
        \\  =>
        \\  > 1 + 2
        \\  3
    ,
        \\> example
        \\  > 1 + 2
        \\  =>
        \\  > 1 + 2
        \\  3
    );
    try expectRender(
        \\> example
        \\  > 1 + 2
        \\  =>
        \\  > 1 + 2
        \\  4
    ,
        \\> example
        \\  > 1 + 2
        \\  =>
        \\  > 1 + 2
        \\  4
        \\example failed
        \\expected:
        \\> 1 + 2
        \\4
        \\got:
        \\> 1 + 2
        \\3
    );
}

test "empty block does not consume following blocks" {
    try expectRender(
        \\> 
        \\> 1
        \\> 2
    ,
        \\> 
        \\error expected expression
        \\> 1
        \\1
        \\> 2
        \\2
    );
}

test "missing expression does not consume following blocks" {
    // `a` remains a known but failed definition. Its consumers stay quiet under the
    // root-cause-only diagnostic policy; evaluating `b` proves its block survived recovery.
    try expectRender(
        \\> a =
        \\> b = 2
        \\> a + b
        \\> b
    ,
        \\> a =
        \\error expected expression
        \\> b = 2
        \\> a + b
        \\> b
        \\2
    );
}

test "unterminated multiline collection does not consume following blocks" {
    const source =
        \\> broken = [
        \\    1
        \\> kept = 2
        \\> kept
    ;
    var diagnostics: diagnostic.List = .empty;
    defer diagnostics.deinit(std.testing.allocator);
    var tree = try parse.parseRaw(std.testing.allocator, source, &diagnostics);
    defer tree.deinit();

    try std.testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try std.testing.expectEqual(diagnostic.Code.expected_token, diagnostics.items[0].code);
    try std.testing.expectEqual(@as(usize, 3), tree.extras(tree.root).len);
}

test "item boundary terminates unterminated collections" {
    // Expression recovery deliberately leaves a semicolon for parseItems to own. Collection
    // loops must therefore stop at the item boundary instead of repeatedly parsing a missing
    // child at the same token.
    inline for (.{
        \\> broken = [value;
        \\> kept = 1
        ,
        \\> broken = {value;
        \\> kept = 1
        ,
    }) |source| {
        var diagnostics: diagnostic.List = .empty;
        defer diagnostics.deinit(std.testing.allocator);
        var tree = try parse.parseRaw(std.testing.allocator, source, &diagnostics);
        defer tree.deinit();

        try std.testing.expect(diagnostics.items.len > 0);
        try std.testing.expectEqual(@as(usize, 2), tree.extras(tree.root).len);
    }
}

test "C-like editor input terminates parser recovery" {
    const source = "> code \"c\" ~~\n  \n> code\n  main( ) {\n          printf(\"hello, world\");\n  }";
    var diagnostics: diagnostic.List = .empty;
    defer diagnostics.deinit(std.testing.allocator);
    var tree = try parse.parseRaw(std.testing.allocator, source, &diagnostics);
    defer tree.deinit();

    try std.testing.expect(diagnostics.items.len > 0);
    try std.testing.expectEqual(@as(usize, 2), tree.extras(tree.root).len);
}

test "unterminated string stops before the structural newline" {
    const source = "> \"\n> 1";
    var diagnostics: diagnostic.List = .empty;
    defer diagnostics.deinit(std.testing.allocator);
    var tree = try parse.parseRaw(std.testing.allocator, source, &diagnostics);
    defer tree.deinit();

    try std.testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try std.testing.expectEqual(diagnostic.Code.unterminated_string, diagnostics.items[0].code);
    try std.testing.expectEqual(syntax.TokenTag.string, tree.tokenTag(1));
    try std.testing.expectEqual(syntax.Span{ .start = 2, .len = 1 }, tree.tokenSpan(1));
    try std.testing.expectEqual(syntax.TokenTag.newline, tree.tokenTag(2));
    try std.testing.expectEqual(@as(u32, 3), tree.tokenSpan(2).start);
    try std.testing.expectEqual(@as(usize, 2), tree.extras(tree.root).len);
}

test "deeper-indented newline continues expression" {
    try expectRender(
        \\> total = 1 +
        \\    2
        \\> total
    ,
        \\> total = 1 +
        \\    2
        \\> total
        \\3
    );
}

test "indented query stages continue one expression" {
    try expectRender(
        \\> flags = |:bool Qualified| true false
        \\> result = flags
        \\    |> filter Qualified
        \\    |> select Qualified
        \\> result
    ,
        \\> flags = |:bool Qualified| true false
        \\> result = flags
        \\    |> filter Qualified
        \\    |> select Qualified
        \\> result
        \\Qualified
        \\true
    );
}

test "text render displays table values as grids" {
    try expectRender(
        \\> depts = |Dept Lead| Eng Alice Sales Bob Ops Charlie
        \\> depts
        \\> |Dept Lead| Eng Alice Sales Bob Ops Charlie Eng Dave
        \\> show depts
    ,
        \\> depts = |Dept Lead| Eng Alice Sales Bob Ops Charlie
        \\> depts
        \\Dept  Lead
        \\Eng   Alice
        \\Sales Bob
        \\Ops   Charlie
        \\> |Dept Lead| Eng Alice Sales Bob Ops Charlie Eng Dave
        \\Dept  Lead
        \\Eng   Alice
        \\Sales Bob
        \\Ops   Charlie
        \\Eng   Dave
        \\> show depts
        \\"|Dept Lead| Eng Alice Sales Bob Ops Charlie"
    );
}

test "incomplete infix diagnostic stays on expression row" {
    try expectRender(
        \\hi
        \\> 1 +
    ,
        \\hi
        \\> 1 +
        \\error expected expression
    );
}

test "incomplete function arrow avoids checker recovery diagnostics" {
    try expectRender(
        \\> x = fn x -
    ,
        \\error expected expression
        \\> x = fn x -
        \\error expected token: '->'
    );
}

test "the day boundary re-fires cells that read the clock" {
    const text = "> today-view = io.today\n> today-view => 2026-08-24\n";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();
    const Clock = struct {
        // 2026-08-24T12:00:00Z in Unix microseconds.
        var now_us: i64 = 1787572800000000;
        fn read(_: ?*anyopaque) i64 {
            return now_us;
        }
    };
    Clock.now_us = 1787572800000000;
    ws.env().setClockCallback(Clock.read, null);

    const file = try ws.repo.createFile("clock.ki", 0o100644);
    try file.insert(0, text);
    const source = file.asConst();
    var artifact = try ws.update(&source);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var before: diagnostic.List = .empty;
    defer before.deinit(std.testing.allocator);
    try ws.collectRuntimeDiagnostics(&artifact, &before);
    try std.testing.expectEqual(@as(usize, 0), before.items.len);

    // Midnight passes: the bump re-fires the reader, so the expectation now sees the new day.
    Clock.now_us += 24 * 60 * 60 * 1_000_000;
    try ws.bumpClockReads();
    try ws.runToIdle();

    var after: diagnostic.List = .empty;
    defer after.deinit(std.testing.allocator);
    try ws.collectRuntimeDiagnostics(&artifact, &after);
    try std.testing.expectEqual(@as(usize, 1), after.items.len);
    try std.testing.expectEqual(diagnostic.Code.assert_failed, after.items[0].code);
}

test "failed value expectation points at its operator and has a concise description" {
    const text = "> 1 + 2 => 4";
    var ws = try workspace_mod.Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const file = try ws.repo.createFile("expectation.ki", 0o100644);
    try file.insert(0, text);
    const source = file.asConst();
    var artifact = try ws.update(&source);
    defer artifact.deinit(std.testing.allocator);
    try ws.runToIdle();

    var runtime: diagnostic.List = .empty;
    defer runtime.deinit(std.testing.allocator);
    try ws.collectRuntimeDiagnostics(&artifact, &runtime);
    try std.testing.expectEqual(@as(usize, 1), runtime.items.len);
    const item = runtime.items[0];
    try std.testing.expectEqual(diagnostic.Code.assert_failed, item.code);

    const resolved = (try diagnostic.resolveRange(item.location, &source, &artifact.parse.tree)).?;
    try std.testing.expectEqualStrings("=>", text[resolved.start..resolved.end]);

    var description: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer description.deinit();
    try diagnostic.formatDescription(item, ws.diagnosticContext(), &description.writer);
    try std.testing.expectEqualStrings("test failed: expected 4, got 3", description.written());
}

// Every corpus page (doc/, std/, test/) formats without error and formatting is idempotent: a
// second pass over the formatted output is a fixed point.
test "formatter sweeps the corpus and is idempotent" {
    const corpus = @import("ki_corpus");
    for (corpus.files) |entry| {
        const source = entry.source;

        var diagnostics: diagnostic.List = .empty;
        defer diagnostics.deinit(std.testing.allocator);
        var tree = try parse.parseRaw(std.testing.allocator, source, &diagnostics);
        defer tree.deinit();
        var once: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer once.deinit();
        try format.formatDocument(std.testing.allocator, &tree, source, &once.writer);

        var diagnostics2: diagnostic.List = .empty;
        defer diagnostics2.deinit(std.testing.allocator);
        var tree2 = try parse.parseRaw(std.testing.allocator, once.written(), &diagnostics2);
        defer tree2.deinit();
        var twice: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer twice.deinit();
        try format.formatDocument(std.testing.allocator, &tree2, once.written(), &twice.writer);

        try std.testing.expectEqualStrings(once.written(), twice.written());
    }
}

test "formatter handles multiline if chain else arm" {
    try expectFormat(
        \\> say = fn :int n -> if n % 15 == 0 -> "FizzBuzz"
        \\                     if n % 3 == 0  -> "Fizz"
        \\                     if n % 5 == 0  -> "Buzz"
        \\                     else             -> show n
    ,
        \\> say = fn :int n -> if n % 15 == 0 -> "FizzBuzz"
        \\                     if n % 3 == 0  -> "Fizz"
        \\                     if n % 5 == 0  -> "Buzz"
        \\                     else           -> show n
    );
}

test "formatter preserves paragraph breaks in do scopes" {
    try expectFormat(
        \\> total = do
        \\    a=1
        \\
        \\
        \\    // the doubling step
        \\    b=a+a
        \\
        \\    a+b
    ,
        \\> total = do
        \\    a = 1
        \\
        \\    // the doubling step
        \\    b = a + a
        \\
        \\    a + b
    );
}

test "formatter renders do scopes" {
    try expectFormat(
        \\> total=do
        \\      a=1
        \\      b=2
        \\      a+b
        \\> nested = do
        \\             value = do
        \\                a=20; a+a
        \\             value+2
    ,
        \\> total = do
        \\    a = 1
        \\    b = 2
        \\    a + b
        \\> nested = do
        \\    value = do
        \\      a = 20; a + a
        \\    value + 2
    );

    // A non-last arm keeps parens around its low-precedence body (see renderIf), and a broken
    // arm body indents under its `if` without aligning the arrow against single-line arms.
    try expectFormat(
        \\> doubled = if true -> do
        \\                       value = 21
        \\                       value + value
        \\            else -> 0
    ,
        \\> doubled = if true ->
        \\              (do
        \\                value = 21
        \\                value + value)
        \\            else -> 0
    );
}

test "formatter preserves syntax comments in multiline collections and scopes" {
    try expectFormat(
        \\> a=[
        \\      1
        \\      2 // some comment
        \\      3
        \\  ]
        \\> f=fn x ->
        \\    // normalize once
        \\    clean=x+1 // keep adjustment
        \\    clean+clean
    ,
        \\> a = [
        \\    1
        \\    2 // some comment
        \\    3
        \\  ]
        \\> f = fn x ->
        \\    // normalize once
        \\    clean = x + 1 // keep adjustment
        \\    clean + clean
    );
}

test "formatter preserves multiline table schema columns" {
    try expectFormat(
        \\> schema = :|
        \\   When=timestamp? Author=string
        \\   Files=int Added=int|
    ,
        \\> schema = :|
        \\    When = timestamp? Author = string
        \\    Files = int Added = int|
    );
}

test "formatter renders spaced function composition without changing application precedence" {
    try expectFormat(
        \\> after-double=inc  .  double
        \\> (inc . double) 5
        \\> chained=inc . (double . inc)
        \\
    ,
        \\> after-double = inc . double
        \\> (inc . double) 5
        \\> chained = inc . double . inc
        \\
    );
}

test "formatter preserves unparsed block tail" {
    try expectFormat(
        \\> say = fn :int n -> if n % 15 == 0 -> "FizzBuzz"
        \\                    if n % 3 == 0 -> "Fizz"
        \\                    if n % 5 == 0 -> "Buzz"
        \\                    else -> show n
    ,
        \\> say = fn :int n -> if n % 15 == 0 -> "FizzBuzz"
        \\                    if n % 3 == 0 -> "Fizz"
        \\                    if n % 5 == 0 -> "Buzz"
        \\                    else -> show n
    );
}

test "formatter aligns multiline fn chain arrows" {
    try expectFormat(
        \\> sign = fn :int n if n < 0 -> -1
        \\         fn :int n if n == 0 -> 0
        \\         fn :int n -> 1
    ,
        \\> sign = fn :int n if n < 0  -> -1
        \\         fn :int n if n == 0 -> 0
        \\         fn :int n           -> 1
    );
}

test "formatter aligns expectation runs containing function types" {
    try expectFormat(
        \\> null => null
        \\> type-of null => :a?
        \\> :int? => :int?
        \\> :[int?] => :[int?]
        \\> :(fn int -> int?) => :(fn int -> int?)
    ,
        \\> null              => null
        \\> type-of null      => :a?
        \\> :int?             => :int?
        \\> :[int?]           => :[int?]
        \\> :(fn int -> int?) => :(fn int -> int?)
    );
}

test "formatter aligns multiline table rows after binding prefix" {
    try expectFormat(
        \\> scores = |Cohort Score|
        \\            A 48
        \\            B 78
    ,
        \\> scores = |Cohort  Score|
        \\            A       48
        \\            B       78
    );
}

test "formatter keeps ragged trailing table cells" {
    // A mid-edit table often has a partial last row; formatting must lay it out, not drop it.
    try expectFormat(
        \\> scores = |Cohort Score|
        \\            A 48
        \\            B
    ,
        \\> scores = |Cohort  Score|
        \\            A       48
        \\            B
    );
}

test "formatter preserves multiline query projections, lists, records, and calls" {
    try expectFormat(
        \\> waiting
        \\    |> select Name Day
        \\      Approve=(button "Approve" (decide Name Day "Approved"))
        \\      Decline=(button "Decline" (decide Name Day "Declined"))
        \\> grid 2 [
        \\   (metric "Waiting" (length waiting))
        \\   (metric "Approved" (length approved))]
        \\> row = {
        \\   Name = who
        \\   Day = day}
        \\> enabled ok "Reason"
        \\   (button "Run" act)
    ,
        \\> waiting
        \\    |> select Name Day
        \\        Approve = (button "Approve" (decide Name Day "Approved"))
        \\        Decline = (button "Decline" (decide Name Day "Declined"))
        \\> grid 2 [
        \\    (metric "Waiting" (length waiting))
        \\    (metric "Approved" (length approved))]
        \\> row = {
        \\    Name = who
        \\    Day = day}
        \\> enabled ok "Reason"
        \\    (button "Run" act)
    );
}

test "formatter preserves parenthesized pipe steps, short table rows, and higher-order fn types" {
    try expectFormat(
        \\> x |> (format.number 1 2)
        \\> signups = |Name Age|
        \\             Alice 30
        \\             Bob
        \\             Cara 22
        \\> export slider = :(fn decimal decimal decimal -> (fn num -> num !ui)) native
        \\> export required = :(fn string (state a) -> (state a)) native
    ,
        \\> x |> (format.number 1 2)
        \\> signups = |Name   Age|
        \\             Alice  30
        \\             Bob
        \\             Cara   22
        \\> export slider = :(fn decimal decimal decimal -> (fn num -> num !ui)) native
        \\> export required = :(fn string (state a) -> (state a)) native
    );
}

test "formatter prefers underscore for literal-table nulls" {
    try expectFormat(
        \\> values=|A B| null "_" 1 null
    ,
        \\> values = |A B| _ "_" 1 _
    );
    try expectFormat(
        \\> values = |A B|
        \\           null x
        \\           1 null
    ,
        \\> values = |A  B|
        \\            _  x
        \\            1  _
    );
    try expectFormat(
        \\> nested=|:|A| Inner| (null 1)
    ,
        \\> nested = |:|A| Inner| (_ 1)
    );
    try expectFormat(
        \\> ignore=fn :int _ -> 1
    ,
        \\> ignore = fn :int _ -> 1
    );
}

test "formatter preserves decorated literal table headers" {
    try expectFormat(
        \\> flags=|Name (Selected|>bold) (plain (dim Note))| Alpha true okay
    ,
        \\> flags = |Name (Selected |> bold) (plain (dim Note))| Alpha true okay
    );
}

test "formatter renders queries in both verb forms" {
    try expectFormat(
        \\> people   |>   select    Name   Doubled = Age + Age
        \\
        \\> select people Name
    ,
        \\> people |> select Name Doubled = (Age + Age)
        \\
        \\> select people Name
    );
}

test "formatter keeps load-bearing parens in query specs" {
    try expectFormat(
        \\> t |> sort (0 - n) |> filter (if a -> true else -> false) |> select word
    ,
        \\> t |> sort (0 - n) |> filter (if a -> true else -> false) |> select word
    );
    try expectFormat(
        \\> t |> filter a or b |> aggregate (count Name)
    ,
        \\> t |> filter a or b |> aggregate count Name
    );
}

test "formatter renders sort embed and mark specs" {
    try expectFormat(
        \\> t |> sort -Age Name |> embed u Key (A == B)
        \\
        \\> t |> chart.bar x=Name y=Age
    ,
        \\> t |> sort -Age Name |> embed u Key A == B
        \\
        \\> t |> chart.bar x = Name y = Age
    );
}

test "formatter preserves multiline pipelines and formats nested chart bodies" {
    try expectFormat(
        \\> t
        \\      |> filter Active
        \\      |> select Name Age
    ,
        \\> t
        \\    |> filter Active
        \\    |> select Name Age
    );
    try expectFormat(
        \\> t |> chart.compose
        \\      bar  x=Name  y=Age
        \\      (title="People")
    ,
        \\> t |> chart.compose
        \\    bar x = Name y = Age
        \\    (title = "People")
    );
    try expectFormat(
        \\> t
        \\      |> chart.compose
        \\        bar x=Name y=Age
    ,
        \\> t
        \\    |> chart.compose
        \\      bar x = Name y = Age
    );
}

test "formatter formats reshape, string templates, prose, one-of, and with" {
    try expectFormat(
        \\> t |> reshape Key  Month..
    ,
        \\> t |> reshape Key Month..
    );
    try expectFormat(
        \\> t |> reshape Key  Quarter=[Q1  Q2] Value
    ,
        \\> t |> reshape Key Quarter = [Q1 Q2] Value
    );
    try expectFormat(
        \\> "hi \(1+2)!"
    ,
        \\> "hi \(1 + 2)!"
    );
    try expectFormat(
        \\> ~ hello \(1+2)
    ,
        \\> ~ hello \(1 + 2)
    );
    try expectFormat(
        \\> T = :(one-of A  B=int)
    ,
        \\> T = :(one-of A B = int)
    );
    try expectFormat(
        \\> with {a=1}; a+2
    ,
        \\> with {a = 1}; a + 2
    );
}

test "formatter keeps parens around applied type operands" {
    try expectFormat(
        \\> type-of (print "hi")   => :(task void)
    ,
        \\> type-of (print "hi") => :(task void)
    );
}

test "file path derives module name from stem" {
    try std.testing.expect(main.moduleNameFromFile("-") == null);
    try std.testing.expectEqualStrings("math", main.moduleNameFromFile("std/math.kk").?);
    try std.testing.expectEqualStrings("app", main.moduleNameFromFile("/tmp/app.kiki").?);
}

fn repeatStr(allocator: std.mem.Allocator, prefix: []const u8, unit: []const u8, count: usize, suffix: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, prefix);
    for (0..count) |_| try buf.appendSlice(allocator, unit);
    try buf.appendSlice(allocator, suffix);
    return buf.toOwnedSlice(allocator);
}

test "parser survives adversarial and malformed inputs without crashing or looping" {
    const allocator = std.testing.allocator;
    const indent_line = try repeatStr(allocator, "> t |> select -\n", " ", 250, "x\n");
    defer allocator.free(indent_line);
    const many_semis = try repeatStr(allocator, "> ", ";", 2000, "\n");
    defer allocator.free(many_semis);
    const deep_parens_open = try repeatStr(allocator, "> ", "(", 500, "1");
    defer allocator.free(deep_parens_open);
    const deep_parens = try repeatStr(allocator, deep_parens_open, ")", 500, "\n");
    defer allocator.free(deep_parens);
    const deep_unary = try repeatStr(allocator, "> ", "-", 500, "1\n");
    defer allocator.free(deep_unary);
    const deep_interp = try repeatStr(allocator, "> ", "\"\\(", 100, "\n");
    defer allocator.free(deep_interp);
    const cases = [_][]const u8{
        // Former UAF in parseNestedCell when extra.buffer reallocates.
        "> |:|A B| Items| ((a b) (c d) (e f) (g h) (i j) (k l) (m n) (o p) (q r))\n",
        // Former infinite loops in parseChartLayer.
        "> t |> chart.compose (bar",
        "> t |> chart.compose (bar x = 1\n> y = 2\n",
        "> t |> chart.compose (bar x = 1 |> select a)\n",
        // Former bogus SymbolId OOB panic on hugely indented newline after missing name.
        indent_line,
        // Former stack overflows on flat/deeply nested input.
        many_semis,
        deep_parens,
        deep_unary,
        deep_interp,
        // Former stale eof_token / double-parsed line on unclosed multiline string escape.
        "> \"\\(1 +\n          2)\n> y = 3\n",
        "> \"\\(1 +\n          \\(2)",
        // Former boundary-eating recovery.
        "> [~ hi \\(1]\n",
        "> (a.)\n",
        "> (.)\n",
        "> (|A|\n  1 // c\n  )\n",
        // Former collection boundary lexing across block-ending newline.
        "> [\n>= 1\n",
        "> [1 2\n\"note\n",
        // Former formatter slice panics.
        ">\n> 1\n",
        "> [1",
        "> {a = 1",
        "> |A",
        "> if a -> 1\n  else 2\n",
    };

    for (cases) |source| {
        var diagnostics: diagnostic.List = .empty;
        defer diagnostics.deinit(allocator);
        var tree = try parse.parseRaw(allocator, source, &diagnostics);
        defer tree.deinit();

        // Formatting any malformed tree must never panic.
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try format.formatDocument(allocator, &tree, source, &out.writer);

        // Full workspace compile (parse + desugar + check) must never crash.
        var ws = try workspace_mod.Workspace.initOwned(allocator);
        defer ws.deinit();
        const file = try ws.repo.createFile("fuzz.ki", 0o100644);
        try file.insert(0, source);
        const src = file.asConst();
        var artifact = try ws.update(&src);
        defer artifact.deinit(allocator);
    }
}

test "parser fixes: tight unary minus, pattern type context, query or, blank raw block, escaped interp" {
    try expectRender(
        \\> (10)-3 => 7
        \\> f = fn :|Name = string Age = int| t -> t
        \\> t = |A B| true false false true
        \\> t |> extend ok = A or B |> select ok => |ok| true true
        \\> blank = ~~
        \\  
        \\> blank => ""
        \\> esc = "\\(x)"
        \\> esc => "\\(x)"
    ,
        \\> (10)-3 => 7
        \\> f = fn :|Name = string Age = int| t -> t
        \\> t = |A B| true false false true
        \\> t |> extend ok = A or B |> select ok => |ok| true true
        \\> blank = ~~
        \\  
        \\> blank => ""
        \\> esc = "\\(x)"
        \\> esc => "\\(x)"
    );
}

test "desugar survives empty pipe target, mixed fn groups, huge hole indices, and long reducer names" {
    const allocator = std.testing.allocator;
    const long_col = "very_long_aggregated_column_name_exceeding_sixty_four_bytes_easily_here";
    const long_group = "> t = |K V| a 1 a 2\n> t |> group K " ++ long_col ++ " = ((sum V) + (count))\n";
    const cases = [_][]const u8{
        "> 1 |> ()\n",
        "> (fn x -> x) (fn y -> y) 1\n",
        "> f $99999999999\n",
        "> f $100000000\n",
        "> \"\\\"\n",
        long_group,
    };

    for (cases) |source| {
        var ws = try workspace_mod.Workspace.initOwned(allocator);
        defer ws.deinit();
        const file = try ws.repo.createFile("desugar.ki", 0o100644);
        try file.insert(0, source);
        const src = file.asConst();
        var artifact = try ws.update(&src);
        defer artifact.deinit(allocator);
    }
}

test "formatter preserves precedence, table cells, empty tables, handles, patterns, and UTF-8 grids" {
    try expectFormat(
        \\> |A| (1 + 2)
        \\> ||
        \\> (-x).field
        \\> (:int)?
        \\> (:int).foo
        \\> (fn x -> x) => 1
        \\> f = fn x -> return (a => b)
        \\> g = fn ('none) x -> x
        \\> h = fn :int `a b` -> 1
        \\> handle !tag ->
        \\    1
        \\> |Name Age|
        \\   α 1
        \\   bb 2
    ,
        \\> |A| (1 + 2)
        \\> ||
        \\> (-x).field
        \\> (:int)?
        \\> (:int).foo
        \\> (fn x -> x) => 1
        \\> f = fn x -> return (a => b)
        \\> g = fn ('none) x -> x
        \\> h = fn :int `a b` -> 1
        \\> handle !tag ->
        \\    1
        \\> |Name  Age|
        \\   α     1
        \\   bb    2
    );
}

test "formatter preserves table parens, piped fn clauses, error blocks, and inline prose tails" {
    try expectFormat(
        \\> concat (|Reply| No) (answered |> select Reply) => |Reply| No Yes
        \\> concat (|A|) 1
        \\> (|A| 1).0
        \\> type-of [a b] => :[|Name = string Age = int|]
        \\> :|A|?
        \\> (2 |> fn 1 -> "one"
        \\        fn _ -> "other") => "two"
        \\> ledger = fn s -> s
        \\    |> filter Active
        \\    |> select Name
        \\> f = fn x -> // arrow comment
        \\    x + 1
        \\> broken = [
        \\    1
        \\
        \\    2
        \\  ]
        \\> image (:url "logo.svg") ~ kiki logo
        \\> to-text (~ Please \(bold ~ read) this) => "Please read this"
        \\> to-text ~ Please \(bold ~ read) this
        \\> if ok -> button "Go" act |> tag "primary" else -> dim ""
        \\> a = 1   
    ,
        \\> concat (|Reply| No) (answered |> select Reply) => |Reply| No Yes
        \\> concat (|A|) 1
        \\> (|A| 1).0
        \\> type-of [a b] => :[|Name = string Age = int|]
        \\> :|A|?
        \\> (2 |> fn 1 -> "one"
        \\        fn _ -> "other") => "two"
        \\> ledger = fn s -> s
        \\    |> filter Active
        \\    |> select Name
        \\> f = fn x -> // arrow comment
        \\    x + 1
        \\> broken = [
        \\    1
        \\
        \\    2
        \\  ]
        \\> image (:url "logo.svg") ~ kiki logo
        \\> to-text (~ Please \(bold ~ read) this) => "Please read this"
        \\> to-text ~ Please \(bold ~ read) this
        \\> if ok -> button "Go" act |> tag "primary" else -> dim ""
        \\> a = 1
    );
}

test "formatter preserves binding newlines, multiline binary/one-of/patterns, and bounded => alignment" {
    try expectFormat(
        \\> badge =
        \\    if ok ->
        \\      ~ Looks good
        \\    else ->
        \\      ~ Needs work
        \\> items =
        \\    |A B|
        \\     1 2
        \\> tree = :(one-of
        \\    leaf = a
        \\    node = {left = (tree a) right = (tree a)})
        \\> head = fn [
        \\    x
        \\  | _
        \\  ] -> x fn _ -> 0
        \\> t |> filter
        \\    A == 1 or
        \\    B == 2
        \\> short => 1
        \\> medium-expr => 2
        \\> very-long-expression-that-exceeds-the-alignment-cap-so-it-should-not-stretch-short-lines => 3
        \\> late = rows
        \\    |> map Name
        \\    |> string.join ", "
        \\> top = (rows
        \\    |> sort -Score).0.Name
        \\> note = ~
        \\  Hello \(1+2).
        \\
        \\> note
    ,
        \\> badge =
        \\    if ok ->
        \\      ~ Looks good
        \\    else ->
        \\      ~ Needs work
        \\> items =
        \\    |A  B|
        \\     1  2
        \\> tree = :(one-of
        \\    leaf = a
        \\    node = {left = (tree a) right = (tree a)})
        \\> head = fn [
        \\    x
        \\  | _
        \\  ] -> x fn _ -> 0
        \\> t |> filter
        \\    A == 1 or
        \\    B == 2
        \\> short       => 1
        \\> medium-expr => 2
        \\> very-long-expression-that-exceeds-the-alignment-cap-so-it-should-not-stretch-short-lines => 3
        \\> late = rows
        \\    |> map Name
        \\    |> string.join ", "
        \\> top = (rows
        \\    |> sort -Score).0.Name
        \\> note = ~
        \\  Hello \(1 + 2).
        \\
        \\> note
    );
}

test "kiki test runs assertions inside with, do, and called functions" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    // `with` wrapping a failing assertion must fail (not silently skip).
    {
        var report: std.Io.Writer.Allocating = .init(gpa);
        const failures = try render.testSource(gpa, null,
            \\> with {cell = 'both}
            \\    context.cell => 'wrong
        , &report.writer);
        try std.testing.expectEqual(@as(usize, 1), failures);
        try std.testing.expect(std.mem.find(u8, report.written(), "test.ki:2:18: error: test failed") != null);
    }

    // `with` wrapping an effect expectation passes cleanly.
    {
        var report: std.Io.Writer.Allocating = .init(gpa);
        const failures = try render.testSource(gpa, null,
            \\> with {cell = 'source}
            \\    1 / 0 => !div-by-zero
        , &report.writer);
        try std.testing.expectEqual(@as(usize, 0), failures);
        try std.testing.expectEqualStrings("", report.written());
    }

    // `do` block ending in a failing assertion must fail and count the assertion.
    {
        var report: std.Io.Writer.Allocating = .init(gpa);
        const failures = try render.testSource(gpa, null,
            \\> do
            \\    1 => 999
        , &report.writer);
        try std.testing.expectEqual(@as(usize, 1), failures);
        try std.testing.expect(std.mem.find(u8, report.written(), "expected 999, got 1") != null);
        try std.testing.expect(std.mem.endsWith(u8, report.written(), "fail: 1 failures, 1 assertions\n"));
    }

    // Inline assertion inside a non-void `do` formats with the assertion's own type and location.
    {
        var report: std.Io.Writer.Allocating = .init(gpa);
        const failures = try render.testSource(gpa, null,
            \\> do
            \\    "hi" => "bye"
            \\    0
        , &report.writer);
        try std.testing.expectEqual(@as(usize, 1), failures);
        try std.testing.expect(std.mem.find(u8, report.written(), "test.ki:2:") != null);
        try std.testing.expect(std.mem.find(u8, report.written(), "expected \"bye\", got \"hi\"") != null);
        try std.testing.expect(std.mem.endsWith(u8, report.written(), "fail: 1 failures, 1 assertions\n"));
    }

    // Assertion inside a called function runs and reports its values.
    {
        var report: std.Io.Writer.Allocating = .init(gpa);
        const failures = try render.testSource(gpa, null,
            \\> check = fn x -> x => 999
            \\> check 1
        , &report.writer);
        try std.testing.expectEqual(@as(usize, 1), failures);
        try std.testing.expect(std.mem.find(u8, report.written(), "expected 999, got 1") != null);
    }
}

test "kiki test reports locations, actual errors/effects, and example validation errors" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    // Wrong error code shows location and the actual error code/message.
    {
        var report: std.Io.Writer.Allocating = .init(gpa);
        const failures = try render.testSource(gpa, null, "> 1 + \"a\" => error type_mismatch\n", &report.writer);
        try std.testing.expectEqual(@as(usize, 1), failures);
        try std.testing.expect(std.mem.find(u8, report.written(), "fail test.ki:1:11: error: expected error type_mismatch, got error expected_numeric") != null);
    }

    // No error when an error was expected.
    {
        var report: std.Io.Writer.Allocating = .init(gpa);
        const failures = try render.testSource(gpa, null, "> 1 + 2 => error type_mismatch\n", &report.writer);
        try std.testing.expectEqual(@as(usize, 1), failures);
        try std.testing.expect(std.mem.find(u8, report.written(), "fail test.ki:1:9: error: expected error type_mismatch, got no error") != null);
    }

    // Wrong effect shows `!` prefix and actual effect.
    {
        var report: std.Io.Writer.Allocating = .init(gpa);
        const failures = try render.testSource(gpa, null, "> 1 / 0 => !null\n", &report.writer);
        try std.testing.expectEqual(@as(usize, 1), failures);
        try std.testing.expect(std.mem.find(u8, report.written(), "fail test.ki:1:9: error: expected effect !null, got !div-by-zero") != null);
    }

    // Missing error code surfaces the parse error instead of swallowing it.
    {
        var report: std.Io.Writer.Allocating = .init(gpa);
        const failures = try render.testSource(gpa, null, "> 1 => error\n", &report.writer);
        try std.testing.expectEqual(@as(usize, 1), failures);
        try std.testing.expect(std.mem.find(u8, report.written(), "expected identifier") != null);
    }

    // Second unrelated error in an `=> error` cell is not silently swallowed.
    {
        var report: std.Io.Writer.Allocating = .init(gpa);
        const failures = try render.testSource(gpa, null, "> foo + (1 + \"a\") => error unknown_name\n", &report.writer);
        try std.testing.expectEqual(@as(usize, 1), failures);
        try std.testing.expect(std.mem.find(u8, report.written(), "expected numeric") != null);
    }

    // Empty example and unknown example format fail with line/col instead of silently passing.
    {
        var report: std.Io.Writer.Allocating = .init(gpa);
        const failures = try render.testSource(gpa, null, "> example", &report.writer);
        try std.testing.expectEqual(@as(usize, 1), failures);
        try std.testing.expect(std.mem.find(u8, report.written(), "fail test.ki:1:1: example missing '=>' divider") != null);
    }
    {
        var report: std.Io.Writer.Allocating = .init(gpa);
        const failures = try render.testSource(gpa, null,
            \\> example htm
            \\  > 1 + 2
            \\  =>
            \\  > 1 + 2
            \\  3
        , &report.writer);
        try std.testing.expectEqual(@as(usize, 1), failures);
        try std.testing.expect(std.mem.find(u8, report.written(), "fail test.ki:1:1: unknown example format 'htm'") != null);
    }

    // `testCliAtPath` reports the display path rather than the synthetic repo path.
    {
        var report: std.Io.Writer.Allocating = .init(gpa);
        const summary = try render.testCliAtPath(gpa, null, "test.ki", "/abs/path/suite.ki", "> 1 => 2\n", &report.writer);
        try std.testing.expectEqual(@as(usize, 1), summary.failures);
        try std.testing.expectEqual(@as(usize, 1), summary.assertions);
        try std.testing.expect(std.mem.find(u8, report.written(), "fail /abs/path/suite.ki:1:5:") != null);
    }
}

test "format preserves @key and @owner table column attributes" {
    try expectFormat(
        \\> t = |@key Id @owner Author @key (:string Code |> label "Code")|
        \\       a1 ada@x.y c1
    ,
        \\> t = |@key Id  @owner Author  @key (:string Code |> label "Code")|
        \\       a1       ada@x.y        c1
    );
}

test "format preserves explicit parameterized nominal type lambdas and typed patterns" {
    try expectFormat(
        \\> pair = :(type a b -> {first = a second = b})
        \\> tree = :(type a -> one-of leaf = a node = {left = (tree a) right = (tree a)})
        \\> area = fn :shape ('circle r) -> r
        \\         fn :shape ('rect {w h}) -> w * h
        \\> drop-a = fn :pair {a | rest} -> rest
        \\> head = fn :[int] [x | _] -> x
    ,
        \\> pair = :(type a b -> {first = a second = b})
        \\> tree = :(type a -> one-of leaf = a node = {left = (tree a) right = (tree a)})
        \\> area = fn :shape ('circle r)   -> r
        \\         fn :shape ('rect {w h}) -> w * h
        \\> drop-a = fn :pair {a | rest} -> rest
        \\> head = fn :[int] [x | _] -> x
    );
}
