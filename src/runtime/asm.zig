//! Table-driven Assembler and Disassembler for the Register-Based VM.

const std = @import("std");
const bytecode = @import("bytecode.zig");
const Code = bytecode.Code;
const Prototype = bytecode.Prototype;
const SourceMap = bytecode.SourceMap;
const CellId = bytecode.CellId;
const obj_mod = @import("object.zig");

fn appendDup(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8), bytes: []const u8) !void {
    const copy = try allocator.dupe(u8, bytes);
    errdefer allocator.free(copy);
    try list.append(allocator, copy);
}

pub const AssemblyError = error{
    InvalidHeader,
    UnknownOpcode,
    InvalidRegister,
    InvalidOperand,
    ConstantParseFailure,
    MissingEndToken,
    LexicalError,
    DuplicateConstant,
    AssignmentMismatch,
};

fn parseReg(str: []const u8) !bytecode.Register {
    if (str.len < 2 or (str[0] != 'r' and str[0] != 'R')) {
        return error.InvalidRegister;
    }
    const reg = std.fmt.parseInt(bytecode.Register, str[1..], 10) catch return error.InvalidRegister;
    if (reg >= bytecode.max_registers_limit) return error.InvalidRegister;
    return reg;
}

fn parseU64(str: []const u8) !u64 {
    const is_hex = std.mem.startsWith(u8, str, "0x") or std.mem.startsWith(u8, str, "0X") or
        std.mem.startsWith(u8, str, "-0x") or std.mem.startsWith(u8, str, "-0X");
    if (!is_hex and (std.mem.findScalar(u8, str, '.') != null or
        std.mem.findAny(u8, str, "eE") != null))
    {
        const f = std.fmt.parseFloat(f64, str) catch return error.ConstantParseFailure;
        return @bitCast(f);
    }
    if (std.mem.startsWith(u8, str, "-")) {
        const val = std.fmt.parseInt(i64, str, 0) catch return error.ConstantParseFailure;
        return @bitCast(val);
    }
    return std.fmt.parseInt(u64, str, 0) catch error.ConstantParseFailure;
}

fn stripComment(raw_line: []const u8) []const u8 {
    var in_quotes = false;
    var escaped = false;
    for (raw_line, 0..) |byte, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (in_quotes) {
            if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') {
                in_quotes = false;
            }
        } else if (byte == '"') {
            in_quotes = true;
        } else if (byte == ';') {
            return raw_line[0..i];
        }
    }
    return raw_line;
}

fn parseI32(str: []const u8) !i32 {
    return std.fmt.parseInt(i32, str, 0) catch error.InvalidOperand;
}

fn parseU16(str: []const u8) !u16 {
    return std.fmt.parseInt(u16, str, 0) catch error.InvalidOperand;
}

fn parseU32(str: []const u8) !u32 {
    return std.fmt.parseInt(u32, str, 0) catch error.InvalidOperand;
}

fn writeOrigin(writer: *std.Io.Writer, origin: u64) !void {
    const event: u32 = @truncate(origin);
    const offset: u32 = @truncate(origin >> 32);
    try writer.print("{d}.{d}", .{ event, offset });
}

fn writeCellId(writer: *std.Io.Writer, cid: CellId) !void {
    const module: u32 = @truncate(cid);
    const event: u32 = @truncate(cid >> 32);
    const offset: u32 = @truncate(cid >> 64);
    try writer.print("{d}.{d}.{d}", .{ module, event, offset });
}

fn parseCellId(str: []const u8) !CellId {
    if (std.mem.findScalar(u8, str, '.') == null) {
        return std.fmt.parseInt(CellId, str, 0) catch error.InvalidOperand;
    }
    var it = std.mem.splitScalar(u8, str, '.');
    const module = try parseU32(it.next() orelse return error.InvalidOperand);
    const event = try parseU32(it.next() orelse return error.InvalidOperand);
    const offset = try parseU32(it.next() orelse return error.InvalidOperand);
    if (it.next() != null) return error.InvalidOperand;
    return @as(CellId, module) | (@as(CellId, event) << 32) | (@as(CellId, offset) << 64);
}

fn writeOriginComment(writer: *std.Io.Writer, proto: *const Prototype, ip: usize) !void {
    for (proto.source_map) |entry| {
        if (entry.ip_offset == ip) {
            try writer.writeAll("  ; origin ");
            try writeOrigin(writer, entry.origin);
            return;
        }
    }
}

/// Disassembles a Prototype into a human-readable assignment-style string using the provided writer.
fn isPointerConstant(proto: *const Prototype, value: u64) bool {
    for (proto.owned_objects) |bits| if (bits == value) return true;
    for (proto.children) |child| if (@intFromPtr(child) == value) return true;
    return false;
}

