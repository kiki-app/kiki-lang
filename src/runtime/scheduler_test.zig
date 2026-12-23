//! Unit tests for the reactive dataflow scheduler.

const std = @import("std");
const scheduler_mod = @import("scheduler.zig");
const obj_mod = @import("object.zig");
const vm_mod = @import("vm.zig");
const asm_parser = @import("asm.zig");

const Scheduler = scheduler_mod.Scheduler;
const CellId = scheduler_mod.CellId;
const CellStatus = scheduler_mod.CellStatus;
const CellView = scheduler_mod.CellView;
const Priority = scheduler_mod.Priority;

fn setCells(scheduler: *Scheduler, source: []const u8) !void {
    const protos = try asm_parser.assemble(std.testing.allocator, source);
    defer std.testing.allocator.free(protos);
    errdefer for (protos) |p| p.release(std.testing.allocator);
    for (protos) |proto| {
        try scheduler.setCell(proto.cell_id.?, proto);
    }
}

fn runToIdle(scheduler: *Scheduler) !void {
    while (scheduler.pending() > 0) {
        _ = try scheduler.run(10_000);
    }
}

const Recorder = struct {
    runs: usize = 0,
    completions: usize = 0,
    last_completed: ?CellId = null,
    last_value: ?u64 = null,
    failed: ?CellId = null,
    blocked: ?CellId = null,

    fn callback(context: ?*anyopaque, cell_id: CellId, status: CellStatus) void {
        const self: *Recorder = @ptrCast(@alignCast(context.?));
        switch (status) {
            .pending => {},
            .running => self.runs += 1,
            .completed => |val| {
                self.completions += 1;
                self.last_completed = cell_id;
                self.last_value = val;
            },
            .failed => self.failed = cell_id,
            .blocked => self.blocked = cell_id,
            .awaiting_input => {},
        }
    }
};

test "scheduler runs independent cells and caches values" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    try setCells(&scheduler,
        \\proto a cell_id=1 max_regs=1 params=0
        \\c0 = 11
        \\r0 = const 0
        \\ret
        \\end
        \\proto b cell_id=2 max_regs=1 params=0
        \\c0 = 22
        \\r0 = const 0
        \\ret
        \\end
    );
    try runToIdle(&scheduler);

    try std.testing.expectEqual(@as(?u64, 11), scheduler.value(1));
    try std.testing.expectEqual(@as(?u64, 22), scheduler.value(2));
}

test "scheduler fires readers only after writer commits" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    var recorder = Recorder{};
    scheduler.setStatusCallback(Recorder.callback, &recorder);

    try setCells(&scheduler,
        \\proto reader cell_id=2 max_regs=2 params=0 read=0
        \\c0 = 1
        \\r0 = load-slot 0
        \\r1 = const 0
        \\r0 = add-int r0 r1
        \\ret
        \\end
        \\proto writer cell_id=1 max_regs=1 params=0 write=0
        \\c0 = 41
        \\r0 = const 0
        \\store-slot r0 0
        \\ret
        \\end
    );
    try runToIdle(&scheduler);

    try std.testing.expectEqual(@as(?u64, 41), scheduler.value(1));
    try std.testing.expectEqual(@as(?u64, 42), scheduler.value(2));
    try std.testing.expectEqual(@as(usize, 2), recorder.runs);
}

test "scheduler fails a reader of an unwritten slot instead of hanging" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    var recorder = Recorder{};
    scheduler.setStatusCallback(Recorder.callback, &recorder);

    try setCells(&scheduler,
        \\proto reader cell_id=2 max_regs=2 params=0 read=0
        \\c0 = 1
        \\r0 = load-slot 0
        \\r1 = const 0
        \\r0 = add-int r0 r1
        \\ret
        \\end
    );
    _ = try scheduler.run(10_000);

    try std.testing.expectEqual(@as(?u64, null), scheduler.value(2));
    try std.testing.expectEqual(@as(?CellId, 2), recorder.failed);
    const failure = scheduler.cellFailure(2).?;
    try std.testing.expectEqual(vm_mod.RuntimeError.Tag.unresolved_external, failure.tag);
}

