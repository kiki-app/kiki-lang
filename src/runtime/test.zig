const std = @import("std");
const vm_mod = @import("vm.zig");
const VM = vm_mod.VM;
const Fiber = vm_mod.Fiber;
const bytecode = @import("bytecode.zig");
const Prototype = bytecode.Prototype;
const VMStatus = vm_mod.VMStatus;
const RuntimeError = vm_mod.RuntimeError;
const obj_mod = @import("object.zig");
const value_mod = @import("value.zig");
const native_mod = @import("native.zig");
const sym = @import("../base/symbol.zig");

const asm_parser = @import("asm.zig");

fn testProto(allocator: std.mem.Allocator, vm: *VM, source: []const u8, expected: u64) !void {
    const protos = try asm_parser.assemble(allocator, source);
    defer Prototype.freeSlice(allocator, protos);

    const fiber = try Fiber.init(allocator, protos[0], 1024, 64);
    defer fiber.deinit();

    const status = try vm.resumeFiber(fiber, 1000);
    try std.testing.expectEqual(VMStatus{ .completed = expected }, status);
}

fn batchIntInput(allocator: std.mem.Allocator, vals: []const i64) !*obj_mod.Vector {
    const v = try obj_mod.Vector.initFlat(allocator, .int64, @intCast(vals.len));
    const data = v.dataPtr(i64);
    for (vals, 0..) |x, i| data[i] = x;
    return v;
}

test "batch: vector-vector arithmetic over a column" {
    const allocator = std.testing.allocator;
    var vm = VM.init(allocator);
    defer vm.deinit();

    const protos = try asm_parser.assemble(allocator,
        \\proto add_self max_regs=1 params=1
        \\r0 = add-int r0 r0
        \\ret
        \\end
    );
    defer Prototype.freeSlice(allocator, protos);

    const input = try batchIntInput(allocator, &.{ 10, 20, 30 });
    defer obj_mod.release(input, allocator);

    const out = try vm.evalBatch(allocator, protos[0], &.{}, &.{input});
    defer obj_mod.release(out, allocator);

    try std.testing.expectEqual(obj_mod.DataType.int64, out.data_type);
    const data = out.dataPtr(i64);
    try std.testing.expectEqual(@as(i64, 20), data[0]);
    try std.testing.expectEqual(@as(i64, 40), data[1]);
    try std.testing.expectEqual(@as(i64, 60), data[2]);
}

test "batch: vector-scalar comparison yields a mask column" {
    const allocator = std.testing.allocator;
    var vm = VM.init(allocator);
    defer vm.deinit();

    const protos = try asm_parser.assemble(allocator,
        \\proto gt15 max_regs=2 params=1
        \\c0 = 15
        \\r1 = const 0
        \\r0 = gt-int r0 r1
        \\ret
        \\end
    );
    defer Prototype.freeSlice(allocator, protos);

    const input = try batchIntInput(allocator, &.{ 10, 20, 30 });
    defer obj_mod.release(input, allocator);

    const out = try vm.evalBatch(allocator, protos[0], &.{}, &.{input});
    defer obj_mod.release(out, allocator);

    try std.testing.expectEqual(obj_mod.DataType.boolean, out.data_type);
    const acc = obj_mod.VectorAccessor(bool){ .vector = out };
    try std.testing.expectEqual(false, acc.get(0));
    try std.testing.expectEqual(true, acc.get(1));
    try std.testing.expectEqual(true, acc.get(2));
}

test "batch: call-native maps a native over a column" {
    const allocator = std.testing.allocator;
    var vm = VM.init(allocator);
    defer vm.deinit();

    const year_id = native_mod.lookupShort("year").?;
    const source = try allocator.print(
        \\proto year_col max_regs=2 params=1
        \\r0 = call-native r0 {d}
        \\ret
        \\end
    , .{year_id});
    defer allocator.free(source);
    const protos = try asm_parser.assemble(allocator, source);
    defer Prototype.freeSlice(allocator, protos);

    // day 0 = 1970-01-01; day 20257 = 2025-06-18.
    const input = try batchIntInput(allocator, &.{ 0, 20257 });
    defer obj_mod.release(input, allocator);

    const out = try vm.evalBatch(allocator, protos[0], &.{}, &.{input});
    defer obj_mod.release(out, allocator);

    try std.testing.expectEqual(obj_mod.DataType.int64, out.data_type);
    const data = out.dataPtr(i64);
    try std.testing.expectEqual(@as(i64, 1970), data[0]);
    try std.testing.expectEqual(@as(i64, 2025), data[1]);
}

test "basic execution" {
    const allocator = std.testing.allocator;
    var vm = VM.init(allocator);
    defer vm.deinit();

    try testProto(allocator, &vm,
        \\proto test_cell cell_id=1 max_regs=2 params=0
        \\c0 = 10
        \\c1 = 5
        \\
        \\r0 = const 0
        \\r1 = const 1
        \\r0 = add-int r0 r1
        \\ret
        \\end
    , 15);

    try testProto(allocator, &vm,
        \\proto float_test cell_id=42 max_regs=3 params=0
        \\c0 = 10.5
        \\c1 = 2.0
        \\c2 = 1.5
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
    , @bitCast(@as(f64, 10.25)));
}

