//! Regression tests for SSA transformation passes and bytecode emission:
//! `inline`, `present`, `blend`, `relational`, `optimize`, `emit`, and `asm` round-tripping.

const std = @import("std");
const workspace_mod = @import("../workspace/workspace.zig");
const helpers = @import("helpers.zig");
const diagnostic = @import("../compiler/diagnostic.zig");
const asm_mod = @import("../runtime/asm.zig");
const bytecode = @import("../runtime/bytecode.zig");

const Workspace = workspace_mod.Workspace;

fn expectDiag(source_text: []const u8, expected: diagnostic.Code) !void {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const src = try helpers.addTestSource(&workspace, source_text);
    var artifact = try helpers.updateAndRun(&workspace, &src);
    defer artifact.deinit(workspace.allocator);
    try std.testing.expect(helpers.hasDiagnostic(&artifact, expected));
}

test "blend does not speculate partial list indexing on empty list" {
    try helpers.expectRender(
        \\> first-of = fn [x | _] -> x fn [] -> 0
        \\> first-of [42 43]
        \\> first-of []
    ,
        \\> first-of = fn [x | _] -> x fn [] -> 0
        \\> first-of [42 43]
        \\42
        \\> first-of []
        \\0
    );
}

test "blend does not speculate failing natives on untaken branches" {
    try helpers.expectRender(
        \\> safe-repeat = fn n -> if n > 10 -> "" else -> string.repeat "ab" n
        \\> safe-repeat 6000000
        \\> safe-repeat 3
    ,
        \\> safe-repeat = fn n -> if n > 10 -> "" else -> string.repeat "ab" n
        \\> safe-repeat 6000000
        \\""
        \\> safe-repeat 3
        \\"ababab"
    );
}

test "optimize DCE preserves unused raising natives and division effects" {
    try helpers.expectRender(
        \\> handle !parse-error e -> "caught"
        \\  x = parse.int "bad"
        \\  "ok"
        \\> handle !div-by-zero e -> -1
        \\  x = 1 / 0
        \\  0
    ,
        \\> handle !parse-error e -> "caught"
        \\  x = parse.int "bad"
        \\  "ok"
        \\"caught"
        \\> handle !div-by-zero e -> -1
        \\  x = 1 / 0
        \\  0
        \\-1
    );
}

test "optimize CSE does not collapse resumable user effects" {
    try helpers.expectRender(
        \\> handle !tick ->
        \\    r = resume 10
        \\    r + 1
        \\  a = !tick
        \\  b = !tick
        \\  a + b
    ,
        \\> handle !tick ->
        \\    r = resume 10
        \\    r + 1
        \\  a = !tick
        \\  b = !tick
        \\  a + b
        \\22
    );
}

test "inline handles higher-order mutual recursion without code blowup" {
    try helpers.expectRender(
        \\> apply = fn h x -> h x
        \\> is-even = fn n -> if n == 0 -> true else -> apply is-odd (n - 1)
        \\> is-odd = fn n -> if n == 0 -> false else -> is-even (n - 1)
        \\> is-even 6
    ,
        \\> apply = fn h x -> h x
        \\> is-even = fn n -> if n == 0 -> true else -> apply is-odd (n - 1)
        \\> is-odd = fn n -> if n == 0 -> false else -> is-even (n - 1)
        \\> is-even 6
        \\true
    );
}

test "inline does not bypass failure in a slot-linked closure producer" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const src = try helpers.addTestSource(&workspace,
        \\> k = 1 + 1
        \\> mk = fn :int _ ->
        \\    boom = 1 / 0
        \\    fn :int x -> x + k
        \\> bad = mk 0
        \\> bad 5
    );
    var artifact = try helpers.updateAndRun(&workspace, &src);
    defer artifact.deinit(workspace.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    // `bad` (cell 2) fails with div-by-zero, so `bad 5` (cell 3) must not bypass it and succeed.
    try std.testing.expect(workspace.cellFailure(artifact.cells.items[2].id) != null);
    try std.testing.expect(workspace.cellValue(artifact.cells.items[3].id) == null);
}

