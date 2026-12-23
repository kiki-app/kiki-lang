//! Block-argument SSA program.
//!
//! Blocks accept explicit `.arg` parameters filled by incoming `.jump` terminators (no phi nodes).
//! Each operation's `ValueId` is its index in `Function.codes`.

const std = @import("std");
const bytecode = @import("../runtime/bytecode.zig");
const native_mod = @import("../runtime/native.zig");
const obj_mod = @import("../runtime/object.zig");
pub const plan = @import("plan.zig");
const source_mod = @import("../base/source.zig");
const type_abi = @import("../runtime/type_abi.zig");
const type_table = @import("../runtime/type_table.zig");

pub const TableColumnLane = bytecode.TableColumnLane;
pub const TypeId = type_table.TypeId;

const Atom = source_mod.Atom;
const CellId = source_mod.CellId;

pub const ValueId = u32;

/// An operand slot that holds no value: a bare `count` aggregate has no value closure. It is not
/// a ValueId, so the value iterator skips it and no pass remaps or traces it as a reference.
pub const no_value: ValueId = std.math.maxInt(u32);
pub const BlockId = u32;

/// Coarse VM register class derived on demand from a value's `TypeId`.
pub const RegClass = enum(u8) {
    void,
    int,
    float,
    decimal,
    bool,
    object,
    option, // pointer-shaped like object: 0 is null, otherwise a box or the inner object

    pub fn isObject(self: RegClass) bool {
        return self == .object or self == .option;
    }
};

/// Sentinel `TypeId` for internal SSA heap objects that have no Kiki source type
/// (`Column*`, `Vector*`, handler closures).
pub const opaque_object: TypeId = @fromBackingInt(std.math.maxInt(u32));

/// Derives the coarse VM register class of an SSA value's `TypeId`.
pub fn regClass(types: *const type_table.Table, raw: TypeId) RegClass {
    if (raw == opaque_object) return .object;
    const ty = types.unfolded(raw);
    return switch (ty) {
        .none, .type, .void, .dynamic, .data, .err => .void,
        .int, .date, .time, .timestamp, .duration => .int,
        .float => .float,
        .decimal => .decimal,
        .bool => .bool,
        .string, .email, .url, .action, .view, .bytes, .chart => .object,
        _ => switch (types.get(ty)) {
            .list, .dict, .record, .table, .func, .task, .widget, .face => .object,
            .optional => .option,
            .variant => |rec| blk: {
                if (rec.tail != .none) break :blk .option;
                for (rec.fields) |field| {
                    if (types.unfolded(field.ty) != .void) break :blk .option;
                }
                break :blk .int;
            },
            else => .void,
        },
    };
}

pub const SlotKind = bytecode.SlotKind;
pub const packVariantMeta = bytecode.packVariantMeta;

pub fn slotKind(types: *const type_table.Table, raw: TypeId) SlotKind {
    return switch (regClass(types, raw)) {
        .object, .option => .object,
        .float => .float,
        .decimal => .decimal,
        .void, .int, .bool => .bits,
    };
}

pub fn dataTypeOf(types: *const type_table.Table, raw: TypeId) ?obj_mod.DataType {
    if (raw == opaque_object) return null;
    return type_abi.dataTypeFor(types, raw);
}

pub fn isNullable(types: *const type_table.Table, raw: TypeId) bool {
    if (raw == opaque_object) return false;
    return types.typeIsNullable(raw);
}

pub const OpTag = enum(u8) {
    // zig fmt: off
    // Basic
    arg,                         // Block argument filled by incoming jumps
    get_slot,                    // Read cell slot. data = slot u16
    set_slot,                    // Write cell slot. a = value, data = slot u16

    // Constants
    const_val,                   // Scalar constant. data = 64-bit value bits
    const_str,                   // String constant. data = SymbolId
    const_list,                  // Constant list. b/c = [pair_words_len, pairs..., null_mask...]; data = list TypeId
    const_table,                 // Constant table. b/c = [rk_len, rk_words..., pair_words_len, pairs..., null_mask...]; data = table TypeId

    // Operator
    add,                         // Addition. a = lhs, b = rhs
    sub,                         // Subtraction. a = lhs, b = rhs
    mul,                         // Multiplication. a = lhs, b = rhs
    div,                         // Division. a = lhs, b = rhs
    mod,                         // Modulo. a = lhs, b = rhs
    neg,                         // Negate. a = operand
    eq,                          // Equal. a = lhs, b = rhs
    lt,                          // Less than. a = lhs, b = rhs
    le,                          // Less or equal. a = lhs, b = rhs
    gt,                          // Greater than. a = lhs, b = rhs
    ge,                          // Greater or equal. a = lhs, b = rhs
    not,                         // Logical not. a = operand
    select,                      // Ternary select. a = cond, b = then, c = else

    // Time
    date_diff,                   // Date difference. a = lhs, b = rhs
    date_add,                    // Date add duration. a = lhs, b = rhs
    time_add,                    // Time add duration. a = lhs, b = rhs
    combine_datetime,            // Combine date and time. a = lhs, b = rhs

    // Type
    cast,                        // Type cast. a = operand
    unbox,                       // Optional unbox. a = present optional

    // Variant
    make_variant,                // Pack variant. a = payload, data = variant metadata
    variant,                     // Read variant tag. a = variant

    // Data
    make_vector,                 // Vector from extra elements. b/c = Extra values, data = DataType | nullable << 8
    make_record,                 // Record from extra fields. b/c = Extra values, data = TypeId
    make_table,                  // Table from extra cells. b/c = [rk_len, rk_words..., cells_or_cols...]; data = TypeId | ((rows + 1) << 32) if pre-sealed cols
    get_field,                   // Total record field or table column load. a = receiver, data = canonical slot u32
    get_item,                    // Partial sequence element load (may trap OOB). a = receiver, data = index u32
    get_row,                     // Table row load. a = receiver, data = row index u32
    len,                         // Sequence length. a = receiver
    slice_tail,                  // Slice tail. a = receiver, data = count to drop u32
    slice,                       // Slice range. a = receiver, b = start, c = end
    get_at,                      // List item at dynamic index. a = receiver, b = index
    get_row_at,                  // Table row at dynamic index. a = table, b = index
    vec_alloc,                   // Empty vector of dynamic length. a = len, data = DataType | nullable << 8
    vec_set,                     // Write vector cell. a = vector, b = index, c = value
    vec_seal,                    // Wrap filled vector as list Column. a = vector, data = DataType

    // Function & Effects
    closure,                     // Build closure. b/c = Extra captures, data = child function index u32
    call,                        // Call closure. a = callee, b/c = Extra args, data = 1 if may perform effect
    tail_call,                   // Tail call closure. a = callee, b/c = Extra args, data = 1 if may perform effect
    call_self,                   // Direct self-recursion. b/c = Extra args, data = 1 if may perform effect
    tail_call_self,              // Tail-recursive self-recursion. b/c = Extra args, data = 1 if may perform effect
    call_native,                 // Call native. a = 1 if raises, b/c = Extra args, data = native id u16
    perform,                     // Perform effect. a = effect id, b = payload
    @"resume",                   // Resume continuation. a = fiber, b = reply
    handle_push,                 // Push handler. a = handler closure, b = effect id, data = 1 if inlineable
    handle_pop,                  // Pop handler. a = rest, b = matching handle_push

    // Terminator & Assertion
    branch,                      // Conditional branch. a = cond, b = then BlockId, c = else BlockId
    jump,                        // Unconditional jump. b/c = Extra block args, data = target BlockId
    ret,                         // Return. a = value
    assert,                      // Runtime assert. a = cond, b = got, c = expected

    // Relational (embedded logical query plan)
    exec_plan,                   // Execute logical query plan. a = PlanId, b/c = Extra input ValueIds, data = result TypeId
    reverse,                     // Reverse table/list. a = sequence
    distinct,                    // Distinct list. a = list

    // Column (physical plan)
    col_constant,                // Broadcast scalar b to a.len Column. data = applyData(dt, nullable)
    col_compact,                 // Compact column by bool mask. a = Column, b = mask Column
    col_order,                   // Order permutation from key Columns. b/c = Extra keys, data = descending mask u64
    col_gather,                  // Gather rows by permutation. a = Column, b = permutation Column
    col_coalesce,                // Fill nulls with fallback scalar. a = nullable Column, b = fallback, data = DataType
    col_reduce,                  // Reduce column. a = Column, data = packed ReduceMeta
    col_segment,                 // Segment sorted keys. b/c = Extra key Columns, data = descending mask u64
    col_reduce_seg,              // Reduce by segment. a = Column, b = starts Column, data = packed ReduceMeta
    col_scan_seg,                // Running reduce by segment. a = Column, b = starts Column, data = packed ReduceMeta
    col_nest,                    // Nest non-key columns. a = starts Column, b/c = Extra [m cols, m programs], data = sub-row TypeId
    col_nest_join,               // Nest equi-join. a = m, b/c = Extra [m cols, m programs, k sorted keys, k probe keys], data = sub-row TypeId
    col_match,                   // First match per probe row (-1 if none). b/c = Extra [k sorted keys, k probe keys]
    col_take,                    // Gather rows or null on -1. a = Column, b = index Column
    col_apply,                   // Row-wise batch evaluate. a = closure, b/c = Extra input Columns, data = applyData(dt, nullable)
    make_presentation,           // Immutable static program. a = packed spec, b/c = Extra payload args
    merge_presentation,          // Merge orthogonal static presentation categories. a = base, b = overlay
    without_seat,                // Strip seat attributes (control, label) for reducer output. a = program
    flatten,                     // Flatten nested table. a = table, b = nested column index, data = row TypeId
    table_column_meta,           // Column auxiliary lane. a = table, data = (lane << 32) | canonical_col_index
    table_apply,                 // Whole-row closure per row. a = table, b = closure, data = DataType
    table_from_records,          // Split records into table. a = records Column, b = row-key Column, data = row TypeId
    reshape_pivot,               // Dynamic pivot. a = table, b/c = Extra key indexes, data = packed PivotMeta
    reshape_unpivot,             // Explicit unpivot. a = table, b/c = Extra [key indexes..., source indexes...], data = packed UnpivotMeta
    make_table_cols,             // Derived table. a = row keys, b/c = Extra [source, keys..., pres..., cols...], data = row TypeId
    parse_table,                 // Parse bytes to table. a = bytes, b = dynamic flag, c = table format, data = result TypeId
    // zig fmt: on
};