pub fn disassemble(writer: *std.Io.Writer, proto: *const Prototype) !void {
    try writer.print("proto {s}", .{proto.name});
    if (proto.cell_id) |cid| {
        try writer.writeAll(" cell_id=");
        try writeCellId(writer, cid);
    }
    try writer.print(" max_regs={} params={}", .{ proto.max_registers, proto.num_params });

    if (proto.read_slots.len > 0) {
        try writer.writeAll(" read=");
        for (proto.read_slots, 0..) |slot, idx| {
            if (idx > 0) try writer.writeAll(",");
            try writer.print("{}", .{slot});
        }
    }
    if (proto.write_slots.len > 0) {
        try writer.writeAll(" write=");
        for (proto.write_slots, 0..) |slot, idx| {
            if (idx > 0) try writer.writeAll(",");
            try writer.print("{}", .{slot});
        }
    }
    if (proto.object_slots.len > 0) {
        try writer.writeAll(" objects=");
        for (proto.object_slots, 0..) |slot, idx| {
            if (idx > 0) try writer.writeAll(",");
            try writer.print("{}", .{slot});
        }
    }
    if (proto.result_is_object) try writer.writeAll(" result_object");
    try writer.writeByte('\n');

    // Mask pointer-valued constants (owned objects, schemas, child prototypes) so disassembly
    // is reproducible across runs.
    for (proto.constants, 0..) |c, idx| {
        if (isPointerConstant(proto, c)) {
            try writer.print("c{} = <ptr>\n", .{idx});
        } else {
            try writer.print("c{} = {}\n", .{ idx, c });
        }
    }
    for (proto.string_constants, 0..) |bytes, idx| {
        try writer.print("s{} = \"{s}\"\n", .{ idx, bytes });
    }

    for (proto.code, 0..) |inst, ip| {
        const name = @tagName(inst.tag);
        const spec = inst.tag.spec();

        if (spec.writes_a) {
            try writer.print("r{} = {s}", .{ inst.a, name });
        } else {
            try writer.writeAll(name);
            switch (spec.format) {
                .i32 => {},
                .r, .r_r, .r_r_r, .r_r_u16, .r_u32, .r_i32 => try writer.print(" r{}", .{inst.a}),
            }
        }

        switch (spec.format) {
            .r => {},
            .r_r => try writer.print(" r{}", .{inst.b}),
            .r_r_r => try writer.print(" r{} r{}", .{ inst.b, inst.c }),
            .r_r_u16 => try writer.print(" r{} {}", .{ inst.b, inst.c }),
            .r_u32 => {
                const idx = inst.getU32();
                try writer.print(" {}", .{idx});
                if (spec.imm == .desc_idx and idx < proto.descriptors.len) {
                    try writeOpDesc(writer, proto, proto.descriptors[idx]);
                }
            },
            .r_i32, .i32 => try writer.print(" {}", .{inst.getI32()}),
        }

        switch (spec.aux) {
            .none => {},
            .dt_flag => {
                const dt = inst.auxDataType();
                if (inst.auxNullable()) {
                    try writer.print(" [dt={s}, nullable]", .{@tagName(dt)});
                } else {
                    try writer.print(" [dt={s}]", .{@tagName(dt)});
                }
            },
            .dt_only => try writer.print(" [dt={s}]", .{@tagName(inst.auxDataType())}),
            .col_lane => try writer.print(" [lane={s}]", .{@tagName(inst.auxColLane())}),
            .assert_info => {
                const got_obj = inst.auxGotIsObject();
                const exp_obj = inst.auxExpectedIsObject();
                if (got_obj and exp_obj) {
                    try writer.writeAll(" [got_obj, expected_obj]");
                } else if (got_obj) {
                    try writer.writeAll(" [got_obj]");
                } else if (exp_obj) {
                    try writer.writeAll(" [expected_obj]");
                }
            },
        }

        try writeOriginComment(writer, proto, ip);
        try writer.writeByte('\n');
    }
    try writer.writeAll("end\n");
}