test "scheduler re-runs reader when writer value changes" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    try setCells(&scheduler,
        \\proto writer cell_id=1 max_regs=1 params=0 write=0
        \\c0 = 1
        \\r0 = const 0
        \\store-slot r0 0
        \\ret
        \\end
        \\proto reader cell_id=2 max_regs=2 params=0 read=0
        \\c0 = 10
        \\r0 = load-slot 0
        \\r1 = const 0
        \\r0 = add-int r0 r1
        \\ret
        \\end
    );
    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(?u64, 11), scheduler.value(2));

    try setCells(&scheduler,
        \\proto writer cell_id=1 max_regs=1 params=0 write=0
        \\c0 = 5
        \\r0 = const 0
        \\store-slot r0 0
        \\ret
        \\end
    );
    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(?u64, 15), scheduler.value(2));
}

test "scheduler cut-off: same committed value skips reader" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    var recorder = Recorder{};
    scheduler.setStatusCallback(Recorder.callback, &recorder);

    try setCells(&scheduler,
        \\proto writer cell_id=1 max_regs=2 params=0 write=0
        \\c0 = 3
        \\c1 = 4
        \\r0 = const 0
        \\r1 = const 1
        \\r0 = add-int r0 r1
        \\store-slot r0 0
        \\ret
        \\end
        \\proto reader cell_id=2 max_regs=2 params=0 read=0
        \\c0 = 100
        \\r0 = load-slot 0
        \\r1 = const 0
        \\r0 = add-int r0 r1
        \\ret
        \\end
    );
    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(?u64, 107), scheduler.value(2));
    try std.testing.expectEqual(@as(usize, 2), recorder.runs);

    try setCells(&scheduler,
        \\proto writer cell_id=1 max_regs=2 params=0 write=0
        \\c0 = 2
        \\c1 = 5
        \\r0 = const 0
        \\r1 = const 1
        \\r0 = add-int r0 r1
        \\store-slot r0 0
        \\ret
        \\end
    );
    try runToIdle(&scheduler);

    try std.testing.expectEqual(@as(?u64, 107), scheduler.value(2));
    try std.testing.expectEqual(@as(usize, 3), recorder.runs);
    try std.testing.expectEqual(@as(usize, 4), recorder.completions);
}

test "scheduler keeps byte-equal cell untouched" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    var recorder = Recorder{};
    scheduler.setStatusCallback(Recorder.callback, &recorder);

    const source =
        \\proto a cell_id=1 max_regs=1 params=0
        \\c0 = 7
        \\r0 = const 0
        \\ret
        \\end
    ;
    try setCells(&scheduler, source);
    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(usize, 1), recorder.runs);

    try setCells(&scheduler, source);
    try runToIdle(&scheduler);

    try std.testing.expectEqual(@as(usize, 1), recorder.runs);
    try std.testing.expectEqual(@as(?u64, 7), scheduler.value(1));
}

test "scheduler keeps long-running fiber alive across unrelated edits" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    try setCells(&scheduler,
        \\proto looper cell_id=1 max_regs=2 params=0
        \\c0 = 3000
        \\c1 = 1
        \\r0 = const 0
        \\r1 = const 1
        \\jmp-if-zero r0 2
        \\r0 = sub-int r0 r1
        \\jmp -3
        \\ret
        \\end
        \\proto other cell_id=2 max_regs=1 params=0
        \\c0 = 9
        \\r0 = const 0
        \\ret
        \\end
    );

    _ = try scheduler.run(50);
    try std.testing.expect(scheduler.cells.get(1).?.eval.isRunning());

    try setCells(&scheduler,
        \\proto other cell_id=2 max_regs=1 params=0
        \\c0 = 10
        \\r0 = const 0
        \\ret
        \\end
    );
    try std.testing.expect(scheduler.cells.get(1).?.eval.isRunning());

    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(?u64, 0), scheduler.value(1));
    try std.testing.expectEqual(@as(?u64, 10), scheduler.value(2));
}

