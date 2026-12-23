//! Register-based virtual machine bytecode and prototype layout.
//!
//! Every instruction is a single self-contained 64-bit `Code` word with `u16` virtual registers
//! (`0..65534`), an 8-bit `aux` metadata byte, and 32-bit pool/jump immediates. Variable-length
//! or >3-operand instructions store typed static payloads in `Prototype.descriptors`.

const std = @import("std");
const object_mod = @import("object.zig");

pub const Register = u16;
/// Maximum register count per frame (`0..65534` allocatable so `max_registers` fits in `u16`).
pub const max_registers_limit: usize = std.math.maxInt(u16);

/// Which auxiliary metadata lane of a table column `table-column-meta` reads.
pub const TableColumnLane = enum(u8) {
    key,
    presentation,
};

/// Physical operand layout of a 64-bit `Code` word `(tag, aux, a, b, c)` (`bc` = 32-bit pair).
/// Slot `a` always holds the destination register when `OpSpec.writes_a` is true, or the first
/// register operand otherwise.
pub const OpFormat = enum {
    r, // a: reg
    r_r, // a: reg, b: reg
    r_r_r, // a: reg, b: reg, c: reg
    r_r_u16, // a: reg, b: reg, c: u16 immediate
    r_u32, // a: reg, bc: u32 immediate
    r_i32, // a: reg, bc: i32 jump offset
    i32, // bc: i32 jump offset
};

/// Semantic role of an instruction's immediate operand (`c` for `r_r_u16`, `bc` for 32-bit formats).
pub const ImmKind = enum {
    none,
    u16_val,
    const_idx,
    string_idx,
    native_id,
    slot,
    desc_idx,
    jump_offset,
};

/// Semantic role of the 8-bit `Code.aux` byte.
pub const AuxKind = enum {
    none,
    dt_flag, // aux = dt (bits 0..6) | (nullable << 7)
    dt_only, // aux = DataType
    col_lane, // aux = TableColumnLane
    assert_info, // aux = got_is_obj | (expected_is_obj << 1)
};

pub const OpSpec = struct {
    format: OpFormat,
    /// True when the instruction writes its result into `a` (`rA = op ...` in assembly).
    writes_a: bool = true,
    imm: ImmKind = .none,
    aux: AuxKind = .none,
};