test "present handles deeply nested face descriptors and preserves chained arithmetic formats" {
    try helpers.expectRender(
        \\> usd = format.money "USD"
        \\> deep = 1 |> plain |> plain |> plain |> plain |> plain |> plain |> plain |> plain |> usd
        \\> ~ [\(deep)]
        \\> total = (10 |> usd) + (5 |> usd)
        \\> grand = total + (2 |> usd)
        \\> ~ [\(grand)]
    ,
        \\> usd = format.money "USD"
        \\> deep = 1 |> plain |> plain |> plain |> plain |> plain |> plain |> plain |> plain |> usd
        \\> ~ [\(deep)]
        \\[$1.00]
        \\> total = (10 |> usd) + (5 |> usd)
        \\> grand = total + (2 |> usd)
        \\> ~ [\(grand)]
        \\[$17.00]
    );
}

test "present strips seat label across runtime-presented slot reads" {
    const doc =
        \\> usd = format.money "USD"
        \\> t = |Amt| 10 20 |> select Amt = (Amt |> usd)
        \\> x = (t |> aggregate sum Amt) |> table.label "Sum"
        \\> y = x
        \\> ~ [\(y)]
    ;
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const src = try helpers.addTestSource(&workspace, doc);
    var artifact = try helpers.updateAndRun(&workspace, &src);
    defer artifact.deinit(workspace.allocator);
    try helpers.expectRender(doc,
        \\> usd = format.money "USD"
        \\> t = |Amt| 10 20 |> select Amt = (Amt |> usd)
        \\> x = (t |> aggregate sum Amt) |> table.label "Sum"
        \\> y = x
        \\> ~ [\(y)]
        \\[$30.00]
    );
    const y_cell = artifact.cells.items[3];
    const fmt = artifact.check.?.formats.cellFormat(y_cell.id.atom);
    try std.testing.expect(fmt != 0);
    const bytes = workspace.symbols.name(fmt);
    const pres = @import("kiki_presentation").spec(bytes);
    try std.testing.expectEqual(@import("kiki_presentation").Format.money, pres.format);
    try std.testing.expectEqualStrings("", @import("kiki_presentation").labelPayload(bytes));
}

test "format_flow joins value formats statically across conditional branches" {
    try helpers.expectRender(
        \\> usd = format.money "USD"
        \\> t = |Amt| 10 20 |> select Amt = (Amt |> usd)
        \\> a = if true -> (t |> aggregate sum Amt) else -> 0
        \\> b = if false -> (t |> aggregate sum Amt) else -> 0
        \\> c = if false -> (t |> aggregate sum Amt) else -> (5 |> usd)
        \\> d = if true -> t.0.Amt else -> 0
        \\> ~ [\(a) | \(b) | \(c) | \(d)]
    ,
        \\> usd = format.money "USD"
        \\> t = |Amt| 10 20 |> select Amt = (Amt |> usd)
        \\> a = if true -> (t |> aggregate sum Amt) else -> 0
        \\> b = if false -> (t |> aggregate sum Amt) else -> 0
        \\> c = if false -> (t |> aggregate sum Amt) else -> (5 |> usd)
        \\> d = if true -> t.0.Amt else -> 0
        \\> ~ [\(a) | \(b) | \(c) | \(d)]
        \\[$30.00 | $0.00 | $5.00 | $10.00]
    );
}

test "relational preserves mid-chain sibling queries inside a single scope" {
    try helpers.expectRender(
        \\> a = |X Z| 1 10 2 50
        \\> b = |Y W| 1 20 0 100
        \\> run = fn n ->
        \\    t1 = a |> filter X > n
        \\    t2 = b |> filter Y > n
        \\    t1 |> filter Z > (t2 |> aggregate sum W) |> aggregate count
        \\> run 0
    ,
        \\> a = |X Z| 1 10 2 50
        \\> b = |Y W| 1 20 0 100
        \\> run = fn n ->
        \\    t1 = a |> filter X > n
        \\    t2 = b |> filter Y > n
        \\    t1 |> filter Z > (t2 |> aggregate sum W) |> aggregate count
        \\> run 0
        \\1
    );
}