pub const ExtraKind = enum {
    /// No extra payload.
    none,
    /// `b`/`c` = `[]ValueId` (all words are operand ValueIds).
    values,
    /// `b`/`c` = non-value `u32` data (`reshape_pivot`, `reshape_unpivot`).
    data_only,
    /// `const_list`: `b`/`c` = `[pair_words_len, pairs..., null_mask...]`.
    const_list,
    /// `const_table`: `b`/`c` = `[rk_len, rk_words..., pair_words_len, pairs..., null_mask...]`.
    const_table,
    /// `make_table`: `b`/`c` = `[rk_len, rk_words..., cell_or_col_values...]`.
    make_table,
};

pub const EffectClass = enum {
    /// Pure & total: speculatable and DCE-droppable.
    pure,
    /// Pure unless `ty == .decimal` (decimal arithmetic/casts can trap with DecimalOverflow).
    decimal_trapping,
    /// Pure read of a cell slot: DCE-droppable, speculatable only when `allow_slot_read`.
    slot_read,
    /// Pure allocation or query/column stage: DCE-droppable, not speculatable.
    alloc_or_query,
    /// May trap at runtime (`div`, `mod`, `unbox`, `get_item`, `get_row`, `slice`, `parse_table`, etc.):
    /// not speculatable and always a DCE root.
    may_trap,
    /// `.call_native`: pure if `!raises and !native_mod.mayFail(id)`, else trapping/effectful.
    native_call,
    /// Side-effecting, mutating, or control-flow op: not speculatable and always a DCE root.
    side_effect,
};

pub const OpInfo = struct {
    /// Number of direct ValueId operands in `a`, `b`, `c` (0..3).
    direct: u8 = 0,
    /// Layout of any extra-pool payload(s) attached to this op.
    extra: ExtraKind = .none,
    /// Purity, speculation safety, and DCE-root classification.
    effect: EffectClass = .pure,
    /// Whether this op terminates a basic block.
    terminator: bool = false,
    /// Whether `emit.zig` allocates a runtime register for this op's result.
    produces_value: bool = true,
    /// Whether `optimize.zig` same-block CSE may deduplicate this op.
    cseable: bool = false,
    /// Whether this op reads mutable heap (`vec_set` target) and must be fenced by heap epoch.
    reads_mutable_heap: bool = false,
    /// Whether this op may mutate heap (`vec_set`, `call`, `perform`, `resume`).
    mutates_heap: bool = false,
    /// Whether `inline.zig` allows this op inside an inlined callee body.
    inlineable: bool = true,
};