test "scheduler cancels fiber when its own cell changes" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    try setCells(&scheduler,
        \\proto looper cell_id=1 max_regs=2 params=0
        \\c0 = 3000
        \\c1 = 1
        \\r0 = const 0
        \\r1 = const 1
        \\jmp-if-zero r0 2
        \\r0 = sub-int r0 r1
        \\jmp -3
        \\ret
        \\end
    );
    _ = try scheduler.run(50);
    try std.testing.expect(scheduler.cells.get(1).?.eval.isRunning());

    try setCells(&scheduler,
        \\proto looper cell_id=1 max_regs=1 params=0
        \\c0 = 123
        \\r0 = const 0
        \\ret
        \\end
    );
    try std.testing.expect(!scheduler.cells.get(1).?.eval.isRunning());

    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(?u64, 123), scheduler.value(1));
}

test "scheduler cancels doomed reader as soon as its input commits a new value" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    var recorder = Recorder{};
    scheduler.setStatusCallback(Recorder.callback, &recorder);

    try setCells(&scheduler,
        \\proto writer cell_id=1 max_regs=1 params=0 write=0
        \\c0 = 1
        \\r0 = const 0
        \\store-slot r0 0
        \\ret
        \\end
        \\proto reader cell_id=2 max_regs=3 params=0 read=0
        \\c0 = 2000
        \\c1 = 1
        \\r0 = const 0
        \\r1 = const 1
        \\jmp-if-zero r0 2
        \\r0 = sub-int r0 r1
        \\jmp -3
        \\r2 = load-slot 0
        \\r0 = add-int r0 r2
        \\ret
        \\end
    );

    _ = try scheduler.run(100);
    try std.testing.expect(scheduler.cells.get(2).?.eval.isRunning());
    try std.testing.expectEqual(@as(u64, 1), scheduler.cells.get(2).?.start_versions[0]);

    try setCells(&scheduler,
        \\proto writer cell_id=1 max_regs=1 params=0 write=0
        \\c0 = 50
        \\r0 = const 0
        \\store-slot r0 0
        \\ret
        \\end
    );

    _ = try scheduler.run(300);
    try std.testing.expect(scheduler.cells.get(2).?.eval.isRunning());
    try std.testing.expectEqual(@as(u64, 2), scheduler.cells.get(2).?.start_versions[0]);

    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(?u64, 50), scheduler.value(2));
    try std.testing.expectEqual(@as(usize, 4), recorder.runs);
}

test "scheduler fails cell and notifies blocked readers" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    var recorder = Recorder{};
    scheduler.setStatusCallback(Recorder.callback, &recorder);

    try setCells(&scheduler,
        \\proto writer cell_id=1 max_regs=2 params=0 write=0
        \\c0 = 1
        \\c1 = 0
        \\r0 = const 0
        \\r1 = const 1
        \\r0 = div-int r0 r1
        \\store-slot r0 0
        \\ret
        \\end
        \\proto reader cell_id=2 max_regs=1 params=0 read=0
        \\r0 = load-slot 0
        \\ret
        \\end
    );
    try runToIdle(&scheduler);

    try std.testing.expectEqual(@as(?CellId, 1), recorder.failed);
    try std.testing.expectEqual(@as(?CellId, 2), recorder.blocked);
    try std.testing.expectEqual(@as(?u64, null), scheduler.value(2));
    try std.testing.expectEqual(CellView.State.failed, scheduler.cellView(1).?.state);
    try std.testing.expectEqual(CellView.State.blocked, scheduler.cellView(2).?.state);

    try setCells(&scheduler,
        \\proto writer cell_id=1 max_regs=2 params=0 write=0
        \\c0 = 8
        \\c1 = 2
        \\r0 = const 0
        \\r1 = const 1
        \\r0 = div-int r0 r1
        \\store-slot r0 0
        \\ret
        \\end
    );
    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(?u64, 4), scheduler.value(2));
    try std.testing.expectEqual(CellView.State.fresh, scheduler.cellView(2).?.state);
}

test "scheduler removeCell leaves readers waiting and unblocks on new writer" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    try setCells(&scheduler,
        \\proto writer cell_id=1 max_regs=1 params=0 write=0
        \\c0 = 1
        \\r0 = const 0
        \\store-slot r0 0
        \\ret
        \\end
        \\proto reader cell_id=2 max_regs=1 params=0 read=0
        \\r0 = load-slot 0
        \\ret
        \\end
    );
    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(?u64, 1), scheduler.value(2));

    scheduler.removeCell(1);
    try std.testing.expect(!scheduler.contains(1));
    try runToIdle(&scheduler);
    try std.testing.expect(scheduler.cells.get(2).?.isDirty());

    try setCells(&scheduler,
        \\proto writer cell_id=3 max_regs=1 params=0 write=0
        \\c0 = 2
        \\r0 = const 0
        \\store-slot r0 0
        \\ret
        \\end
    );
    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(?u64, 2), scheduler.value(2));
}