pub const Code = packed struct(u64) {
    tag: Tag,
    aux: u8 = 0,
    a: Register = 0,
    b: u16 = 0,
    c: u16 = 0,

    pub const Tag = enum(u8) {
        // zig fmt: off
        @"const",                // A = const bc (u32 const_idx)
        @"const-string",         // A = const-string bc (u32 string_idx)
        move,                    // A = move B
        @"load-slot",            // A = load-slot bc (slot)
        @"store-slot",           // store-slot A bc (slot)
        @"col-scan-seg",         // A = col-scan-seg desc_u32 (OpDesc.col_scan_seg)
        @"add-int",              // A = add-int B C
        @"sub-int",              // A = sub-int B C
        @"mul-int",              // A = mul-int B C
        @"div-int",              // A = div-int B C
        @"mod-int",              // A = mod-int B C (integer remainder; performs !div-by-zero on 0)
        @"neg-int",              // A = neg-int B
        @"add-float",            // A = add-float B C
        @"sub-float",            // A = sub-float B C
        @"mul-float",            // A = mul-float B C
        @"div-float",            // A = div-float B C
        @"neg-float",            // A = neg-float B
        @"add-decimal",          // A = add-decimal B C
        @"sub-decimal",          // A = sub-decimal B C
        @"mul-decimal",          // A = mul-decimal B C
        @"div-decimal",          // A = div-decimal B C
        @"neg-decimal",          // A = neg-decimal B
        @"int-to-float",         // A = int-to-float B
        @"int-to-decimal",       // A = int-to-decimal B
        @"decimal-to-float",     // A = decimal-to-float B
        @"float-to-decimal",     // A = float-to-decimal B
        @"date-diff",            // A = date-diff B C (date - date -> duration)
        @"date-add",             // A = date-add B C (date + duration -> date)
        @"time-add",             // A = time-add B C (time + duration -> time, wraps)
        @"combine-datetime",     // A = combine-datetime B C (date + time -> timestamp)
        unbox,                   // A = unbox B (B=present optional Variant; reads its payload)
        @"variant-tag",          // A = variant-tag B (B=variant value; reads its tag id)
        @"eq-value",             // A = eq-value B C (null-aware structural equality of boxed values)
        @"lt-value",             // A = lt-value B C (structural ordering of boxed values; false when either is null)
        @"le-value",             // A = le-value B C
        @"gt-value",             // A = gt-value B C
        @"ge-value",             // A = ge-value B C
        assert,                  // assert A B C [got_obj, expected_obj] (A=eq result; traps with got=B, expected=C)
        @"not",                  // A = not B
        @"eq-int",               // A = eq-int B C
        @"lt-int",               // A = lt-int B C
        @"le-int",               // A = le-int B C
        @"gt-int",               // A = gt-int B C
        @"ge-int",               // A = ge-int B C
        @"eq-float",             // A = eq-float B C
        @"lt-float",             // A = lt-float B C
        @"le-float",             // A = le-float B C
        @"gt-float",             // A = gt-float B C
        @"ge-float",             // A = ge-float B C
        @"eq-decimal",           // A = eq-decimal B C
        @"lt-decimal",           // A = lt-decimal B C
        @"le-decimal",           // A = le-decimal B C
        @"gt-decimal",           // A = gt-decimal B C
        @"ge-decimal",           // A = ge-decimal B C
        jmp,                     // jmp bc (i32)
        @"jmp-if-zero",          // jmp-if-zero A bc (i32)
        call,                    // call A B (A=callee, B=arg window start)
        @"tail-call",            // tail-call A B (A=callee, B=arg window start; reuses the frame)
        @"call-self",            // call-self A (A=arg window start; target is the running proto)
        @"tail-call-self",       // tail-call-self A (A=arg window start; self-recursion, reuses frame)
        @"call-native",          // A = call-native B C_u16 (B=args start, C=native registry id)
        ret,                     // ret A (returns rA; bare `ret` in asm means `ret r0`)
        perform,                 // A = perform B C (B=effect, C=payload)
        @"resume",               // A = resume B C (B=fiber, C=value)
        @"push-handler",         // push-handler A desc_u32 (A=dest on abort; OpDesc.push_handler)
        @"pop-handler",          // A = pop-handler B (dest := rest value; sliced continuation completes on empty stack)
        // Column data-plane ops operate on Column registers; the runtime materializes each
        // Column's chunk(s) (Vectors) internally (see vm.zig). No Column<->Vector bridge ops.
        @"col-constant",         // A = col-constant B C [dt, nullable] (B=anchor Column, C=scalar)
        @"col-compact",          // A = col-compact B C (B=column, C=bool mask column; keeps masked rows)
        @"col-order",            // A = col-order desc_u32 (OpDesc.col_order) -> index column
        @"col-gather",           // A = col-gather B C (B=column, C=index column; reorders rows)
        @"col-coalesce",         // A = col-coalesce B C [dt] (B=nullable column, C=fallback scalar)
        @"col-reduce",           // A = col-reduce desc_u32 (OpDesc.col_reduce) -> scalar
        @"col-segment",          // A = col-segment desc_u32 (OpDesc.col_segment) -> group-start index column
        @"col-reduce-seg",       // A = col-reduce-seg desc_u32 (OpDesc.col_reduce_seg) -> per-group column
        @"col-nest",             // A = col-nest desc_u32 (OpDesc.col_nest) -> nested table column
        @"col-nest-join",        // A = col-nest-join desc_u32 (OpDesc.col_nest_join) -> nested table column
        @"col-match",            // A = col-match desc_u32 (OpDesc.col_match) -> match index column
        @"col-take",             // A = col-take B C (B=column, C=index column; -1 gathers null, so result is nullable)
        @"col-apply",            // A = col-apply desc_u32 (OpDesc.col_apply)
        @"make-presentation",    // A = make-presentation B C_u16 (B=scratch [spec, payload...], C=payload count)
        select,                  // A = select desc_u32 (OpDesc.select: cond ? then : else)
        @"make-table",           // A = make-table desc_u32 (OpDesc.make_table)
        @"make-table-literal",   // A = make-table-literal desc_u32 (OpDesc.make_table_literal)
        @"table-column-meta",    // A = table-column-meta B C_u16 [lane] (B=table, C=canonical slot)
        @"table-apply",          // A = table-apply B C [dt, nullable] (B=table, C=whole-row closure)
        @"table-from-records",   // A = table-from-records desc_u32 (OpDesc.table_from_records)
        @"reshape-pivot",        // A = reshape-pivot desc_u32 (OpDesc.reshape_pivot)
        @"reshape-unpivot",      // A = reshape-unpivot desc_u32 (OpDesc.reshape_unpivot)
        @"flatten-table",        // A = flatten-table desc_u32 (OpDesc.flatten_table)
        @"parse-table",          // A = parse-table desc_u32 (OpDesc.parse_table)
        @"vec-alloc",            // A = vec-alloc B [dt, nullable] (B=length reg) -> Vector
        @"vec-seal",             // A = vec-seal B (B=Vector) -> single-slice Column
        @"make-record",          // A = make-record desc_u32 (OpDesc.make_record)
        @"make-closure",         // A = make-closure desc_u32 (OpDesc.make_closure)
        @"make-variant",         // A = make-variant B C_u16 (B=payload, C=const idx of packed tag)
        @"self-closure",         // A = self-closure (no-capture closure over the running frame's own prototype)
        get,                     // A = get B C (B=object, C=index/key)
        @"get-imm",              // A = get-imm B C_u16 (B=object, C=u16 static index)
        @"get-row",              // A = get-row B C (B=table, C=row index) -> record
        @"get-row-imm",          // A = get-row-imm B C_u16 (B=table, C=u16 static row index) -> record
        set,                     // set A B C (A=object, B=index/key, C=value)
        len,                     // A = len B (B=object)
        @"slice-tail",           // A = slice-tail B C_u16 (B=sequence, C=count to drop from front)
        slice,                   // A = slice desc_u32 (OpDesc.slice: receiver[start..end])
        reverse,                 // A = reverse B (B=table/list; reverses row/element order)
        distinct,                // A = distinct B (B=list; its distinct elements, sorted)
        // zig fmt: on

        pub fn spec(self: Tag) OpSpec {
            return switch (self) {
                .@"self-closure" => .{ .format = .r },
                .ret, .@"call-self", .@"tail-call-self" => .{ .format = .r, .writes_a = false },
                .call, .@"tail-call" => .{ .format = .r_r, .writes_a = false },
                .@"const" => .{ .format = .r_u32, .imm = .const_idx },
                .@"const-string" => .{ .format = .r_u32, .imm = .string_idx },
                .@"load-slot" => .{ .format = .r_u32, .imm = .slot },
                .@"store-slot" => .{ .format = .r_u32, .writes_a = false, .imm = .slot },
                .@"push-handler" => .{ .format = .r_u32, .writes_a = false, .imm = .desc_idx },
                .@"make-table", .@"make-table-literal", .@"make-record", .@"make-closure", .@"col-order", .@"col-segment", .@"col-match", .@"col-nest", .@"col-nest-join", .@"col-apply", .@"col-reduce", .@"col-reduce-seg", .@"col-scan-seg", .@"reshape-pivot", .@"reshape-unpivot", .@"flatten-table", .@"parse-table", .@"table-from-records", .select, .slice => .{ .format = .r_u32, .imm = .desc_idx },
                .move, .@"pop-handler", .@"vec-seal", .reverse, .distinct, .not, .@"neg-int", .@"neg-float", .@"neg-decimal", .@"int-to-float", .@"int-to-decimal", .@"decimal-to-float", .@"float-to-decimal", .unbox, .@"variant-tag", .len => .{ .format = .r_r },
                .@"vec-alloc" => .{ .format = .r_r, .aux = .dt_flag },
                .@"make-variant" => .{ .format = .r_r_u16, .imm = .const_idx },
                .@"call-native" => .{ .format = .r_r_u16, .imm = .native_id },
                .@"add-int", .@"sub-int", .@"mul-int", .@"div-int", .@"mod-int", .@"add-float", .@"sub-float", .@"mul-float", .@"div-float", .@"add-decimal", .@"sub-decimal", .@"mul-decimal", .@"div-decimal", .@"eq-int", .@"lt-int", .@"le-int", .@"gt-int", .@"ge-int", .@"eq-float", .@"lt-float", .@"le-float", .@"gt-float", .@"ge-float", .@"eq-decimal", .@"lt-decimal", .@"le-decimal", .@"gt-decimal", .@"ge-decimal", .@"date-diff", .@"date-add", .@"time-add", .@"combine-datetime", .@"eq-value", .@"lt-value", .@"le-value", .@"gt-value", .@"ge-value", .perform, .@"resume", .@"col-compact", .@"col-gather", .@"col-take", .get, .@"get-row" => .{ .format = .r_r_r },
                .@"col-constant", .@"table-apply" => .{ .format = .r_r_r, .aux = .dt_flag },
                .@"col-coalesce" => .{ .format = .r_r_r, .aux = .dt_only },
                .@"get-imm", .@"get-row-imm", .@"slice-tail", .@"make-presentation" => .{ .format = .r_r_u16, .imm = .u16_val },
                .@"table-column-meta" => .{ .format = .r_r_u16, .imm = .u16_val, .aux = .col_lane },
                .set => .{ .format = .r_r_r, .writes_a = false },
                .assert => .{ .format = .r_r_r, .writes_a = false, .aux = .assert_info },
                .jmp => .{ .format = .i32, .writes_a = false, .imm = .jump_offset },
                .@"jmp-if-zero" => .{ .format = .r_i32, .writes_a = false, .imm = .jump_offset },
            };
        }

        pub fn expectedDescriptorTag(self: Tag) ?std.meta.Tag(OpDesc) {
            return switch (self) {
                .@"make-table" => .make_table,
                .@"make-table-literal" => .make_table_literal,
                .@"make-record" => .make_record,
                .@"make-closure" => .make_closure,
                .@"col-order" => .col_order,
                .@"col-segment" => .col_segment,
                .@"col-match" => .col_match,
                .@"col-nest" => .col_nest,
                .@"col-nest-join" => .col_nest_join,
                .@"col-apply" => .col_apply,
                .@"col-reduce" => .col_reduce,
                .@"col-reduce-seg" => .col_reduce_seg,
                .@"col-scan-seg" => .col_scan_seg,
                .@"reshape-pivot" => .reshape_pivot,
                .@"reshape-unpivot" => .reshape_unpivot,
                .@"flatten-table" => .flatten_table,
                .@"parse-table" => .parse_table,
                .@"table-from-records" => .table_from_records,
                .select => .select,
                .slice => .slice,
                .@"push-handler" => .push_handler,
                else => null,
            };
        }
    };

    pub inline fn abc(tag: Tag, a: Register, b: u16, c: u16) Code {
        return .{ .tag = tag, .a = a, .b = b, .c = c };
    }

    pub inline fn abcAux(tag: Tag, aux: u8, a: Register, b: u16, c: u16) Code {
        return .{ .tag = tag, .aux = aux, .a = a, .b = b, .c = c };
    }

    pub inline fn au32(tag: Tag, a: Register, val: u32) Code {
        var code = Code{ .tag = tag, .a = a };
        code.setU32(val);
        return code;
    }

    pub inline fn ai32(tag: Tag, a: Register, val: i32) Code {
        var code = Code{ .tag = tag, .a = a };
        code.setI32(val);
        return code;
    }

    pub inline fn getU32(self: Code) u32 {
        return (@as(u32, self.c) << 16) | self.b;
    }

    pub inline fn setU32(self: *Code, val: u32) void {
        self.b = @truncate(val);
        self.c = @intCast(val >> 16);
    }

    pub inline fn getI32(self: Code) i32 {
        return @bitCast(self.getU32());
    }

    pub inline fn setI32(self: *Code, val: i32) void {
        self.setU32(@bitCast(val));
    }

    pub inline fn dtFlagAux(dt: object_mod.DataType, nullable: bool) u8 {
        std.debug.assert(@backingInt(dt) < 128);
        return @backingInt(dt) | (@as(u8, @intFromBool(nullable)) << 7);
    }

    pub inline fn auxDataType(self: Code) object_mod.DataType {
        return @fromBackingInt(self.aux & 0x7F);
    }

    pub inline fn auxNullable(self: Code) bool {
        return (self.aux >> 7) != 0;
    }

    pub inline fn auxColLane(self: Code) TableColumnLane {
        return @fromBackingInt(@intCast(self.aux));
    }

    pub inline fn assertAux(got_is_obj: bool, expected_is_obj: bool) u8 {
        return @as(u8, @intFromBool(got_is_obj)) | (@as(u8, @intFromBool(expected_is_obj)) << 1);
    }

    pub inline fn auxGotIsObject(self: Code) bool {
        return (self.aux & 1) != 0;
    }

    pub inline fn auxExpectedIsObject(self: Code) bool {
        return ((self.aux >> 1) & 1) != 0;
    }
};

