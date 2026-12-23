//! Unified pure scalar & batch opcode semantics shared by `vm.zig` and `vm_batch.zig`.
//!
//! Every pure unary/binary/cast bytecode tag is classified exhaustively here so scalar execution
//! (`vm.zig`) and vectorized batch execution (`vm_batch.zig`) share one implementation and cannot
//! drift when new opcodes are added.

const std = @import("std");
const bytecode = @import("bytecode.zig");
const decimal_mod = @import("decimal.zig");
const obj = @import("object.zig");
const temporal_mod = @import("temporal.zig");

const Code = bytecode.Code;
const DataType = obj.DataType;
const Vector = obj.Vector;
const StringObject = obj.StringObject;
const VectorAccessor = obj.VectorAccessor;

pub const PureOpKind = enum {
    binary,
    unary,
    none,
};

/// Exhaustive classification of every bytecode tag. Adding a new tag to `bytecode.Code.Tag`
/// fails compilation here until its scalar/batch disposition is decided.
pub fn pureOpKind(tag: Code.Tag) PureOpKind {
    return switch (tag) {
        // Pure binary ops (unified scalar + batch)
        .@"add-int",
        .@"sub-int",
        .@"mul-int",
        .@"add-float",
        .@"sub-float",
        .@"mul-float",
        .@"add-decimal",
        .@"sub-decimal",
        .@"mul-decimal",
        .@"eq-int",
        .@"lt-int",
        .@"le-int",
        .@"gt-int",
        .@"ge-int",
        .@"eq-float",
        .@"lt-float",
        .@"le-float",
        .@"gt-float",
        .@"ge-float",
        .@"eq-decimal",
        .@"lt-decimal",
        .@"le-decimal",
        .@"gt-decimal",
        .@"ge-decimal",
        .@"date-diff",
        .@"date-add",
        .@"time-add",
        .@"combine-datetime",
        .@"eq-value",
        .@"lt-value",
        .@"le-value",
        .@"gt-value",
        .@"ge-value",
        => .binary,

        // Pure unary and numeric cast ops (unified scalar + batch)
        .not,
        .@"neg-int",
        .@"neg-float",
        .@"neg-decimal",
        .@"int-to-float",
        .@"int-to-decimal",
        .@"decimal-to-float",
        .@"float-to-decimal",
        => .unary,

        // VM-only: control flow, effects, division/modulo (!div-by-zero), slots, heap, kernels
        .@"const",
        .@"const-string",
        .move,
        .@"load-slot",
        .@"store-slot",
        .@"div-int",
        .@"mod-int",
        .@"div-float",
        .@"div-decimal",
        .unbox,
        .@"variant-tag",
        .assert,
        .jmp,
        .@"jmp-if-zero",
        .call,
        .@"tail-call",
        .@"call-self",
        .@"tail-call-self",
        .@"call-native",
        .ret,
        .perform,
        .@"resume",
        .@"push-handler",
        .@"pop-handler",
        .@"col-constant",
        .@"col-compact",
        .@"col-order",
        .@"col-gather",
        .@"col-coalesce",
        .@"col-reduce",
        .@"col-segment",
        .@"col-reduce-seg",
        .@"col-scan-seg",
        .@"col-nest",
        .@"col-nest-join",
        .@"col-match",
        .@"col-take",
        .@"col-apply",
        .@"make-presentation",
        .select,
        .@"make-table",
        .@"make-table-literal",
        .@"table-column-meta",
        .@"table-apply",
        .@"table-from-records",
        .@"reshape-pivot",
        .@"reshape-unpivot",
        .@"flatten-table",
        .@"parse-table",
        .@"vec-alloc",
        .@"vec-seal",
        .@"make-record",
        .@"make-closure",
        .@"make-variant",
        .@"self-closure",
        .get,
        .@"get-imm",
        .@"get-row",
        .@"get-row-imm",
        .set,
        .len,
        .@"slice-tail",
        .slice,
        .reverse,
        .distinct,
        => .none,
    };
}