fn writeOpDesc(writer: *std.Io.Writer, proto: *const Prototype, desc: bytecode.OpDesc) !void {
    try writer.writeAll(" {");
    switch (desc) {
        .make_table => |d| {
            try writer.print("row_keys=r{}, src=r{}, cols={}", .{ d.row_keys, d.lineage_source, d.cols.len });
        },
        .make_table_literal => |d| {
            try writer.print("rows={}, cols={}", .{ d.row_count, d.cols.len });
        },
        .make_record => |d| {
            try writer.print("fields={}", .{d.fields.len});
        },
        .make_closure => |d| {
            try writer.print("proto={s}, caps={}", .{ d.proto.name, d.captures.len });
        },
        .col_order => |d| {
            try writer.writeAll("keys=[");
            for (d.keys.slice(proto.desc_regs), 0..) |r, i| {
                if (i > 0) try writer.writeByte(',');
                try writer.print("r{}", .{r});
            }
            try writer.print("], desc=0x{x}", .{d.descending});
        },
        .col_segment => |regs| {
            try writer.writeAll("keys=[");
            for (regs.slice(proto.desc_regs), 0..) |r, i| {
                if (i > 0) try writer.writeByte(',');
                try writer.print("r{}", .{r});
            }
            try writer.writeByte(']');
        },
        .col_match => |d| try writer.print("keys={}, regs={}", .{ d.key_count, d.regs.len }),
        .col_nest => |d| try writer.print("starts=r{}, cols={}", .{ d.starts, d.col_count }),
        .col_nest_join => |d| try writer.print("cols={}, keys={}", .{ d.col_count, d.key_count }),
        .col_apply => |d| {
            try writer.print("fn=r{}, dt={s}{s}, in=[", .{ d.closure, @tagName(d.dt), if (d.nullable) "?" else "" });
            for (d.inputs.slice(proto.desc_regs), 0..) |r, i| {
                if (i > 0) try writer.writeByte(',');
                try writer.print("r{}", .{r});
            }
            try writer.writeByte(']');
            if (d.mask) |m| try writer.print(", mask=r{}", .{m});
        },
        .col_reduce => |d| try writer.print("col=r{}, reducer={s}, dt={s}, count={s}", .{ d.col, @tagName(d.reducer), @tagName(d.dt), @tagName(d.count_mode) }),
        .col_reduce_seg, .col_scan_seg => |d| {
            try writer.print("vals=r{}, starts=r{}, reducer={s}, dt={s}", .{ d.values, d.starts, @tagName(d.reducer), @tagName(d.dt) });
            if (d.count_mode != .rows) try writer.print(", count={s}", .{@tagName(d.count_mode)});
            if (d.offset != 0) try writer.print(", offset={}", .{d.offset});
        },
        .reshape_pivot => |d| try writer.print("tbl=r{}, axis={}, val={}, reducer={s}, dt={s}", .{ d.table, d.axis, d.value, @tagName(d.reducer), @tagName(d.dt) }),
        .reshape_unpivot => |d| try writer.print("tbl=r{}, keys={}, sources={}", .{ d.table, d.key_count, d.indexes.len - d.key_count }),
        .flatten_table => |d| try writer.print("tbl=r{}, nest={}", .{ d.table, d.nest_index }),
        .parse_table => |d| try writer.print("bytes=r{}, fmt={}, dyn={}", .{ d.bytes, d.format, d.dynamic }),
        .table_from_records => |d| try writer.print("recs=r{}, row_keys=r{}", .{ d.records, d.row_keys }),
        .select => |d| {
            try writer.print("cond=r{}, then=r{}, else=r{}", .{ d.cond, d.then_reg, d.else_reg });
            if (d.dt) |dt| try writer.print(", dt={s}", .{@tagName(dt)});
        },
        .slice => |d| try writer.print("recv=r{}, start=r{}, end=r{}", .{ d.receiver, d.start, d.end }),
        .push_handler => |d| try writer.print("fn=r{}, eff=r{}, pad={}, inline={}", .{ d.handler, d.effect, d.pad_offset, d.inlineable }),
    }
    try writer.writeByte('}');
}