pub const VerifyError = error{
    InvalidHeader,
    RegisterOutOfBounds,
    ConstantOutOfBounds,
    StringOutOfBounds,
    DescriptorOutOfBounds,
    DescriptorTagMismatch,
    JumpOutOfBounds,
};

fn checkReg(reg: Register, max_regs: u16) VerifyError!void {
    if (reg >= max_regs) return error.RegisterOutOfBounds;
}

fn checkJumpTarget(code: []const Code, base_ip: usize, offset: i32) VerifyError!void {
    const target = @as(i64, @intCast(base_ip)) + @as(i64, offset);
    if (target < 0 or target >= @as(i64, @intCast(code.len))) return error.JumpOutOfBounds;
}

fn checkRegRange(range: DescRange(Register), proto: *const Prototype, max_regs: u16) VerifyError!void {
    if (!range.inBounds(proto.desc_regs.len)) return error.DescriptorOutOfBounds;
    for (range.slice(proto.desc_regs)) |r| try checkReg(r, max_regs);
}

fn checkOpDesc(desc: OpDesc, proto: *const Prototype, next_ip: usize, max_regs: u16) VerifyError!void {
    switch (desc) {
        .make_table => |d| {
            try checkReg(d.row_keys, max_regs);
            try checkReg(d.lineage_source, max_regs);
            if (!d.cols.inBounds(proto.desc_table_cols.len)) return error.DescriptorOutOfBounds;
            for (d.cols.slice(proto.desc_table_cols)) |c| {
                try checkReg(c.value, max_regs);
                try checkReg(c.key, max_regs);
                try checkReg(c.presentation, max_regs);
            }
        },
        .make_table_literal => |d| try checkRegRange(d.cols, proto, max_regs),
        .make_record => |d| try checkRegRange(d.fields, proto, max_regs),
        .make_closure => |d| try checkRegRange(d.captures, proto, max_regs),
        .col_order => |d| try checkRegRange(d.keys, proto, max_regs),
        .col_segment => |regs| try checkRegRange(regs, proto, max_regs),
        .col_match => |d| {
            if (d.regs.len != @as(usize, d.key_count) * 2) return error.DescriptorOutOfBounds;
            try checkRegRange(d.regs, proto, max_regs);
        },
        .col_nest => |d| {
            try checkReg(d.starts, max_regs);
            if (d.regs.len != @as(usize, d.col_count) * 2) return error.DescriptorOutOfBounds;
            try checkRegRange(d.regs, proto, max_regs);
        },
        .col_nest_join => |d| {
            if (d.regs.len != @as(usize, d.col_count) * 2 + @as(usize, d.key_count) * 2) return error.DescriptorOutOfBounds;
            try checkRegRange(d.regs, proto, max_regs);
        },
        .col_apply => |d| {
            try checkReg(d.closure, max_regs);
            try checkRegRange(d.inputs, proto, max_regs);
            if (d.mask) |m| try checkReg(m, max_regs);
        },
        .col_reduce => |d| try checkReg(d.col, max_regs),
        .col_reduce_seg, .col_scan_seg => |d| {
            try checkReg(d.values, max_regs);
            try checkReg(d.starts, max_regs);
        },
        .reshape_pivot => |d| {
            try checkReg(d.table, max_regs);
            if (!d.keys.inBounds(proto.desc_u32s.len)) return error.DescriptorOutOfBounds;
        },
        .reshape_unpivot => |d| {
            try checkReg(d.table, max_regs);
            if (!d.indexes.inBounds(proto.desc_u32s.len) or d.key_count > d.indexes.len) return error.DescriptorOutOfBounds;
        },
        .flatten_table => |d| try checkReg(d.table, max_regs),
        .parse_table => |d| try checkReg(d.bytes, max_regs),
        .table_from_records => |d| {
            try checkReg(d.records, max_regs);
            try checkReg(d.row_keys, max_regs);
        },
        .select => |d| {
            try checkReg(d.cond, max_regs);
            try checkReg(d.then_reg, max_regs);
            try checkReg(d.else_reg, max_regs);
        },
        .slice => |d| {
            try checkReg(d.receiver, max_regs);
            try checkReg(d.start, max_regs);
            try checkReg(d.end, max_regs);
        },
        .push_handler => |d| {
            try checkReg(d.handler, max_regs);
            try checkReg(d.effect, max_regs);
            try checkJumpTarget(proto.code, next_ip, d.pad_offset);
        },
    }
}

