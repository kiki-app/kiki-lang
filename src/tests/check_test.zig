//! Checker regression tests covering type inference, effects, patterns, projections,
//! queries, and table literal validation.

const std = @import("std");
const workspace_mod = @import("../workspace/workspace.zig");
const helpers = @import("helpers.zig");
const diagnostic = @import("../compiler/diagnostic.zig");
const cell_mod = @import("../compiler/cell.zig");

const Workspace = workspace_mod.Workspace;

fn expectDiag(source_text: []const u8, expected: diagnostic.Code) !void {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const src = try helpers.addTestSource(&workspace, source_text);
    var artifact = try helpers.updateAndRun(&workspace, &src);
    defer artifact.deinit(workspace.allocator);
    try std.testing.expect(helpers.hasDiagnostic(&artifact, expected));
}

test "forward binding resolution isolates caller lexical scope" {
    try helpers.expectRender(
        \\> f = fn x -> g x
        \\> g = fn y -> y + 1
        \\> f 41
    ,
        \\> f = fn x -> g x
        \\> g = fn y -> y + 1
        \\> f 41
        \\42
    );
}

test "forward binding cannot observe caller local variable" {
    try expectDiag(
        \\> f = fn x -> g
        \\> g = x + 1
        \\> f 1
    , .unknown_name);
}

test "cyclic named type aliases are rejected" {
    try expectDiag(
        \\> A = :A
        \\> x = :A 1
    , .cyclic_binding);

    try expectDiag(
        \\> A = :B
        \\> B = :A
        \\> x = :A 1
    , .cyclic_binding);
}

test "internal effects cannot be handled" {
    try expectDiag(
        \\> handle !list-files _ -> 0
        \\  1
    , .internal_effect);
    try expectDiag(
        \\> handle !host-table _ -> 0
        \\  1
    , .internal_effect);
}

test "return cannot escape a handle body or task thunk" {
    try expectDiag(
        \\> f = fn x ->
        \\    handle !oops _ -> return x
        \\    !oops 1
    , .return_outside_function);
    try expectDiag(
        \\> f = fn x -> task (return x)
    , .return_outside_function);
}

test "row tails in type annotations must be unconstrained type variables" {
    try expectDiag("> x = :{a = int | int}", .invalid_row_tail);
    try expectDiag("> x = :{a = int | num}", .invalid_row_tail);
    try expectDiag("> x = :{a = int | state}", .invalid_row_tail);
}

test "effectful function type annotations unify with inferred effectful functions" {
    try helpers.expectRender(
        \\> apply-eff = fn :(fn int -> int !bump) f x -> f x
        \\> inc = fn :int n -> !bump n + 1
        \\> handle !bump n -> resume n
        \\  apply-eff inc 41
    ,
        \\> apply-eff = fn :(fn int -> int !bump) f x -> f x
        \\> inc = fn :int n -> !bump n + 1
        \\> handle !bump n -> resume n
        \\  apply-eff inc 41
        \\42
    );
}

test "list pattern rejects non-binder tails" {
    try expectDiag(
        \\> f = fn [x | 1] -> x
        \\      fn _ -> 0
    , .not_a_pattern);
}

test "record pattern rejects duplicate fields" {
    try expectDiag(
        \\> f = fn {a = x a = y} -> x + y
    , .duplicate_field);
}

test "if with null and view arms joins to optional view" {
    try helpers.expectRender(
        \\> f = fn b -> if b -> null else -> ~ hi
        \\> type-of f
    ,
        \\> f = fn b -> if b -> null else -> ~ hi
        \\> type-of f
        \\:(fn bool -> view?)
    );
}

test "unhygienic decorator referencing parameter in choice options does not crash" {
    try helpers.expectRender(
        \\> dyn = fn x -> x |> choice [x]
        \\> dyn "a"
    ,
        \\> dyn = fn x -> x |> choice [x]
        \\> dyn "a"
        \\"a"
    );
}

test "extend rejects replacing the same column twice" {
    try expectDiag(
        \\> t = |A B| 1 2
        \\> t |> extend A = (A + 1) A = (A + 2)
    , .duplicate_field);
}