fn parseOpDesc(tag: Code.Tag, body: []const u8) !bytecode.OpDesc {
    var tokens = std.mem.tokenizeAny(u8, body, " \t,");
    switch (tag) {
        .select => {
            var cond: bytecode.Register = 0;
            var then_reg: bytecode.Register = 0;
            var else_reg: bytecode.Register = 0;
            var dt: ?obj_mod.DataType = null;
            while (tokens.next()) |tok| {
                if (std.mem.startsWith(u8, tok, "cond=")) {
                    cond = try parseReg(tok["cond=".len..]);
                } else if (std.mem.startsWith(u8, tok, "then=")) {
                    then_reg = try parseReg(tok["then=".len..]);
                } else if (std.mem.startsWith(u8, tok, "else=")) {
                    else_reg = try parseReg(tok["else=".len..]);
                } else if (std.mem.startsWith(u8, tok, "dt=")) {
                    dt = std.meta.stringToEnum(obj_mod.DataType, tok["dt=".len..]) orelse return error.InvalidOperand;
                } else return error.InvalidOperand;
            }
            return .{ .select = .{ .cond = cond, .then_reg = then_reg, .else_reg = else_reg, .dt = dt } };
        },
        .slice => {
            var receiver: bytecode.Register = 0;
            var start: bytecode.Register = 0;
            var end: bytecode.Register = 0;
            while (tokens.next()) |tok| {
                if (std.mem.startsWith(u8, tok, "recv=")) {
                    receiver = try parseReg(tok["recv=".len..]);
                } else if (std.mem.startsWith(u8, tok, "start=")) {
                    start = try parseReg(tok["start=".len..]);
                } else if (std.mem.startsWith(u8, tok, "end=")) {
                    end = try parseReg(tok["end=".len..]);
                } else return error.InvalidOperand;
            }
            return .{ .slice = .{ .receiver = receiver, .start = start, .end = end } };
        },
        .@"push-handler" => {
            var handler: bytecode.Register = 0;
            var effect: bytecode.Register = 0;
            var pad_offset: i32 = 0;
            var inlineable = false;
            while (tokens.next()) |tok| {
                if (std.mem.startsWith(u8, tok, "fn=")) {
                    handler = try parseReg(tok["fn=".len..]);
                } else if (std.mem.startsWith(u8, tok, "eff=")) {
                    effect = try parseReg(tok["eff=".len..]);
                } else if (std.mem.startsWith(u8, tok, "pad=")) {
                    pad_offset = try parseI32(tok["pad=".len..]);
                } else if (std.mem.startsWith(u8, tok, "inline=")) {
                    const val = tok["inline=".len..];
                    if (std.mem.eql(u8, val, "true")) {
                        inlineable = true;
                    } else if (std.mem.eql(u8, val, "false")) {
                        inlineable = false;
                    } else return error.InvalidOperand;
                } else return error.InvalidOperand;
            }
            return .{ .push_handler = .{ .handler = handler, .effect = effect, .pad_offset = pad_offset, .inlineable = inlineable } };
        },
        .@"col-reduce" => {
            var col: bytecode.Register = 0;
            var reducer: obj_mod.Reducer = .sum;
            var dt: obj_mod.DataType = .int64;
            var count_mode: obj_mod.CountMode = .rows;
            while (tokens.next()) |tok| {
                if (std.mem.startsWith(u8, tok, "col=")) {
                    col = try parseReg(tok["col=".len..]);
                } else if (std.mem.startsWith(u8, tok, "reducer=")) {
                    reducer = std.meta.stringToEnum(obj_mod.Reducer, tok["reducer=".len..]) orelse return error.InvalidOperand;
                } else if (std.mem.startsWith(u8, tok, "dt=")) {
                    dt = std.meta.stringToEnum(obj_mod.DataType, tok["dt=".len..]) orelse return error.InvalidOperand;
                } else if (std.mem.startsWith(u8, tok, "count=")) {
                    count_mode = std.meta.stringToEnum(obj_mod.CountMode, tok["count=".len..]) orelse return error.InvalidOperand;
                } else return error.InvalidOperand;
            }
            return .{ .col_reduce = .{ .col = col, .reducer = reducer, .dt = dt, .count_mode = count_mode } };
        },
        .@"col-reduce-seg", .@"col-scan-seg" => {
            var seg: bytecode.SegReduceDesc = .{
                .values = 0,
                .starts = 0,
                .reducer = .sum,
                .dt = .int64,
            };
            while (tokens.next()) |tok| {
                if (std.mem.startsWith(u8, tok, "vals=")) {
                    seg.values = try parseReg(tok["vals=".len..]);
                } else if (std.mem.startsWith(u8, tok, "starts=")) {
                    seg.starts = try parseReg(tok["starts=".len..]);
                } else if (std.mem.startsWith(u8, tok, "reducer=")) {
                    seg.reducer = std.meta.stringToEnum(obj_mod.Reducer, tok["reducer=".len..]) orelse return error.InvalidOperand;
                } else if (std.mem.startsWith(u8, tok, "dt=")) {
                    seg.dt = std.meta.stringToEnum(obj_mod.DataType, tok["dt=".len..]) orelse return error.InvalidOperand;
                } else if (std.mem.startsWith(u8, tok, "count=")) {
                    seg.count_mode = std.meta.stringToEnum(obj_mod.CountMode, tok["count=".len..]) orelse return error.InvalidOperand;
                } else if (std.mem.startsWith(u8, tok, "offset=")) {
                    seg.offset = std.fmt.parseInt(u8, tok["offset=".len..], 0) catch return error.InvalidOperand;
                } else return error.InvalidOperand;
            }
            return if (tag == .@"col-reduce-seg") .{ .col_reduce_seg = seg } else .{ .col_scan_seg = seg };
        },
        else => return error.InvalidOperand,
    }
}