/// Per-`OpTag` operand layouts, purity/effect traits, CSE/inlining eligibility, and emission
/// properties. Exhaustive over `OpTag` at compile time.
pub const op_info: std.EnumArray(OpTag, OpInfo) = .init(.{
    // Basic
    .arg = .{ .effect = .side_effect },
    .get_slot = .{ .effect = .slot_read },
    .set_slot = .{ .direct = 1, .effect = .side_effect, .produces_value = false, .inlineable = false },

    // Constants
    .const_val = .{ .effect = .pure, .cseable = true },
    .const_str = .{ .effect = .pure, .cseable = true },
    .const_list = .{ .extra = .const_list, .effect = .pure },
    .const_table = .{ .extra = .const_table, .effect = .pure },

    // Operators
    .add = .{ .direct = 2, .effect = .decimal_trapping, .cseable = true },
    .sub = .{ .direct = 2, .effect = .decimal_trapping, .cseable = true },
    .mul = .{ .direct = 2, .effect = .decimal_trapping, .cseable = true },
    .div = .{ .direct = 2, .effect = .may_trap, .cseable = true },
    .mod = .{ .direct = 2, .effect = .may_trap, .cseable = true },
    .neg = .{ .direct = 1, .effect = .pure, .cseable = true },
    .eq = .{ .direct = 2, .effect = .pure, .cseable = true },
    .lt = .{ .direct = 2, .effect = .pure, .cseable = true },
    .le = .{ .direct = 2, .effect = .pure, .cseable = true },
    .gt = .{ .direct = 2, .effect = .pure, .cseable = true },
    .ge = .{ .direct = 2, .effect = .pure, .cseable = true },
    .not = .{ .direct = 1, .effect = .pure, .cseable = true },
    .select = .{ .direct = 3, .effect = .pure, .cseable = true },

    // Time
    .date_diff = .{ .direct = 2, .effect = .pure, .cseable = true },
    .date_add = .{ .direct = 2, .effect = .pure, .cseable = true },
    .time_add = .{ .direct = 2, .effect = .pure, .cseable = true },
    .combine_datetime = .{ .direct = 2, .effect = .pure, .cseable = true },

    // Type
    .cast = .{ .direct = 1, .effect = .decimal_trapping, .cseable = true },
    .unbox = .{ .direct = 1, .effect = .may_trap, .cseable = true },

    // Variant (small fixed-size fiber-heap allocations stay `.pure` so `blend` can if-convert them)
    .make_variant = .{ .direct = 1, .effect = .pure },
    .variant = .{ .direct = 1, .effect = .pure, .cseable = true },

    // Data (small literal constructors `make_vector`/`make_record` stay `.pure` for `blend`)
    .make_vector = .{ .extra = .values, .effect = .pure },
    .make_record = .{ .extra = .values, .effect = .pure },
    .make_table = .{ .extra = .make_table, .effect = .alloc_or_query },
    .get_field = .{ .direct = 1, .effect = .pure, .cseable = true },
    .get_item = .{ .direct = 1, .effect = .may_trap, .cseable = true, .reads_mutable_heap = true },
    .get_row = .{ .direct = 1, .effect = .may_trap, .cseable = true },
    .len = .{ .direct = 1, .effect = .pure, .cseable = true },
    .slice_tail = .{ .direct = 1, .effect = .may_trap, .cseable = true },
    .slice = .{ .direct = 3, .effect = .may_trap },
    .get_at = .{ .direct = 2, .effect = .may_trap, .cseable = true, .reads_mutable_heap = true },
    .get_row_at = .{ .direct = 2, .effect = .may_trap, .cseable = true },
    .vec_alloc = .{ .direct = 1, .effect = .alloc_or_query },
    .vec_set = .{ .direct = 3, .effect = .side_effect, .produces_value = false, .mutates_heap = true, .inlineable = false },
    .vec_seal = .{ .direct = 1, .effect = .alloc_or_query },

    // Function & Effects
    .closure = .{ .extra = .values, .effect = .alloc_or_query },
    .call = .{ .direct = 1, .extra = .values, .effect = .side_effect, .mutates_heap = true },
    .tail_call = .{ .direct = 1, .extra = .values, .effect = .side_effect, .terminator = true, .produces_value = false, .inlineable = false },
    .call_self = .{ .extra = .values, .effect = .side_effect, .mutates_heap = true, .inlineable = false },
    .tail_call_self = .{ .extra = .values, .effect = .side_effect, .terminator = true, .produces_value = false, .inlineable = false },
    .call_native = .{ .extra = .values, .effect = .native_call },
    .perform = .{ .direct = 2, .effect = .side_effect, .mutates_heap = true, .inlineable = false },
    .@"resume" = .{ .direct = 2, .effect = .side_effect, .mutates_heap = true, .inlineable = false },
    .handle_push = .{ .direct = 2, .effect = .side_effect, .produces_value = false, .inlineable = false },
    .handle_pop = .{ .direct = 2, .effect = .side_effect, .inlineable = false },

    // Terminators & Assertions
    .branch = .{ .direct = 1, .effect = .side_effect, .terminator = true, .produces_value = false },
    .jump = .{ .extra = .values, .effect = .side_effect, .terminator = true, .produces_value = false },
    .ret = .{ .direct = 1, .effect = .side_effect, .terminator = true, .produces_value = false },
    .assert = .{ .direct = 3, .effect = .side_effect, .produces_value = false, .inlineable = false },

    // Relational (embedded logical query plan)
    .exec_plan = .{ .extra = .values, .effect = .alloc_or_query, .inlineable = false },
    .reverse = .{ .direct = 1, .effect = .alloc_or_query },
    .distinct = .{ .direct = 1, .effect = .alloc_or_query },

    // Column (physical plan)
    .col_constant = .{ .direct = 2, .effect = .alloc_or_query, .cseable = true },
    .col_compact = .{ .direct = 2, .effect = .alloc_or_query, .cseable = true },
    .col_order = .{ .extra = .values, .effect = .alloc_or_query, .cseable = true },
    .col_gather = .{ .direct = 2, .effect = .alloc_or_query, .cseable = true },
    .col_coalesce = .{ .direct = 2, .effect = .alloc_or_query, .cseable = true },
    .col_reduce = .{ .direct = 1, .effect = .alloc_or_query, .cseable = true },
    .col_segment = .{ .extra = .values, .effect = .alloc_or_query, .cseable = true },
    .col_reduce_seg = .{ .direct = 2, .effect = .alloc_or_query, .cseable = true },
    .col_scan_seg = .{ .direct = 2, .effect = .alloc_or_query, .cseable = true },
    .col_nest = .{ .direct = 1, .extra = .values, .effect = .alloc_or_query, .cseable = true },
    .col_nest_join = .{ .extra = .values, .effect = .alloc_or_query },
    .col_match = .{ .extra = .values, .effect = .alloc_or_query, .cseable = true },
    .col_take = .{ .direct = 2, .effect = .alloc_or_query, .cseable = true },
    .col_apply = .{ .direct = 1, .extra = .values, .effect = .alloc_or_query },
    .make_presentation = .{ .direct = 1, .extra = .values, .effect = .pure, .cseable = true },
    .merge_presentation = .{ .direct = 2, .effect = .pure, .cseable = true },
    .without_seat = .{ .direct = 1, .effect = .pure, .cseable = true },
    .flatten = .{ .direct = 1, .effect = .alloc_or_query },
    .table_column_meta = .{ .direct = 1, .effect = .pure, .cseable = true },
    .table_apply = .{ .direct = 2, .effect = .alloc_or_query },
    .table_from_records = .{ .direct = 2, .effect = .alloc_or_query },
    .reshape_pivot = .{ .direct = 1, .extra = .data_only, .effect = .alloc_or_query },
    .reshape_unpivot = .{ .direct = 1, .extra = .data_only, .effect = .alloc_or_query },
    .make_table_cols = .{ .direct = 1, .extra = .values, .effect = .alloc_or_query },
    .parse_table = .{ .direct = 1, .effect = .may_trap },
});

pub inline fn info(tag: OpTag) OpInfo {
    return op_info.get(tag);
}