test "Fiber.init rejects insufficient stack capacity" {
    const allocator = std.testing.allocator;
    const code = [_]@import("bytecode.zig").Code{.{ .tag = .ret }};
    const proto = Prototype{
        .name = "stack_too_small",
        .code = &code,
        .constants = &.{},
        .source_map = &.{},
        .max_registers = 2,
        .num_params = 0,
    };

    try std.testing.expectError(error.StackOverflow, Fiber.init(allocator, &proto, 1, 64));
    try std.testing.expectError(error.StackOverflow, Fiber.init(allocator, &proto, 2, 0));
}

test "fiber stacks start small, grow on demand, and overflow gracefully at the limit" {
    const allocator = std.testing.allocator;
    var vm = VM.init(allocator);
    defer vm.deinit();

    const source =
        \\proto inf max_regs=2 params=0
        \\call-self r1
        \\ret
        \\end
    ;
    const protos = try asm_parser.assemble(allocator, source);
    defer Prototype.freeSlice(allocator, protos);

    const fiber = try Fiber.init(allocator, protos[0], 4096, 256);
    defer fiber.deinit();
    try std.testing.expect(fiber.frame_stack.len < 256);
    try std.testing.expect(fiber.val_stack.len < 4096);

    const status = try vm.resumeFiber(fiber, std.math.maxInt(usize));
    try std.testing.expectEqual(RuntimeError.Tag.stack_overflow, status.failed.tag);
    try std.testing.expectEqual(@as(usize, 256), fiber.frame_stack.len);
}

test "VM: record object self-assignment on fiber heap" {
    const allocator = std.testing.allocator;

    var vm = VM.init(allocator);
    defer vm.deinit();

    const source =
        \\proto record_self_assign max_regs=4 params=0
        \\c0 = 0 ; rec
        \\c1 = 0 ; str
        \\c2 = 0 ; index 0
        \\r1 = const 0
        \\r2 = const 1
        \\r3 = const 2
        \\set r1 r3 r2
        \\ret
        \\end
    ;

    const protos = try asm_parser.assemble(allocator, source);
    defer Prototype.freeSlice(allocator, protos);
    const proto = protos[0];

    const fiber = try Fiber.init(allocator, proto, 1024, 64);
    defer fiber.deinit();
    const heap = fiber.heapAllocator();

    const schema_types = [_]obj_mod.DataType{.string};
    const schema = try obj_mod.Schema.init(heap, &.{"name"}, &schema_types, null);
    const str = try obj_mod.StringObject.init(heap, "Alice");
    const rec = try obj_mod.Record.init(heap, schema, &[_]obj_mod.Value{obj_mod.Value.fromObject(str)});

    const mutable_consts = @constCast(proto.constants);
    mutable_consts[0] = @intFromPtr(rec);
    mutable_consts[1] = @intFromPtr(str);

    const status = try vm.resumeFiber(fiber, 100);
    try std.testing.expect(status == .completed);
    try std.testing.expectEqual(str, @as(*obj_mod.StringObject, @ptrCast(@alignCast(rec.valuesPtr()[0].asObject()))));
}

test "simple cell execution: logical and comparison" {
    const allocator = std.testing.allocator;
    var vm = VM.init(allocator);
    defer vm.deinit();

    // int comparisons
    try testProto(allocator, &vm,
        \\proto test_cmp cell_id=1 max_regs=3 params=0
        \\c0 = 10
        \\c1 = 20
        \\
        \\r0 = const 0
        \\r1 = const 1
        \\r0 = lt-int r0 r1
        \\ret
        \\end
    , 1);

    try testProto(allocator, &vm,
        \\proto test_cmp cell_id=1 max_regs=3 params=0
        \\c0 = 10
        \\c1 = 20
        \\
        \\r0 = const 0
        \\r1 = const 1
        \\r0 = gt-int r0 r1
        \\ret
        \\end
    , 0);

    // Float comparisons
    try testProto(allocator, &vm,
        \\proto test_cmp_float cell_id=2 max_regs=3 params=0
        \\c0 = 1.5
        \\c1 = 1.5
        \\
        \\r0 = const 0
        \\r1 = const 1
        \\r0 = eq-float r0 r1
        \\ret
        \\end
    , 1);

    // Logical operations
    try testProto(allocator, &vm,
        \\proto test_logic cell_id=3 max_regs=2 params=0
        \\c0 = 5
        \\
        \\r0 = const 0
        \\r0 = not r0
        \\ret
        \\end
    , 0);
}

test "cooperative yielding and resumption" {
    const allocator = std.testing.allocator;
    var vm = VM.init(allocator);
    defer vm.deinit();

    const source =
        \\proto yielding_loop cell_id=2 max_regs=2 params=0
        \\c0 = 3
        \\c1 = 1
        \\
        \\r0 = const 0
        \\r1 = const 1
        \\jmp-if-zero r0 2
        \\r0 = sub-int r0 r1
        \\jmp -3
        \\ret
        \\end
    ;

    const protos = try asm_parser.assemble(allocator, source);
    defer Prototype.freeSlice(allocator, protos);

    const fiber = try Fiber.init(allocator, protos[0], 1024, 64);
    defer fiber.deinit();

    const status1 = try vm.resumeFiber(fiber, 4);
    try std.testing.expect(status1 == .yielded);
    try std.testing.expectEqual(Fiber.Status.suspended, fiber.status);

    const status2 = try vm.resumeFiber(fiber, 100);
    try std.testing.expectEqual(VMStatus{ .completed = 0 }, status2);
    try std.testing.expectEqual(Fiber.Status.completed, fiber.status);
}