/// Validates a prototype's structural invariants: register bounds (including `OpDesc` operands),
/// constant/string/descriptor pool bounds and descriptor tags, and jump / handler landing-pad targets.
pub fn verifyPrototype(proto: *const Prototype) VerifyError!void {
    if (proto.num_params > proto.max_registers) return error.InvalidHeader;
    const code = proto.code;
    const max_regs = proto.max_registers;

    for (code, 0..) |inst, ip| {
        const spec = inst.tag.spec();

        switch (spec.format) {
            .i32 => {},
            .r, .r_u32, .r_i32 => try checkReg(inst.a, max_regs),
            .r_r, .r_r_u16 => {
                try checkReg(inst.a, max_regs);
                try checkReg(inst.b, max_regs);
            },
            .r_r_r => {
                try checkReg(inst.a, max_regs);
                try checkReg(inst.b, max_regs);
                try checkReg(inst.c, max_regs);
            },
        }

        const next_ip = ip + 1;
        switch (spec.imm) {
            .none, .u16_val, .native_id, .slot => {},
            .const_idx => {
                const idx: usize = if (spec.format == .r_r_u16) inst.c else inst.getU32();
                if (idx >= proto.constants.len) return error.ConstantOutOfBounds;
            },
            .string_idx => if (inst.getU32() >= proto.string_constants.len) return error.StringOutOfBounds,
            .desc_idx => {
                const idx = inst.getU32();
                if (idx >= proto.descriptors.len) return error.DescriptorOutOfBounds;
                const expected = inst.tag.expectedDescriptorTag() orelse return error.DescriptorTagMismatch;
                if (std.meta.activeTag(proto.descriptors[idx]) != expected) return error.DescriptorTagMismatch;
                try checkOpDesc(proto.descriptors[idx], proto, next_ip, max_regs);
            },
            .jump_offset => try checkJumpTarget(code, next_ip, inst.getI32()),
        }

        if (inst.tag == .@"make-presentation") {
            if (@as(usize, inst.b) + @as(usize, inst.c) >= max_regs) return error.RegisterOutOfBounds;
        }
    }
}