pub const Op = struct {
    tag: OpTag,
    a: ValueId = 0,
    b: ValueId = 0,
    c: ValueId = 0,
    data: u64 = 0,

    // Basic

    pub inline fn slot(self: Op) u16 {
        return @truncate(self.data);
    }

    // Constant

    pub inline fn literalBits(self: Op) u64 {
        return self.data;
    }

    pub inline fn symbol(self: Op) u32 {
        return @truncate(self.data);
    }

    pub fn literalPairs(self: Op, func: *const Function) []const u32 {
        const pair_start = if (self.tag == .const_table) self.b + 1 + func.extra.items[self.b] else self.b;
        const pair_len = func.extra.items[pair_start];
        return func.extras(pair_start + 1, pair_len);
    }

    /// The per-cell null mask words stored after the literal pairs (set bit = null cell).
    pub fn literalNullMask(self: Op, func: *const Function) []const u32 {
        const pair_start = if (self.tag == .const_table) self.b + 1 + func.extra.items[self.b] else self.b;
        const pair_len = func.extra.items[pair_start];
        return func.extras(pair_start + 1 + pair_len, (pair_len / 2 + 31) / 32);
    }

    pub inline fn tableRolesWord(key_lineage: u8, owner_lineage: u8) u32 {
        return @as(u32, key_lineage) | (@as(u32, owner_lineage) << 8);
    }

    pub inline fn tableRoles(self: Op) struct { key_lineage: u8, owner_lineage: u8 } {
        return .{ .key_lineage = @truncate(self.a), .owner_lineage = @truncate(self.a >> 8) };
    }

    /// The row-key anchor `(lo, hi)` pairs for `const_table` / `make_table`, stored length-prefixed
    /// at the start of `op.b` (`[word_count, words...]`).
    pub fn tableRowKeys(self: Op, func: *const Function) []const u32 {
        const len = func.extra.items[self.b];
        return func.extras(self.b + 1, len);
    }

    // Operator

    pub inline fn operands(self: Op) struct { lhs: ValueId, rhs: ValueId } {
        return .{ .lhs = self.a, .rhs = self.b };
    }

    pub inline fn operand(self: Op) ValueId {
        return self.a;
    }

    pub inline fn select(self: Op) struct { cond: ValueId, then_val: ValueId, else_val: ValueId } {
        return .{ .cond = self.a, .then_val = self.b, .else_val = self.c };
    }

    // Variant

    pub inline fn makeVariant(self: Op) struct { payload: ValueId, meta: u64 } {
        return .{ .payload = self.a, .meta = self.data };
    }

    // Data

    pub fn makeVector(self: Op, func: *const Function) struct { elements: []const ValueId, dt: obj_mod.DataType, nullable: bool } {
        return .{
            .elements = func.extras(self.b, self.c),
            .dt = @fromBackingInt(@as(u8, @truncate(self.data))),
            .nullable = ((self.data >> 8) & 1) != 0,
        };
    }

    pub fn makeRecord(self: Op, func: *const Function) struct { fields: []const ValueId, ty: TypeId } {
        return .{ .fields = func.extras(self.b, self.c), .ty = @fromBackingInt(@as(u32, @truncate(self.data))) };
    }

    pub fn makeTable(self: Op, func: *const Function) struct { cells: []const ValueId, ty: TypeId } {
        const skip = 1 + func.extra.items[self.b];
        return .{
            .cells = func.extras(self.b + skip, self.c - skip),
            .ty = @fromBackingInt(@as(u32, @truncate(self.data))),
        };
    }

    /// When non-null, `make_table`'s `b/c` extra holds pre-sealed `Column` values (one per
    /// canonical column) instead of flat cells, and the returned value is the table's row count.
    pub inline fn makeTableFromColumns(self: Op) ?u32 {
        const hi = self.data >> 32;
        return if (hi != 0) @intCast(hi - 1) else null;
    }

    pub inline fn makeTableColumnsData(table_ty: TypeId, row_count: usize) u64 {
        return @as(u64, @backingInt(table_ty)) | ((@as(u64, row_count) + 1) << 32);
    }

    pub inline fn access(self: Op) struct { receiver: ValueId, index: u32 } {
        return .{ .receiver = self.a, .index = @truncate(self.data) };
    }

    /// Whether an op is safe to execute unconditionally (speculatively on an untaken branch or
    /// hoisted out of a loop/empty table). Driven by `op_info`.
    pub fn isSpeculatable(self: Op, ty: TypeId, allow_slot_read: bool) bool {
        return switch (info(self.tag).effect) {
            .pure => true,
            .decimal_trapping => ty != .decimal,
            .slot_read => allow_slot_read,
            .native_call => self.a == 0 and !native_mod.mayFail(@truncate(self.data)),
            .alloc_or_query, .may_trap, .side_effect => false,
        };
    }

    /// Whether DCE must retain this op even when its result ValueId has no uses. Driven by `op_info`.
    pub fn isDceRoot(self: Op, ty: TypeId) bool {
        if (self.tag == .col_apply or self.tag == .table_apply) {
            return self.applyHasEffects();
        }
        return switch (info(self.tag).effect) {
            .pure, .slot_read, .alloc_or_query => false,
            .decimal_trapping => ty == .decimal,
            .native_call => self.a != 0 or native_mod.mayFail(@truncate(self.data)),
            .may_trap, .side_effect => true,
        };
    }

    pub inline fn slice(self: Op) struct { receiver: ValueId, start: ValueId, end: ValueId } {
        return .{ .receiver = self.a, .start = self.b, .end = self.c };
    }

    // Function

    pub fn closure(self: Op, func: *const Function) struct { captures: []const ValueId, func_index: u32 } {
        return .{ .captures = func.extras(self.b, self.c), .func_index = @truncate(self.data) };
    }

    pub fn callArgs(self: Op, func: *const Function) struct { callee: ValueId, args: []const ValueId } {
        return .{ .callee = self.a, .args = func.extras(self.b, self.c) };
    }

    pub fn callSelfArgs(self: Op, func: *const Function) []const ValueId {
        return func.extras(self.b, self.c);
    }

    pub fn native(self: Op, func: *const Function) struct { args: []const ValueId, native_id: u16, raises: bool } {
        return .{ .args = func.extras(self.b, self.c), .native_id = @truncate(self.data), .raises = self.a != 0 };
    }

    pub inline fn pair(self: Op) struct { first: ValueId, second: ValueId } {
        return .{ .first = self.a, .second = self.b };
    }

    pub inline fn handlePush(self: Op) struct { handler: ValueId, effect_id: ValueId, inlineable: bool } {
        return .{ .handler = self.a, .effect_id = self.b, .inlineable = self.data == 1 };
    }

    pub inline fn handlePop(self: Op) struct { rest: ValueId, push_op: ValueId } {
        return .{ .rest = self.a, .push_op = self.b };
    }

    // Terminator

    pub inline fn branchTargets(self: Op) struct { then_block: BlockId, else_block: BlockId } {
        return .{ .then_block = self.b, .else_block = self.c };
    }

    pub fn jump(self: Op, func: *const Function) struct { args: []const ValueId, target: BlockId } {
        return .{ .args = func.extras(self.b, self.c), .target = @truncate(self.data) };
    }

    pub inline fn assert(self: Op) struct { cond: ValueId, got: ValueId, expected: ValueId } {
        return .{ .cond = self.a, .got = self.b, .expected = self.c };
    }

    // Relational

    pub inline fn planId(self: Op) plan.PlanId {
        return self.a;
    }

    // Column

    pub fn colOrder(self: Op, func: *const Function) struct { keys: []const ValueId, descending: u64 } {
        return .{ .keys = func.extras(self.b, self.c), .descending = self.data };
    }

    pub inline fn reduceMeta(self: Op) ReduceMeta {
        return @bitCast(@as(u32, @truncate(self.data)));
    }

    pub fn colSegment(self: Op, func: *const Function) []const ValueId {
        return func.extras(self.b, self.c);
    }

    pub fn colMatch(self: Op, func: *const Function) struct { sorted_keys: []const ValueId, probe_keys: []const ValueId } {
        const keys = func.extras(self.b, self.c);
        const k = keys.len / 2;
        return .{ .sorted_keys = keys[0..k], .probe_keys = keys[k..] };
    }

    pub fn nest(self: Op, func: *const Function) struct { columns: []const ValueId, programs: []const ValueId, starts: ValueId, sub_row: TypeId } {
        const span = func.extras(self.b, self.c);
        const m = self.c / 2;
        return .{ .columns = span[0..m], .programs = span[m .. 2 * m], .starts = self.a, .sub_row = @fromBackingInt(@as(u32, @truncate(self.data))) };
    }

    pub fn nestJoin(self: Op, func: *const Function) struct { columns: []const ValueId, programs: []const ValueId, sorted_keys: []const ValueId, probe_keys: []const ValueId, sub_row: TypeId } {
        const span = func.extras(self.b, self.c);
        const m = self.a;
        const k = (self.c - 2 * m) / 2;
        return .{
            .columns = span[0..m],
            .programs = span[m .. 2 * m],
            .sorted_keys = span[2 * m .. 2 * m + k],
            .probe_keys = span[2 * m + k .. 2 * m + 2 * k],
            .sub_row = @fromBackingInt(@as(u32, @truncate(self.data))),
        };
    }

    pub fn apply(self: Op, func: *const Function) struct { closure: ValueId, inputs: []const ValueId, mask: ?ValueId, dt: obj_mod.DataType, nullable: bool } {
        const raw = func.extras(self.b, self.c);
        const has_mask = self.applyHasMask();
        return .{
            .closure = self.a,
            .inputs = if (has_mask and raw.len > 0) raw[0 .. raw.len - 1] else raw,
            .mask = if (has_mask and raw.len > 0) raw[raw.len - 1] else null,
            .dt = @fromBackingInt(@as(u8, @truncate(self.data))),
            .nullable = (self.data >> 8) & 1 != 0,
        };
    }

    /// The data word of a col_apply/table_apply: the result's storage type (bits 0..7),
    /// whether the result is optional (bit 8), whether the row closure may trap or perform
    /// effects (bit 16, pinning the op against DCE), and whether the trailing extra value is an
    /// active-row boolean mask column (bit 17).
    pub fn applyData(dt: obj_mod.DataType, nullable: bool) u64 {
        return applyDataWithMask(dt, nullable, false, false);
    }

    pub fn applyDataWithEffects(dt: obj_mod.DataType, nullable: bool, has_effects: bool) u64 {
        return applyDataWithMask(dt, nullable, has_effects, false);
    }

    pub fn applyDataWithMask(dt: obj_mod.DataType, nullable: bool, has_effects: bool, has_mask: bool) u64 {
        return @as(u64, @backingInt(dt)) |
            (@as(u64, @intFromBool(nullable)) << 8) |
            (@as(u64, @intFromBool(has_effects)) << 16) |
            (@as(u64, @intFromBool(has_mask)) << 17);
    }

    pub inline fn applyHasEffects(self: Op) bool {
        return ((self.data >> 16) & 1) != 0;
    }

    pub inline fn applyHasMask(self: Op) bool {
        return ((self.data >> 17) & 1) != 0;
    }

    pub inline fn flatten(self: Op) struct { table: ValueId, nest_index: u32, row: TypeId } {
        return .{
            .table = self.a,
            .nest_index = self.b,
            .row = @fromBackingInt(@as(u32, @truncate(self.data))),
        };
    }

    pub fn cols(self: Op, func: *const Function) struct { row_keys: ValueId, lineage_source: ValueId, column_keys: []const ValueId, column_presentations: []const ValueId, values: []const ValueId, ty: u32 } {
        const span = func.extras(self.b, self.c);
        std.debug.assert(span.len >= 1 and (span.len - 1) % 3 == 0);
        const count = (span.len - 1) / 3;
        return .{
            .row_keys = self.a,
            .lineage_source = span[0],
            .column_keys = span[1..][0..count],
            .column_presentations = span[1 + count ..][0..count],
            .values = span[1 + 2 * count ..],
            .ty = @truncate(self.data),
        };
    }

    pub inline fn pivot(self: Op, func: *const Function) struct { table: ValueId, keys: []const u32, axis: u32, value: u32, reducer: obj_mod.Reducer, dt: obj_mod.DataType } {
        const meta: PivotMeta = @bitCast(self.data);
        return .{
            .table = self.a,
            .keys = func.extras(self.b, self.c),
            .axis = meta.axis,
            .value = meta.value,
            .reducer = meta.reducer,
            .dt = meta.dt,
        };
    }

    pub inline fn unpivot(self: Op, func: *const Function) struct { table: ValueId, indexes: []const u32, key_count: u32, source_count: u32, result_ty: TypeId } {
        const meta: UnpivotMeta = @bitCast(self.data);
        return .{
            .table = self.a,
            .indexes = func.extras(self.b, self.c),
            .key_count = meta.key_count,
            .source_count = meta.source_count,
            .result_ty = meta.result_ty,
        };
    }

    pub inline fn extraLen(self: Op) u32 {
        return switch (info(self.tag).extra) {
            .none => 0,
            else => self.c,
        };
    }

    pub inline fn ternary(self: Op) struct { first: ValueId, second: ValueId, third: ValueId } {
        return .{ .first = self.a, .second = self.b, .third = self.c };
    }

    pub inline fn dataType(self: Op) obj_mod.DataType {
        return @fromBackingInt(@as(u8, @truncate(self.data)));
    }

    pub inline fn descendingMask(self: Op) u64 {
        return self.data;
    }

    pub inline fn funcIndex(self: Op) u32 {
        return @truncate(self.data);
    }

    pub inline fn nativeId(self: Op) u16 {
        return @truncate(self.data);
    }

    pub inline fn jumpTarget(self: Op) BlockId {
        return @truncate(self.data);
    }

    pub inline fn typeId(self: Op) TypeId {
        return @fromBackingInt(@as(u32, @truncate(self.data)));
    }

    pub inline fn tableColumnMeta(table: ValueId, lane: TableColumnLane, col_index: usize) Op {
        return .{
            .tag = .table_column_meta,
            .a = table,
            .data = (@as(u64, @backingInt(lane)) << 32) | @as(u32, @intCast(col_index)),
        };
    }

    pub inline fn tableColumnMetaLane(self: Op) TableColumnLane {
        return @fromBackingInt(@intCast(@as(u8, @truncate(self.data >> 32))));
    }

    pub inline fn tableColumnMetaIndex(self: Op) u32 {
        return @truncate(self.data);
    }

    pub fn extra(self: Op, func: *const Function) []const ValueId {
        return func.extras(self.b, self.c);
    }
};