test "relational handles list-of-records field access and list of optionals" {
    try helpers.expectRender(
        \\> xs = [{a = 10 ok = true} {a = 20 ok = false} {a = 30 ok = true}]
        \\> xs |> filter $.ok |> map $.a
        \\> xs |> aggregate sum $.a
        \\> opts = [1 null 1 2]
        \\> opts |> filter ($ == 1) |> aggregate count
    ,
        \\> xs = [{a = 10 ok = true} {a = 20 ok = false} {a = 30 ok = true}]
        \\> xs |> filter $.ok |> map $.a
        \\[10 30]
        \\> xs |> aggregate sum $.a
        \\60
        \\> opts = [1 null 1 2]
        \\> opts |> filter ($ == 1) |> aggregate count
        \\2
    );
}

test "relational supports computed string keys in sort" {
    try helpers.expectRender(
        \\> t = |Name Val| b 1 A 2 c 3
        \\> t |> sort (string.to-lower Name) |> map Name
    ,
        \\> t = |Name Val| b 1 A 2 c 3
        \\> t |> sort (string.to-lower Name) |> map Name
        \\["A" "b" "c"]
    );
}

test "relational resolves nested table column in canonical slot order" {
    try helpers.expectRender(
        \\> t = |Orders Name| (|N| 1 2) alpha (|N| 3) beta
        \\> t |> select Len = (string.length Name) Count = (Orders |> aggregate count)
    ,
        \\> t = |Orders Name| (|N| 1 2) alpha (|N| 3) beta
        \\> t |> select Len = (string.length Name) Count = (Orders |> aggregate count)
        \\Len Count
        \\  5     2
        \\  4     1
    );
}

test "relational open-row aggregate count evaluates operand instead of total row count" {
    try helpers.expectRender(
        \\> count-pos = fn t -> t |> aggregate count (X > 0)
        \\> count-pos (|X Y| -1 a 2 b 5 c)
    ,
        \\> count-pos = fn t -> t |> aggregate count (X > 0)
        \\> count-pos (|X Y| -1 a 2 b 5 c)
        \\2
    );
}

test "u16 registers run wide derived table with >255 live registers cleanly" {
    var src_buf: std.ArrayList(u8) = .empty;
    defer src_buf.deinit(std.testing.allocator);
    try src_buf.appendSlice(std.testing.allocator, "> t = |");
    for (0..60) |i| {
        if (i > 0) try src_buf.append(std.testing.allocator, ' ');
        var name_buf: [8]u8 = undefined;
        try src_buf.appendSlice(std.testing.allocator, std.fmt.bufPrint(&name_buf, "C{d}", .{i}) catch unreachable);
    }
    try src_buf.appendSlice(std.testing.allocator, "|");
    for (0..60) |_| try src_buf.appendSlice(std.testing.allocator, " 1");
    try src_buf.appendSlice(std.testing.allocator, "\n> ");
    for (0..80) |i| {
        var line_buf: [32]u8 = undefined;
        try src_buf.appendSlice(std.testing.allocator, std.fmt.bufPrint(&line_buf, "x{d} = {d} + t.0.C0\n  ", .{ i, i }) catch unreachable);
    }
    try src_buf.appendSlice(std.testing.allocator, "u = t |> filter C0 > 0\n  u.0.C0");
    for (0..80) |i| {
        var term_buf: [16]u8 = undefined;
        try src_buf.appendSlice(std.testing.allocator, std.fmt.bufPrint(&term_buf, " + x{d}", .{i}) catch unreachable);
    }
    try src_buf.append(std.testing.allocator, '\n');

    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const src = try helpers.addTestSource(&workspace, src_buf.items);
    var artifact = try helpers.updateAndRun(&workspace, &src);
    defer artifact.deinit(workspace.allocator);
    try std.testing.expect(!helpers.hasDiagnostic(&artifact, .cell_too_large));
    const proto = workspace.runtime.scheduler.cellProto(@bitCast(artifact.cells.items[1].id)).?;
    try std.testing.expect(proto.max_registers > 255);
    // u.0.C0 (= 1) + sum_{i=0..79} (i + 1) = 1 + 3240 = 3241
    try std.testing.expectEqual(@as(?u64, 3241), workspace.runtime.scheduler.value(@bitCast(artifact.cells.items[1].id)));
}