pub const CellId = u128;

/// Maps an instruction back to the source atom of the expression it came from. The origin is
/// opaque to the runtime; the compiler stores atom bits in it.
pub const SourceMap = struct {
    ip_offset: u32,
    origin: u64,
};

/// Bundled register indices for one column of a derived table (`OpDesc.make_table`).
pub const TableColRegs = struct {
    value: Register,
    key: Register,
    presentation: Register,
};

/// Contiguous slice range inside one of `Prototype`'s flat descriptor payload pools.
pub fn DescRange(comptime T: type) type {
    return struct {
        start: u32 = 0,
        len: u16 = 0,

        pub fn slice(self: @This(), pool: []const T) []const T {
            return pool[self.start..][0..self.len];
        }

        pub fn inBounds(self: @This(), pool_len: usize) bool {
            return @as(usize, self.start) + @as(usize, self.len) <= pool_len;
        }
    };
}

/// Segment reduction/scan payload shared by `col_reduce_seg` and `col_scan_seg`.
pub const SegReduceDesc = struct {
    values: Register,
    starts: Register,
    reducer: object_mod.Reducer,
    dt: object_mod.DataType,
    count_mode: object_mod.CountMode = .rows,
    offset: u8 = 0,
};

/// Typed static metadata and operand-register descriptors owned by a `Prototype`, referenced by
/// 32-bit index from descriptor-backed opcodes. Variable-length register/index slices live in
/// `Prototype`'s flat payload pools (`desc_regs`, `desc_table_cols`, `desc_u32s`) so descriptors
/// require zero per-entry heap allocations.
pub const OpDesc = union(enum) {
    make_table: struct {
        schema: *object_mod.Schema,
        row_keys: Register,
        lineage_source: Register,
        cols: DescRange(TableColRegs),
    },
    make_table_literal: struct {
        schema: *object_mod.Schema,
        row_keys: *object_mod.Column,
        row_count: u32,
        origin_module: u32,
        origin_atom: u64,
        key_lineage: u8 = 0,
        owner_lineage: u8 = 0,
        cols: DescRange(Register),
    },
    make_record: struct {
        schema: *object_mod.Schema,
        fields: DescRange(Register),
    },
    make_closure: struct {
        proto: *const Prototype,
        captures: DescRange(Register),
    },
    col_order: struct {
        keys: DescRange(Register),
        descending: u64,
    },
    col_segment: DescRange(Register),
    col_match: struct {
        /// `[key_count sorted keys, key_count probe keys]`.
        regs: DescRange(Register),
        key_count: u16,
    },
    col_nest: struct {
        schema: *object_mod.Schema,
        starts: Register,
        /// `[col_count columns, col_count programs]`.
        regs: DescRange(Register),
        col_count: u16,
    },
    col_nest_join: struct {
        schema: *object_mod.Schema,
        /// `[col_count columns, col_count programs, key_count sorted, key_count probe]`.
        regs: DescRange(Register),
        col_count: u16,
        key_count: u16,
    },
    col_apply: struct {
        closure: Register,
        inputs: DescRange(Register),
        mask: ?Register = null,
        dt: object_mod.DataType,
        nullable: bool,
    },
    col_reduce: struct {
        col: Register,
        reducer: object_mod.Reducer,
        dt: object_mod.DataType,
        count_mode: object_mod.CountMode = .rows,
    },
    col_reduce_seg: SegReduceDesc,
    col_scan_seg: SegReduceDesc,
    reshape_pivot: struct {
        table: Register,
        keys: DescRange(u32),
        axis: u32,
        value: u32,
        reducer: object_mod.Reducer,
        dt: object_mod.DataType,
    },
    reshape_unpivot: struct {
        schema: *object_mod.Schema,
        table: Register,
        /// `[key_count key indexes, source_count source indexes]`.
        indexes: DescRange(u32),
        key_count: u16,
    },
    flatten_table: struct {
        schema: *object_mod.Schema,
        table: Register,
        nest_index: u32,
    },
    parse_table: struct {
        schema: *object_mod.Schema,
        bytes: Register,
        format: u8,
        dynamic: bool,
    },
    table_from_records: struct {
        schema: *object_mod.Schema,
        records: Register,
        row_keys: Register,
    },
    select: struct {
        cond: Register,
        then_reg: Register,
        else_reg: Register,
        /// Non-nullable flat DataType for `vm_batch`, or null when nullable/non-flat.
        dt: ?object_mod.DataType = null,
    },
    slice: struct {
        receiver: Register,
        start: Register,
        end: Register,
    },
    push_handler: struct {
        handler: Register,
        effect: Register,
        pad_offset: i32,
        inlineable: bool,
    },

    pub fn eql(a: OpDesc, a_proto: *const Prototype, b: OpDesc, b_proto: *const Prototype) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            inline else => |pa, tag| eqlValue(pa, a_proto, @field(b, @tagName(tag)), b_proto),
        };
    }

    fn eqlValue(a: anytype, a_proto: *const Prototype, b: @TypeOf(a), b_proto: *const Prototype) bool {
        const T = @TypeOf(a);
        if (T == *object_mod.Schema or T == *object_mod.Column) return object_mod.equalObject(a, b, .reactive);
        if (T == DescRange(Register)) return std.mem.eql(Register, a.slice(a_proto.desc_regs), b.slice(b_proto.desc_regs));
        if (T == DescRange(u32)) return std.mem.eql(u32, a.slice(a_proto.desc_u32s), b.slice(b_proto.desc_u32s));
        if (T == DescRange(TableColRegs)) {
            const sa = a.slice(a_proto.desc_table_cols);
            const sb = b.slice(b_proto.desc_table_cols);
            if (sa.len != sb.len) return false;
            for (sa, sb) |ea, eb| {
                if (!std.meta.eql(ea, eb)) return false;
            }
            return true;
        }
        return switch (@typeInfo(T)) {
            .@"struct" => |s| blk: {
                inline for (s.field_names) |name| {
                    if (!eqlValue(@field(a, name), a_proto, @field(b, name), b_proto)) break :blk false;
                }
                break :blk true;
            },
            else => a == b,
        };
    }
};