pub const FunctionOwner = union(enum) {
    cell: CellId,
    lambda,
};

pub const EffectSummary = type_table.Table.EffectSummary;

pub const Function = struct {
    owner: FunctionOwner = .{ .cell = .{} },
    /// Structured effect summary (derived from the function's effect row and refined by
    /// lowered SSA ops). Drives inlining, DCE pinning, and batch vectorization without
    /// conflating abort-only traps with general/resumable effects.
    effects: EffectSummary = .pure,
    codes: std.ArrayList(Op) = .empty,
    types: std.ArrayList(TypeId) = .empty,
    origins: std.ArrayList(Atom) = .empty,
    block_starts: std.ArrayList(u32) = .empty,
    /// Per-function extra payload pool. Rebuilding a function writes into a fresh `Function` (and
    /// frees the old `extra` on commit), so passes never suffer reallocation aliasing against
    /// source functions and never accumulate dead extra spans across passes.
    extra: std.ArrayList(u32) = .empty,

    pub fn deinit(self: *Function, allocator: std.mem.Allocator) void {
        self.extra.deinit(allocator);
        self.block_starts.deinit(allocator);
        self.types.deinit(allocator);
        self.codes.deinit(allocator);
        self.origins.deinit(allocator);
        self.* = undefined;
    }

    pub fn extras(self: *const Function, start: u32, len: u32) []const u32 {
        return self.extra.items[start..][0..len];
    }

    pub fn addExtra(self: *Function, allocator: std.mem.Allocator, items: []const u32) !u32 {
        const start: u32 = @intCast(self.extra.items.len);
        const base = @intFromPtr(self.extra.items.ptr);
        const src = @intFromPtr(items.ptr);
        if (items.len != 0 and src >= base and src < base + self.extra.items.len * @sizeOf(u32)) {
            const offset = (src - base) / @sizeOf(u32);
            try self.extra.ensureUnusedCapacity(allocator, items.len);
            self.extra.appendSliceAssumeCapacity(self.extra.items[offset..][0..items.len]);
        } else {
            try self.extra.appendSlice(allocator, items);
        }
        return start;
    }

    pub fn startBlock(self: *Function, allocator: std.mem.Allocator) !BlockId {
        const id: BlockId = @intCast(self.block_starts.items.len);
        try self.block_starts.append(allocator, @intCast(self.codes.items.len));
        return id;
    }

    pub fn addArg(self: *Function, allocator: std.mem.Allocator, ty: TypeId) !ValueId {
        const last_start = self.block_starts.items[self.block_starts.items.len - 1];
        for (self.codes.items[last_start..]) |op| std.debug.assert(op.tag == .arg);
        return self.addOp(allocator, .{ .tag = .arg }, .root, ty);
    }

    pub fn addOp(self: *Function, allocator: std.mem.Allocator, op: Op, origin: Atom, ty: TypeId) !ValueId {
        try self.codes.ensureUnusedCapacity(allocator, 1);
        try self.types.ensureUnusedCapacity(allocator, 1);
        try self.origins.ensureUnusedCapacity(allocator, 1);
        const id: ValueId = @intCast(self.codes.items.len);
        self.codes.appendAssumeCapacity(op);
        self.types.appendAssumeCapacity(ty);
        self.origins.appendAssumeCapacity(origin);
        return id;
    }

    /// Copies `op` along with every extra payload it owns from `src` into `self.extra`.
    pub fn copyOp(self: *Function, allocator: std.mem.Allocator, src: *const Function, op: Op) !Op {
        var out = op;
        if (info(op.tag).extra != .none) {
            out.b = try self.addExtra(allocator, src.extras(op.b, op.c));
        }
        return out;
    }

    fn extraValueRange(self: *const Function, op: Op) struct { start: u32, len: u32 } {
        return switch (info(op.tag).extra) {
            .none, .data_only, .const_list, .const_table => .{ .start = 0, .len = 0 },
            .values => .{ .start = op.b, .len = op.c },
            .make_table => blk: {
                const skip = 1 + self.extra.items[op.b];
                break :blk .{ .start = op.b + skip, .len = op.c - skip };
            },
        };
    }

    /// Mutable slice of operand `ValueId`s stored in `self.extra` for `op`.
    pub fn extraValuesMut(self: *Function, op: Op) []ValueId {
        const r = self.extraValueRange(op);
        return self.extra.items[r.start..][0..r.len];
    }

    /// Read-only slice of operand `ValueId`s stored in `self.extra` for `op`.
    pub fn extraValues(self: *const Function, op: Op) []const ValueId {
        const r = self.extraValueRange(op);
        return self.extra.items[r.start..][0..r.len];
    }

    pub fn iterateValues(self: *Function, op: *Op) ValueIterator {
        return .{
            .op = op,
            .abc = info(op.tag).direct,
            .extra = self.extraValuesMut(op.*),
        };
    }

    pub fn iterateValuesConst(self: *const Function, op: Op) ConstValueIterator {
        return .{
            .op = op,
            .abc = info(op.tag).direct,
            .extra = self.extraValues(op),
        };
    }

    pub fn blockStart(self: *const Function, block: BlockId) u32 {
        return self.block_starts.items[block];
    }

    pub fn blockEnd(self: *const Function, block: BlockId) u32 {
        const starts = self.block_starts.items;
        return if (block + 1 < starts.len) starts[block + 1] else @intCast(self.codes.items.len);
    }

    pub fn blockArgCount(self: *const Function, block: BlockId) u32 {
        const start = self.blockStart(block);
        const end = self.blockEnd(block);
        var count: u32 = 0;
        while (start + count < end and self.codes.items[start + count].tag == .arg) count += 1;
        return count;
    }

    pub fn blockOf(self: *const Function, value: ValueId) BlockId {
        const starts = self.block_starts.items;
        var lo: usize = 0;
        var hi: usize = starts.len;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            if (starts[mid] <= value) {
                lo = mid;
            } else {
                hi = mid;
            }
        }
        return @intCast(lo);
    }

    /// Returns the sole returned value when the function has exactly one `.ret` and no
    /// `.tail_call`/`.tail_call_self` (may span multiple blocks that converge on the final return).
    pub fn singleRet(self: *const Function) ?ValueId {
        var ret_val: ?ValueId = null;
        for (self.codes.items) |op| switch (op.tag) {
            .ret => {
                if (ret_val != null) return null;
                ret_val = op.operand();
            },
            .tail_call, .tail_call_self => return null,
            else => {},
        };
        return ret_val;
    }

    /// Returns the single returned value when the function is single-block, has exactly one `.ret`,
    /// and no `.tail_call`/`.tail_call_self`. Null otherwise.
    pub fn singleBlockRet(self: *const Function) ?ValueId {
        if (self.block_starts.items.len != 1) return null;
        return self.singleRet();
    }

    /// Appends `op` from `src` into `self` with every operand ValueId mapped through `map`.
    pub fn appendRemapped(
        self: *Function,
        allocator: std.mem.Allocator,
        src: *const Function,
        op: Op,
        origin: Atom,
        ty: TypeId,
        map: []const ValueId,
    ) !ValueId {
        var clone = try self.copyOp(allocator, src, op);
        var iter = self.iterateValues(&clone);
        while (iter.next()) |ptr| {
            ptr.* = map[ptr.*];
        }
        return self.addOp(allocator, clone, origin, ty);
    }
};