/// Parses an assembly string buffer into a slice of allocated Prototypes.
pub fn assemble(allocator: std.mem.Allocator, source: []const u8) ![]*Prototype {
    var protos: std.ArrayList(*Prototype) = .empty;
    errdefer {
        for (protos.items) |p| p.release(allocator);
        protos.deinit(allocator);
    }

    var lines = std.mem.splitScalar(u8, source, '\n');

    // Active parsing context
    var active_name: ?[]const u8 = null;
    var cell_id: ?CellId = null;
    var max_regs: u16 = 0;
    var params: u16 = 0;
    var read_slots: std.ArrayList(u16) = .empty;
    defer read_slots.deinit(allocator);
    var write_slots: std.ArrayList(u16) = .empty;
    defer write_slots.deinit(allocator);
    var object_slots: std.ArrayList(u16) = .empty;
    defer object_slots.deinit(allocator);
    var result_is_object = false;
    var constants: std.ArrayList(u64) = .empty;
    defer constants.deinit(allocator);
    var string_constants: std.ArrayList([]const u8) = .empty;
    defer {
        for (string_constants.items) |bytes| allocator.free(bytes);
        string_constants.deinit(allocator);
    }
    var code: std.ArrayList(Code) = .empty;
    defer code.deinit(allocator);
    var descriptors: std.ArrayList(bytecode.OpDesc) = .empty;
    defer descriptors.deinit(allocator);
    var source_map: std.ArrayList(SourceMap) = .empty;
    defer source_map.deinit(allocator);

    var line_num: u32 = 0;

    while (lines.next()) |raw_line| {
        line_num += 1;
        const line = std.mem.trim(u8, stripComment(raw_line), " \t\r");
        if (line.len == 0) continue;

        if (std.mem.startsWith(u8, line, "proto ")) {
            if (active_name != null) return error.MissingEndToken;

            var tokens = std.mem.tokenizeAny(u8, line["proto ".len..], " \t");
            active_name = tokens.next() orelse return error.InvalidHeader;

            cell_id = null;
            max_regs = 0;
            params = 0;
            read_slots.clearRetainingCapacity();
            write_slots.clearRetainingCapacity();
            object_slots.clearRetainingCapacity();
            result_is_object = false;
            constants.clearRetainingCapacity();
            for (string_constants.items) |bytes| allocator.free(bytes);
            string_constants.clearRetainingCapacity();
            code.clearRetainingCapacity();
            descriptors.clearRetainingCapacity();
            source_map.clearRetainingCapacity();

            while (tokens.next()) |tok| {
                if (std.mem.startsWith(u8, tok, "cell_id=")) {
                    cell_id = try parseCellId(tok["cell_id=".len..]);
                } else if (std.mem.startsWith(u8, tok, "max_regs=")) {
                    max_regs = try std.fmt.parseInt(u16, tok["max_regs=".len..], 10);
                } else if (std.mem.startsWith(u8, tok, "params=")) {
                    params = try std.fmt.parseInt(u16, tok["params=".len..], 10);
                } else if (std.mem.startsWith(u8, tok, "read=")) {
                    var it = std.mem.splitScalar(u8, tok["read=".len..], ',');
                    while (it.next()) |item| {
                        try read_slots.append(allocator, try std.fmt.parseInt(u16, item, 10));
                    }
                } else if (std.mem.startsWith(u8, tok, "write=")) {
                    var it = std.mem.splitScalar(u8, tok["write=".len..], ',');
                    while (it.next()) |item| {
                        try write_slots.append(allocator, try std.fmt.parseInt(u16, item, 10));
                    }
                } else if (std.mem.startsWith(u8, tok, "objects=")) {
                    var it = std.mem.splitScalar(u8, tok["objects=".len..], ',');
                    while (it.next()) |item| {
                        try object_slots.append(allocator, try std.fmt.parseInt(u16, item, 10));
                    }
                } else if (std.mem.eql(u8, tok, "result_object")) {
                    result_is_object = true;
                }
            }
            continue;
        }

        if (std.mem.eql(u8, line, "end")) {
            const name = try allocator.dupe(u8, active_name orelse return error.MissingEndToken);
            errdefer allocator.free(name);

            const const_slice = try allocator.dupe(u64, constants.items);
            errdefer allocator.free(const_slice);

            const code_slice = try allocator.dupe(Code, code.items);
            errdefer allocator.free(code_slice);

            const desc_slice = try allocator.dupe(bytecode.OpDesc, descriptors.items);
            errdefer allocator.free(desc_slice);

            const sm_slice = try allocator.dupe(SourceMap, source_map.items);
            errdefer allocator.free(sm_slice);

            const read_slice = try allocator.dupe(u16, read_slots.items);
            errdefer allocator.free(read_slice);

            const write_slice = try allocator.dupe(u16, write_slots.items);
            errdefer allocator.free(write_slice);

            const objects_slice = try allocator.dupe(u16, object_slots.items);
            errdefer allocator.free(objects_slice);

            const strings_slice = try allocator.alloc([]const u8, string_constants.items.len);
            errdefer allocator.free(strings_slice);
            var strings_made: usize = 0;
            errdefer for (strings_slice[0..strings_made]) |bytes| allocator.free(bytes);
            for (string_constants.items, 0..) |bytes, idx| {
                strings_slice[idx] = try allocator.dupe(u8, bytes);
                strings_made += 1;
            }

            if (params > max_regs) return error.InvalidHeader;

            const p = try allocator.create(Prototype);
            errdefer allocator.destroy(p);
            p.* = .{
                .name = name,
                .cell_id = cell_id,
                .code = code_slice,
                .constants = const_slice,
                .source_map = sm_slice,
                .max_registers = max_regs,
                .num_params = params,
                .read_slots = read_slice,
                .write_slots = write_slice,
                .object_slots = objects_slice,
                .result_is_object = result_is_object,
                .string_constants = strings_slice,
                .descriptors = desc_slice,
            };
            bytecode.verifyPrototype(p) catch |err| return switch (err) {
                error.InvalidHeader => error.InvalidHeader,
                error.RegisterOutOfBounds => error.InvalidRegister,
                else => error.InvalidOperand,
            };

            try protos.append(allocator, p);
            active_name = null;
            continue;
        }

        if (active_name == null) return error.InvalidHeader;

        // Parse Constants: cX = Val
        if ((line[0] == 'c' or line[0] == 'C') and line.len > 1 and std.ascii.isDigit(line[1])) {
            if (std.mem.findScalar(u8, line, '=')) |eq_idx| {
                const lhs = std.mem.trim(u8, line[0..eq_idx], " \t");
                const rhs = std.mem.trim(u8, line[eq_idx + 1 ..], " \t");

                const c_idx = try std.fmt.parseInt(usize, lhs[1..], 10);
                const val = try parseU64(rhs);

                if (c_idx >= constants.items.len) {
                    const needed = std.math.add(usize, c_idx, 1) catch return error.ConstantParseFailure;
                    try constants.appendNTimes(allocator, 0, needed - constants.items.len);
                }
                constants.items[c_idx] = val;
                continue;
            }
        }

        // Parse String Constants: sX = "text"
        if ((line[0] == 's' or line[0] == 'S') and line.len > 1 and std.ascii.isDigit(line[1])) {
            if (std.mem.findScalar(u8, line, '=')) |eq_idx| {
                const lhs = std.mem.trim(u8, line[0..eq_idx], " \t");
                const rhs = std.mem.trim(u8, line[eq_idx + 1 ..], " \t");

                const s_idx = try std.fmt.parseInt(usize, lhs[1..], 10);
                const text = if (rhs.len >= 2 and rhs[0] == '"' and rhs[rhs.len - 1] == '"')
                    rhs[1 .. rhs.len - 1]
                else
                    rhs;

                while (s_idx >= string_constants.items.len) {
                    try appendDup(allocator, &string_constants, "");
                }
                const duped = try allocator.dupe(u8, text);
                allocator.free(string_constants.items[s_idx]);
                string_constants.items[s_idx] = duped;
                continue;
            }
        }

        // Parse instruction line using Shape Table
        var is_assignment = false;
        var dest_reg: bytecode.Register = 0;
        var brace_body: ?[]const u8 = null;
        var inst_line = line;
        if (std.mem.findScalar(u8, line, '{')) |open_brace| {
            const close_brace = std.mem.findScalarLast(u8, line, '}') orelse return error.InvalidOperand;
            if (close_brace < open_brace) return error.InvalidOperand;
            brace_body = std.mem.trim(u8, line[open_brace + 1 .. close_brace], " \t");
            inst_line = std.mem.trim(u8, line[0..open_brace], " \t");
        }

        var rhs_expr = inst_line;
        const before_bracket = if (std.mem.findScalar(u8, inst_line, '[')) |bi| inst_line[0..bi] else inst_line;
        if (std.mem.findScalar(u8, before_bracket, '=')) |eq_idx| {
            is_assignment = true;
            const lhs = std.mem.trim(u8, inst_line[0..eq_idx], " \t");
            dest_reg = try parseReg(lhs);
            rhs_expr = std.mem.trim(u8, inst_line[eq_idx + 1 ..], " \t");
        }

        var tokens = std.mem.tokenizeAny(u8, rhs_expr, " \t,");
        const op = tokens.next() orelse return error.UnknownOpcode;
        const tag = std.meta.stringToEnum(Code.Tag, op) orelse return error.UnknownOpcode;
        const spec = tag.spec();

        if (is_assignment != spec.writes_a) return error.AssignmentMismatch;

        var inst = Code{ .tag = tag };

        if (spec.writes_a) {
            inst.a = dest_reg;
        } else switch (spec.format) {
            .i32 => {},
            .r => {
                // Accept bare `ret` as shorthand for `ret r0` alongside explicit `ret rA`.
                inst.a = if (tokens.next()) |tok|
                    try parseReg(tok)
                else if (tag == .ret)
                    0
                else
                    return error.InvalidOperand;
            },
            .r_r, .r_r_r, .r_r_u16, .r_u32, .r_i32 => {
                inst.a = try parseReg(tokens.next() orelse return error.InvalidOperand);
            },
        }

        switch (spec.format) {
            .r => {},
            .r_r => {
                inst.b = try parseReg(tokens.next() orelse return error.InvalidOperand);
            },
            .r_r_r => {
                inst.b = try parseReg(tokens.next() orelse return error.InvalidOperand);
                inst.c = try parseReg(tokens.next() orelse return error.InvalidOperand);
            },
            .r_r_u16 => {
                inst.b = try parseReg(tokens.next() orelse return error.InvalidOperand);
                inst.c = try parseU16(tokens.next() orelse return error.InvalidOperand);
            },
            .r_u32 => {
                const imm = try parseU32(tokens.next() orelse return error.InvalidOperand);
                inst.setU32(imm);
                if (spec.imm == .desc_idx) {
                    const body = brace_body orelse return error.InvalidOperand;
                    const desc = try parseOpDesc(tag, body);
                    if (imm >= descriptors.items.len) {
                        const needed = std.math.add(usize, imm, 1) catch return error.InvalidOperand;
                        try descriptors.appendNTimes(allocator, .{ .col_segment = .{} }, needed - descriptors.items.len);
                    }
                    descriptors.items[imm] = desc;
                }
            },
            .r_i32, .i32 => {
                inst.setI32(try parseI32(tokens.next() orelse return error.InvalidOperand));
            },
        }

        if (spec.aux != .none) {
            while (tokens.next()) |tok| {
                const clean_tok = std.mem.trim(u8, tok, "[] \t,");
                if (clean_tok.len == 0) continue;
                if (std.mem.startsWith(u8, clean_tok, "dt=")) {
                    const d = std.meta.stringToEnum(obj_mod.DataType, clean_tok["dt=".len..]) orelse return error.InvalidOperand;
                    inst.aux = (inst.aux & 0x80) | @backingInt(d);
                } else if (std.mem.eql(u8, clean_tok, "nullable")) {
                    inst.aux |= 0x80;
                } else if (std.mem.startsWith(u8, clean_tok, "lane=")) {
                    const lane = std.meta.stringToEnum(bytecode.TableColumnLane, clean_tok["lane=".len..]) orelse return error.InvalidOperand;
                    inst.aux = @backingInt(lane);
                } else if (std.mem.eql(u8, clean_tok, "got_obj")) {
                    inst.aux |= 1;
                } else if (std.mem.eql(u8, clean_tok, "expected_obj")) {
                    inst.aux |= 2;
                } else {
                    return error.InvalidOperand;
                }
            }
        }

        const ip = @as(u32, @intCast(code.items.len));
        try source_map.append(allocator, SourceMap{ .ip_offset = ip, .origin = line_num });
        try code.append(allocator, inst);
    }

    if (active_name != null) return error.MissingEndToken;

    return protos.toOwnedSlice(allocator);
}