test "slot writes stay fiber-local until committed" {
    const allocator = std.testing.allocator;
    var vm = VM.init(allocator);
    defer vm.deinit();

    const source =
        \\proto write_global max_regs=2 params=0
        \\c0 = 99
        \\c1 = 1
        \\r0 = const 0
        \\store-slot r0 5
        \\r0 = load-slot 5
        \\r1 = const 1
        \\r0 = add-int r0 r1
        \\ret
        \\end
        \\
        \\proto read_global max_regs=2 params=0
        \\c0 = 1
        \\r0 = load-slot 5
        \\r1 = const 0
        \\r0 = add-int r0 r1
        \\ret
        \\end
    ;

    const protos = try asm_parser.assemble(allocator, source);
    defer Prototype.freeSlice(allocator, protos);

    // The writer sees its own buffered write; shared slots are untouched until a commit.
    const fiber1 = try Fiber.init(allocator, protos[0], 1024, 64);
    defer fiber1.deinit();
    const write_status = try vm.resumeFiber(fiber1, 100);
    try std.testing.expectEqual(VMStatus{ .completed = 100 }, write_status);
    try std.testing.expectEqual(@as(?u64, 99), fiber1.slot_writes.get(5));
    try std.testing.expectEqual(@as(usize, 0), vm.slots.len);

    // Another fiber reads the shared slot only after the write is published (value and
    // readiness both: an unready slot suspends the reader instead).
    var slots: [6]vm_mod.Slot = @splat(.{});
    slots[5] = .{ .value = fiber1.slot_writes.get(5).?, .version = 1, .ready = true };
    vm.slots = &slots;
    const fiber2 = try Fiber.init(allocator, protos[1], 1024, 64);
    defer fiber2.deinit();
    const status = try vm.resumeFiber(fiber2, 100);
    try std.testing.expectEqual(VMStatus{ .completed = 100 }, status);
}

test "division by zero raises the builtin effect" {
    const allocator = std.testing.allocator;
    var vm = VM.init(allocator);
    defer vm.deinit();

    const source =
        \\proto div_cell cell_id=3735928559 max_regs=2 params=0
        \\c0 = 10
        \\c1 = 0
        \\
        \\r0 = const 0
        \\r1 = const 1
        \\r0 = div-int r0 r1
        \\ret
        \\end
    ;

    const protos = try asm_parser.assemble(allocator, source);
    defer Prototype.freeSlice(allocator, protos);

    const fiber = try Fiber.init(allocator, protos[0], 1024, 64);
    defer fiber.deinit();

    const status = try vm.resumeFiber(fiber, 100);
    try std.testing.expect(status == .suspended_effect);
    try std.testing.expectEqual(
        @as(u64, sym.Symbol.@"div-by-zero".value()),
        status.suspended_effect.effect_id,
    );

    const resumed = try vm.resumeFiberWithVal(fiber, 7, 100);
    try std.testing.expect(resumed == .completed);
    try std.testing.expectEqual(@as(u64, 7), resumed.completed);
}

test "host-driven single-shot algebraic effect" {
    const allocator = std.testing.allocator;
    var vm = VM.init(allocator);
    defer vm.deinit();

    const source =
        \\proto effect_caller max_regs=2 params=0
        \\c0 = 1
        \\c1 = 42
        \\
        \\r0 = const 0
        \\r1 = const 1
        \\r0 = perform r0 r1
        \\ret
        \\end
    ;

    const protos = try asm_parser.assemble(allocator, source);
    defer Prototype.freeSlice(allocator, protos);

    const fiber = try Fiber.init(allocator, protos[0], 1024, 64);
    defer fiber.deinit();

    const status1 = try vm.resumeFiber(fiber, 100);
    try std.testing.expect(status1 == .suspended_effect);
    try std.testing.expectEqual(@as(u64, 1), status1.suspended_effect.effect_id);
    try std.testing.expectEqual(@as(u64, 42), status1.suspended_effect.payload);

    const status2 = try vm.resumeFiberWithVal(fiber, 123, 100);
    try std.testing.expectEqual(VMStatus{ .completed = 123 }, status2);
}