/// Shared function-rebuilding helper for SSA rewrite passes. Holds the output `Function` and
/// value remap table, tracks source block starts, and commits the rebuilt function back into
/// `program.functions.items[fi]` (safe across passes that append new child functions to `program`).
pub const Rewriter = struct {
    program: *Program,
    fi: u32,
    out: Function,
    remap: []ValueId,
    block_cursor: usize = 0,
    committed: bool = false,

    pub fn init(program: *Program, fi: u32) !Rewriter {
        const source = &program.functions.items[fi];
        const remap = try program.allocator.alloc(ValueId, source.codes.items.len);
        return .{
            .program = program,
            .fi = fi,
            .out = .{ .owner = source.owner, .effects = source.effects },
            .remap = remap,
        };
    }

    pub fn deinit(self: *Rewriter) void {
        const a = self.program.allocator;
        a.free(self.remap);
        if (!self.committed) self.out.deinit(a);
    }

    pub fn src(self: *const Rewriter) *const Function {
        return &self.program.functions.items[self.fi];
    }

    pub fn startBlock(self: *Rewriter) !BlockId {
        return self.out.startBlock(self.program.allocator);
    }

    /// Starts any source blocks whose start index equals `old_index`. Returns the last started
    /// source block index, or null if no block started at `old_index`.
    pub fn advanceBlocks(self: *Rewriter, old_index: usize) !?BlockId {
        const starts = self.src().block_starts.items;
        var started: ?BlockId = null;
        while (self.block_cursor < starts.len and starts[self.block_cursor] == old_index) : (self.block_cursor += 1) {
            _ = try self.out.startBlock(self.program.allocator);
            started = @intCast(self.block_cursor);
        }
        return started;
    }

    /// Starts any source blocks at `old_index`, recording each source block's new BlockId in `block_map`.
    pub fn advanceBlocksMapped(self: *Rewriter, old_index: usize, block_map: []BlockId) !void {
        const starts = self.src().block_starts.items;
        while (self.block_cursor < starts.len and starts[self.block_cursor] == old_index) : (self.block_cursor += 1) {
            block_map[self.block_cursor] = try self.out.startBlock(self.program.allocator);
        }
    }

    /// Starts any remaining trailing empty source blocks.
    pub fn finishBlocks(self: *Rewriter) !void {
        const starts = self.src().block_starts.items;
        while (self.block_cursor < starts.len) : (self.block_cursor += 1) {
            _ = try self.out.startBlock(self.program.allocator);
        }
    }

    /// Starts any remaining trailing empty source blocks, recording each new BlockId in `block_map`.
    pub fn finishBlocksMapped(self: *Rewriter, block_map: []BlockId) !void {
        const starts = self.src().block_starts.items;
        while (self.block_cursor < starts.len) : (self.block_cursor += 1) {
            block_map[self.block_cursor] = try self.out.startBlock(self.program.allocator);
        }
    }

    /// Copies op at `old_index` from `src()` into `out`, remapping operands via `self.remap`.
    pub fn copyOp(self: *Rewriter, old_index: usize) !ValueId {
        const s = self.src();
        const id = try self.out.appendRemapped(
            self.program.allocator,
            s,
            s.codes.items[old_index],
            s.origins.items[old_index],
            s.types.items[old_index],
            self.remap,
        );
        self.remap[old_index] = id;
        return id;
    }

    /// Copies op at `old_index` from `src()` into `out`, remapping each operand `v` through
    /// `self.remap[resolve[v]]`.
    pub fn copyOpResolved(self: *Rewriter, old_index: usize, resolve: []const ValueId) !ValueId {
        const a = self.program.allocator;
        const s = self.src();
        var clone = try self.out.copyOp(a, s, s.codes.items[old_index]);
        var iter = self.out.iterateValues(&clone);
        while (iter.next()) |ptr| {
            ptr.* = self.remap[resolve[ptr.*]];
        }
        const id = try self.out.addOp(a, clone, s.origins.items[old_index], s.types.items[old_index]);
        self.remap[old_index] = id;
        return id;
    }

    /// Copies ops `[lo, hi)` from `src()` into `out`, remapping operands via `self.remap`.
    pub fn copyRange(self: *Rewriter, lo: usize, hi: usize) !void {
        for (lo..hi) |i| {
            _ = try self.copyOp(i);
        }
    }

    pub fn addOp(self: *Rewriter, op: Op, origin: Atom, ty: TypeId) !ValueId {
        return self.out.addOp(self.program.allocator, op, origin, ty);
    }

    pub fn addExtra(self: *Rewriter, items: []const u32) !u32 {
        return self.out.addExtra(self.program.allocator, items);
    }

    /// Remaps `.branch` and `.jump` targets on the listed terminator indices in `self.out`.
    pub fn remapTerminators(self: *Rewriter, terminators: []const ValueId, block_map: []const BlockId) void {
        for (terminators) |index| {
            const term = &self.out.codes.items[index];
            switch (term.tag) {
                .branch => {
                    term.b = block_map[term.b];
                    term.c = block_map[term.c];
                },
                .jump => term.data = block_map[term.jumpTarget()],
                else => unreachable,
            }
        }
    }

    /// Replaces `program.functions.items[fi]` with `self.out`.
    pub fn commit(self: *Rewriter) void {
        const a = self.program.allocator;
        self.program.functions.items[self.fi].deinit(a);
        self.program.functions.items[self.fi] = self.out;
        self.committed = true;
    }
};