test "asm disassembles and re-assembles compiler-emitted prototype cleanly" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    const src = try helpers.addTestSource(&workspace,
        \\> f = fn x -> if x > 0 -> x + 1 else -> x - 1
        \\> f 5
    );
    var artifact = try helpers.updateAndRun(&workspace, &src);
    defer artifact.deinit(workspace.allocator);
    const proto = workspace.runtime.scheduler.cellProto(@bitCast(artifact.cells.items[1].id)).?;

    var dis: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer dis.deinit();
    try asm_mod.disassemble(&dis.writer, proto);
    const round_trip = try asm_mod.assemble(std.testing.allocator, dis.written());
    defer bytecode.Prototype.freeSlice(std.testing.allocator, round_trip);
    try std.testing.expectEqual(@as(usize, 1), round_trip.len);
    try std.testing.expectEqual(proto.code.len, round_trip[0].code.len);
}

test "SSA TypeId distinguishes payload variants from optionals and types string select in queries" {
    try helpers.expectRender(
        \\> Tag = :(one-of small = int big = int)
        \\> t = |N| 1 20 5
        \\> t |> select N Label = (if N > 10 -> "high" else -> "low") Bucket = (:Tag (if N > 10 -> 'big N else -> 'small N))
    ,
        \\> Tag = :(one-of small = int big = int)
        \\> t = |N| 1 20 5
        \\> t |> select N Label = (if N > 10 -> "high" else -> "low") Bucket = (:Tag (if N > 10 -> 'big N else -> 'small N))
        \\ N Label Bucket
        \\ 1 low   'small 1
        \\20 high  'big 20
        \\ 5 low   'small 5
    );
}