test "guest-driven algebraic effect throw and resume" {
    const allocator = std.testing.allocator;
    var vm = VM.init(allocator);
    defer vm.deinit();

    const source_target =
        \\proto target_fiber max_regs=4 params=0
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
    ;

    const protos_target = try asm_parser.assemble(allocator, source_target);
    defer Prototype.freeSlice(allocator, protos_target);

    const target_fiber = try Fiber.init(allocator, protos_target[0], 1024, 64);
    defer target_fiber.deinit();

    const target_status1 = try vm.resumeFiber(target_fiber, 100);
    try std.testing.expect(target_status1 == .suspended_effect);

    // Compile handler using the target fiber pointer address dynamically
    var buf: [256]u8 = undefined;
    const source_handler = try std.mem.print(&buf,
        \\proto handler_fiber max_regs=2 params=0
        \\c0 = {}
        \\c1 = 100
        \\
        \\r0 = const 0
        \\r1 = const 1
        \\r0 = resume r0 r1
        \\ret
        \\end
    , .{@intFromPtr(target_fiber)});

    const protos_handler = try asm_parser.assemble(allocator, source_handler);
    defer Prototype.freeSlice(allocator, protos_handler);

    const handler_fiber = try Fiber.init(allocator, protos_handler[0], 1024, 64);
    defer handler_fiber.deinit();

    const handler_status1 = try vm.resumeFiber(handler_fiber, 100);
    try std.testing.expect(handler_status1 == .resume_request);
    try std.testing.expectEqual(target_fiber, handler_status1.resume_request.target_fiber);
    try std.testing.expectEqual(@as(u64, 100), handler_status1.resume_request.resume_val);

    const target_status2 = try vm.resumeFiberWithVal(
        handler_status1.resume_request.target_fiber,
        handler_status1.resume_request.resume_val,
        100,
    );
    try std.testing.expectEqual(VMStatus{ .completed = 105 }, target_status2);

    const handler_status2 = try vm.resumeFiberWithVal(
        handler_status1.resume_request.caller_fiber,
        target_status2.completed,
        100,
    );
    try std.testing.expectEqual(VMStatus{ .completed = 105 }, handler_status2);
}

test "VM: alloc on fiber bump heap" {
    const allocator = std.testing.allocator;

    var vm = VM.init(allocator);
    defer vm.deinit();

    const source =
        \\proto alloc_test max_regs=8 params=0
        \\c0 = 4
        \\r1 = const 0
        \\r2 = vec-alloc r1 [dt=boolean]
        \\ret
        \\end
    ;

    const protos = try asm_parser.assemble(allocator, source);
    defer Prototype.freeSlice(allocator, protos);
    const proto = protos[0];

    const fiber = try Fiber.init(allocator, proto, 1024, 64);
    defer fiber.deinit();

    const status = try vm.resumeFiber(fiber, 100);
    try std.testing.expect(status == .completed);

    const vec_val = fiber.val_stack[2];
    const vec = obj_mod.ptrFromInt(*obj_mod.Vector, vec_val);
    try std.testing.expectEqual(obj_mod.Owner.fiber, vec.header.owner);
    try std.testing.expectEqual(obj_mod.DataType.boolean, vec.data_type);
    try std.testing.expectEqual(@as(u32, 4), vec.len);
}

test "VM: scalar call-native operations" {
    const allocator = std.testing.allocator;

    var vm = VM.init(allocator);
    defer vm.deinit();

    const gcd_id = native_mod.lookupShort("gcd").?;
    const source = try allocator.print(
        \\proto scalar_native_test max_regs=6 params=0
        \\c0 = 48
        \\c1 = 18
        \\
        \\r1 = const 0
        \\r2 = const 1
        \\r5 = call-native r1 {d}
        \\ret r5
        \\end
    , .{gcd_id});
    defer allocator.free(source);

    const protos = try asm_parser.assemble(allocator, source);
    defer Prototype.freeSlice(allocator, protos);

    const fiber = try Fiber.init(allocator, protos[0], 1024, 64);
    defer fiber.deinit();

    const status = try vm.resumeFiber(fiber, 100);
    try std.testing.expectEqual(VMStatus{ .completed = 6 }, status);
}

test "VM: col-apply MapFrame fallback yields cooperatively and preserves results" {
    const allocator = std.testing.allocator;

    var vm = VM.init(allocator);
    defer vm.deinit();

    // Closure with a branch so evalBatch returns BatchUnsupported and falls back to MapFrame.
    const closure_source =
        \\proto add_ten max_regs=4 params=1
        \\c0 = 10
        \\jmp 0
        \\r1 = const 0
        \\r0 = add-int r0 r1
        \\ret
        \\end
    ;
    const closure_protos = try asm_parser.assemble(allocator, closure_source);
    defer Prototype.freeSlice(allocator, closure_protos);

    var desc_regs = [_]bytecode.Register{1};
    var descs = [_]bytecode.OpDesc{.{ .col_apply = .{
        .closure = 0,
        .inputs = .{ .start = 0, .len = 1 },
        .dt = .int64,
        .nullable = false,
    } }};
    var code = [_]bytecode.Code{
        .{ .tag = .@"col-apply", .a = 2, .b = 0, .c = 0 },
        .{ .tag = .ret, .a = 2 },
    };
    const driver = Prototype{
        .name = "driver",
        .max_registers = 4,
        .num_params = 2,
        .code = &code,
        .constants = &.{},
        .source_map = &.{},
        .descriptors = &descs,
        .desc_regs = &desc_regs,
    };

    const fiber = try Fiber.init(allocator, &driver, 1024, 64);
    defer fiber.deinit();
    const heap = fiber.heapAllocator();

    const closure_obj = try obj_mod.ClosureObject.init(heap, closure_protos[0], &.{});
    const input_vec = try obj_mod.Vector.initFlat(heap, .int64, 4);
    @memcpy(input_vec.dataPtr(i64)[0..4], &[_]i64{ 10, 20, 30, 40 });
    const input_col = try obj_mod.Column.fromVector(heap, input_vec);

    fiber.val_stack[0] = @intFromPtr(closure_obj);
    fiber.val_stack[1] = @intFromPtr(input_col);

    // Tight budget forces cooperative yields across MapFrame rows.
    var yields: usize = 0;
    const result_bits = while (true) {
        switch (try vm.resumeFiber(fiber, 2)) {
            .yielded => yields += 1,
            .completed => |val| break val,
            else => return error.TestUnexpectedResult,
        }
    };
    try std.testing.expect(yields >= 4);

    const out_col = obj_mod.ptrFromInt(*obj_mod.Column, result_bits);
    try std.testing.expectEqual(@as(u32, 4), out_col.len);
    const out_vec = out_col.chunks()[0].vec;
    try std.testing.expectEqualSlices(i64, &[_]i64{ 20, 30, 40, 50 }, out_vec.dataPtr(i64)[0..4]);
}