pub const Program = struct {
    allocator: std.mem.Allocator,
    functions: std.ArrayList(Function) = .empty,
    plans: std.ArrayList(plan.Plan) = .empty,

    pub fn init(allocator: std.mem.Allocator) Program {
        return .{ .allocator = allocator };
    }

    pub fn clear(self: *Program) void {
        for (self.plans.items) |*p| {
            p.deinit(self.allocator);
        }
        self.plans.deinit(self.allocator);
        self.plans = .empty;
        for (self.functions.items) |*function| {
            function.deinit(self.allocator);
        }
        self.functions.deinit(self.allocator);
        self.functions = .empty;
    }

    pub fn deinit(self: *Program) void {
        self.clear();
        self.* = undefined;
    }

    pub fn clone(self: *const Program, allocator: std.mem.Allocator) !Program {
        var out: Program = .init(allocator);
        errdefer out.deinit();
        try out.functions.ensureTotalCapacity(allocator, self.functions.items.len);
        for (self.functions.items) |*function| {
            var copy: Function = .{ .owner = function.owner, .effects = function.effects };
            errdefer copy.deinit(allocator);
            try copy.codes.appendSlice(allocator, function.codes.items);
            try copy.types.appendSlice(allocator, function.types.items);
            try copy.origins.appendSlice(allocator, function.origins.items);
            try copy.block_starts.appendSlice(allocator, function.block_starts.items);
            try copy.extra.appendSlice(allocator, function.extra.items);
            out.functions.appendAssumeCapacity(copy);
        }
        try out.plans.ensureTotalCapacity(allocator, self.plans.items.len);
        for (self.plans.items) |*p| {
            out.plans.appendAssumeCapacity(try p.clone(allocator));
        }
        return out;
    }

    pub fn addPlan(self: *Program, p: plan.Plan) !plan.PlanId {
        const id: plan.PlanId = @intCast(self.plans.items.len);
        try self.plans.append(self.allocator, p);
        return id;
    }

    pub fn addExtra(self: *Program, function_id: u32, items: []const u32) !u32 {
        return self.functions.items[function_id].addExtra(self.allocator, items);
    }

    pub fn addFunction(self: *Program, cell: CellId) !u32 {
        const id: u32 = @intCast(self.functions.items.len);
        var function: Function = .{ .owner = .{ .cell = cell } };
        errdefer function.deinit(self.allocator);
        try function.block_starts.append(self.allocator, 0);
        try self.functions.append(self.allocator, function);
        return id;
    }

    /// Appends an independent copy of a function and returns its index.
    pub fn cloneFunction(self: *Program, index: u32) !u32 {
        const allocator = self.allocator;
        var copy: Function = .{ .owner = .lambda, .effects = self.functions.items[index].effects };
        errdefer copy.deinit(allocator);
        const source = &self.functions.items[index];
        try copy.codes.appendSlice(allocator, source.codes.items);
        try copy.types.appendSlice(allocator, source.types.items);
        try copy.origins.appendSlice(allocator, source.origins.items);
        try copy.block_starts.appendSlice(allocator, source.block_starts.items);
        try copy.extra.appendSlice(allocator, source.extra.items);
        try self.functions.append(allocator, copy);
        return @intCast(self.functions.items.len - 1);
    }

    pub fn addChildFunction(self: *Program) !u32 {
        const id: u32 = @intCast(self.functions.items.len);
        var function: Function = .{ .owner = .lambda };
        errdefer function.deinit(self.allocator);
        try function.block_starts.append(self.allocator, 0);
        try self.functions.append(self.allocator, function);
        return id;
    }

    pub fn startBlock(self: *Program, function_id: u32) !BlockId {
        return self.functions.items[function_id].startBlock(self.allocator);
    }

    pub fn addArg(self: *Program, function_id: u32, ty: TypeId) !ValueId {
        return self.functions.items[function_id].addArg(self.allocator, ty);
    }

    pub fn addOp(self: *Program, function_id: u32, op: Op, origin: Atom, ty: TypeId) !ValueId {
        return self.functions.items[function_id].addOp(self.allocator, op, origin, ty);
    }

    /// Marks every function reachable from `.cell` roots via `.closure` and `.exec_plan` edges.
    pub fn reachableFunctions(self: *const Program, allocator: std.mem.Allocator) ![]bool {
        const n = self.functions.items.len;
        const live = try allocator.alloc(bool, n);
        errdefer allocator.free(live);
        @memset(live, false);

        var work: std.ArrayList(u32) = .empty;
        defer work.deinit(allocator);
        for (self.functions.items, 0..) |*f, i| {
            if (f.owner == .cell) {
                live[i] = true;
                try work.append(allocator, @intCast(i));
            }
        }
        const Ctx = struct { live: []bool, work: *std.ArrayList(u32), allocator: std.mem.Allocator };
        while (work.pop()) |fi| {
            for (self.functions.items[fi].codes.items) |op| {
                switch (op.tag) {
                    .closure => {
                        const child = op.funcIndex();
                        if (child < n and !live[child]) {
                            live[child] = true;
                            try work.append(allocator, child);
                        }
                    },
                    .exec_plan => {
                        const pid = op.planId();
                        if (pid < self.plans.items.len) {
                            try self.plans.items[pid].forEachRowExpr(
                                Ctx{ .live = live, .work = &work, .allocator = allocator },
                                struct {
                                    fn visit(c: Ctx, expr: plan.RowExpr) std.mem.Allocator.Error!void {
                                        if (expr.func_index < c.live.len and !c.live[expr.func_index]) {
                                            c.live[expr.func_index] = true;
                                            try c.work.append(c.allocator, expr.func_index);
                                        }
                                    }
                                }.visit,
                            );
                        }
                    },
                    else => {},
                }
            }
        }
        return live;
    }

    /// Collects child function indices referenced as query row expressions inside `exec_plan`s.
    pub fn collectRowClosures(self: *const Program, allocator: std.mem.Allocator) !std.AutoHashMap(u32, void) {
        var set: std.AutoHashMap(u32, void) = .init(allocator);
        errdefer set.deinit();
        for (self.functions.items) |*func| {
            for (func.codes.items) |op| {
                if (op.tag != .exec_plan) continue;
                const pid = op.planId();
                if (pid >= self.plans.items.len) continue;
                try self.plans.items[pid].forEachRowExpr(&set, struct {
                    fn visit(s: *std.AutoHashMap(u32, void), expr: plan.RowExpr) std.mem.Allocator.Error!void {
                        try s.put(expr.func_index, {});
                    }
                }.visit);
            }
        }
        return set;
    }

    /// Removes unreachable `.lambda` functions and unreferenced `Plan`s, compacting both tables
    /// in order and remapping `.closure`, `.exec_plan`, and `RowExpr.func_index` targets (plus
    /// `tracked_set` if provided). Returns true if any function or plan was removed.
    pub fn pruneUnreachable(self: *Program, tracked_set: ?*std.AutoHashMap(u32, void)) !bool {
        const a = self.allocator;
        const n = self.functions.items.len;
        if (n == 0) return false;

        const live = try self.reachableFunctions(a);
        defer a.free(live);

        const remap = try a.alloc(u32, n);
        defer a.free(remap);
        var kept: u32 = 0;
        for (0..n) |i| {
            if (live[i]) {
                remap[i] = kept;
                kept += 1;
            }
        }

        const p_count = self.plans.items.len;
        const live_plans = try a.alloc(bool, p_count);
        defer a.free(live_plans);
        @memset(live_plans, false);
        for (self.functions.items, 0..) |*f, fi| {
            if (!live[fi]) continue;
            for (f.codes.items) |op| {
                if (op.tag == .exec_plan and op.planId() < p_count) live_plans[op.planId()] = true;
            }
        }
        const plan_remap = try a.alloc(plan.PlanId, p_count);
        defer a.free(plan_remap);
        var kept_plans: plan.PlanId = 0;
        for (0..p_count) |pi| {
            if (live_plans[pi]) {
                plan_remap[pi] = kept_plans;
                kept_plans += 1;
            }
        }

        if (kept == n and kept_plans == p_count) return false;

        var remapped_set: ?std.AutoHashMap(u32, void) = null;
        errdefer if (remapped_set) |*s| s.deinit();
        if (tracked_set) |set| {
            var next: std.AutoHashMap(u32, void) = .init(set.allocator);
            errdefer next.deinit();
            var it = set.keyIterator();
            while (it.next()) |key| {
                if (key.* < n and live[key.*]) try next.put(remap[key.*], {});
            }
            remapped_set = next;
        }

        // Infallible compaction and target remapping.
        if (kept < n) {
            var write: usize = 0;
            for (0..n) |i| {
                if (live[i]) {
                    if (write != i) self.functions.items[write] = self.functions.items[i];
                    write += 1;
                } else {
                    self.functions.items[i].deinit(a);
                }
            }
            self.functions.shrinkRetainingCapacity(write);
        }

        if (kept_plans < p_count) {
            var pwrite: usize = 0;
            for (0..p_count) |pi| {
                if (live_plans[pi]) {
                    if (pwrite != pi) self.plans.items[pwrite] = self.plans.items[pi];
                    pwrite += 1;
                } else {
                    self.plans.items[pi].deinit(a);
                }
            }
            self.plans.shrinkRetainingCapacity(pwrite);
        }

        for (self.functions.items) |*f| {
            for (f.codes.items) |*op| {
                if (op.tag == .closure and kept < n) op.data = remap[op.funcIndex()];
                if (op.tag == .exec_plan and kept_plans < p_count) op.a = plan_remap[op.planId()];
            }
        }

        if (kept < n) {
            for (self.plans.items) |*p| {
                p.forEachRowExprMut(remap, struct {
                    fn visit(rm: []const u32, expr: *plan.RowExpr) void {
                        expr.func_index = rm[expr.func_index];
                    }
                }.visit);
            }
        }

        if (tracked_set) |set| {
            set.deinit();
            set.* = remapped_set.?;
        }
        return true;
    }
};