test "descriptor-backed relational ops handle wide tables (35 cols) and >16 descending sort keys" {
    const allocator = std.testing.allocator;

    // 35-column derived table exercises descriptor-backed ops beyond the 8-bit register window.
    var wide_buf: std.ArrayList(u8) = .empty;
    defer wide_buf.deinit(allocator);
    try wide_buf.appendSlice(allocator, "> t = |");
    for (0..35) |i| {
        if (i > 0) try wide_buf.append(allocator, ' ');
        var name_buf: [8]u8 = undefined;
        try wide_buf.appendSlice(allocator, std.fmt.bufPrint(&name_buf, "C{d}", .{i}) catch unreachable);
    }
    try wide_buf.appendSlice(allocator, "|");
    for (0..35) |_| try wide_buf.appendSlice(allocator, " 1");
    for (0..35) |_| try wide_buf.appendSlice(allocator, " 2");
    try wide_buf.appendSlice(allocator, "\n> t |> filter C0 > 1 |> aggregate count\n");

    {
        var workspace = try Workspace.initOwned(allocator);
        defer workspace.deinit();
        const src = try helpers.addTestSource(&workspace, wide_buf.items);
        var artifact = try helpers.updateAndRun(&workspace, &src);
        defer artifact.deinit(workspace.allocator);
        try std.testing.expect(!helpers.hasDiagnostic(&artifact, .cell_too_large));
        try std.testing.expectEqual(@as(?u64, 1), workspace.runtime.scheduler.value(@bitCast(artifact.cells.items[1].id)));
    }

    // 20-key sort with keys #18 and #19 descending (bits 18..19 of u64 descending mask).
    var sort_buf: std.ArrayList(u8) = .empty;
    defer sort_buf.deinit(allocator);
    try sort_buf.appendSlice(allocator, "> t = |");
    for (0..20) |i| {
        if (i > 0) try sort_buf.append(allocator, ' ');
        var name_buf: [8]u8 = undefined;
        try sort_buf.appendSlice(allocator, std.fmt.bufPrint(&name_buf, "C{d}", .{i}) catch unreachable);
    }
    try sort_buf.appendSlice(allocator, "|");
    // Row 0: C0..C17 = 1, C18 = 10, C19 = 1
    for (0..18) |_| try sort_buf.appendSlice(allocator, " 1");
    try sort_buf.appendSlice(allocator, " 10 1");
    // Row 1: C0..C17 = 1, C18 = 30, C19 = 2
    for (0..18) |_| try sort_buf.appendSlice(allocator, " 1");
    try sort_buf.appendSlice(allocator, " 30 2");
    // Row 2: C0..C17 = 1, C18 = 20, C19 = 3
    for (0..18) |_| try sort_buf.appendSlice(allocator, " 1");
    try sort_buf.appendSlice(allocator, " 20 3");
    try sort_buf.appendSlice(allocator, "\n> t |> sort");
    for (0..18) |i| {
        var name_buf: [8]u8 = undefined;
        try sort_buf.appendSlice(allocator, std.fmt.bufPrint(&name_buf, " C{d}", .{i}) catch unreachable);
    }
    try sort_buf.appendSlice(allocator, " -C18 -C19 |> select C18\n");

    {
        var workspace = try Workspace.initOwned(allocator);
        defer workspace.deinit();
        const src = try helpers.addTestSource(&workspace, sort_buf.items);
        var artifact = try helpers.updateAndRun(&workspace, &src);
        defer artifact.deinit(workspace.allocator);
        try std.testing.expect(!helpers.hasDiagnostic(&artifact, .cell_too_large));
        const tbl_bits = workspace.runtime.scheduler.value(@bitCast(artifact.cells.items[1].id)).?;
        const tbl = @import("../runtime/object.zig").ptrFromInt(*@import("../runtime/object.zig").Table, tbl_bits);
        const col = tbl.col(0).data;
        try std.testing.expectEqual(@as(i64, 30), @import("../runtime/object.zig").seqResolve(col, 0).get(i64));
        try std.testing.expectEqual(@as(i64, 20), @import("../runtime/object.zig").seqResolve(col, 1).get(i64));
        try std.testing.expectEqual(@as(i64, 10), @import("../runtime/object.zig").seqResolve(col, 2).get(i64));
    }
}

