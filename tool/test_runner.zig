//! Stock Zig test runner (`lib/compiler/test_runner.zig`, minus fuzzing) with one change:
//! `testing.allocator` sets `stack_trace_frames = 0` unless `KIKI_TEST_STACK_TRACES` is set
//! (`zig build test -Dtest-stack-traces`).
//!
//! Why this exists: Zig's stock runner hardcodes per-allocation stack unwinding in Debug mode,
//! which dominates test time on macOS. Leak, double-free, and write-after-free checks remain on;
//! the rest of this file is the `std.zig.Server` IPC boilerplate required by `zig build test`.
//! Delete this file once upstream Zig allows disabling testing-allocator stack traces directly.
const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const testing = std.testing;

pub const std_options: std.Options = .{
    .logFn = log,
};

const stack_traces_env = "KIKI_TEST_STACK_TRACES";
const default_trace_frames = (std.heap.SafeAllocator.Options{}).stack_trace_frames;

var log_err_count: usize = 0;
var trace_frames: usize = 0;
var fba_buffer: [8192]u8 = undefined;
var fba: std.heap.FixedBufferAllocator = .init(&fba_buffer);
var stdin_buffer: [4096]u8 = undefined;
var stdout_buffer: [4096]u8 = undefined;
const runner_io: Io = Io.Threaded.global_single_threaded.io();

pub fn main(init: std.process.Init.Minimal) void {
    @disableInstrumentation();
    const args = init.args.toSlice(fba.allocator()) catch |err| std.debug.panic("unable to parse command line args: {t}", .{err});
    if (init.environ.getPosix(stack_traces_env) != null) trace_frames = default_trace_frames;

    var listen = false;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--listen=-")) {
            listen = true;
        } else if (std.mem.startsWith(u8, arg, "--seed=")) {
            testing.random_seed = std.fmt.parseUnsigned(u32, arg["--seed=".len..], 0) catch
                @panic("unable to parse --seed command line argument");
        } else if (std.mem.startsWith(u8, arg, "--cache-dir")) {
            // Only fuzzing reads the cache dir.
        } else {
            std.debug.panic("unrecognized command line argument: {s}", .{arg});
        }
    }

    if (listen) {
        mainServer(init) catch |err| std.debug.panic("internal test runner failure: {t}", .{err});
    } else {
        mainTerminal(init);
    }
}

fn beginTest(init: std.process.Init.Minimal) void {
    testing.environ = init.environ;
    testing.log_level = .warn;
    testing.allocator_instance = .init(std.heap.page_allocator, .{
        .canary = 0xc3a701ba,
        .check_write_after_free = true,
        // Only difference from stock: 0 by default; restored via KIKI_TEST_STACK_TRACES.
        .stack_trace_frames = trace_frames,
    });
    testing.io_instance = .init(testing.allocator, .{
        .argv0 = .init(init.args),
        .environ = init.environ,
    });
    log_err_count = 0;
}

fn endTest() usize {
    testing.io_instance.deinit();
    const leaks = testing.allocator_instance.deinit();
    if (leaks != 0 and trace_frames == 0) {
        std.debug.print("\nallocation stack traces are off; rerun with -Dtest-stack-traces to see where the leak was allocated\n", .{});
    }
    return leaks;
}