// Unit Tests

test "round-trip assemble and disassemble" {
    const allocator = std.testing.allocator;

    const source =
        \\proto target_fiber cell_id=123 max_regs=4 params=0 write=5
        \\c0 = 10
        \\c1 = 0
        \\c2 = 5
        \\
        \\r0 = const 0
        \\r1 = const 1
        \\r0 = perform r0 r1
        \\r3 = const 2
        \\r0 = add-int r0 r3
        \\ret
        \\end
        \\proto handler_cell cell_id=1 max_regs=2 params=0 read=5
        \\c0 = 65612
        \\c1 = 100
        \\
        \\r0 = const 0
        \\r1 = const 1
        \\r0 = resume r0 r1
        \\ret
        \\end
        \\
    ;

    const protos = try assemble(allocator, source);
    defer Prototype.freeSlice(allocator, protos);

    try std.testing.expectEqual(@as(usize, 2), protos.len);

    // Validate target_fiber
    const p1 = protos[0];
    try std.testing.expectEqualStrings("target_fiber", p1.name);
    try std.testing.expectEqual(@as(CellId, 123), p1.cell_id.?);
    try std.testing.expectEqual(@as(u16, 4), p1.max_registers);
    try std.testing.expectEqual(@as(u16, 5), p1.write_slots[0]);
    try std.testing.expectEqual(@as(usize, 3), p1.constants.len);
    try std.testing.expectEqual(@as(u64, 10), p1.constants[0]);
    try std.testing.expectEqual(@as(u64, 5), p1.constants[2]);
    try std.testing.expectEqual(@as(usize, 6), p1.code.len);
    try std.testing.expectEqual(Code.Tag.perform, p1.code[2].tag);

    // Validate handler_cell
    const p2 = protos[1];
    try std.testing.expectEqualStrings("handler_cell", p2.name);
    try std.testing.expectEqual(@as(CellId, 1), p2.cell_id.?);
    try std.testing.expectEqual(@as(u16, 5), p2.read_slots[0]);
    try std.testing.expectEqual(@as(u64, 65612), p2.constants[0]);
    try std.testing.expectEqual(Code.Tag.@"resume", p2.code[2].tag);

    // Disassemble and compare using fixed buffer streams with std.Io.Writer
    var buf1: [1024]u8 = undefined;
    var writer1 = std.Io.Writer.fixed(&buf1);
    try disassemble(&writer1, p1);
    const p1_dis = writer1.buffered();

    var buf2: [1024]u8 = undefined;
    var writer2 = std.Io.Writer.fixed(&buf2);
    try disassemble(&writer2, p2);
    const p2_dis = writer2.buffered();

    // Re-assemble disassembled text to verify round-trip fidelity.
    var full_dis: std.ArrayList(u8) = .empty;
    defer full_dis.deinit(allocator);
    try full_dis.print(allocator, "{s}{s}", .{ p1_dis, p2_dis });

    const round_trip_protos = try assemble(allocator, full_dis.items);
    defer Prototype.freeSlice(allocator, round_trip_protos);

    try std.testing.expectEqual(@as(usize, 2), round_trip_protos.len);
    try std.testing.expectEqualStrings(p1.name, round_trip_protos[0].name);
    try std.testing.expectEqual(p1.code.len, round_trip_protos[0].code.len);
    try std.testing.expectEqual(p1.constants[0], round_trip_protos[0].constants[0]);
}