test "query kernels reject list and record keys at check time" {
    try expectDiag(
        \\> t = |Tags V| ["a"] 1 ["b"] 2
        \\> t |> sort Tags
    , .sort_key_not_orderable);
    try expectDiag(
        \\> t = |Tags V| ["a"] 1 ["b"] 2
        \\> t |> group Tags n = count
    , .unsupported_query);
    try expectDiag(
        \\> t = |Tags V| ["a"] 1 ["b"] 2
        \\> t |> aggregate min Tags
    , .type_mismatch);
    try expectDiag(
        \\> t = |Tags V| ["a"] 1 ["b"] 2
        \\> t |> flatten
    , .unsupported_query);
}

test "polymorphic avg stays sound for float and decimal tables" {
    try helpers.expectRender(
        \\> mean = fn t -> t |> aggregate avg X
        \\> mean (|X| 1e0 2e0)
        \\> mean (|X| 1.0 2.0)
    ,
        \\> mean = fn t -> t |> aggregate avg X
        \\> mean (|X| 1e0 2e0)
        \\1.5
        \\> mean (|X| 1.0 2.0)
        \\1.5
    );
}

test "table discarded row does not poison unannotated column type" {
    try helpers.expectRender(
        \\> t = |A :int B|
        \\       1 "bad"
        \\       "ok" 2
        \\> t |> select A B
    ,
        \\> t = |A :int B|
        \\       1 "bad"
        \\       "ok" 2
        \\warning table row set aside: a cell does not match its column: :int vs :string
        \\> t |> select A B
        \\A  B
        \\ok 2
    );
}

test "string column stays string when later cells mix int and decimal" {
    try helpers.expectRender(
        \\> codes = |Code| "A1" "B2" 1 2.5
        \\> type-of codes
        \\> codes.Code
    ,
        \\> codes = |Code| "A1" "B2" 1 2.5
        \\> type-of codes
        \\:|Code = string|
        \\> codes.Code
        \\["A1" "B2" "1" "2.5"]
    );
}

test "nested string list stays list of string lists rather than collapsing to view" {
    try helpers.expectRender(
        \\> type-of [["a" "b"] ["c"]]
    ,
        \\> type-of [["a" "b"] ["c"]]
        \\:[[string]]
    );
}

test "optional list widens int elements to decimal" {
    try helpers.expectRender(
        \\> xs = [(:int 1) 2.5 null]
        \\> type-of xs
    ,
        \\> xs = [(:int 1) 2.5 null]
        \\> type-of xs
        \\:[decimal?]
    );
}

test "return and resume cannot escape into query row closures" {
    try expectDiag(
        \\> f = fn t -> t |> filter (if A > 1 -> return t else -> true)
        \\> f (|A| 1 2)
    , .return_outside_function);

    try expectDiag(
        \\> t = |A| 1 2
        \\> handle !ask _ -> t |> filter (resume true)
        \\> perform !ask 0
    , .invalid_resume);
}

test "empty keyed table defaults columns to string before registering insert facts" {
    try helpers.expectRender(
        \\> items = |@key Id Name|
        \\> act = table.insert items [{ Name = "widget" }]
        \\> type-of act
    ,
        \\> items = |@key Id Name|
        \\> act = table.insert items [{ Name = "widget" }]
        \\> type-of act
        \\:(task void)
    );
}

test "div-by-zero is abort-only across numeric and temporal divisions" {
    try expectDiag(
        \\> handle !div-by-zero -> resume 0
        \\  1 / 0
    , .abort_only_effect);

    try helpers.expectRender(
        \\> mixed = fn :int d ->
        \\    handle !div-by-zero -> -1
        \\    a = 10 / d
        \\    b = (:float 1.0) / (:float d)
        \\    c = 5 % d
        \\    c
        \\> mixed 0
        \\> handle !div-by-zero -> -1
        \\  (:float 1.0) / (:float 0.0)
        \\> handle !div-by-zero -> 0s
        \\  (2h) / 0
    ,
        \\> mixed = fn :int d ->
        \\    handle !div-by-zero -> -1
        \\    a = 10 / d
        \\    b = (:float 1.0) / (:float d)
        \\    c = 5 % d
        \\    c
        \\> mixed 0
        \\-1
        \\> handle !div-by-zero -> -1
        \\  (:float 1.0) / (:float 0.0)
        \\-1.0
        \\> handle !div-by-zero -> 0s
        \\  (2h) / 0
        \\0s
    );
}