// Stock std.zig.Server IPC loop (keep in sync with lib/compiler/test_runner.zig on Zig upgrades).
fn mainServer(init: std.process.Init.Minimal) !void {
    @disableInstrumentation();
    var stdin_reader: Io.File.Reader = .initStreaming(.stdin(), runner_io, &stdin_buffer);
    var stdout_writer: Io.File.Writer = .initStreaming(.stdout(), runner_io, &stdout_buffer);
    var server: std.zig.Server = .{
        .in = &stdin_reader.interface,
        .out = &stdout_writer.interface,
    };
    try server.serveStringMessage(.zig_version, builtin.zig_version_string);

    while (true) {
        const hdr = try server.receiveMessage();
        switch (hdr.tag) {
            .exit => return std.process.exit(0),
            .query_test_metadata => try serveMetadata(&server),
            .run_test => {
                beginTest(init);
                const index = try server.receiveBody_u32();
                const test_fn = builtin.test_functions[index];
                try server.serveStringMessage(.test_started, &.{});

                const TestResults = std.zig.Server.Message.TestResults;
                const status: TestResults.Status = if (test_fn.func()) |_| .pass else |err| switch (err) {
                    error.SkipZigTest => .skip,
                    else => s: {
                        if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
                        break :s .fail;
                    },
                };
                const leak_count = endTest();
                try server.serveTestResults(.{
                    .index = index,
                    .flags = .{
                        .status = status,
                        .fuzz = false,
                        .log_err_count = std.math.lossyCast(@FieldType(TestResults.Flags, "log_err_count"), log_err_count),
                        .leak_count = std.math.lossyCast(@FieldType(TestResults.Flags, "leak_count"), leak_count),
                    },
                });
            },
            else => {
                std.debug.print("unsupported message: {x}\n", .{@backingInt(hdr.tag)});
                std.process.exit(1);
            },
        }
    }
}

fn serveMetadata(server: *std.zig.Server) !void {
    var sa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer if (sa.deinit() != 0) @panic("internal test runner memory leak");
    const gpa = sa.allocator();

    var string_bytes: std.ArrayList(u8) = .empty;
    defer string_bytes.deinit(gpa);
    try string_bytes.append(gpa, 0); // Reserve 0 for null.

    const test_fns = builtin.test_functions;
    const names = try gpa.alloc(u32, test_fns.len);
    defer gpa.free(names);
    const expected_panic_msgs = try gpa.alloc(u32, test_fns.len);
    defer gpa.free(expected_panic_msgs);

    for (test_fns, names, expected_panic_msgs) |test_fn, *name, *expected_panic_msg| {
        name.* = @intCast(string_bytes.items.len);
        try string_bytes.ensureUnusedCapacity(gpa, test_fn.name.len + 1);
        string_bytes.appendSliceAssumeCapacity(test_fn.name);
        string_bytes.appendAssumeCapacity(0);
        expected_panic_msg.* = 0;
    }

    try server.serveTestMetadata(.{
        .names = names,
        .expected_panic_msgs = expected_panic_msgs,
        .string_bytes = string_bytes.items,
    });
}

fn mainTerminal(init: std.process.Init.Minimal) void {
    @disableInstrumentation();
    const test_fns = builtin.test_functions;
    var ok_count: usize = 0;
    var skip_count: usize = 0;
    var fail_count: usize = 0;
    var leaks: usize = 0;
    var logged_errors: usize = 0;

    for (test_fns, 0..) |test_fn, i| {
        beginTest(init);
        std.debug.print("{d}/{d} {s}...", .{ i + 1, test_fns.len, test_fn.name });
        if (test_fn.func()) |_| {
            ok_count += 1;
            std.debug.print("OK\n", .{});
        } else |err| switch (err) {
            error.SkipZigTest => {
                skip_count += 1;
                std.debug.print("SKIP\n", .{});
            },
            else => {
                fail_count += 1;
                std.debug.print("FAIL ({t})\n", .{err});
                if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            },
        }
        logged_errors += log_err_count;
        if (endTest() != 0) leaks += 1;
    }

    if (ok_count == test_fns.len) {
        std.debug.print("All {d} tests passed.\n", .{ok_count});
    } else {
        std.debug.print("{d} passed; {d} skipped; {d} failed.\n", .{ ok_count, skip_count, fail_count });
    }
    if (logged_errors != 0) std.debug.print("{d} errors were logged.\n", .{logged_errors});
    if (leaks != 0) std.debug.print("{d} tests leaked memory.\n", .{leaks});
    if (leaks != 0 or logged_errors != 0 or fail_count != 0) std.process.exit(1);
}

pub fn log(
    comptime message_level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    @disableInstrumentation();
    if (@backingInt(message_level) <= @backingInt(std.log.Level.err)) log_err_count +|= 1;
    if (@backingInt(message_level) <= @backingInt(testing.log_level)) {
        std.debug.print("[" ++ @tagName(scope) ++ "] (" ++ @tagName(message_level) ++ "): " ++ format ++ "\n", args);
    }
}