test "VM: col-apply MapFrame string mapping grows output string buffer" {
    const allocator = std.testing.allocator;

    var vm = VM.init(allocator);
    defer vm.deinit();

    const concat_id = native_mod.lookupShort("concat").?;
    const closure_source = try allocator.print(
        \\proto concat_suffix max_regs=5 params=1
        \\s0 = "_suff"
        \\jmp 0
        \\r1 = move r0
        \\r2 = const-string 0
        \\r0 = call-native r1 {d}
        \\ret
        \\end
    , .{concat_id});
    defer allocator.free(closure_source);
    const closure_protos = try asm_parser.assemble(allocator, closure_source);
    defer Prototype.freeSlice(allocator, closure_protos);

    var desc_regs = [_]bytecode.Register{1};
    var descs = [_]bytecode.OpDesc{.{ .col_apply = .{
        .closure = 0,
        .inputs = .{ .start = 0, .len = 1 },
        .dt = .string,
        .nullable = false,
    } }};
    var code = [_]bytecode.Code{
        .{ .tag = .@"col-apply", .a = 2, .b = 0, .c = 0 },
        .{ .tag = .ret, .a = 2 },
    };
    const driver = Prototype{
        .name = "driver_str",
        .max_registers = 4,
        .num_params = 2,
        .code = &code,
        .constants = &.{},
        .source_map = &.{},
        .descriptors = &descs,
        .desc_regs = &desc_regs,
    };

    const fiber = try Fiber.init(allocator, &driver, 1024, 64);
    defer fiber.deinit();
    const heap = fiber.heapAllocator();

    const closure_obj = try obj_mod.ClosureObject.init(heap, closure_protos[0], &.{});
    const input_strings = [_][]const u8{ "apple", "banana", "this_is_a_very_long_string_input" };
    const input_vec = try obj_mod.Vector.initFlatString(heap, &input_strings);
    const input_col = try obj_mod.Column.fromVector(heap, input_vec);

    fiber.val_stack[0] = @intFromPtr(closure_obj);
    fiber.val_stack[1] = @intFromPtr(input_col);

    const status = try vm.resumeFiber(fiber, 1000);
    const out_col = obj_mod.ptrFromInt(*obj_mod.Column, status.completed);
    const out_vec = out_col.chunks()[0].vec;
    const out_views = out_vec.dataPtr(obj_mod.StringView);
    const backing_buf = out_vec.stringBufferPtr();

    try std.testing.expectEqualStrings("apple_suff", out_views[0].asSlice(backing_buf));
    try std.testing.expectEqualStrings("banana_suff", out_views[1].asSlice(backing_buf));
    try std.testing.expectEqualStrings("this_is_a_very_long_string_input_suff", out_views[2].asSlice(backing_buf));
}

test "VM: injectValue writes call-native target and does not clobber on assert" {
    const allocator = std.testing.allocator;
    var vm = VM.init(allocator);
    defer vm.deinit();

    // 1. Failing assert suspends with !assert-failed; resuming must not overwrite r0/r1/r2.
    {
        const source =
            \\proto assert_resume max_regs=3 params=0
            \\c0 = 0
            \\c1 = 42
            \\c2 = 99
            \\r0 = const 0
            \\r1 = const 1
            \\r2 = const 2
            \\assert r0 r1 r2
            \\ret r1
            \\end
        ;
        const protos = try asm_parser.assemble(allocator, source);
        defer Prototype.freeSlice(allocator, protos);
        const fiber = try Fiber.init(allocator, protos[0], 1024, 64);
        defer fiber.deinit();

        const st1 = try vm.resumeFiber(fiber, 100);
        try std.testing.expect(st1 == .suspended_effect);
        // Resuming with a sentinel value must leave r0=0, r1=42, r2=99 untouched.
        vm.injectValue(fiber, 777);
        try std.testing.expectEqual(@as(u64, 0), fiber.val_stack[0]);
        try std.testing.expectEqual(@as(u64, 42), fiber.val_stack[1]);
        try std.testing.expectEqual(@as(u64, 99), fiber.val_stack[2]);
        const st2 = try vm.resumeFiber(fiber, 100);
        try std.testing.expectEqual(VMStatus{ .completed = 42 }, st2);
    }

    // 2. call-native raising an effect (parse-int on bad input) writes resumed value to inst.a.
    {
        const parse_int_id = native_mod.lookupShort("parse-int").?;
        const source = try allocator.print(
            \\proto native_effect_resume max_regs=3 params=0
            \\s0 = "not-a-number"
            \\r1 = const-string 0
            \\r2 = call-native r1 {d}
            \\ret r2
            \\end
        , .{parse_int_id});
        defer allocator.free(source);
        const protos = try asm_parser.assemble(allocator, source);
        defer Prototype.freeSlice(allocator, protos);
        const fiber = try Fiber.init(allocator, protos[0], 1024, 64);
        defer fiber.deinit();

        const st1 = try vm.resumeFiber(fiber, 100);
        try std.testing.expect(st1 == .suspended_effect);
        const st2 = try vm.resumeFiberWithVal(fiber, 1234, 100);
        try std.testing.expectEqual(VMStatus{ .completed = 1234 }, st2);
    }
}