test "assemble and disassemble floats" {
    const allocator = std.testing.allocator;

    const source =
        \\proto float_test cell_id=42 max_regs=3 params=0
        \\c0 = 10.5
        \\c1 = 2.0
        \\c2 = -1.5
        \\
        \\r0 = const 0
        \\r1 = const 1
        \\r2 = const 2
        \\r0 = mul-float r0 r1
        \\r0 = add-float r0 r2
        \\r0 = sub-float r0 r1
        \\r0 = div-float r0 r1
        \\ret
        \\end
        \\
    ;

    const protos = try assemble(allocator, source);
    defer Prototype.freeSlice(allocator, protos);

    try std.testing.expectEqual(@as(usize, 1), protos.len);

    const p = protos[0];
    try std.testing.expectEqualStrings("float_test", p.name);
    try std.testing.expectEqual(@as(usize, 3), p.constants.len);
    try std.testing.expectEqual(@as(f64, 10.5), @as(f64, @bitCast(p.constants[0])));
    try std.testing.expectEqual(@as(f64, 2.0), @as(f64, @bitCast(p.constants[1])));
    try std.testing.expectEqual(@as(f64, -1.5), @as(f64, @bitCast(p.constants[2])));

    var buf: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try disassemble(&writer, p);
    const p_dis = writer.buffered();

    const round_trip = try assemble(allocator, p_dis);
    defer Prototype.freeSlice(allocator, round_trip);

    try std.testing.expectEqual(@as(usize, 1), round_trip.len);
    const rp = round_trip[0];
    try std.testing.expectEqual(p.constants[0], rp.constants[0]);
    try std.testing.expectEqual(p.constants[1], rp.constants[1]);
    try std.testing.expectEqual(p.constants[2], rp.constants[2]);
    try std.testing.expectEqual(p.code.len, rp.code.len);
}