const vector_writer_source =
    \\proto writer cell_id=1 max_regs=4 params=0 write=0 objects=0 result_object
    \\c0 = 3
    \\c1 = 0
    \\c2 = 7
    \\c3 = 2
    \\c4 = 9
    \\r1 = const 0
    \\r0 = vec-alloc r1 [dt=int64]
    \\r1 = const 1
    \\r2 = const 2
    \\set r0 r1 r2
    \\r1 = const 3
    \\r2 = const 4
    \\set r0 r1 r2
    \\store-slot r0 0
    \\ret
    \\end
;

const vector_reader_source =
    \\proto reader cell_id=2 max_regs=3 params=0 read=0
    \\c0 = 2
    \\r1 = load-slot 0
    \\r2 = const 0
    \\r0 = get r1 r2
    \\ret
    \\end
;

test "scheduler commits heap values into the cache" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    try setCells(&scheduler, vector_writer_source);
    try setCells(&scheduler, vector_reader_source);
    try runToIdle(&scheduler);

    try std.testing.expectEqual(@as(?u64, 9), scheduler.value(2));

    const committed = scheduler.slot_values.items[0].value;
    try std.testing.expect(committed != 0);
    try std.testing.expectEqual(@as(?u64, committed), scheduler.readySlotValue(0));
    const vec = obj_mod.ptrFromInt(*obj_mod.Vector, committed);
    try std.testing.expectEqual(obj_mod.Owner.durable, vec.header.owner);
    try std.testing.expectEqual(@as(u32, 3), vec.len);
    try std.testing.expectEqual(@as(i64, 7), vec.dataPtr(i64)[0]);

    try std.testing.expectEqual(committed, scheduler.value(1).?);
    try std.testing.expectEqual(CellView.State.fresh, scheduler.cellView(1).?.state);
}

test "scheduler cut-off: recomputed equal heap value keeps version and skips readers" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    var recorder = Recorder{};
    scheduler.setStatusCallback(Recorder.callback, &recorder);

    try setCells(&scheduler, vector_writer_source);
    try setCells(&scheduler, vector_reader_source);
    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(usize, 2), recorder.runs);
    const committed_before = scheduler.slot_values.items[0].value;

    try setCells(&scheduler,
        \\proto writer cell_id=1 max_regs=4 params=0 write=0 objects=0 result_object
        \\c0 = 3
        \\c1 = 0
        \\c2 = 3
        \\c3 = 2
        \\c4 = 9
        \\c5 = 4
        \\r1 = const 0
        \\r0 = vec-alloc r1 [dt=int64]
        \\r1 = const 1
        \\r2 = const 2
        \\r3 = const 5
        \\r2 = add-int r2 r3
        \\set r0 r1 r2
        \\r1 = const 3
        \\r2 = const 4
        \\set r0 r1 r2
        \\store-slot r0 0
        \\ret
        \\end
    );
    try runToIdle(&scheduler);

    try std.testing.expectEqual(@as(usize, 3), recorder.runs);
    try std.testing.expectEqual(@as(usize, 4), recorder.completions);
    try std.testing.expectEqual(@as(?u64, 9), scheduler.value(2));
    try std.testing.expectEqual(committed_before, scheduler.slot_values.items[0].value);
}

test "scheduler re-runs readers when a heap value changes" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    try setCells(&scheduler, vector_writer_source);
    try setCells(&scheduler, vector_reader_source);
    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(?u64, 9), scheduler.value(2));

    try setCells(&scheduler,
        \\proto writer cell_id=1 max_regs=4 params=0 write=0 objects=0 result_object
        \\c0 = 3
        \\c1 = 0
        \\c2 = 7
        \\c3 = 2
        \\c4 = 10
        \\r1 = const 0
        \\r0 = vec-alloc r1 [dt=int64]
        \\r1 = const 1
        \\r2 = const 2
        \\set r0 r1 r2
        \\r1 = const 3
        \\r2 = const 4
        \\set r0 r1 r2
        \\store-slot r0 0
        \\ret
        \\end
    );
    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(?u64, 10), scheduler.value(2));
}