test "VM: get and set vector record values" {
    const allocator = std.testing.allocator;

    // Create a schema and record
    const schema_types = [_]obj_mod.DataType{
        .int64,
    };
    const schema = try obj_mod.Schema.init(allocator, &.{"id"}, &schema_types, null);
    defer obj_mod.release(schema, allocator);

    const rec = try obj_mod.Record.init(allocator, schema, &[_]obj_mod.Value{obj_mod.Value.fromInt(42)});

    // Initialize flat record vector
    var rec_vec = try obj_mod.Vector.initFlat(allocator, .record, 2);
    defer obj_mod.release(rec_vec, allocator);

    // Verify it is zero-initialized
    const data = rec_vec.dataPtr(*obj_mod.Record);
    try std.testing.expect(@intFromPtr(data[0]) == 0);
    try std.testing.expect(@intFromPtr(data[1]) == 0);

    // Use setVectorValue
    try value_mod.writeVectorValue(allocator, &rec_vec, 0, obj_mod.Value.fromObject(rec));

    // Verify value was set and ownership was transferred
    try std.testing.expectEqual(rec, data[0]);

    // Use getVectorValue
    const get_val = try value_mod.readVectorValue(allocator, rec_vec, 0);
    try std.testing.expectEqual(rec, @as(*obj_mod.Record, @ptrCast(@alignCast(get_val.asObject()))));

    // Decrement the reference returned by getVectorValue
    obj_mod.release(get_val.asObject(), allocator);
}

test "VM: get, set, and len instructions" {
    const allocator = std.testing.allocator;

    var vm = VM.init(allocator);
    defer vm.deinit();

    // Compile test code
    const source =
        \\proto vector_ops_test max_regs=16 params=0
        \\c0 = 0  ; vec
        \\c1 = 0  ; str
        \\c2 = 0  ; slice
        \\c3 = 0  ; index 0
        \\c4 = 100 ; value 100
        \\c5 = 65  ; char 'A'
        \\c6 = 200 ; value 200
        \\
        \\r1 = const 0
        \\r2 = const 1
        \\r3 = const 2
        \\
        \\; Get lengths using polymorphic len
        \\r14 = len r1
        \\r15 = len r2
        \\
        \\; Get and set elements on int64 vector
        \\r4 = const 3   ; index 0
        \\r5 = const 4   ; value 100
        \\set r1 r4 r5
        \\r6 = get r1 r4
        \\
        \\; Get character from StringObject
        \\r8 = get r2 r4
        \\
        \\; Mutate character in StringObject
        \\r9 = const 5   ; char 'A'
        \\set r2 r4 r9
        \\
        \\; Get elements via Column chunk sharing vec
        \\r11 = get r3 r4
        \\r12 = const 6  ; value 200
        \\set r1 r4 r12
        \\r13 = get r3 r4 ; should be 200 now!
        \\
        \\ret
        \\end
    ;

    const protos = try asm_parser.assemble(allocator, source);
    defer Prototype.freeSlice(allocator, protos);
    const proto = protos[0];

    const fiber = try Fiber.init(allocator, proto, 1024, 64);
    defer fiber.deinit();
    const heap = fiber.heapAllocator();

    // Fiber-owned mutable structures
    const vec = try obj_mod.Vector.initFlat(heap, .int64, 2);
    vec.dataPtr(i64)[0] = 0;
    vec.dataPtr(i64)[1] = 0;

    const str = try obj_mod.StringObject.init(heap, "hello");
    const col = try obj_mod.Column.init(heap, .int64, &.{.{ .vec = vec, .offset = 0, .len = 1 }});

    const mutable_consts = @constCast(proto.constants);
    mutable_consts[0] = @intFromPtr(vec);
    mutable_consts[1] = @intFromPtr(str);
    mutable_consts[2] = @intFromPtr(col);

    const status = try vm.resumeFiber(fiber, 100);
    try std.testing.expect(status == .completed);

    // Verify registers
    const r6_val = fiber.val_stack[fiber.frame_stack[0].bp + 6];
    const r8_val = fiber.val_stack[fiber.frame_stack[0].bp + 8];
    const r11_val = fiber.val_stack[fiber.frame_stack[0].bp + 11];
    const r13_val = fiber.val_stack[fiber.frame_stack[0].bp + 13];
    const r14_val = fiber.val_stack[fiber.frame_stack[0].bp + 14];
    const r15_val = fiber.val_stack[fiber.frame_stack[0].bp + 15];

    // Length of vec should be 2
    try std.testing.expectEqual(@as(u64, 2), r14_val);

    // Length of str should be 5
    try std.testing.expectEqual(@as(u64, 5), r15_val);

    // r6 should be 100
    try std.testing.expectEqual(@as(i64, 100), @as(i64, @bitCast(r6_val)));

    // r8 should be 'h' (104)
    try std.testing.expectEqual(@as(i64, 'h'), @as(i64, @bitCast(r8_val)));

    // String should now start with 'A' (Aello)
    try std.testing.expectEqualStrings("Aello", str.asSlice());

    // r11 should be 100
    try std.testing.expectEqual(@as(i64, 100), @as(i64, @bitCast(r11_val)));

    // r13 should be 200 (since slice set affected underlying vector)
    try std.testing.expectEqual(@as(i64, 200), @as(i64, @bitCast(r13_val)));
}