pub inline fn directCount(tag: OpTag) u8 {
    return info(tag).direct;
}

pub inline fn hasExtra(tag: OpTag) bool {
    return info(tag).extra != .none;
}

pub const ValueIterator = struct {
    op: *Op,
    abc: u8,
    extra: []ValueId,

    abc_cursor: u8 = 0,
    extra_cursor: u32 = 0,

    pub fn next(self: *ValueIterator) ?*ValueId {
        while (self.abc_cursor < self.abc) {
            const ptr = switch (self.abc_cursor) {
                0 => &self.op.a,
                1 => &self.op.b,
                2 => &self.op.c,
                else => unreachable,
            };
            self.abc_cursor += 1;
            if (ptr.* != no_value) return ptr;
        }
        while (self.extra_cursor < self.extra.len) {
            const ptr = &self.extra[self.extra_cursor];
            self.extra_cursor += 1;
            if (ptr.* != no_value) return ptr;
        }
        return null;
    }
};

pub const ConstValueIterator = struct {
    op: Op,
    abc: u8,
    extra: []const ValueId,

    abc_cursor: u8 = 0,
    extra_cursor: u32 = 0,

    pub fn next(self: *ConstValueIterator) ?ValueId {
        while (self.abc_cursor < self.abc) {
            const val = switch (self.abc_cursor) {
                0 => self.op.a,
                1 => self.op.b,
                2 => self.op.c,
                else => unreachable,
            };
            self.abc_cursor += 1;
            if (val != no_value) return val;
        }
        while (self.extra_cursor < self.extra.len) {
            const val = self.extra[self.extra_cursor];
            self.extra_cursor += 1;
            if (val != no_value) return val;
        }
        return null;
    }
};

/// Packed reduction metadata carried in `op.data`, keeping the bit layout in one place.
pub const ReduceMeta = packed struct(u32) {
    reducer: obj_mod.Reducer,
    dt: obj_mod.DataType,
    count: obj_mod.CountMode = .rows,
    offset: u14 = 0,

    pub fn bits(self: ReduceMeta) u64 {
        return @as(u32, @bitCast(self));
    }
};

/// Packed `reshape_pivot` metadata carried in `op.data`.
pub const PivotMeta = packed struct(u64) {
    axis: u16,
    value: u16,
    reducer: obj_mod.Reducer,
    dt: obj_mod.DataType,
    _pad: u16 = 0,

    pub fn bits(self: PivotMeta) u64 {
        return @bitCast(self);
    }
};

/// Packed `reshape_unpivot` metadata carried in `op.data`.
pub const UnpivotMeta = packed struct(u64) {
    key_count: u16,
    source_count: u16,
    result_ty: TypeId,

    pub fn bits(self: UnpivotMeta) u64 {
        return @bitCast(self);
    }
};

test "size" {
    try std.testing.expectEqual(24, @sizeOf(Op));
}

test "ssa stores const and ret ops" {
    var program = Program.init(std.testing.allocator);
    defer program.deinit();

    const function = try program.addFunction(.{});
    const value = try program.addOp(function, .{ .tag = .const_val, .data = 12 }, .root, .int);
    _ = try program.addOp(function, .{ .tag = .ret, .a = value }, .root, .void);

    try std.testing.expectEqual(@as(usize, 1), program.functions.items.len);
    try std.testing.expectEqual(@as(usize, 2), program.functions.items[0].codes.items.len);
}