test "cyclic linear-scan register allocation handles loops with >300 SSA ops in few registers" {
    const ssa_mod = @import("../ir/ssa.zig");
    const emit_mod = @import("../compiler/emit.zig");
    const symbol_table = @import("../base/symbol_table.zig");
    const type_table = @import("../runtime/type_table.zig");
    const vm_mod = @import("../runtime/vm.zig");
    const allocator = std.testing.allocator;

    var symbols = try symbol_table.Table.init(allocator);
    defer symbols.deinit();
    var types = try type_table.Table.init(allocator);
    defer types.deinit();

    var program = ssa_mod.Program.init(allocator);
    defer program.deinit();

    const fn_id = try program.addFunction(.{ .module = 0, .atom = .{ .event = 1, .offset = 0 } });
    const origin = @import("../base/source.zig").Atom.root;

    // Entry (block 0): outer invariant `limit = 5`, `step = 1`, `zero = 0`, jump loop(zero, zero)
    const limit = try program.addOp(fn_id, .{ .tag = .const_val, .data = 5 }, origin, .int);
    const step = try program.addOp(fn_id, .{ .tag = .const_val, .data = 1 }, origin, .int);
    const zero = try program.addOp(fn_id, .{ .tag = .const_val, .data = 0 }, origin, .int);
    const entry_args = try program.addExtra(fn_id, &.{ zero, zero });
    const entry_jump = try program.addOp(fn_id, .{ .tag = .jump, .b = entry_args, .c = 2, .data = 1 }, origin, .void);

    // Loop header (block 1): (i, acc); branch (i < limit) ? body : exit
    const loop = try program.startBlock(fn_id);
    program.functions.items[fn_id].codes.items[entry_jump].data = loop;
    const i_arg = try program.addArg(fn_id, .int);
    const acc_arg = try program.addArg(fn_id, .int);
    const cond = try program.addOp(fn_id, .{ .tag = .lt, .a = i_arg, .b = limit }, origin, .bool);
    const branch_op = try program.addOp(fn_id, .{ .tag = .branch, .a = cond }, origin, .void);

    // Body (block 2): 300 sequential additions inside a loop while live register width stays small.
    const body = try program.startBlock(fn_id);
    program.functions.items[fn_id].codes.items[branch_op].b = body;
    var cur = acc_arg;
    for (0..300) |_| {
        const one = try program.addOp(fn_id, .{ .tag = .const_val, .data = 1 }, origin, .int);
        cur = try program.addOp(fn_id, .{ .tag = .add, .a = cur, .b = one }, origin, .int);
    }
    const next_i = try program.addOp(fn_id, .{ .tag = .add, .a = i_arg, .b = step }, origin, .int);
    const back_args = try program.addExtra(fn_id, &.{ next_i, cur });
    _ = try program.addOp(fn_id, .{ .tag = .jump, .b = back_args, .c = 2, .data = loop }, origin, .void);

    // Exit (block 3): return acc
    const exit = try program.startBlock(fn_id);
    program.functions.items[fn_id].codes.items[branch_op].c = exit;
    _ = try program.addOp(fn_id, .{ .tag = .ret, .a = acc_arg }, origin, .void);

    try @import("../ir/ssa_verify.zig").verify(&program, allocator);

    var emitted = try emit_mod.run(.{
        .allocator = allocator,
        .module = 0,
        .program = &program,
        .types = &types,
        .symbols = &symbols,
    });
    defer {
        bytecode.Prototype.freeSlice(allocator, emitted.prototypes);
        emitted.diagnostics.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 0), emitted.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 1), emitted.prototypes.len);
    // Live width is tiny (limit, step, i_arg, acc_arg, cur, one -> < 16 regs, not 600+!).
    try std.testing.expect(emitted.prototypes[0].max_registers < 16);

    var vm = vm_mod.VM.init(allocator);
    defer vm.deinit();
    const fiber = try vm_mod.Fiber.init(allocator, emitted.prototypes[0], 1024, 64);
    defer fiber.deinit();
    const status = try vm.resumeFiber(fiber, 100_000);
    // 5 iterations * 300 increments = 1500
    try std.testing.expectEqual(vm_mod.VMStatus{ .completed = 1500 }, status);
}

test "blend folds nested if inside then arm into a single block" {
    const allocator = std.testing.allocator;
    var workspace = try Workspace.initOwned(allocator);
    defer workspace.deinit();
    workspace.record_passes = true;

    const src = try helpers.addTestSource(&workspace,
        \\> T = |A B| 1 10 2 5 0 20
        \\> T |> extend Score = (if A > 0 -> (if B >= 10 -> 100 else -> 50) else -> 0) |> aggregate sum Score
    );
    var artifact = try helpers.updateAndRun(&workspace, &src);
    defer artifact.deinit(workspace.allocator);

    const score_bits = workspace.runtime.scheduler.value(@bitCast(artifact.cells.items[1].id)).?;
    try std.testing.expectEqual(@as(i64, 150), @as(i64, @bitCast(score_bits)));

    // After blending, every surviving function in the optimized program is single-block.
    const opt = artifact.relational.?.at("optimize").?;
    for (opt.functions.items) |*f| {
        try std.testing.expectEqual(@as(usize, 1), f.block_starts.items.len);
    }
}

test "inline prunes unreachable inlined lambdas before kernel and emit" {
    const allocator = std.testing.allocator;
    var workspace = try Workspace.initOwned(allocator);
    defer workspace.deinit();
    workspace.record_passes = true;

    const src = try helpers.addTestSource(&workspace,
        \\> (fn x -> x + 1) 41
    );
    var artifact = try helpers.updateAndRun(&workspace, &src);
    defer artifact.deinit(workspace.allocator);

    const val_bits = workspace.runtime.scheduler.value(@bitCast(artifact.cells.items[0].id)).?;
    try std.testing.expectEqual(@as(i64, 42), @as(i64, @bitCast(val_bits)));

    const lowered = artifact.relational.?.at("lower").?;
    const after_inline = artifact.relational.?.at("inline").?;
    try std.testing.expect(lowered.functions.items.len >= 2);
    try std.testing.expectEqual(@as(usize, 1), after_inline.functions.items.len);
}