test "VM: get and set record elements on fiber heap without mutating durable refcounts" {
    const allocator = std.testing.allocator;

    var vm = VM.init(allocator);
    defer vm.deinit();

    // Durable schema and records (e.g. from committed slots)
    const schema_types = [_]obj_mod.DataType{.int64};
    const schema = try obj_mod.Schema.init(allocator, &.{"id"}, &schema_types, null);
    defer obj_mod.release(schema, allocator);

    const rec1 = try obj_mod.Record.init(allocator, schema, &[_]obj_mod.Value{obj_mod.Value.fromInt(42)});
    defer obj_mod.release(rec1, allocator);
    const rec2 = try obj_mod.Record.init(allocator, schema, &[_]obj_mod.Value{obj_mod.Value.fromInt(99)});
    defer obj_mod.release(rec2, allocator);

    const source =
        \\proto record_gc_test max_regs=10 params=0
        \\c0 = 0 ; rec_vec (fiber-owned)
        \\c1 = 0 ; rec1 (durable)
        \\c2 = 0 ; rec2 (durable)
        \\c3 = 0 ; index 0
        \\
        \\r1 = const 0
        \\r2 = const 1
        \\r3 = const 2
        \\r4 = const 3
        \\
        \\; Get length of record (should be 1)
        \\r6 = len r2
        \\
        \\; set rec1 into rec_vec[0]
        \\set r1 r4 r2
        \\
        \\; get rec1 back into r5
        \\r5 = get r1 r4
        \\
        \\; overwrite with rec2
        \\set r1 r4 r3
        \\
        \\ret
        \\end
    ;

    const protos = try asm_parser.assemble(allocator, source);
    defer Prototype.freeSlice(allocator, protos);
    const proto = protos[0];

    const fiber = try Fiber.init(allocator, proto, 1024, 64);
    defer fiber.deinit();

    // Fiber-owned flat record vector of len 1
    const rec_vec = try obj_mod.Vector.initFlat(fiber.heapAllocator(), .record, 1);

    const mutable_consts = @constCast(proto.constants);
    mutable_consts[0] = @intFromPtr(rec_vec);
    mutable_consts[1] = @intFromPtr(rec1);
    mutable_consts[2] = @intFromPtr(rec2);

    try std.testing.expectEqual(@as(u32, 1), rec1.header.refcount);
    try std.testing.expectEqual(@as(u32, 1), rec2.header.refcount);

    const status = try vm.resumeFiber(fiber, 100);
    try std.testing.expect(status == .completed);

    // Verify length of record in r6 and that fiber operations never mutated durable refcounts.
    const r6_val = fiber.val_stack[fiber.frame_stack[0].bp + 6];
    try std.testing.expectEqual(@as(u64, 1), r6_val);
    try std.testing.expectEqual(rec2, rec_vec.dataPtr(*obj_mod.Record)[0]);
    try std.testing.expectEqual(@as(u32, 1), rec1.header.refcount);
    try std.testing.expectEqual(@as(u32, 1), rec2.header.refcount);
}