test "scheduler frees fiber heap allocations when a running cell is cancelled" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    try setCells(&scheduler,
        \\proto writer cell_id=1 max_regs=4 params=0 write=0 objects=0
        \\c0 = 3
        \\c1 = 3000
        \\c2 = 1
        \\r1 = const 0
        \\r0 = vec-alloc r1 [dt=int64]
        \\r1 = const 1
        \\r2 = const 2
        \\jmp-if-zero r1 2
        \\r1 = sub-int r1 r2
        \\jmp -3
        \\store-slot r0 0
        \\ret
        \\end
    );
    _ = try scheduler.run(50);
    try std.testing.expect(scheduler.cells.get(1).?.eval.isRunning());

    try setCells(&scheduler, vector_writer_source);
    try setCells(&scheduler, vector_reader_source);
    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(?u64, 9), scheduler.value(2));
}

test "scheduler pass-through commit shares one cache object across slots" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    try setCells(&scheduler, vector_writer_source);
    try setCells(&scheduler,
        \\proto pass cell_id=2 max_regs=1 params=0 read=0 write=1 objects=1 result_object
        \\r0 = load-slot 0
        \\store-slot r0 1
        \\ret
        \\end
        \\proto reader cell_id=3 max_regs=3 params=0 read=1
        \\c0 = 2
        \\r1 = load-slot 1
        \\r2 = const 0
        \\r0 = get r1 r2
        \\ret
        \\end
    );
    try runToIdle(&scheduler);

    try std.testing.expectEqual(@as(?u64, 9), scheduler.value(3));
    const slot0 = scheduler.slot_values.items[0].value;
    const slot1 = scheduler.slot_values.items[1].value;
    try std.testing.expectEqual(slot0, slot1);
    try std.testing.expectEqual(slot0, scheduler.value(2).?);

    const vec = obj_mod.ptrFromInt(*obj_mod.Vector, slot0);
    try std.testing.expectEqual(@as(u32, 4), vec.header.refcount);
}

test "scheduler flips a slot between scalar and object representations" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    try setCells(&scheduler,
        \\proto writer cell_id=1 max_regs=1 params=0 write=0
        \\c0 = 41
        \\r0 = const 0
        \\store-slot r0 0
        \\ret
        \\end
        \\proto reader cell_id=2 max_regs=2 params=0 read=0
        \\c0 = 1
        \\r0 = load-slot 0
        \\r1 = const 0
        \\r0 = add-int r0 r1
        \\ret
        \\end
    );
    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(?u64, 42), scheduler.value(2));

    try setCells(&scheduler, vector_writer_source);
    try setCells(&scheduler, vector_reader_source);
    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(?u64, 9), scheduler.value(2));
    try std.testing.expect(scheduler.slot_values.items[0].is_object);

    try setCells(&scheduler,
        \\proto writer cell_id=1 max_regs=1 params=0 write=0
        \\c0 = 41
        \\r0 = const 0
        \\store-slot r0 0
        \\ret
        \\end
        \\proto reader cell_id=2 max_regs=2 params=0 read=0
        \\c0 = 1
        \\r0 = load-slot 0
        \\r1 = const 0
        \\r0 = add-int r0 r1
        \\ret
        \\end
    );
    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(?u64, 42), scheduler.value(2));
    try std.testing.expect(!scheduler.slot_values.items[0].is_object);
}

test "scheduler high priority runs first and elevates unready writers" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    var recorder = Recorder{};
    scheduler.setStatusCallback(Recorder.callback, &recorder);

    try setCells(&scheduler,
        \\proto slow cell_id=1 max_regs=1 params=0
        \\c0 = 100
        \\r0 = const 0
        \\ret
        \\end
        \\proto writer cell_id=2 max_regs=1 params=0 write=0
        \\c0 = 7
        \\r0 = const 0
        \\store-slot r0 0
        \\ret
        \\end
        \\proto urgent cell_id=3 max_regs=1 params=0 read=0
        \\r0 = load-slot 0
        \\ret
        \\end
    );

    try scheduler.setPriority(3, .high);
    try std.testing.expectEqual(Priority.high, scheduler.cells.get(2).?.priority);

    _ = try scheduler.run(5);
    try std.testing.expectEqual(@as(?CellId, 3), recorder.last_completed);
    try std.testing.expectEqual(@as(?u64, 7), recorder.last_value);
    try std.testing.expect(scheduler.value(1) == null);

    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(?u64, 100), scheduler.value(1));
}