test "pattern matrix checks nested, multi-column, bool, and list spine exhaustiveness" {
    try helpers.expectRender(
        \\> bool-fn = fn true -> 1 fn false -> 0
        \\> list-spine = fn [] -> 0 fn [x] -> x fn [x y | _] -> x + y
        \\> nested-rec = fn {a = true b = true} -> 1 fn {a = true b = false} -> 2 fn {a = false} -> 3
        \\> nested-var = fn 'red true -> 1 fn 'red false -> 2 fn 'blue _ -> 3
        \\> multi-col = fn true 'red -> 1 fn false 'red -> 2 fn _ 'blue -> 3
        \\> variant-grid = fn 'red 'a -> 1 fn 'red 'b -> 2 fn 'blue 'a -> 3 fn 'blue 'b -> 4
        \\> bool-fn true
        \\> list-spine [3 4 5]
        \\> nested-rec {a = true b = false}
        \\> nested-var ('red false)
        \\> multi-col false 'red
        \\> variant-grid 'blue 'b
    ,
        \\> bool-fn = fn true -> 1 fn false -> 0
        \\> list-spine = fn [] -> 0 fn [x] -> x fn [x y | _] -> x + y
        \\> nested-rec = fn {a = true b = true} -> 1 fn {a = true b = false} -> 2 fn {a = false} -> 3
        \\> nested-var = fn 'red true -> 1 fn 'red false -> 2 fn 'blue _ -> 3
        \\> multi-col = fn true 'red -> 1 fn false 'red -> 2 fn _ 'blue -> 3
        \\> variant-grid = fn 'red 'a -> 1 fn 'red 'b -> 2 fn 'blue 'a -> 3 fn 'blue 'b -> 4
        \\> bool-fn true
        \\1
        \\> list-spine [3 4 5]
        \\7
        \\> nested-rec {a = true b = false}
        \\2
        \\> nested-var ('red false)
        \\2
        \\> multi-col false 'red
        \\2
        \\> variant-grid 'blue 'b
        \\4
    );

    // Missing single-element list `[x]`
    try expectDiag(
        \\> gap = fn [] -> 0 fn [x y | _] -> x
    , .match_not_exhaustive);

    // Missing `('blue, 'b)` cell in multi-column variant grid
    try expectDiag(
        \\> gap = fn 'red 'a -> 1 fn 'red 'b -> 2 fn 'blue 'a -> 3
    , .match_not_exhaustive);

    // Missing `{a = true b = false}` in nested record
    try expectDiag(
        \\> gap = fn {a = true b = true} -> 1 fn {a = false} -> 2
    , .match_not_exhaustive);
}

test "pattern matrix warns on redundant clauses without blocking guards" {
    // Redundant literal clause after catch-all emits a warning, not an error.
    {
        var workspace = try Workspace.initOwned(std.testing.allocator);
        defer workspace.deinit();
        const src = try helpers.addTestSource(&workspace,
            \\> f = fn _ -> 0 fn 1 -> 1
            \\> f 1
        );
        var artifact = try helpers.updateAndRun(&workspace, &src);
        defer artifact.deinit(workspace.allocator);
        var found_warning = false;
        for (artifact.check.?.diagnostics.items) |d| {
            if (d.code == .match_redundant_clause) {
                try std.testing.expectEqual(diagnostic.Severity.warning, d.severity);
                found_warning = true;
            }
        }
        try std.testing.expect(found_warning);
    }

    // A guarded clause never makes a subsequent catch-all redundant.
    {
        var workspace = try Workspace.initOwned(std.testing.allocator);
        defer workspace.deinit();
        const src = try helpers.addTestSource(&workspace,
            \\> g = fn :int n if n > 0 -> 1 fn _ -> 0
            \\> g 5
        );
        var artifact = try helpers.updateAndRun(&workspace, &src);
        defer artifact.deinit(workspace.allocator);
        try std.testing.expect(!helpers.hasDiagnostic(&artifact, .match_redundant_clause));
    }
}

test "unused effect handler warns with typo suggestions and skips polymorphic callbacks" {
    // Typo on a state effect warns and suggests the performed effect name.
    {
        var workspace = try Workspace.initOwned(std.testing.allocator);
        defer workspace.deinit();
        const src = try helpers.addTestSource(&workspace,
            \\> growth = state 1.2
            \\> handle !grwoth cur -> resume 2.0
            \\  100.0 * growth
        );
        var artifact = try helpers.updateAndRun(&workspace, &src);
        defer artifact.deinit(workspace.allocator);
        var found = false;
        for (artifact.check.?.diagnostics.items) |d| {
            if (d.code == .unused_effect_handler) {
                try std.testing.expectEqual(diagnostic.Severity.warning, d.severity);
                try std.testing.expect(d.args == .symbol_hint);
                try std.testing.expectEqualStrings("grwoth", workspace.symbols.name(d.args.symbol_hint.symbol));
                try std.testing.expectEqualStrings("growth", workspace.types.name(d.args.symbol_hint.suggestion));
                found = true;
            }
        }
        try std.testing.expect(found);
    }

    // Handling an effect over a pure expression warns without a bogus suggestion.
    {
        var workspace = try Workspace.initOwned(std.testing.allocator);
        defer workspace.deinit();
        const src = try helpers.addTestSource(&workspace,
            \\> handle !ask -> resume 1
            \\  1 + 2
        );
        var artifact = try helpers.updateAndRun(&workspace, &src);
        defer artifact.deinit(workspace.allocator);
        var found = false;
        for (artifact.check.?.diagnostics.items) |d| {
            if (d.code == .unused_effect_handler) {
                try std.testing.expectEqual(diagnostic.Severity.warning, d.severity);
                try std.testing.expect(d.args == .symbol);
                found = true;
            }
        }
        try std.testing.expect(found);
    }

    // A matching state or higher-order handler must not warn.
    {
        var workspace = try Workspace.initOwned(std.testing.allocator);
        defer workspace.deinit();
        const src = try helpers.addTestSource(&workspace,
            \\> growth = state 1.2
            \\> handle !growth cur -> resume 2.0
            \\  100.0 * growth
            \\> handle-ask = fn f x ->
            \\    handle !ask n -> resume (n + 10)
            \\    f x
            \\> handle-ask (fn n -> !ask n) 5
        );
        var artifact = try helpers.updateAndRun(&workspace, &src);
        defer artifact.deinit(workspace.allocator);
        try std.testing.expect(!helpers.hasDiagnostic(&artifact, .unused_effect_handler));
    }
}

test "annotated polymorphic functions generalize across call sites" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const src = try helpers.addTestSource(&workspace,
        \\> double = :(fn num -> num) (fn x -> x + x)
        \\> double 2 => 4
        \\> double 1.5 => 3.0
    );
    var artifact = try helpers.updateAndRun(&workspace, &src);
    defer artifact.deinit(workspace.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
}

test "equatable constraint propagates through open row tails and compound named_app args" {
    // Open record unified with equality cannot later acquire a non-equatable field.
    try expectDiag(
        \\> eq-a = fn r -> r == r and r.a == 1
        \\> eq-a {a = 1 f = (fn x -> x)}
    , .type_mismatch);

    // Parameterized nominal wrapping another nominal with a compound arg propagates eq.
    try expectDiag(
        \\> box = :(type a -> {val = a})
        \\> wrap = :(type a -> (box [a]))
        \\> same = fn x y -> x == y
        \\> w = :(wrap (fn int -> int)) (:(box [(fn int -> int)]) {val = [(fn :int x -> x)]})
        \\> same w w
    , .type_mismatch);
}

test "post-zonk body_hash tracks extra payloads and ignores unrelated earlier defs" {
    const bodyHashOf = struct {
        fn get(source: []const u8) !u64 {
            var workspace = try Workspace.initOwned(std.testing.allocator);
            defer workspace.deinit();
            const src = try helpers.addTestSource(&workspace, source);
            var artifact = try helpers.updateAndRun(&workspace, &src);
            defer artifact.deinit(workspace.allocator);
            const sym_id = try workspace.symbols.intern("f");
            for (artifact.check.?.defs.items) |def| {
                if (def.symbol == sym_id) return def.body_hash;
            }
            return error.TestUnexpectedResult;
        }
    }.get;

    const base = try bodyHashOf(
        \\> helper = fn x -> x + 1
        \\> export f = fn x -> helper x
    );
    // Adding an unrelated definition before `f` must not alter `f`'s semantic body_hash.
    const with_unrelated = try bodyHashOf(
        \\> unrelated = 123
        \\> helper = fn x -> x + 1
        \\> export f = fn x -> helper x
    );
    try std.testing.expectEqual(base, with_unrelated);

    // Changing a private helper's body must change `f`'s body_hash.
    const changed_helper = try bodyHashOf(
        \\> helper = fn x -> x + 2
        \\> export f = fn x -> helper x
    );
    try std.testing.expect(base != changed_helper);

    // Changing an argument inside `apply`'s extra payload must change `f`'s body_hash.
    const call_a = try bodyHashOf(
        \\> g = fn a b -> a + b
        \\> export f = fn x -> g x 1
    );
    const call_b = try bodyHashOf(
        \\> g = fn a b -> a + b
        \\> export f = fn x -> g x 2
    );
    try std.testing.expect(call_a != call_b);
}

test "nominal type parameter headers and typed nominal patterns validate cleanly" {
    // Unknown non-type-var name in shorthand nominal binding is rejected.
    try expectDiag("> box = :{val = foo}", .unknown_type);
    // Unbound type variable inside an explicit type lambda is rejected.
    try expectDiag("> pair = :(type a -> {first = a second = b})", .unknown_type);
    // Duplicate parameter name in a type lambda is rejected.
    try expectDiag("> bad = :(type a a -> {first = a second = a})", .duplicate_definition);
    // Primitive name in a type lambda parameter list is rejected.
    try expectDiag("> bad = :(type int -> {val = int})", .not_a_type);
    // Standalone type lambda outside a nominal binding is rejected.
    try expectDiag("> :(type a -> a)", .not_a_type);
    // Typed nominal variant pattern checks exhaustiveness against the nominal's closed arms.
    try expectDiag(
        \\> shape = :(one-of circle = decimal square = int)
        \\> f = fn :shape ('circle r) -> r
    , .match_not_exhaustive);
}

test "a row that does not fit is a warning and the table still compiles" {
    const source =
        \\> t = |Name Age|
        \\       Alice 30
        \\       Bob
        \\       Cara "forty"
        \\       Dan 22
    ;
    var ws = try Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const file = try ws.repo.createFile("fit.ki", 0o100644);
    try file.insert(0, source);
    const src = file.asConst();
    var artifact = try ws.compileSource(&src);
    defer artifact.deinit(std.testing.allocator);

    var arity: usize = 0;
    var type_misfit: usize = 0;
    for (artifact.check.?.diagnostics.items) |item| {
        try std.testing.expectEqual(diagnostic.Severity.warning, item.severity);
        const range = (try diagnostic.resolveRange(item.location, &src, &artifact.parse.tree)) orelse return error.TestFailed;
        switch (item.code) {
            .table_row_arity_mismatch => {
                arity += 1;
                try std.testing.expectEqual(@as(u32, @intCast(std.mem.find(u8, source, "Bob").?)), range.start);
            },
            .table_row_type_mismatch => {
                type_misfit += 1;
                try std.testing.expectEqual(@as(u32, @intCast(std.mem.find(u8, source, "\"forty\"").?)), range.start);
            },
            else => return error.TestFailed,
        }
    }
    try std.testing.expectEqual(@as(usize, 1), arity);
    try std.testing.expectEqual(@as(usize, 1), type_misfit);
    // The definition keeps its two valid rows.
    for (artifact.cells.items) |cell| {
        if (cell.name == 0) continue;
        try std.testing.expectEqual(cell_mod.CellStatus.ok, cell.status);
    }
}

test "malformed multiline table rows have independent row diagnostics" {
    const source =
        \\> t = |a b|
        \\       1
        \\       2
        \\       3 4
    ;
    var ws = try Workspace.initOwned(std.testing.allocator);
    defer ws.deinit();

    const file = try ws.repo.createFile("rows.ki", 0o100644);
    try file.insert(0, source);
    const src = file.asConst();
    var artifact = try ws.compileSource(&src);
    defer artifact.deinit(std.testing.allocator);

    const diagnostics = artifact.check.?.diagnostics.items;
    var starts: [2]u32 = undefined;
    var count: usize = 0;
    for (diagnostics) |item| {
        if (item.code != .table_row_arity_mismatch) continue;
        try std.testing.expect(count < starts.len);
        const range = (try diagnostic.resolveRange(item.location, &src, &artifact.parse.tree)) orelse return error.TestFailed;
        starts[count] = range.start;
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(u32, @intCast(std.mem.find(u8, source, "       1").? + 7)), starts[0]);
    try std.testing.expectEqual(@as(u32, @intCast(std.mem.find(u8, source, "       2").? + 7)), starts[1]);
}