test "VM: evalBatch handles nullable comparisons, unbox traps, and division traps" {
    const allocator = std.testing.allocator;
    const vm_batch = @import("vm_batch.zig");

    var vm = VM.init(allocator);
    defer vm.deinit();

    // 1. Nullable column compared with null (0): [10, null, 30, null]
    const opt_vec = try obj_mod.Vector.initFlatNullable(allocator, .int64, 4);
    defer obj_mod.release(opt_vec, allocator);
    opt_vec.dataPtr(i64)[0] = 10;
    opt_vec.setNull(1);
    opt_vec.dataPtr(i64)[2] = 30;
    opt_vec.setNull(3);

    const eq_null_protos = try asm_parser.assemble(allocator,
        \\proto eq_null max_regs=3 params=1
        \\c0 = 0
        \\r1 = const 0
        \\r0 = eq-value r0 r1
        \\ret r0
        \\end
    );
    defer Prototype.freeSlice(allocator, eq_null_protos);

    const is_null_res = try vm.evalBatch(allocator, eq_null_protos[0], &.{}, &.{opt_vec});
    defer obj_mod.release(is_null_res, allocator);
    const null_acc = obj_mod.VectorAccessor(bool){ .vector = is_null_res };
    try std.testing.expectEqual(false, null_acc.get(0));
    try std.testing.expectEqual(true, null_acc.get(1));
    try std.testing.expectEqual(false, null_acc.get(2));
    try std.testing.expectEqual(true, null_acc.get(3));

    // 2. Unbox raises NullEffect when an active row is null, but succeeds when masked out.
    const unbox_protos = try asm_parser.assemble(allocator,
        \\proto unbox_add max_regs=3 params=1
        \\c0 = 1
        \\r0 = unbox r0
        \\r1 = const 0
        \\r0 = add-int r0 r1
        \\ret r0
        \\end
    );
    defer Prototype.freeSlice(allocator, unbox_protos);

    try std.testing.expectError(error.NullEffect, vm.evalBatch(allocator, unbox_protos[0], &.{}, &.{opt_vec}));

    const mask_vec = try obj_mod.Vector.initFlat(allocator, .boolean, 4);
    defer obj_mod.release(mask_vec, allocator);
    mask_vec.dataPtr(u64)[0] = 0b0101; // rows 0 and 2 active; nulls at 1 and 3 inactive
    const masked_unbox = try vm_batch.evalBatchSlice(
        &vm.native_ctx,
        allocator,
        unbox_protos[0],
        &.{},
        &.{.{ .vec = opt_vec, .offset = 0 }},
        4,
        .{ .vec = mask_vec, .offset = 0 },
        false,
    );
    defer obj_mod.release(masked_unbox, allocator);
    try std.testing.expectEqual(@as(i64, 11), masked_unbox.dataPtr(i64)[0]);
    try std.testing.expectEqual(@as(i64, 31), masked_unbox.dataPtr(i64)[2]);

    // 3. Division raises DivByZeroEffect when active, but succeeds when zero divisor is masked out.
    const num_vec = try obj_mod.Vector.initFlat(allocator, .int64, 4);
    defer obj_mod.release(num_vec, allocator);
    @memcpy(num_vec.dataPtr(i64)[0..4], &[_]i64{ 10, 20, 30, 40 });
    const den_vec = try obj_mod.Vector.initFlat(allocator, .int64, 4);
    defer obj_mod.release(den_vec, allocator);
    @memcpy(den_vec.dataPtr(i64)[0..4], &[_]i64{ 2, 0, 5, 0 });

    const div_protos = try asm_parser.assemble(allocator,
        \\proto div_cols max_regs=3 params=2
        \\r0 = div-int r0 r1
        \\ret r0
        \\end
    );
    defer Prototype.freeSlice(allocator, div_protos);

    try std.testing.expectError(error.DivByZeroEffect, vm.evalBatch(allocator, div_protos[0], &.{}, &.{ num_vec, den_vec }));

    const masked_div = try vm_batch.evalBatchSlice(
        &vm.native_ctx,
        allocator,
        div_protos[0],
        &.{},
        &.{ .{ .vec = num_vec, .offset = 0 }, .{ .vec = den_vec, .offset = 0 } },
        4,
        .{ .vec = mask_vec, .offset = 0 },
        false,
    );
    defer obj_mod.release(masked_div, allocator);
    try std.testing.expectEqual(@as(i64, 5), masked_div.dataPtr(i64)[0]);
    try std.testing.expectEqual(@as(i64, 6), masked_div.dataPtr(i64)[2]);
}

test "VM: chunked col-apply yields cooperatively across 1024-row batches and preserves chunks" {
    const allocator = std.testing.allocator;

    var vm = VM.init(allocator);
    defer vm.deinit();

    const closure_protos = try asm_parser.assemble(allocator,
        \\proto add_one max_regs=3 params=1
        \\c0 = 1
        \\r1 = const 0
        \\r0 = add-int r0 r1
        \\ret r0
        \\end
    );
    defer Prototype.freeSlice(allocator, closure_protos);

    var desc_regs = [_]bytecode.Register{1};
    var descs = [_]bytecode.OpDesc{.{ .col_apply = .{
        .closure = 0,
        .inputs = .{ .start = 0, .len = 1 },
        .dt = .int64,
        .nullable = false,
    } }};
    var code = [_]bytecode.Code{
        .{ .tag = .@"col-apply", .a = 2, .b = 0, .c = 0 },
        .{ .tag = .ret, .a = 2 },
    };
    const driver = Prototype{
        .name = "chunked_driver",
        .max_registers = 4,
        .num_params = 2,
        .code = &code,
        .constants = &.{},
        .source_map = &.{},
        .descriptors = &descs,
        .desc_regs = &desc_regs,
    };

    const fiber = try Fiber.init(allocator, &driver, 1024, 64);
    defer fiber.deinit();
    const heap = fiber.heapAllocator();

    const closure_obj = try obj_mod.ClosureObject.init(heap, closure_protos[0], &.{});
    const total: u32 = 2500;
    const input_vec = try obj_mod.Vector.initFlat(heap, .int64, total);
    for (0..total) |i| input_vec.dataPtr(i64)[i] = @intCast(i);
    const input_col = try obj_mod.Column.fromVector(heap, input_vec);

    fiber.val_stack[0] = @intFromPtr(closure_obj);
    fiber.val_stack[1] = @intFromPtr(input_col);

    var yields: usize = 0;
    const result_bits = while (true) {
        switch (try vm.resumeFiber(fiber, 32)) {
            .yielded => yields += 1,
            .completed => |val| break val,
            else => return error.TestUnexpectedResult,
        }
    };
    try std.testing.expect(yields >= 2);

    const out_col = obj_mod.ptrFromInt(*obj_mod.Column, result_bits);
    try std.testing.expectEqual(total, out_col.len);
    try std.testing.expectEqual(@as(u32, 3), out_col.chunks_len);

    var cur = obj_mod.SeqCursor.init(out_col);
    var idx: i64 = 0;
    while (cur.next()) |ref| : (idx += 1) {
        try std.testing.expectEqual(idx + 1, ref.get(i64));
    }
    try std.testing.expectEqual(@as(i64, total), idx);
}

test {
    _ = @import("page_memory.zig");
}
