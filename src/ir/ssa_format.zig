//! Human-readable debug formatter for `ssa.Program` (`kiki debug --stage`).

const std = @import("std");
const debug = @import("debug.zig");
const obj_mod = @import("../runtime/object.zig");
const ssa = @import("ssa.zig");

fn countModeSuffix(mode: obj_mod.CountMode) []const u8 {
    return switch (mode) {
        .rows => "",
        .non_null => " count-non-null",
        .true_only => " count-true",
    };
}

pub fn format(program: *const ssa.Program, ctx: *const debug.Context, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    for (program.functions.items, 0..) |*function, function_index| {
        switch (function.owner) {
            .cell => |cell| try writer.print("f{d}: cell {f}\n", .{ function_index, cell }),
            .lambda => try writer.print("f{d}: lambda\n", .{function_index}),
        }
        var block: usize = 0;
        for (function.codes.items, 0..) |op, op_index| {
            while (block < function.block_starts.items.len and function.block_starts.items[block] == op_index) {
                try writer.print("  b{d}:\n", .{block});
                block += 1;
            }
            const ty = function.types.items[op_index];
            var ty_buf: [16]u8 = undefined;
            const ty_label: []const u8 = if (ty == ssa.opaque_object)
                "object"
            else switch (ty) {
                .none, .void, .type, .int, .float, .bool, .string, .decimal, .date, .time, .timestamp, .duration, .email, .url, .action, .view, .bytes, .chart, .dynamic, .data, .err => @tagName(ty),
                _ => std.fmt.bufPrint(&ty_buf, "ty{d}", .{@backingInt(ty)}) catch "ty",
            };
            try writer.print("    r{d} = :{s:<7} {s}", .{ op_index, ty_label, @tagName(op.tag) });
            switch (op.tag) {
                // Basic
                .arg => {},
                .get_slot => try writer.print(" {d}", .{op.slot()}),
                .set_slot => try writer.print(" {d} r{d}", .{ op.slot(), op.operand() }),

                // Constant
                .const_val => try writer.print(" {d}", .{op.literalBits()}),
                .const_str => try writer.print(" \"{s}\"", .{ctx.symbolName(op.symbol())}),
                .const_list, .const_table => try writer.print(" ty{d} x{d}", .{ @backingInt(op.typeId()), op.literalPairs(function).len / 2 }),

                // Operator
                .add, .sub, .mul, .div, .mod, .eq, .lt, .le, .gt, .ge, .date_diff, .date_add, .time_add, .combine_datetime => {
                    const ops = op.operands();
                    try writer.print(" r{d} r{d}", .{ ops.lhs, ops.rhs });
                },
                .neg, .not => try writer.print(" r{d}", .{op.operand()}),
                .select => {
                    const t = op.select();
                    try writer.print(" r{d} ? r{d} : r{d}", .{ t.cond, t.then_val, t.else_val });
                },

                // Type
                .cast, .unbox => try writer.print(" r{d}", .{op.operand()}),

                // Variant
                .make_variant => try writer.print(" r{d} {d}", .{ op.operand(), op.literalBits() }),
                .variant => try writer.print(" r{d}", .{op.operand()}),

                // Data
                .make_vector => {
                    const m = op.makeVector(function);
                    try writer.print(" {s}", .{@tagName(m.dt)});
                    for (m.elements) |item| try writer.print(" r{d}", .{item});
                },
                .make_record => {
                    const m = op.makeRecord(function);
                    try writer.print(" ty{d}", .{@backingInt(m.ty)});
                    for (m.fields) |item| try writer.print(" r{d}", .{item});
                },
                .make_table => {
                    const m = op.makeTable(function);
                    try writer.print(" ty{d}", .{@backingInt(m.ty)});
                    for (m.cells) |item| try writer.print(" r{d}", .{item});
                },
                .get_field, .get_item, .get_row, .slice_tail => try writer.print(" r{d} {d}", .{ op.access().receiver, op.access().index }),
                .len => try writer.print(" r{d}", .{op.operand()}),
                .get_at, .get_row_at => try writer.print(" r{d}[r{d}]", .{ op.a, op.b }),
                .vec_alloc => try writer.print(" r{d} {s}", .{ op.a, @tagName(@as(obj_mod.DataType, @fromBackingInt(@as(u8, @truncate(op.data))))) }),
                .vec_set => try writer.print(" r{d}[r{d}] = r{d}", .{ op.a, op.b, op.c }),
                .vec_seal => try writer.print(" r{d}", .{op.operand()}),
                .slice => {
                    const t = op.slice();
                    try writer.print(" r{d}[r{d}..r{d}]", .{ t.receiver, t.start, t.end });
                },

                // Function
                .closure => {
                    const c = op.closure(function);
                    try writer.print(" f{d}", .{c.func_index});
                    for (c.captures) |item| try writer.print(" r{d}", .{item});
                },
                .call, .tail_call => {
                    const c = op.callArgs(function);
                    try writer.print(" r{d}", .{c.callee});
                    for (c.args) |item| try writer.print(" r{d}", .{item});
                },
                .call_self, .tail_call_self => for (op.callSelfArgs(function)) |item| try writer.print(" r{d}", .{item}),
                .call_native => {
                    const n = op.native(function);
                    try writer.print(" native{d}", .{n.native_id});
                    if (n.raises) try writer.writeAll(" raises");
                    for (n.args) |item| try writer.print(" r{d}", .{item});
                },
                .perform, .@"resume" => {
                    const p = op.pair();
                    try writer.print(" r{d} r{d}", .{ p.first, p.second });
                },
                .handle_push => {
                    const p = op.handlePush();
                    try writer.print(" r{d} r{d}", .{ p.handler, p.effect_id });
                },
                .handle_pop => {
                    const p = op.handlePop();
                    try writer.print(" r{d} r{d}", .{ p.rest, p.push_op });
                },

                // Terminator
                .branch => {
                    const targets = op.branchTargets();
                    try writer.print(" r{d} -> b{d} b{d}", .{ op.operand(), targets.then_block, targets.else_block });
                },
                .jump => {
                    const j = op.jump(function);
                    try writer.print(" b{d}", .{j.target});
                    for (j.args) |item| try writer.print(" r{d}", .{item});
                },
                .ret => try writer.print(" r{d}", .{op.operand()}),
                .assert => {
                    const t = op.assert();
                    try writer.print(" r{d} r{d} r{d}", .{ t.cond, t.got, t.expected });
                },

                // Relational
                .exec_plan => {
                    try writer.print(" p{d}", .{op.planId()});
                    for (op.extra(function)) |item| try writer.print(" r{d}", .{item});
                },
                .reverse, .distinct => try writer.print(" r{d}", .{op.operand()}),

                // Column
                .col_constant => {
                    const p = op.pair();
                    const dt: obj_mod.DataType = @fromBackingInt(@as(u8, @truncate(op.data)));
                    const nullable = (op.data >> 8) & 1 != 0;
                    try writer.print(" r{d} r{d} [dt={s}{s}]", .{ p.first, p.second, @tagName(dt), if (nullable) "?" else "" });
                },
                .col_compact, .col_gather, .col_take => {
                    const p = op.pair();
                    try writer.print(" r{d} r{d}", .{ p.first, p.second });
                },
                .col_coalesce => {
                    const p = op.pair();
                    const dt: obj_mod.DataType = @fromBackingInt(@as(u8, @truncate(op.data)));
                    try writer.print(" r{d} r{d} [dt={s}]", .{ p.first, p.second, @tagName(dt) });
                },
                .col_order => {
                    const o = op.colOrder(function);
                    try writer.print(" desc{d}", .{o.descending});
                    for (o.keys) |item| try writer.print(" r{d}", .{item});
                },
                .col_reduce => {
                    const meta = op.reduceMeta();
                    try writer.print(" r{d} [reducer={s} dt={s}{s}]", .{ op.operand(), @tagName(meta.reducer), @tagName(meta.dt), countModeSuffix(meta.count) });
                },
                .col_segment => {
                    for (op.colSegment(function)) |item| try writer.print(" r{d}", .{item});
                },
                .col_reduce_seg, .col_scan_seg => {
                    const p = op.pair();
                    const meta = op.reduceMeta();
                    try writer.print(" r{d} r{d} [reducer={s} dt={s}{s}]", .{ p.first, p.second, @tagName(meta.reducer), @tagName(meta.dt), countModeSuffix(meta.count) });
                },
                .col_nest => {
                    const n = op.nest(function);
                    try writer.print(" starts r{d} sub{d}", .{ n.starts, @backingInt(n.sub_row) });
                    for (n.columns) |item| try writer.print(" r{d}", .{item});
                    try writer.writeAll(" programs");
                    for (n.programs) |item| try writer.print(" r{d}", .{item});
                },
                .col_match => {
                    const m = op.colMatch(function);
                    try writer.writeAll(" keys");
                    for (m.sorted_keys, m.probe_keys) |s, p| try writer.print(" r{d}==r{d}", .{ s, p });
                },
                .col_nest_join => {
                    const n = op.nestJoin(function);
                    try writer.print(" sub{d} keys", .{@backingInt(n.sub_row)});
                    for (n.sorted_keys, n.probe_keys) |s, p| try writer.print(" r{d}==r{d}", .{ s, p });
                    try writer.writeAll(" cols");
                    for (n.columns) |item| try writer.print(" r{d}", .{item});
                    try writer.writeAll(" programs");
                    for (n.programs) |item| try writer.print(" r{d}", .{item});
                },
                .col_apply => {
                    const ap = op.apply(function);
                    try writer.print(" r{d} [dt={s}{s}]", .{ ap.closure, @tagName(ap.dt), if (ap.nullable) "?" else "" });
                    for (ap.inputs) |item| try writer.print(" r{d}", .{item});
                    if (ap.mask) |m| try writer.print(" mask=r{d}", .{m});
                },
                .flatten => {
                    const f = op.flatten();
                    try writer.print(" r{d} nest{d}", .{ f.table, f.nest_index });
                },
                .make_presentation => {
                    try writer.print(" r{d}", .{op.operand()});
                    for (op.extra(function)) |arg| try writer.print(" r{d}", .{arg});
                },
                .without_seat => try writer.print(" r{d}", .{op.operand()}),
                .merge_presentation => try writer.print(" r{d} r{d}", .{ op.a, op.b }),
                .table_column_meta => try writer.print(" {s} r{d} col{d}", .{ @tagName(op.tableColumnMetaLane()), op.operand(), op.tableColumnMetaIndex() }),
                .table_apply => {
                    const p = op.pair();
                    try writer.print(" r{d} r{d} [dt={s}]", .{ p.first, p.second, @tagName(op.dataType()) });
                },
                .table_from_records => try writer.print(" r{d} rows r{d} ty{d}", .{ op.a, op.b, @backingInt(op.typeId()) }),
                .reshape_pivot => {
                    const p = op.pivot(function);
                    try writer.print(" r{d} axis{d} value{d} {s}", .{ p.table, p.axis, p.value, @tagName(p.reducer) });
                    for (p.keys) |k| try writer.print(" key{d}", .{k});
                },
                .reshape_unpivot => {
                    const u = op.unpivot(function);
                    try writer.print(" r{d} keys{d} sources{d}", .{ u.table, u.key_count, u.source_count });
                },
                .make_table_cols => {
                    const m = op.cols(function);
                    try writer.print(" ty{d} rows r{d} source r{d}", .{ m.ty, m.row_keys, m.lineage_source });
                    for (m.column_keys, m.column_presentations, m.values) |key, presentation_code, value| {
                        try writer.print(" key r{d} presentation r{d} col r{d}", .{ key, presentation_code, value });
                    }
                },
                .parse_table => try writer.print(" r{d} [format={d} dynamic={d}]", .{ op.operand(), op.c, op.b }),
            }
            try ctx.writeOrigin(writer, function.origins.items[op_index]);
            try writer.writeByte('\n');
        }
        while (block < function.block_starts.items.len) : (block += 1) {
            try writer.print("  b{d}:\n", .{block});
        }
    }
    for (program.plans.items, 0..) |*p, plan_index| {
        try writer.print("p{d}: plan ({d} inputs)\n", .{ plan_index, p.input_count });
        try p.format(writer);
    }
}