test "emit keeps entry parameters in r0..P-1 with zero prologue moves" {
    const allocator = std.testing.allocator;
    var workspace = try Workspace.initOwned(allocator);
    defer workspace.deinit();

    const src = try helpers.addTestSource(&workspace,
        \\> rem = fn a b -> a % b
        \\> rem 47 5
    );
    var job = try workspace.beginCompile(&src);
    errdefer job.deinit();
    while (try job.step()) {}
    var artifact = job.finish();
    defer artifact.deinit(workspace.allocator);

    const cell_proto = artifact.emit.?.prototypes[0];
    try std.testing.expectEqual(@as(usize, 1), cell_proto.children.len);
    const fn_proto = cell_proto.children[0];
    try std.testing.expectEqual(@as(u8, 2), fn_proto.num_params);
    try std.testing.expect(fn_proto.code.len >= 2);
    try std.testing.expectEqual(bytecode.Code.Tag.@"mod-int", fn_proto.code[0].tag);
    try std.testing.expectEqual(@as(u8, 0), fn_proto.code[0].b);
    try std.testing.expectEqual(@as(u8, 1), fn_proto.code[0].c);

    try workspace.apply(&artifact);
    _ = try workspace.run(100_000);
    const val_bits = workspace.runtime.scheduler.value(@bitCast(artifact.cells.items[1].id)).?;
    try std.testing.expectEqual(@as(i64, 2), @as(i64, @bitCast(val_bits)));
}

test "dynamic list and table literals exceed 255 entries without CellTooLarge" {
    const allocator = std.testing.allocator;

    // 1. Dynamic list with 300 computed elements.
    {
        var src_buf: std.ArrayList(u8) = .empty;
        defer src_buf.deinit(allocator);
        try src_buf.appendSlice(allocator, "> x = 1\n> xs = [");
        for (0..300) |i| {
            if (i > 0) try src_buf.append(allocator, ' ');
            try src_buf.print(allocator, "(x + {d})", .{i});
        }
        try src_buf.appendSlice(allocator, "]\n> xs |> aggregate sum $\n");

        var workspace = try Workspace.initOwned(allocator);
        defer workspace.deinit();
        const src = try helpers.addTestSource(&workspace, src_buf.items);
        var artifact = try helpers.updateAndRun(&workspace, &src);
        defer artifact.deinit(workspace.allocator);
        try std.testing.expect(!helpers.hasDiagnostic(&artifact, .cell_too_large));
        const sum_bits = workspace.runtime.scheduler.value(@bitCast(artifact.cells.items[2].id)).?;
        // sum_{i=0..299} (1 + i) = 300 * 301 / 2 = 45150
        try std.testing.expectEqual(@as(i64, 45150), @as(i64, @bitCast(sum_bits)));
    }

    // 2. Dynamic table with 260 computed rows.
    {
        var src_buf: std.ArrayList(u8) = .empty;
        defer src_buf.deinit(allocator);
        try src_buf.appendSlice(allocator, "> x = 1\n> t = |A B|");
        for (0..260) |i| {
            try src_buf.print(allocator, " (x + {d}) {d}", .{ i, i });
        }
        try src_buf.appendSlice(allocator, "\n> t |> aggregate sum A\n");

        var workspace = try Workspace.initOwned(allocator);
        defer workspace.deinit();
        const src = try helpers.addTestSource(&workspace, src_buf.items);
        var artifact = try helpers.updateAndRun(&workspace, &src);
        defer artifact.deinit(workspace.allocator);
        try std.testing.expect(!helpers.hasDiagnostic(&artifact, .cell_too_large));
        const sum_bits = workspace.runtime.scheduler.value(@bitCast(artifact.cells.items[2].id)).?;
        // sum_{i=0..259} (1 + i) = 260 * 261 / 2 = 33930
        try std.testing.expectEqual(@as(i64, 33930), @as(i64, @bitCast(sum_bits)));
    }
}