/// Number of Unicode code points in `s` (falling back to byte length for invalid UTF-8).
pub fn utf8CodepointCount(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

/// Shared object length query used by both `vm.zig` (`.len`) and `vm_batch.zig` (`batchLen`).
pub fn objectLen(header: *const obj.ObjectHeader) ?usize {
    return switch (header.type_tag) {
        .vector => @as(usize, @as(*const obj.Vector, @ptrCast(@alignCast(header))).len),
        .string => utf8CodepointCount(@as(*const obj.StringObject, @ptrCast(@alignCast(header))).asSlice()),
        .record => @as(usize, @as(*const obj.Record, @ptrCast(@alignCast(header))).schema.fields_len),
        .table => @as(usize, @as(*const obj.Table, @ptrCast(@alignCast(header))).row_count),
        .column => @as(usize, @as(*const obj.Column, @ptrCast(@alignCast(header))).len),
        .schema => @as(usize, @as(*const obj.Schema, @ptrCast(@alignCast(header))).fields_len),
        else => null,
    };
}

/// Pure binary register operations, shared by `vm.zig` and `execBatchBinary`.
pub inline fn evalScalarBinary(comptime tag: Code.Tag, lhs: u64, rhs: u64) error{DecimalOverflow}!u64 {
    return switch (tag) {
        .@"add-int" => lhs +% rhs,
        .@"sub-int" => lhs -% rhs,
        .@"mul-int" => lhs *% rhs,
        .@"add-float" => @bitCast(@as(f64, @bitCast(lhs)) + @as(f64, @bitCast(rhs))),
        .@"sub-float" => @bitCast(@as(f64, @bitCast(lhs)) - @as(f64, @bitCast(rhs))),
        .@"mul-float" => @bitCast(@as(f64, @bitCast(lhs)) * @as(f64, @bitCast(rhs))),
        .@"add-decimal" => decimal_mod.add(lhs, rhs) orelse return error.DecimalOverflow,
        .@"sub-decimal" => decimal_mod.sub(lhs, rhs) orelse return error.DecimalOverflow,
        .@"mul-decimal" => decimal_mod.mul(lhs, rhs) orelse return error.DecimalOverflow,
        .@"eq-int" => @intFromBool(lhs == rhs),
        .@"lt-int" => @intFromBool(@as(i64, @bitCast(lhs)) < @as(i64, @bitCast(rhs))),
        .@"le-int" => @intFromBool(@as(i64, @bitCast(lhs)) <= @as(i64, @bitCast(rhs))),
        .@"gt-int" => @intFromBool(@as(i64, @bitCast(lhs)) > @as(i64, @bitCast(rhs))),
        .@"ge-int" => @intFromBool(@as(i64, @bitCast(lhs)) >= @as(i64, @bitCast(rhs))),
        .@"eq-float" => @intFromBool(@as(f64, @bitCast(lhs)) == @as(f64, @bitCast(rhs))),
        .@"lt-float" => @intFromBool(@as(f64, @bitCast(lhs)) < @as(f64, @bitCast(rhs))),
        .@"le-float" => @intFromBool(@as(f64, @bitCast(lhs)) <= @as(f64, @bitCast(rhs))),
        .@"gt-float" => @intFromBool(@as(f64, @bitCast(lhs)) > @as(f64, @bitCast(rhs))),
        .@"ge-float" => @intFromBool(@as(f64, @bitCast(lhs)) >= @as(f64, @bitCast(rhs))),
        .@"eq-decimal" => @intFromBool(decimal_mod.compare(lhs, rhs) == .eq),
        .@"lt-decimal" => @intFromBool(decimal_mod.compare(lhs, rhs) == .lt),
        .@"le-decimal" => @intFromBool(decimal_mod.compare(lhs, rhs) != .gt),
        .@"gt-decimal" => @intFromBool(decimal_mod.compare(lhs, rhs) == .gt),
        .@"ge-decimal" => @intFromBool(decimal_mod.compare(lhs, rhs) != .lt),
        .@"date-diff" => @bitCast(temporal_mod.dateDiff(@bitCast(lhs), @bitCast(rhs))),
        .@"date-add" => @bitCast(temporal_mod.dateAdd(@bitCast(lhs), @bitCast(rhs))),
        .@"time-add" => @bitCast(temporal_mod.timeAdd(@bitCast(lhs), @bitCast(rhs))),
        .@"combine-datetime" => @bitCast(temporal_mod.combine(@bitCast(lhs), @bitCast(rhs))),
        .@"eq-value" => @intFromBool(obj.valuesEqual(lhs, rhs)),
        // An ordering with null on either side is false (see vm.zig).
        .@"lt-value" => @intFromBool(lhs != 0 and rhs != 0 and obj.compareValues(lhs, rhs) == .lt),
        .@"le-value" => @intFromBool(lhs != 0 and rhs != 0 and obj.compareValues(lhs, rhs) != .gt),
        .@"gt-value" => @intFromBool(lhs != 0 and rhs != 0 and obj.compareValues(lhs, rhs) == .gt),
        .@"ge-value" => @intFromBool(lhs != 0 and rhs != 0 and obj.compareValues(lhs, rhs) != .lt),
        else => @compileError("not a pure binary op: " ++ @tagName(tag)),
    };
}

/// Pure unary and cast register operations, shared by `vm.zig` and `vm_batch.zig`.
pub inline fn evalScalarUnary(comptime tag: Code.Tag, val: u64) error{DecimalOverflow}!u64 {
    return switch (tag) {
        .not => @intFromBool(val == 0),
        .@"neg-int" => @bitCast(-%@as(i64, @bitCast(val))),
        .@"neg-float" => @bitCast(-@as(f64, @bitCast(val))),
        .@"neg-decimal" => decimal_mod.negate(val),
        .@"int-to-float" => @bitCast(@as(f64, @floatFromInt(@as(i64, @bitCast(val))))),
        .@"int-to-decimal" => decimal_mod.fromInt(@bitCast(val)) orelse return error.DecimalOverflow,
        .@"decimal-to-float" => @bitCast(decimal_mod.toFloat(val)),
        .@"float-to-decimal" => decimal_mod.fromFloat(@bitCast(val)) orelse return error.DecimalOverflow,
        else => @compileError("not a pure unary op: " ++ @tagName(tag)),
    };
}

pub fn evalScalarBinaryRuntime(tag: Code.Tag, lhs: u64, rhs: u64) error{ DecimalOverflow, BatchUnsupported }!u64 {
    return switch (tag) {
        inline else => |comptime_tag| if (comptime pureOpKind(comptime_tag) == .binary)
            evalScalarBinary(comptime_tag, lhs, rhs)
        else
            error.BatchUnsupported,
    };
}

pub fn evalScalarUnaryRuntime(tag: Code.Tag, val: u64) error{ DecimalOverflow, BatchUnsupported }!u64 {
    return switch (tag) {
        inline else => |comptime_tag| if (comptime pureOpKind(comptime_tag) == .unary)
            evalScalarUnary(comptime_tag, val)
        else
            error.BatchUnsupported,
    };
}

pub const ActiveMask = struct {
    vec: *const Vector,
    offset: u32 = 0,

    pub inline fn isActive(self: ActiveMask, i: usize) bool {
        const idx = @as(usize, self.offset) + i;
        if (self.vec.nullable != 0 and @constCast(self.vec).isNull(idx)) return false;
        return (VectorAccessor(bool){ .vector = @constCast(self.vec) }).get(idx);
    }
};

pub const BatchOperand = union(enum) {
    vector: struct {
        vec: *Vector,
        offset: u32 = 0,
        nullable: bool = false,
    },
    scalar: u64,

    pub inline fn fromVector(vec: *Vector) BatchOperand {
        return .{ .vector = .{ .vec = vec, .offset = 0, .nullable = vec.nullable != 0 } };
    }
};

fn binaryOutType(comptime tag: Code.Tag) DataType {
    return switch (tag) {
        .@"add-int", .@"sub-int", .@"mul-int", .@"date-diff", .@"date-add", .@"time-add", .@"combine-datetime" => .int64,
        .@"add-float", .@"sub-float", .@"mul-float" => .float64,
        .@"add-decimal", .@"sub-decimal", .@"mul-decimal" => .decimal,
        .@"eq-int",
        .@"lt-int",
        .@"le-int",
        .@"gt-int",
        .@"ge-int",
        .@"eq-float",
        .@"lt-float",
        .@"le-float",
        .@"gt-float",
        .@"ge-float",
        .@"eq-decimal",
        .@"lt-decimal",
        .@"le-decimal",
        .@"gt-decimal",
        .@"ge-decimal",
        .@"eq-value",
        .@"lt-value",
        .@"le-value",
        .@"gt-value",
        .@"ge-value",
        => .boolean,
        else => @compileError("not a pure binary op: " ++ @tagName(tag)),
    };
}

fn unaryOutType(comptime tag: Code.Tag) DataType {
    return switch (tag) {
        .not => .boolean,
        .@"neg-int" => .int64,
        .@"neg-float", .@"int-to-float", .@"decimal-to-float" => .float64,
        .@"neg-decimal", .@"int-to-decimal", .@"float-to-decimal" => .decimal,
        else => @compileError("not a pure unary op: " ++ @tagName(tag)),
    };
}

fn binaryAcceptsVectorDt(comptime tag: Code.Tag, dt: DataType) bool {
    return switch (tag) {
        .@"eq-int" => dt == .int64 or dt == .boolean or dt == .variant,
        .@"add-int", .@"sub-int", .@"mul-int", .@"lt-int", .@"le-int", .@"gt-int", .@"ge-int", .@"date-diff", .@"date-add", .@"time-add", .@"combine-datetime" => dt == .int64,
        .@"add-float", .@"sub-float", .@"mul-float", .@"eq-float", .@"lt-float", .@"le-float", .@"gt-float", .@"ge-float" => dt == .float64,
        .@"add-decimal", .@"sub-decimal", .@"mul-decimal", .@"eq-decimal", .@"lt-decimal", .@"le-decimal", .@"gt-decimal", .@"ge-decimal" => dt == .decimal,
        .@"eq-value", .@"lt-value", .@"le-value", .@"gt-value", .@"ge-value" => dt == .string or dt == .record or dt == .variant,
        else => false,
    };
}

fn unaryAcceptsVectorDt(comptime tag: Code.Tag, dt: DataType) bool {
    return switch (tag) {
        .not => dt == .boolean,
        .@"neg-int", .@"int-to-float", .@"int-to-decimal" => dt == .int64,
        .@"neg-float", .@"float-to-decimal" => dt == .float64,
        .@"neg-decimal", .@"decimal-to-float" => dt == .decimal,
        else => false,
    };
}

const BitsInput = union(enum) {
    u64_vec: struct { acc: VectorAccessor(u64), offset: u32 },
    bool_vec: struct { acc: VectorAccessor(bool), offset: u32 },
    scalar: u64,

    inline fn from(op: BatchOperand) BitsInput {
        return switch (op) {
            .scalar => |bits| .{ .scalar = bits },
            .vector => |v| if (v.vec.data_type == .boolean)
                .{ .bool_vec = .{ .acc = .{ .vector = v.vec }, .offset = v.offset } }
            else
                .{ .u64_vec = .{ .acc = .{ .vector = v.vec }, .offset = v.offset } },
        };
    }

    inline fn get(self: BitsInput, i: usize) u64 {
        return switch (self) {
            .u64_vec => |v| v.acc.get(@as(usize, v.offset) + i),
            .bool_vec => |v| @intFromBool(v.acc.get(@as(usize, v.offset) + i)),
            .scalar => |bits| bits,
        };
    }
};

const StringInput = union(enum) {
    vector: struct { vec: *Vector, offset: u32 },
    scalar: ?[]const u8,

    fn from(op: BatchOperand) StringInput {
        return switch (op) {
            .vector => |v| .{ .vector = .{ .vec = v.vec, .offset = v.offset } },
            .scalar => |bits| .{
                .scalar = if (bits == 0) null else obj.ptrFromInt(*StringObject, bits).asSlice(),
            },
        };
    }

    inline fn get(self: StringInput, i: usize) ?[]const u8 {
        return switch (self) {
            .vector => |v| obj.vectorStringSlice(v.vec, @as(usize, v.offset) + i),
            .scalar => |s| s,
        };
    }
};

fn execStringCompare(
    comptime tag: Code.Tag,
    allocator: std.mem.Allocator,
    lhs: BatchOperand,
    rhs: BatchOperand,
    len: u32,
) !*Vector {
    const out = try Vector.initFlat(allocator, .boolean, len);
    errdefer obj.release(out, allocator);
    const op1 = StringInput.from(lhs);
    const op2 = StringInput.from(rhs);
    const dest_words = out.dataPtr(u64);
    var i: usize = 0;
    while (i < len) {
        const chunk_limit = @min(len - i, 64);
        var word: u64 = 0;
        var bit: u8 = 0;
        while (bit < chunk_limit) : (bit += 1) {
            const s1 = op1.get(i + bit);
            const s2 = op2.get(i + bit);
            const matched = if (s1 == null or s2 == null)
                (tag == .@"eq-value" and s1 == null and s2 == null)
            else blk: {
                const ord = std.mem.order(u8, s1.?, s2.?);
                break :blk switch (tag) {
                    .@"eq-value" => ord == .eq,
                    .@"lt-value" => ord == .lt,
                    .@"le-value" => ord != .gt,
                    .@"gt-value" => ord == .gt,
                    .@"ge-value" => ord != .lt,
                    else => unreachable,
                };
            };
            if (matched) word |= (@as(u64, 1) << @as(u6, @intCast(bit)));
        }
        dest_words[i / 64] = word;
        i += chunk_limit;
    }
    return out;
}

fn execBinaryTag(
    comptime tag: Code.Tag,
    allocator: std.mem.Allocator,
    lhs: BatchOperand,
    rhs: BatchOperand,
    len: u32,
) !*Vector {
    const v1 = switch (lhs) {
        .vector => |v| v,
        .scalar => null,
    };
    const v2 = switch (rhs) {
        .vector => |v| v,
        .scalar => null,
    };
    const any_nullable = (v1 != null and v1.?.nullable) or (v2 != null and v2.?.nullable);
    if (any_nullable) {
        if (comptime (tag == .@"eq-value" or tag == .@"lt-value" or tag == .@"le-value" or tag == .@"gt-value" or tag == .@"ge-value")) {
            return execNullableCompareTag(tag, allocator, lhs, rhs, len);
        }
        return error.BatchUnsupported;
    }
    if (v1) |v| if (!binaryAcceptsVectorDt(tag, v.vec.data_type)) return error.BatchUnsupported;
    if (v2) |v| if (!binaryAcceptsVectorDt(tag, v.vec.data_type)) return error.BatchUnsupported;
    if (v1 != null and v2 != null and v1.?.vec.data_type != v2.?.vec.data_type) return error.BatchUnsupported;

    const vec_dt = if (v1) |v| v.vec.data_type else if (v2) |v| v.vec.data_type else return error.BatchUnsupported;
    if (comptime (tag == .@"eq-value" or tag == .@"lt-value" or tag == .@"le-value" or tag == .@"gt-value" or tag == .@"ge-value")) {
        if (vec_dt == .string) return execStringCompare(tag, allocator, lhs, rhs, len);
    }

    const out_dt = comptime binaryOutType(tag);
    const out = try Vector.initFlat(allocator, out_dt, len);
    errdefer obj.release(out, allocator);
    const in1 = BitsInput.from(lhs);
    const in2 = BitsInput.from(rhs);

    if (comptime out_dt == .boolean) {
        const dest_words = out.dataPtr(u64);
        var i: usize = 0;
        while (i < len) {
            const chunk_limit = @min(len - i, 64);
            var word: u64 = 0;
            var bit: u8 = 0;
            while (bit < chunk_limit) : (bit += 1) {
                if ((try evalScalarBinary(tag, in1.get(i + bit), in2.get(i + bit))) != 0) {
                    word |= (@as(u64, 1) << @as(u6, @intCast(bit)));
                }
            }
            dest_words[i / 64] = word;
            i += chunk_limit;
        }
    } else {
        const dest = out.dataPtr(u64);
        for (0..len) |i| {
            dest[i] = try evalScalarBinary(tag, in1.get(i), in2.get(i));
        }
    }
    return out;
}

fn execUnaryTag(
    comptime tag: Code.Tag,
    allocator: std.mem.Allocator,
    operand: BatchOperand,
    len: u32,
) !*Vector {
    const v = switch (operand) {
        .vector => |vec| vec,
        .scalar => return error.BatchUnsupported,
    };
    if (v.nullable or !unaryAcceptsVectorDt(tag, v.vec.data_type)) return error.BatchUnsupported;

    const out_dt = comptime unaryOutType(tag);
    const out = try Vector.initFlat(allocator, out_dt, len);
    errdefer obj.release(out, allocator);
    const in = BitsInput.from(operand);

    if (comptime out_dt == .boolean) {
        const dest_words = out.dataPtr(u64);
        var i: usize = 0;
        while (i < len) {
            const chunk_limit = @min(len - i, 64);
            var word: u64 = 0;
            var bit: u8 = 0;
            while (bit < chunk_limit) : (bit += 1) {
                if ((try evalScalarUnary(tag, in.get(i + bit))) != 0) {
                    word |= (@as(u64, 1) << @as(u6, @intCast(bit)));
                }
            }
            dest_words[i / 64] = word;
            i += chunk_limit;
        }
    } else {
        const dest = out.dataPtr(u64);
        for (0..len) |i| {
            dest[i] = try evalScalarUnary(tag, in.get(i));
        }
    }
    return out;
}

/// Null-aware comparison over optional vectors and optional scalars (0 for null or boxed
/// `*Variant`), operating directly on validity bitmaps and payload lanes without boxing rows.
fn execNullableCompareTag(
    comptime tag: Code.Tag,
    allocator: std.mem.Allocator,
    lhs: BatchOperand,
    rhs: BatchOperand,
    len: u32,
) !*Vector {
    const v1 = switch (lhs) {
        .vector => |v| v,
        .scalar => null,
    };
    const v2 = switch (rhs) {
        .vector => |v| v,
        .scalar => null,
    };
    if (v1 != null and v2 != null and v1.?.vec.data_type != v2.?.vec.data_type) return error.BatchUnsupported;
    const dt = if (v1) |v| v.vec.data_type else if (v2) |v| v.vec.data_type else return error.BatchUnsupported;

    const ScalarOpt = struct {
        is_null: bool,
        payload: u64,
        str: []const u8 = "",

        fn decode(bits: u64, elem_dt: DataType) !@This() {
            if (bits == 0) return .{ .is_null = true, .payload = 0 };
            // Nullary tagged immediate or heap Variant (optional uses tag 0).
            if ((bits & 1) == 1) return error.BatchUnsupported;
            const variant = obj.ptrFromInt(*obj.Variant, bits);
            if (variant.tag != 0) return error.BatchUnsupported;
            if (elem_dt == .string) {
                if (variant.payload == 0) return error.BatchUnsupported;
                return .{
                    .is_null = false,
                    .payload = variant.payload,
                    .str = obj.ptrFromInt(*StringObject, variant.payload).asSlice(),
                };
            }
            return .{ .is_null = false, .payload = variant.payload };
        }
    };

    const s1 = if (lhs == .scalar) try ScalarOpt.decode(lhs.scalar, dt) else ScalarOpt{ .is_null = false, .payload = 0 };
    const s2 = if (rhs == .scalar) try ScalarOpt.decode(rhs.scalar, dt) else ScalarOpt{ .is_null = false, .payload = 0 };

    const out = try Vector.initFlat(allocator, .boolean, len);
    errdefer obj.release(out, allocator);
    const dest_words = out.dataPtr(u64);

    // Ordering against a null scalar is always false (output is already zero-initialized).
    if (comptime tag != .@"eq-value") {
        if ((lhs == .scalar and s1.is_null) or (rhs == .scalar and s2.is_null)) return out;
    }

    const in1 = if (v1 != null) BitsInput.from(lhs) else BitsInput{ .scalar = s1.payload };
    const in2 = if (v2 != null) BitsInput.from(rhs) else BitsInput{ .scalar = s2.payload };

    var i: usize = 0;
    while (i < len) {
        const chunk_limit = @min(len - i, 64);
        var word: u64 = 0;
        var bit: u8 = 0;
        while (bit < chunk_limit) : (bit += 1) {
            const idx = i + bit;
            const n1 = if (v1) |v| (v.nullable and v.vec.isNull(@as(usize, v.offset) + idx)) else s1.is_null;
            const n2 = if (v2) |v| (v.nullable and v.vec.isNull(@as(usize, v.offset) + idx)) else s2.is_null;
            const matched: bool = if (n1 or n2)
                (comptime tag == .@"eq-value") and n1 and n2
            else switch (dt) {
                .int64 => blk: {
                    const a: i64 = @bitCast(in1.get(idx));
                    const b: i64 = @bitCast(in2.get(idx));
                    break :blk switch (tag) {
                        .@"eq-value" => a == b,
                        .@"lt-value" => a < b,
                        .@"le-value" => a <= b,
                        .@"gt-value" => a > b,
                        .@"ge-value" => a >= b,
                        else => unreachable,
                    };
                },
                .float64 => blk: {
                    const a: f64 = @bitCast(in1.get(idx));
                    const b: f64 = @bitCast(in2.get(idx));
                    break :blk switch (tag) {
                        .@"eq-value" => a == b,
                        .@"lt-value" => a < b,
                        .@"le-value" => a <= b,
                        .@"gt-value" => a > b,
                        .@"ge-value" => a >= b,
                        else => unreachable,
                    };
                },
                .decimal => blk: {
                    const ord = decimal_mod.compare(in1.get(idx), in2.get(idx));
                    break :blk switch (tag) {
                        .@"eq-value" => ord == .eq,
                        .@"lt-value" => ord == .lt,
                        .@"le-value" => ord != .gt,
                        .@"gt-value" => ord == .gt,
                        .@"ge-value" => ord != .lt,
                        else => unreachable,
                    };
                },
                .boolean => blk: {
                    const a = in1.get(idx) != 0;
                    const b = in2.get(idx) != 0;
                    break :blk switch (tag) {
                        .@"eq-value" => a == b,
                        .@"lt-value" => !a and b,
                        .@"le-value" => !a or b,
                        .@"gt-value" => a and !b,
                        .@"ge-value" => a or !b,
                        else => unreachable,
                    };
                },
                .string => blk: {
                    const a = if (v1) |v| obj.vectorStringSlice(v.vec, @as(usize, v.offset) + idx) else s1.str;
                    const b = if (v2) |v| obj.vectorStringSlice(v.vec, @as(usize, v.offset) + idx) else s2.str;
                    const ord = std.mem.order(u8, a, b);
                    break :blk switch (tag) {
                        .@"eq-value" => ord == .eq,
                        .@"lt-value" => ord == .lt,
                        .@"le-value" => ord != .gt,
                        .@"gt-value" => ord == .gt,
                        .@"ge-value" => ord != .lt,
                        else => unreachable,
                    };
                },
                .record, .variant => blk: {
                    const a = in1.get(idx);
                    const b = in2.get(idx);
                    break :blk switch (tag) {
                        .@"eq-value" => obj.valuesEqual(a, b),
                        .@"lt-value" => a != 0 and b != 0 and obj.compareValues(a, b) == .lt,
                        .@"le-value" => a != 0 and b != 0 and obj.compareValues(a, b) != .gt,
                        .@"gt-value" => a != 0 and b != 0 and obj.compareValues(a, b) == .gt,
                        .@"ge-value" => a != 0 and b != 0 and obj.compareValues(a, b) != .lt,
                        else => unreachable,
                    };
                },
            };
            if (matched) word |= (@as(u64, 1) << @as(u6, @intCast(bit)));
        }
        dest_words[i / 64] = word;
        i += chunk_limit;
    }
    return out;
}

/// Evaluates scalar division/modulo matching `vm.zig` semantics, returning `error.DivByZeroEffect`
/// on division by zero so the caller can dispatch `!div-by-zero` through the fiber's handler stack.
pub fn evalScalarDiv(tag: Code.Tag, lhs: u64, rhs: u64) error{ DivByZeroEffect, DecimalOverflow, BatchUnsupported }!u64 {
    return switch (tag) {
        .@"div-int" => if (rhs == 0)
            error.DivByZeroEffect
        else
            @bitCast(std.math.divTrunc(i64, @bitCast(lhs), @bitCast(rhs)) catch @as(i64, std.math.minInt(i64))),
        .@"mod-int" => if (rhs == 0)
            error.DivByZeroEffect
        else blk: {
            const lhs_i: i64 = @bitCast(lhs);
            const rhs_i: i64 = @bitCast(rhs);
            const q = std.math.divTrunc(i64, lhs_i, rhs_i) catch break :blk @as(u64, 0);
            break :blk @bitCast(lhs_i -% q *% rhs_i);
        },
        .@"div-float" => if (@as(f64, @bitCast(rhs)) == 0.0)
            error.DivByZeroEffect
        else
            @bitCast(@as(f64, @bitCast(lhs)) / @as(f64, @bitCast(rhs))),
        .@"div-decimal" => decimal_mod.div(lhs, rhs) catch |err| switch (err) {
            error.Overflow => error.DecimalOverflow,
            error.DivisionByZero => error.DivByZeroEffect,
        },
        else => error.BatchUnsupported,
    };
}

/// Vectorized division/modulo over non-nullable operands, respecting an optional `active_mask`
/// so filtered-out rows never trigger `!div-by-zero` or decimal overflow.
pub fn execBatchDiv(
    allocator: std.mem.Allocator,
    tag: Code.Tag,
    lhs: BatchOperand,
    rhs: BatchOperand,
    len: u32,
    active_mask: ?ActiveMask,
) !*Vector {
    const out_dt: DataType = switch (tag) {
        .@"div-int", .@"mod-int" => .int64,
        .@"div-float" => .float64,
        .@"div-decimal" => .decimal,
        else => return error.BatchUnsupported,
    };
    if (lhs == .vector and (lhs.vector.nullable or lhs.vector.vec.data_type != out_dt)) return error.BatchUnsupported;
    if (rhs == .vector and (rhs.vector.nullable or rhs.vector.vec.data_type != out_dt)) return error.BatchUnsupported;

    const out = try Vector.initFlat(allocator, out_dt, len);
    errdefer obj.release(out, allocator);
    const in1 = BitsInput.from(lhs);
    const in2 = BitsInput.from(rhs);
    const dest = out.dataPtr(u64);
    if (active_mask) |mask| {
        for (0..len) |i| {
            if (!mask.isActive(i)) {
                dest[i] = 0;
                continue;
            }
            dest[i] = try evalScalarDiv(tag, in1.get(i), in2.get(i));
        }
    } else {
        for (0..len) |i| {
            dest[i] = try evalScalarDiv(tag, in1.get(i), in2.get(i));
        }
    }
    return out;
}

/// Vectorized execution of any pure binary bytecode tag over at least one vector operand.
pub fn execBatchBinary(
    allocator: std.mem.Allocator,
    tag: Code.Tag,
    lhs: BatchOperand,
    rhs: BatchOperand,
    len: u32,
) !*Vector {
    return switch (tag) {
        inline else => |comptime_tag| if (comptime pureOpKind(comptime_tag) == .binary)
            execBinaryTag(comptime_tag, allocator, lhs, rhs, len)
        else
            error.BatchUnsupported,
    };
}

/// Vectorized execution of any pure unary or cast bytecode tag over a vector operand.
pub fn execBatchUnary(
    allocator: std.mem.Allocator,
    tag: Code.Tag,
    operand: BatchOperand,
    len: u32,
) !*Vector {
    return switch (tag) {
        inline else => |comptime_tag| if (comptime pureOpKind(comptime_tag) == .unary)
            execUnaryTag(comptime_tag, allocator, operand, len)
        else
            error.BatchUnsupported,
    };
}

test "unified batch binary operations match scalar semantics" {
    const allocator = std.testing.allocator;

    const vec1 = try Vector.initFlat(allocator, .int64, 4);
    defer obj.release(vec1, allocator);
    @memcpy(vec1.dataPtr(i64)[0..4], &[_]i64{ 10, 20, 30, 40 });

    const vec2 = try Vector.initFlat(allocator, .int64, 4);
    defer obj.release(vec2, allocator);
    @memcpy(vec2.dataPtr(i64)[0..4], &[_]i64{ 5, 10, 15, 20 });

    const res_add = try execBatchBinary(allocator, .@"add-int", BatchOperand.fromVector(vec1), BatchOperand.fromVector(vec2), 4);
    defer obj.release(res_add, allocator);
    try std.testing.expectEqual(DataType.int64, res_add.data_type);
    try std.testing.expectEqualSlices(i64, &[_]i64{ 15, 30, 45, 60 }, res_add.dataPtr(i64)[0..4]);

    const res_gt = try execBatchBinary(allocator, .@"gt-int", BatchOperand.fromVector(vec1), .{ .scalar = @bitCast(@as(i64, 15)) }, 4);
    defer obj.release(res_gt, allocator);
    try std.testing.expectEqual(DataType.boolean, res_gt.data_type);
    const gt_acc = VectorAccessor(bool){ .vector = res_gt };
    try std.testing.expectEqual(false, gt_acc.get(0));
    try std.testing.expectEqual(true, gt_acc.get(1));
    try std.testing.expectEqual(true, gt_acc.get(2));
    try std.testing.expectEqual(true, gt_acc.get(3));

    // Temporal ops share the unified kernel path.
    const dates = try Vector.initFlat(allocator, .int64, 2);
    defer obj.release(dates, allocator);
    @memcpy(dates.dataPtr(i64)[0..2], &[_]i64{ 100, 110 });
    const diff = try execBatchBinary(allocator, .@"date-diff", BatchOperand.fromVector(dates), .{ .scalar = @bitCast(@as(i64, 100)) }, 2);
    defer obj.release(diff, allocator);
    try std.testing.expectEqual(temporal_mod.dateDiff(100, 100), diff.dataPtr(i64)[0]);
    try std.testing.expectEqual(temporal_mod.dateDiff(110, 100), diff.dataPtr(i64)[1]);
}

test "unified batch decimal arithmetic and comparison align scales" {
    const allocator = std.testing.allocator;

    const vec1 = try Vector.initFlat(allocator, .decimal, 2);
    defer obj.release(vec1, allocator);
    vec1.dataPtr(u64)[0] = try decimal_mod.parse("1.50");
    vec1.dataPtr(u64)[1] = try decimal_mod.parse("2.5");

    const vec2 = try Vector.initFlat(allocator, .decimal, 2);
    defer obj.release(vec2, allocator);
    vec2.dataPtr(u64)[0] = try decimal_mod.parse("0.25");
    vec2.dataPtr(u64)[1] = try decimal_mod.parse("0.5");

    const res = try execBatchBinary(allocator, .@"add-decimal", BatchOperand.fromVector(vec1), BatchOperand.fromVector(vec2), 2);
    defer obj.release(res, allocator);
    try std.testing.expectEqual(DataType.decimal, res.data_type);

    var buf: [32]u8 = undefined;
    var w0 = std.Io.Writer.fixed(&buf);
    try decimal_mod.format(res.dataPtr(u64)[0], &w0);
    try std.testing.expectEqualStrings("1.75", w0.buffered());
    var w1 = std.Io.Writer.fixed(&buf);
    try decimal_mod.format(res.dataPtr(u64)[1], &w1);
    try std.testing.expectEqualStrings("3.0", w1.buffered());

    const res_gt = try execBatchBinary(allocator, .@"gt-decimal", BatchOperand.fromVector(vec1), .{ .scalar = try decimal_mod.parse("2.0") }, 2);
    defer obj.release(res_gt, allocator);
    const acc = VectorAccessor(bool){ .vector = res_gt };
    try std.testing.expectEqual(false, acc.get(0));
    try std.testing.expectEqual(true, acc.get(1));
}