test "scheduler protoEql distinguishes prototypes with different params or registers" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    try setCells(&scheduler,
        \\proto a cell_id=1 max_regs=2 params=0
        \\c0 = 10
        \\r0 = const 0
        \\ret
        \\end
    );
    try runToIdle(&scheduler);
    const first_proto = scheduler.cellProto(1).?;

    try setCells(&scheduler,
        \\proto a cell_id=1 max_regs=4 params=0
        \\c0 = 10
        \\r0 = const 0
        \\ret
        \\end
    );
    try std.testing.expect(scheduler.cellProto(1).? != first_proto);
    try std.testing.expectEqual(@as(u16, 4), scheduler.cellProto(1).?.max_registers);
}

test "scheduler pinCellClock re-runs a settled clock reader with the new date" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    const sym = @import("../base/symbol.zig");
    const today_id = sym.Symbol.today.value();
    const src = try std.fmt.allocPrint(std.testing.allocator,
        \\proto clock_cell cell_id=1 max_regs=2 params=0
        \\c0 = {d}
        \\c1 = 0
        \\r0 = const 0
        \\r1 = const 1
        \\r0 = perform r0 r1
        \\ret
        \\end
    , .{today_id});
    defer std.testing.allocator.free(src);

    try setCells(&scheduler, src);
    try runToIdle(&scheduler);
    // Without a host clock or pin, the cell fails unhandled_effect, but still records .clock.
    try std.testing.expectEqual(vm_mod.RuntimeError.Tag.unhandled_effect, scheduler.cellFailure(1).?.tag);

    // Pinning the cell's clock re-fires it and commits the pinned day.
    try scheduler.pinCellClock(1, 20_000);
    try runToIdle(&scheduler);
    try std.testing.expect(scheduler.cellFailure(1) == null);
    try std.testing.expectEqual(@as(?u64, 20_000), scheduler.value(1));

    // Moving the pin re-runs the cell instead of skipping via commitSkip.
    try scheduler.pinCellClock(1, 20_001);
    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(?u64, 20_001), scheduler.value(1));
}

test "scheduler fails a cell with out_of_memory when commit promotion exceeds page_memory_limit" {
    const source_mod = @import("../base/source.zig");
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    const cell1: CellId = @bitCast(source_mod.CellId{ .module = 0, .atom = .{ .event = 1, .offset = 0 } });
    const cell2: CellId = @bitCast(source_mod.CellId{ .module = 0, .atom = .{ .event = 2, .offset = 0 } });

    // Cell 1 commits a 128-element int64 vector (~1056 bytes) in module 0.
    try setCells(&scheduler,
        \\proto a cell_id=0.1.0 max_regs=2 params=0 result_object
        \\c0 = 128
        \\r1 = const 0
        \\r0 = vec-alloc r1 [dt=int64]
        \\ret
        \\end
    );
    try runToIdle(&scheduler);
    try std.testing.expect(scheduler.cellFailure(cell1) == null);
    try std.testing.expect(scheduler.value(cell1) != null);

    // Cell 2 (also module 0) allocates a 128-element vector in its fiber arena while uncapped,
    // yields on a backward branch before returning, and then hits a tight page_memory_limit
    // specifically during commit() promotion.
    try setCells(&scheduler,
        \\proto b cell_id=0.2.0 max_regs=4 params=0 write=0 objects=0 result_object
        \\c0 = 128
        \\c1 = 1
        \\c2 = 1
        \\r1 = const 0
        \\r0 = vec-alloc r1 [dt=int64]
        \\r2 = const 1
        \\r3 = const 2
        \\jmp-if-zero r2 2
        \\r2 = sub-int r2 r3
        \\jmp -3
        \\store-slot r0 0
        \\ret
        \\end
    );
    _ = try scheduler.run(1);
    try std.testing.expect(scheduler.pending() > 0);
    scheduler.setPageMemoryLimit(1200);

    // Must not return error.OutOfMemory; must fail cell 2 cleanly with .out_of_memory while
    // leaving cell 1 intact and PageMemory accounting exact (verified by Scheduler.deinit).
    try runToIdle(&scheduler);
    try std.testing.expectEqual(vm_mod.RuntimeError.Tag.out_of_memory, scheduler.cellFailure(cell2).?.tag);
    try std.testing.expect(scheduler.value(cell1) != null);
    try std.testing.expect(!scheduler.slot_values.items[0].ready);
}