/// Shared ownership group for mutually recursive prototype cycles (generic mutual recursion).
/// Every member prototype points to the same group; retaining or releasing any member adjusts
/// `group.refs`, and the whole cycle frees together when the last external reference drops.
pub const ProtoGroup = struct {
    protos: []const *Prototype,
    refs: u32 = 1,
};

/// Runtime equality, hashing, and ownership kind for an untyped 64-bit value slot
/// (used by `Prototype.capture_kinds` for closures and `Variant.payload_kind` for variants).
pub const SlotKind = enum(u8) {
    bits = 0,
    float = 1,
    decimal = 2,
    object = 3,
};

pub inline fn packVariantMeta(tag: u32, kind: SlotKind) u64 {
    return (@as(u64, tag) << 2) | @as(u64, @backingInt(kind));
}

pub inline fn unpackVariantTag(meta: u64) u32 {
    return @intCast(meta >> 2);
}

pub inline fn unpackVariantKind(meta: u64) SlotKind {
    return @fromBackingInt(@intCast(@as(u8, @truncate(meta & 0b11))));
}

pub const Prototype = struct {
    name: []const u8,
    cell_id: ?CellId = null,
    code: []const Code,
    constants: []const u64,
    source_map: []const SourceMap,
    max_registers: u16,
    num_params: u16,
    read_slots: []const u16 = &.{},
    write_slots: []const u16 = &.{},
    object_slots: []const u16 = &.{},
    capture_kinds: []const SlotKind = &.{},
    result_is_object: bool = false,
    string_constants: []const []const u8 = &.{},
    owned_objects: []const u64 = &.{},
    descriptors: []const OpDesc = &.{},
    desc_regs: []const Register = &.{},
    desc_table_cols: []const TableColRegs = &.{},
    desc_u32s: []const u32 = &.{},
    children: []const *Prototype = &.{},
    /// Non-null when this prototype belongs to a mutually recursive cycle; `group.refs` then
    /// governs lifetime instead of `self.refs`.
    group: ?*ProtoGroup = null,
    /// How many parents reference this prototype (a closure child, after inlining, can have several)
    /// plus any top-level owner. Inlining a closure-building body copies a closure op, so the inner
    /// child gains parents; release drops one reference and frees only when the last is gone.
    refs: u32 = 1,

    pub fn slotIsObject(self: *const Prototype, slot: u16) bool {
        for (self.object_slots) |object_slot| {
            if (object_slot == slot) return true;
        }
        return false;
    }

    pub fn retain(self: *Prototype) void {
        if (self.group) |group| {
            std.debug.assert(group.refs > 0);
            group.refs += 1;
            return;
        }
        std.debug.assert(self.refs > 0);
        self.refs += 1;
    }

    /// Drops one reference; frees the prototype (or its whole cycle group) and releases external
    /// children when the refcount reaches 0.
    pub fn release(self: *Prototype, allocator: std.mem.Allocator) void {
        if (self.group) |group| {
            std.debug.assert(group.refs > 0);
            group.refs -= 1;
            if (group.refs > 0) return;
            for (group.protos) |member| member.destroyFields(allocator);
            for (group.protos) |member| allocator.destroy(member);
            allocator.free(group.protos);
            allocator.destroy(group);
            return;
        }
        std.debug.assert(self.refs > 0);
        self.refs -= 1;
        if (self.refs > 0) return;
        self.destroyFields(allocator);
        allocator.destroy(self);
    }

    fn destroyFields(self: *Prototype, allocator: std.mem.Allocator) void {
        if (self.name.len > 0) allocator.free(self.name);
        if (self.code.len > 0) allocator.free(self.code);
        if (self.constants.len > 0) allocator.free(self.constants);
        if (self.source_map.len > 0) allocator.free(self.source_map);
        if (self.read_slots.len > 0) allocator.free(self.read_slots);
        if (self.write_slots.len > 0) allocator.free(self.write_slots);
        if (self.object_slots.len > 0) allocator.free(self.object_slots);
        if (self.capture_kinds.len > 0) allocator.free(self.capture_kinds);
        for (self.string_constants) |bytes| allocator.free(bytes);
        if (self.string_constants.len > 0) allocator.free(self.string_constants);
        if (self.descriptors.len > 0) allocator.free(self.descriptors);
        if (self.desc_regs.len > 0) allocator.free(self.desc_regs);
        if (self.desc_table_cols.len > 0) allocator.free(self.desc_table_cols);
        if (self.desc_u32s.len > 0) allocator.free(self.desc_u32s);
        for (self.owned_objects) |bits| {
            object_mod.release(object_mod.ptrFromInt(*anyopaque, bits), allocator);
        }
        if (self.owned_objects.len > 0) allocator.free(self.owned_objects);
        for (self.children) |child| child.release(allocator);
        if (self.children.len > 0) allocator.free(self.children);
    }

    pub fn freeSlice(allocator: std.mem.Allocator, protos: []*Prototype) void {
        for (protos) |p| p.release(allocator);
        allocator.free(protos);
    }

    const ProtoPair = struct { a: *const Prototype, b: *const Prototype };

    /// Structural byte-equality of prototypes, used to keep untouched cells running across
    /// recompiles. Owned objects (emit-built schemas) and pointer constants referencing them
    /// compare by content, since their addresses change every compile. Tracks visited `(a, b)`
    /// pairs so mutually recursive `ProtoGroup` cycles terminate safely.
    pub fn eql(a: *const Prototype, b: *const Prototype) bool {
        var seen: [64]ProtoPair = undefined;
        var seen_len: usize = 0;
        return eqlVisited(a, b, &seen, &seen_len);
    }

    fn eqlVisited(a: *const Prototype, b: *const Prototype, seen: *[64]ProtoPair, seen_len: *usize) bool {
        if (a == b) return true;
        for (seen[0..seen_len.*]) |pair| {
            if (pair.a == a and pair.b == b) return true;
        }
        if (seen_len.* == seen.len) return false;
        seen[seen_len.*] = .{ .a = a, .b = b };
        seen_len.* += 1;

        if (!(std.mem.eql(Code, a.code, b.code) and
            std.mem.eql(u16, a.read_slots, b.read_slots) and
            std.mem.eql(u16, a.write_slots, b.write_slots) and
            std.mem.eql(u16, a.object_slots, b.object_slots) and
            std.mem.eql(SlotKind, a.capture_kinds, b.capture_kinds) and
            a.num_params == b.num_params and
            a.max_registers == b.max_registers and
            a.result_is_object == b.result_is_object)) return false;

        if (a.string_constants.len != b.string_constants.len) return false;
        for (a.string_constants, b.string_constants) |sa, sb| {
            if (!std.mem.eql(u8, sa, sb)) return false;
        }

        if (a.children.len != b.children.len) return false;
        for (a.children, b.children) |ca, cb| {
            if (!eqlVisited(ca, cb, seen, seen_len)) return false;
        }

        if (a.owned_objects.len != b.owned_objects.len) return false;
        for (a.owned_objects, b.owned_objects) |oa, ob| {
            if (ownedObjectEql(a, b, oa, ob, seen, seen_len)) continue;
            if (!object_mod.reactiveValuesEqual(oa, ob)) return false;
        }

        if (a.descriptors.len != b.descriptors.len) return false;
        for (a.descriptors, b.descriptors) |da, db| {
            if (da == .make_closure and db == .make_closure) {
                const ca = da.make_closure;
                const cb = db.make_closure;
                if (!std.mem.eql(Register, ca.captures.slice(a.desc_regs), cb.captures.slice(b.desc_regs))) return false;
                if (!eqlVisited(ca.proto, cb.proto, seen, seen_len)) return false;
                continue;
            }
            if (!da.eql(a, db, b)) return false;
        }

        if (a.constants.len != b.constants.len) return false;
        for (a.constants, b.constants) |ca, cb| {
            if (ca == cb) continue;
            if (valueEql(a, b, ca, cb, seen, seen_len)) continue;
            const a_owned = for (a.owned_objects) |bits| {
                if (bits == ca) break true;
            } else false;
            const b_owned = for (b.owned_objects) |bits| {
                if (bits == cb) break true;
            } else false;
            if (!(a_owned and b_owned)) return false;
            if (ownedObjectEql(a, b, ca, cb, seen, seen_len)) continue;
            if (!object_mod.reactiveValuesEqual(ca, cb)) return false;
        }
        return true;
    }

    fn valueEql(a_parent: *const Prototype, b_parent: *const Prototype, a: u64, b: u64, seen: *[64]ProtoPair, seen_len: *usize) bool {
        if (a == b) return true;
        if (childProtoForBits(a_parent, a)) |a_child| {
            if (childProtoForBits(b_parent, b)) |b_child| return eqlVisited(a_child, b_child, seen, seen_len);
        }
        return false;
    }

    fn childProtoForBits(parent: *const Prototype, bits: u64) ?*const Prototype {
        for (parent.children) |child| {
            if (object_mod.intFromPtr(child) == bits) return child;
        }
        if (parent.group) |group| {
            for (group.protos) |member| {
                if (object_mod.intFromPtr(member) == bits) return member;
            }
        }
        return null;
    }

    fn ownedObjectEql(a_parent: *const Prototype, b_parent: *const Prototype, a: u64, b: u64, seen: *[64]ProtoPair, seen_len: *usize) bool {
        if (!object_mod.isHeapBits(a) or !object_mod.isHeapBits(b)) return false;
        const a_header = object_mod.ptrFromInt(*object_mod.ObjectHeader, a);
        const b_header = object_mod.ptrFromInt(*object_mod.ObjectHeader, b);
        if (a_header.type_tag != b_header.type_tag) return false;
        if (a_header.type_tag != .closure) return false;

        const a_closure = object_mod.ptrFromInt(*object_mod.ClosureObject, a);
        const b_closure = object_mod.ptrFromInt(*object_mod.ClosureObject, b);
        if (a_closure.captures_len != b_closure.captures_len) return false;
        if (!eqlVisited(a_closure.proto, b_closure.proto, seen, seen_len)) return false;

        const a_captures = a_closure.capturesPtr()[0..a_closure.captures_len];
        const b_captures = b_closure.capturesPtr()[0..b_closure.captures_len];
        for (a_captures, b_captures) |a_capture, b_capture| {
            if (!valueEql(a_parent, b_parent, a_capture, b_capture, seen, seen_len)) return false;
        }
        return true;
    }
};