test "assemble and disassemble native scalar call operations" {
    const allocator = std.testing.allocator;

    const source =
        \\proto native_scalar_call_test max_regs=6 params=0
        \\r5 = call-native r2 7
        \\ret
        \\end
        \\
    ;

    const protos = try assemble(allocator, source);
    defer Prototype.freeSlice(allocator, protos);

    try std.testing.expectEqual(@as(usize, 1), protos.len);

    const p = protos[0];
    try std.testing.expectEqualStrings("native_scalar_call_test", p.name);
    try std.testing.expectEqual(@as(usize, 2), p.code.len);
    try std.testing.expectEqual(Code.Tag.@"call-native", p.code[0].tag);
    try std.testing.expectEqual(@as(u16, 7), p.code[0].c);
    try std.testing.expectEqual(Code.Tag.ret, p.code[1].tag);

    var buf: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try disassemble(&writer, p);
    const p_dis = writer.buffered();

    const round_trip = try assemble(allocator, p_dis);
    defer Prototype.freeSlice(allocator, round_trip);

    try std.testing.expectEqual(@as(usize, 1), round_trip.len);
    const rp = round_trip[0];
    try std.testing.expectEqual(p.code.len, rp.code.len);
    for (p.code, 0..) |inst, i| {
        try std.testing.expectEqual(inst, rp.code[i]);
    }
}

test "assemble and disassemble r_r_u16 immediate and >255 registers" {
    const allocator = std.testing.allocator;
    const source =
        \\proto wide_test max_regs=320 params=1
        \\r300 = slice-tail r0 512
        \\r310 = vec-alloc r300 [dt=int64, nullable]
        \\ret r310
        \\end
        \\
    ;
    const protos = try assemble(allocator, source);
    defer Prototype.freeSlice(allocator, protos);

    try std.testing.expectEqual(@as(u16, 320), protos[0].max_registers);
    try std.testing.expectEqual(@as(bytecode.Register, 300), protos[0].code[0].a);
    try std.testing.expectEqual(@as(u16, 512), protos[0].code[0].c);
    try std.testing.expectEqual(obj_mod.DataType.int64, protos[0].code[1].auxDataType());
    try std.testing.expect(protos[0].code[1].auxNullable());

    var buf: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try disassemble(&writer, protos[0]);

    const round_trip = try assemble(allocator, writer.buffered());
    defer Prototype.freeSlice(allocator, round_trip);
    try std.testing.expectEqualSlices(Code, protos[0].code, round_trip[0].code);
}