test "scheduler protoEql terminates cleanly on mutually recursive cyclic prototypes" {
    const bytecode = @import("bytecode.zig");
    const allocator = std.testing.allocator;
    const makeCycle = struct {
        fn build(alloc: std.mem.Allocator) !*bytecode.Prototype {
            const group = try alloc.create(bytecode.ProtoGroup);
            errdefer alloc.destroy(group);
            const members = try alloc.alloc(*bytecode.Prototype, 2);
            errdefer alloc.free(members);

            const a = try alloc.create(bytecode.Prototype);
            const b = try alloc.create(bytecode.Prototype);
            members[0] = a;
            members[1] = b;
            group.* = .{ .protos = members };

            const a_constants = try alloc.alloc(u64, 1);
            a_constants[0] = obj_mod.intFromPtr(b);
            const b_constants = try alloc.alloc(u64, 1);
            b_constants[0] = obj_mod.intFromPtr(a);
            const code_a = try alloc.dupe(bytecode.Code, &.{.{ .tag = .ret }});
            const code_b = try alloc.dupe(bytecode.Code, &.{.{ .tag = .ret }});

            a.* = .{
                .name = try alloc.dupe(u8, "a"),
                .code = code_a,
                .constants = a_constants,
                .source_map = &.{},
                .num_params = 0,
                .max_registers = 1,
                .cell_id = 42,
                .group = group,
            };
            b.* = .{
                .name = try alloc.dupe(u8, "b"),
                .code = code_b,
                .constants = b_constants,
                .source_map = &.{},
                .num_params = 0,
                .max_registers = 1,
                .group = group,
            };
            return a;
        }
    }.build;

    var scheduler = Scheduler.init(allocator);
    defer scheduler.deinit();

    const p1 = try makeCycle(allocator);
    try scheduler.setCell(42, p1);
    try runToIdle(&scheduler);
    const v1 = scheduler.cellView(42).?.version;

    // Re-installing an identically shaped cyclic prototype must terminate and recognize equality.
    const p2 = try makeCycle(allocator);
    try scheduler.setCell(42, p2);
    try std.testing.expectEqual(@as(usize, 0), scheduler.pending());
    try std.testing.expectEqual(v1, scheduler.cellView(42).?.version);
}

test "scheduler zero-copy sharing keeps PageMemory committed_used exact when producer dies" {
    const source_mod = @import("../base/source.zig");
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    const cell1: CellId = @bitCast(source_mod.CellId{ .module = 0, .atom = .{ .event = 1, .offset = 0 } });
    const cell2: CellId = @bitCast(source_mod.CellId{ .module = 0, .atom = .{ .event = 2, .offset = 0 } });

    try setCells(&scheduler,
        \\proto producer cell_id=0.1.0 max_regs=2 params=0 write=0 objects=0 result_object
        \\c0 = 256
        \\r1 = const 0
        \\r0 = vec-alloc r1 [dt=int64]
        \\store-slot r0 0
        \\ret
        \\end
        \\proto consumer cell_id=0.2.0 max_regs=1 params=0 read=0 write=1 objects=1 result_object
        \\r0 = load-slot 0
        \\store-slot r0 1
        \\ret
        \\end
    );
    try runToIdle(&scheduler);
    const pm = scheduler.page_memory.get(0).?;
    const live_with_both = pm.committed_used;
    try std.testing.expect(live_with_both >= 256 * @sizeOf(i64));

    // Removing the producer must NOT subtract the shared vector's bytes while consumer still holds it.
    scheduler.removeCell(cell1);
    try std.testing.expectEqual(live_with_both, pm.committed_used);

    // Removing the last consumer frees the vector and drops committed_used back to zero.
    scheduler.removeCell(cell2);
    try std.testing.expectEqual(@as(usize, 0), pm.committed_used);
}