test "code word is 64-bit with u16 registers and 32-bit immediates" {
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Code));

    const wide = Code.au32(.@"const", 512, 0x1234_5678);
    try std.testing.expectEqual(@as(Register, 512), wide.a);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), wide.getU32());

    const jump = Code.ai32(.@"jmp-if-zero", 400, -70_000);
    try std.testing.expectEqual(@as(Register, 400), jump.a);
    try std.testing.expectEqual(@as(i32, -70_000), jump.getI32());
}

test "verifyPrototype checks registers, immediates, jumps, and descriptors" {
    const valid = Prototype{
        .name = "ok",
        .code = &.{
            Code.abc(.@"slice-tail", 0, 1, 300), // c=300 is a u16 immediate, not a register
            Code.ai32(.@"jmp-if-zero", 0, 1),
            Code.abc(.move, 0, 1, 0),
            Code.abc(.ret, 0, 0, 0),
        },
        .constants = &.{},
        .source_map = &.{},
        .max_registers = 2,
        .num_params = 2,
    };
    try verifyPrototype(&valid);

    // High u16 register valid within max_registers
    const wide = Prototype{
        .name = "wide",
        .code = &.{
            Code.abc(.move, 300, 301, 0),
            Code.abc(.ret, 300, 0, 0),
        },
        .constants = &.{},
        .source_map = &.{},
        .max_registers = 302,
        .num_params = 0,
    };
    try verifyPrototype(&wide);

    // Out-of-bounds register in normal operand
    var bad_reg = valid;
    bad_reg.code = &.{Code.abc(.move, 0, 2, 0)};
    try std.testing.expectError(error.RegisterOutOfBounds, verifyPrototype(&bad_reg));

    // Out-of-bounds register in select descriptor
    var bad_select = valid;
    bad_select.code = &.{Code.au32(.select, 0, 0)};
    bad_select.descriptors = &.{.{ .select = .{ .cond = 0, .then_reg = 1, .else_reg = 2 } }};
    try std.testing.expectError(error.RegisterOutOfBounds, verifyPrototype(&bad_select));

    // Out-of-bounds constant pool index (r_u32 and r_r_u16 make-variant)
    var bad_const = valid;
    bad_const.code = &.{Code.au32(.@"const", 0, 0)};
    try std.testing.expectError(error.ConstantOutOfBounds, verifyPrototype(&bad_const));

    var bad_variant_const = valid;
    bad_variant_const.code = &.{Code.abc(.@"make-variant", 0, 1, 0)};
    try std.testing.expectError(error.ConstantOutOfBounds, verifyPrototype(&bad_variant_const));

    // Out-of-bounds jump target and push-handler landing pad
    var bad_jump = valid;
    bad_jump.code = &.{Code.ai32(.jmp, 0, 5)};
    try std.testing.expectError(error.JumpOutOfBounds, verifyPrototype(&bad_jump));

    var bad_handler = valid;
    bad_handler.code = &.{Code.au32(.@"push-handler", 0, 0)};
    bad_handler.descriptors = &.{.{ .push_handler = .{ .handler = 0, .effect = 1, .pad_offset = 1, .inlineable = true } }};
    try std.testing.expectError(error.JumpOutOfBounds, verifyPrototype(&bad_handler));

    // Descriptor tag mismatch
    var bad_desc = valid;
    bad_desc.code = &.{Code.au32(.@"col-order", 0, 0)};
    bad_desc.descriptors = &.{.{ .col_segment = .{ .start = 0, .len = 1 } }};
    bad_desc.desc_regs = &.{0};
    try std.testing.expectError(error.DescriptorTagMismatch, verifyPrototype(&bad_desc));

    // Descriptor range out of bounds
    var bad_desc_range = valid;
    bad_desc_range.code = &.{Code.au32(.@"col-segment", 0, 0)};
    bad_desc_range.descriptors = &.{.{ .col_segment = .{ .start = 0, .len = 2 } }};
    bad_desc_range.desc_regs = &.{0};
    try std.testing.expectError(error.DescriptorOutOfBounds, verifyPrototype(&bad_desc_range));
}