test "effectful query verbs pipeline through relational bundle with formatted and view columns" {
    try helpers.expectRender(
        \\> usd = format.money "USD"
        \\> t = |Name Amt| A 10.0 B 25.0 C 40.0
        \\> handle !bonus x -> resume (x + 5.0)
        \\  t |> filter (!bonus Amt) >= 30.0 |> extend Adj = ((!bonus Amt) |> usd) |> aggregate sum Adj
    ,
        \\> usd = format.money "USD"
        \\> t = |Name Amt| A 10.0 B 25.0 C 40.0
        \\> handle !bonus x -> resume (x + 5.0)
        \\  t |> filter (!bonus Amt) >= 30.0 |> extend Adj = ((!bonus Amt) |> usd) |> aggregate sum Adj
        \\$75.00
    );
}

test "RPO linear-scan regalloc reuses registers on non-RPO block layouts" {
    const ssa_mod = @import("../ir/ssa.zig");
    const emit_mod = @import("../compiler/emit.zig");
    const symbol_table = @import("../base/symbol_table.zig");
    const type_table = @import("../runtime/type_table.zig");
    const vm_mod = @import("../runtime/vm.zig");
    const allocator = std.testing.allocator;

    var symbols = try symbol_table.Table.init(allocator);
    defer symbols.deinit();
    var types = try type_table.Table.init(allocator);
    defer types.deinit();

    var program = ssa_mod.Program.init(allocator);
    defer program.deinit();

    const fn_id = try program.addFunction(.{ .module = 0, .atom = .{ .event = 1, .offset = 0 } });
    const origin = @import("../base/source.zig").Atom.root;

    // Non-RPO order: block 0 jumps to block 2; block 2 computes a 300-step chain and jumps
    // backward to block 1 (exit), which reads the value defined in block 2 (def > use by op id).
    const one = try program.addOp(fn_id, .{ .tag = .const_val, .data = 1 }, origin, .int);
    const jump_to_work = try program.addOp(fn_id, .{ .tag = .jump, .data = 2 }, origin, .void);
    _ = jump_to_work;

    // Block 1 (exit): receives result from block 2 and returns it.
    const b_exit = try program.startBlock(fn_id);
    try std.testing.expectEqual(@as(u32, 1), b_exit);
    const exit_arg = try program.addArg(fn_id, .int);
    _ = try program.addOp(fn_id, .{ .tag = .ret, .a = exit_arg }, origin, .void);

    // Block 2 (work): runs before block 1 in RPO even though its op indices are higher.
    const b_work = try program.startBlock(fn_id);
    try std.testing.expectEqual(@as(u32, 2), b_work);
    var acc = one;
    for (0..300) |_| {
        const inc = try program.addOp(fn_id, .{ .tag = .const_val, .data = 1 }, origin, .int);
        acc = try program.addOp(fn_id, .{ .tag = .add, .a = acc, .b = inc }, origin, .int);
    }
    const extra = try program.addExtra(fn_id, &.{acc});
    _ = try program.addOp(fn_id, .{ .tag = .jump, .b = extra, .c = 1, .data = b_exit }, origin, .void);

    var emitted = try emit_mod.run(.{
        .allocator = allocator,
        .types = &types,
        .symbols = &symbols,
        .program = &program,
    });
    defer emitted.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 0), emitted.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 1), emitted.prototypes.len);
    // RPO linear-scan reuses registers across all 300 additions instead of allocating 600+.
    try std.testing.expect(emitted.prototypes[0].max_registers <= 8);

    var vm = vm_mod.VM.init(allocator);
    defer vm.deinit();
    const fiber = try vm_mod.Fiber.init(allocator, emitted.prototypes[0], 1024, 64);
    defer fiber.deinit();
    const status = try vm.resumeFiber(fiber, 10_000);
    try std.testing.expectEqual(vm_mod.VMStatus{ .completed = 301 }, status);
}
