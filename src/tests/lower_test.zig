//! Lowering regression tests covering handlers, closures, tail calls, views,
//! pattern matching, table/list literals, queries, and charts.

const std = @import("std");
const workspace_mod = @import("../workspace/workspace.zig");
const helpers = @import("helpers.zig");
const diagnostic = @import("../compiler/diagnostic.zig");

const Workspace = workspace_mod.Workspace;

fn expectDiag(source_text: []const u8, expected: diagnostic.Code) !void {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const src = try helpers.addTestSource(&workspace, source_text);
    var artifact = try helpers.updateAndRun(&workspace, &src);
    defer artifact.deinit(workspace.allocator);
    try std.testing.expect(helpers.hasDiagnostic(&artifact, expected));
}

test "multi-statement handler body captures non-tail resume" {
    try helpers.expectRender(
        \\> f = fn x ->
        \\    handle !bump n ->
        \\      r = resume (n + 1)
        \\      r * 2
        \\    !bump x + 10
        \\> f 5
    ,
        \\> f = fn x ->
        \\    handle !bump n ->
        \\      r = resume (n + 1)
        \\      r * 2
        \\    !bump x + 10
        \\> f 5
        \\32
    );
}

test "handler captures non-tail resume inside string interpolation and prose" {
    try helpers.expectRender(
        \\> handle !word x -> "[\(resume x)]"
        \\  !word "hi"
        \\> handle !word x -> ~ [\(resume x)]
        \\  ~ \(!word "hi")
    ,
        \\> handle !word x -> "[\(resume x)]"
        \\  !word "hi"
        \\"[hi]"
        \\> handle !word x -> ~ [\(resume x)]
        \\  ~ \(!word "hi")
        \\[hi]
    );
}

test "closure captures outer local referenced inside prose" {
    try helpers.expectRender(
        \\> make = fn name -> fn _ -> ~ hello \(name)
        \\> (make "kiki") 0
    ,
        \\> make = fn name -> fn _ -> ~ hello \(name)
        \\> (make "kiki") 0
        \\hello kiki
    );
}