test "scheduler configureSlot zeroes slot value immediately on object-to-scalar flip" {
    var scheduler = Scheduler.init(std.testing.allocator);
    defer scheduler.deinit();

    try setCells(&scheduler, vector_writer_source);
    try runToIdle(&scheduler);
    try std.testing.expect(scheduler.readySlotValue(0) != null);
    try std.testing.expect(scheduler.slot_values.items[0].value != 0);

    // Flipping slot 0 from object to scalar must clear value and ready before re-execution.
    try setCells(&scheduler,
        \\proto writer cell_id=1 max_regs=1 params=0 write=0
        \\c0 = 99
        \\r0 = const 0
        \\store-slot r0 0
        \\ret
        \\end
    );
    try std.testing.expectEqual(@as(?u64, null), scheduler.readySlotValue(0));
    try std.testing.expectEqual(@as(u64, 0), scheduler.slot_values.items[0].value);
    try std.testing.expect(!scheduler.slot_values.items[0].is_object);
    try runToIdle(&scheduler);
    try std.testing.expectEqual(@as(?u64, 99), scheduler.readySlotValue(0));
}

test "scheduler task resolves pending suspended_slot and fails cleanly on missing slot" {
    const bytecode = @import("bytecode.zig");
    const source_mod = @import("../base/source.zig");
    const allocator = std.testing.allocator;
    var store = source_mod.MemStore.init(allocator);
    defer store.deinit();

    var scheduler = Scheduler.init(allocator);
    defer scheduler.deinit();
    scheduler.setRepo(store.store());

    // Build cell 2: a main closure that loads slot 0 (undeclared on cell 2, so cell 2 commits
    // while slot 0 is still unready, then running main suspends on slot 0).
    const body = try allocator.create(bytecode.Prototype);
    body.* = .{
        .name = try allocator.dupe(u8, "main_body"),
        .code = try allocator.dupe(bytecode.Code, &.{
            .{ .tag = .@"load-slot", .a = 0, .b = 0, .c = 0 },
            .{ .tag = .ret },
        }),
        .constants = &.{},
        .source_map = &.{},
        .num_params = 0,
        .max_registers = 1,
    };
    const descs = try allocator.dupe(bytecode.OpDesc, &.{
        .{ .make_closure = .{ .proto = body, .captures = .{} } },
    });
    const children = try allocator.dupe(*bytecode.Prototype, &.{body});
    const main_proto = try allocator.create(bytecode.Prototype);
    main_proto.* = .{
        .name = try allocator.dupe(u8, "main_cell"),
        .code = try allocator.dupe(bytecode.Code, &.{
            .{ .tag = .@"make-closure", .a = 0, .b = 0, .c = 0 },
            .{ .tag = .ret },
        }),
        .constants = &.{},
        .descriptors = descs,
        .children = children,
        .source_map = &.{},
        .num_params = 0,
        .max_registers = 1,
        .cell_id = 2,
        .result_is_object = true,
    };
    try scheduler.setCell(2, main_proto);
    try runToIdle(&scheduler);
    try std.testing.expect(scheduler.value(2) != null);

    // Install cell 1 (writer of slot 0) without running it yet, so slot 0 is pending/unready.
    try setCells(&scheduler,
        \\proto writer cell_id=1 max_regs=1 params=0 write=0
        \\c0 = 77
        \\r0 = const 0
        \\store-slot r0 0
        \\ret
        \\end
    );
    try std.testing.expect(!scheduler.slot_values.items[0].ready);

    // Running main drives the pending writer so slot 0 becomes ready and task succeeds.
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try scheduler.runMain(2));
    try std.testing.expect(scheduler.taskFailure(2) == null);
    try std.testing.expectEqual(@as(?u64, 77), scheduler.readySlotValue(0));

    // Removing the writer leaves slot 0 unready with no writer: task must fail cleanly instead of injecting 0.
    scheduler.removeCell(1);
    try std.testing.expectEqual(scheduler_mod.RunTaskResult.done, try scheduler.runMain(2));
    try std.testing.expectEqual(vm_mod.RuntimeError.Tag.unresolved_external, scheduler.taskFailure(2).?.tag);
}