test "payload-bearing and nullary variants embed safely in prose" {
    try helpers.expectRender(
        \\> box = :(one-of some = string none)
        \\> show-box = fn :box b -> ~ val=\(b)
        \\> show-box (:box ('some "ok"))
        \\> show-box (:box 'none)
    ,
        \\> box = :(one-of some = string none)
        \\> show-box = fn :box b -> ~ val=\(b)
        \\> show-box (:box ('some "ok"))
        \\val='some "ok"
        \\> show-box (:box 'none)
        \\val='none
    );
}

test "partial if handles non-terminating arm evaluating to parameter zero" {
    try helpers.expectRender(
        \\> pick = fn x y ->
        \\    if x > 0 -> x
        \\    if y > 0 -> return y
        \\    x + y
        \\> pick 7 9
        \\> pick -2 9
        \\> pick -2 0
    ,
        \\> pick = fn x y ->
        \\    if x > 0 -> x
        \\    if y > 0 -> return y
        \\    x + y
        \\> pick 7 9
        \\16
        \\> pick -2 9
        \\9
        \\> pick -2 0
        \\-2
    );
}

test "tail-recursive scope and early return lower cleanly" {
    try helpers.expectRender(
        \\> sum-to = fn n acc ->
        \\    if n <= 0 -> acc
        \\    else ->
        \\      next = n - 1
        \\      sum-to next (acc + n)
        \\> early = fn x ->
        \\    if x < 0 -> return 0
        \\    y = x + 1
        \\    y * 2
        \\> sum-to 5 0
        \\> early -3
        \\> early 4
    ,
        \\> sum-to = fn n acc ->
        \\    if n <= 0 -> acc
        \\    else ->
        \\      next = n - 1
        \\      sum-to next (acc + n)
        \\> early = fn x ->
        \\    if x < 0 -> return 0
        \\    y = x + 1
        \\    y * 2
        \\> sum-to 5 0
        \\15
        \\> early -3
        \\0
        \\> early 4
        \\10
    );
}

test "named record type unfolds through typed pattern matching" {
    try helpers.expectRender(
        \\> pair = :{a = int b = int c = int}
        \\> drop-a = fn :pair {a | rest} -> rest
        \\> drop-a (:pair {a = 1 b = 2 c = 3})
    ,
        \\> pair = :{a = int b = int c = int}
        \\> drop-a = fn :pair {a | rest} -> rest
        \\> drop-a (:pair {a = 1 b = 2 c = 3})
        \\{b = 2 c = 3}
    );
}

test "constant lists and tables of prose views lower without crashing" {
    try helpers.expectRender(
        \\> xs = [(~ alpha) (~ beta)]
        \\> xs |> aggregate count
        \\> t = |V| (~ one) (~ two)
        \\> t |> aggregate count
    ,
        \\> xs = [(~ alpha) (~ beta)]
        \\> xs |> aggregate count
        \\2
        \\> t = |V| (~ one) (~ two)
        \\> t |> aggregate count
        \\2
    );
}

test "generic function folds polymorphic numeric list literals per instantiation" {
    try helpers.expectRender(
        \\> with-prefix = fn x -> concat [1 2] [x]
        \\> with-prefix (:float 3.5) |> aggregate sum
        \\> with-prefix 3.5 |> aggregate sum
    ,
        \\> with-prefix = fn x -> concat [1 2] [x]
        \\> with-prefix (:float 3.5) |> aggregate sum
        \\6.5
        \\> with-prefix 3.5 |> aggregate sum
        \\6.5
    );
}

test "table literal evaluates cells in written column order" {
    try helpers.expectRender(
        \\> handle !first x -> x
        \\  t = |Z A| (:int !first 10) (:int !first 20)
        \\  t |> aggregate count
    ,
        \\> handle !first x -> x
        \\  t = |Z A| (:int !first 10) (:int !first 20)
        \\  t |> aggregate count
        \\10
    );
}

test "list group handles scalar numeric elements" {
    try helpers.expectRender(
        \\> [1 2 3 4 5] |> group Mod = ($ % 2) N = count |> sort Mod
    ,
        \\> [1 2 3 4 5] |> group Mod = ($ % 2) N = count |> sort Mod
        \\Mod N
        \\  0 2
        \\  1 3
    );
}

test "table distinct rejects list columns cleanly" {
    try expectDiag(
        \\> t = |Items| [1 2] [1 2]
        \\> t |> distinct
    , .field_storage_unsupported);
}

test "computed chart column captures outer locals" {
    try helpers.expectRender(
        \\> make-chart = fn scale ->
        \\    t = |Name Score| A 2 B 5
        \\    t |> chart.bar x = Name y = (Score * scale)
        \\> show (make-chart 10)
    ,
        \\> make-chart = fn scale ->
        \\    t = |Name Score| A 2 B 5
        \\    t |> chart.bar x = Name y = (Score * scale)
        \\> show (make-chart 10)
        \\"[chart]"
    );
}

test "record rest pattern returns canonical field order" {
    try helpers.expectRender(
        \\> drop-a = fn {a | rest} -> rest
        \\> drop-a {z = 1 a = 2 m = 3}
    ,
        \\> drop-a = fn {a | rest} -> rest
        \\> drop-a {z = 1 a = 2 m = 3}
        \\{m = 3 z = 1}
    );
}

test "permuted record literal evaluates in written order while storing canonically" {
    try helpers.expectRender(
        \\> handle !step n -> n + 10 * resume n
        \\  r = {z = (!step 1) a = (!step 2)}
        \\  r.a - r.z
    ,
        \\> handle !step n -> n + 10 * resume n
        \\  r = {z = (!step 1) a = (!step 2)}
        \\  r.a - r.z
        \\121
    );
    try helpers.expectRender(
        \\> type-of {z = 1 a = "x"} == :{a = string z = int}
        \\> type-of (fn :bool c -> if c -> {z = 1 a = "x"} else -> {a = "y" z = 2}) == :(fn bool -> {a = string z = int})
    ,
        \\> type-of {z = 1 a = "x"} == :{a = string z = int}
        \\true
        \\> type-of (fn :bool c -> if c -> {z = 1 a = "x"} else -> {a = "y" z = 2}) == :(fn bool -> {a = string z = int})
        \\true
    );
}

test "higher-order effectful callback inside map routes to fiber row loop" {
    try helpers.expectRender(
        \\> apply = fn f x -> f x
        \\> bump = fn x -> !bump x
        \\> handle !bump n -> resume (n + 10)
        \\  t = |N| 1 2 3
        \\  t |> map (apply bump N)
    ,
        \\> apply = fn f x -> f x
        \\> bump = fn x -> !bump x
        \\> handle !bump n -> resume (n + 10)
        \\  t = |N| 1 2 3
        \\  t |> map (apply bump N)
        \\[11 12 13]
    );
}

test "sort rejects more than 64 sort keys" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try buf.appendSlice(std.testing.allocator, "> t = |A| 1\n> t |> sort");
    for (0..65) |_| try buf.appendSlice(std.testing.allocator, " A");
    try buf.append(std.testing.allocator, '\n');
    try expectDiag(buf.items, .unsupported_query);
}

test "handle block with early return verifies and unwinds handler cleanly" {
    try helpers.expectRender(
        \\> safe = fn :int x ->
        \\    handle !div-by-zero -> 99.0
        \\    if x < 0 -> return 0.0 else -> 10 / x
        \\> [(safe (0 - 1)) (safe 2) (safe 0)]
    ,
        \\> safe = fn :int x ->
        \\    handle !div-by-zero -> 99.0
        \\    if x < 0 -> return 0.0 else -> 10 / x
        \\> [(safe (0 - 1)) (safe 2) (safe 0)]
        \\[0.0 5 99.0]
    );

    try helpers.expectRender(
        \\> always-return = fn :int x ->
        \\    handle !div-by-zero -> 99.0
        \\    if x < 0 -> return 0.0 else -> return (10 / x)
        \\> [(always-return (0 - 1)) (always-return 2) (always-return 0)]
    ,
        \\> always-return = fn :int x ->
        \\    handle !div-by-zero -> 99.0
        \\    if x < 0 -> return 0.0 else -> return (10 / x)
        \\> [(always-return (0 - 1)) (always-return 2) (always-return 0)]
        \\[0.0 5 99.0]
    );
}

test "multi-chunk nullable list membership unboxes needle consistently" {
    try helpers.expectRender(
        \\> xs = concat [(:int? 1) (:int? 2)] [(:int? null)]
        \\> [((:int? 2) in xs) ((:int? null) in xs) ((:int? 9) in xs)]
    ,
        \\> xs = concat [(:int? 1) (:int? 2)] [(:int? null)]
        \\> [((:int? 2) in xs) ((:int? null) in xs) ((:int? 9) in xs)]
        \\[true true false]
    );
}

test "numeric witness natives unfold nominal numeric types" {
    try helpers.expectRender(
        \\> temp = :int
        \\> a = :temp (0 - 5)
        \\> b = :temp 3
        \\> [(abs a) (min a b) (max a b)]
    ,
        \\> temp = :int
        \\> a = :temp (0 - 5)
        \\> b = :temp 3
        \\> [(abs a) (min a b) (max a b)]
        \\[5 -5 3]
    );
}

test "chart lowers cleanly over nominal table types" {
    try helpers.expectRender(
        \\> row = :|Month = string Sales = int|
        \\> data = :row |Month Sales| Jan 10 Feb 20
        \\> show (data |> chart.bar)
    ,
        \\> row = :|Month = string Sales = int|
        \\> data = :row |Month Sales| Jan 10 Feb 20
        \\> show (data |> chart.bar)
        \\"[chart]"
    );
}
