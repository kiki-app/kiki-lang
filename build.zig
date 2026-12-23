const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Run only Zig tests whose name contains this text");
    const test_filters: []const []const u8 = if (test_filter) |filter| blk: {
        const filters = b.allocator.alloc([]const u8, 1) catch @panic("out of memory");
        filters[0] = filter;
        break :blk filters;
    } else &.{};
    const test_stack_traces = b.option(bool, "test-stack-traces", "Record an allocation stack trace for each testing-allocator leak report (slow)") orelse false;

    const lang = createLangModules(b, target, optimize, true);

    const zon = @import("build.zig.zon");
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", zon.version);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addImport("kiki_lang", lang.lang);
    exe_mod.addOptions("build_options", build_options);

    const exe = b.addExecutable(.{
        .name = "kiki",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    const run_exe = b.addRunArtifact(exe);
    run_exe.addPassthruArgs();

    const run_step = b.step("run", "Run kiki");
    run_step.dependOn(&run_exe.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/test.zig"),
        .target = target,
        .optimize = optimize,
    });
    wireLangImports(b, test_mod, lang);
    addKiCorpusModule(b, test_mod);

    const test_runner = b.path("tool/test_runner.zig");
    const test_step = b.step("test", "Run unit tests");
    const run_unit_tests = addTestRun(b, test_runner, test_stack_traces, .{ .root_module = test_mod, .filters = test_filters });
    test_step.dependOn(&run_unit_tests.step);
    const run_render_tests = addTestRun(b, test_runner, test_stack_traces, .{ .root_module = lang.render, .filters = test_filters });
    test_step.dependOn(&run_render_tests.step);
    const run_presentation_tests = addTestRun(b, test_runner, test_stack_traces, .{ .root_module = lang.presentation, .filters = test_filters });
    test_step.dependOn(&run_presentation_tests.step);
    const run_exe_tests = addTestRun(b, test_runner, test_stack_traces, .{ .root_module = exe_mod, .filters = test_filters });
    test_step.dependOn(&run_exe_tests.step);

    if (test_filter == null) {
        addCliKiSuiteTests(b, exe, test_step);
        addCliRunTests(b, exe, test_step);
    }

    const check_layers_mod = b.createModule(.{
        .root_source_file = b.path("tool/check_layers.zig"),
        .target = b.graph.host,
    });
    const check_layers_exe = b.addExecutable(.{
        .name = "check-layers",
        .root_module = check_layers_mod,
    });
    const run_check_layers = b.addRunArtifact(check_layers_exe);
    run_check_layers.setCwd(b.path("."));
    test_step.dependOn(&run_check_layers.step);

    // -- Scale benchmark (see tool/bench.zig). Run with -Doptimize=ReleaseFast for real numbers;
    // a debug build reports but does not gate.
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("tool/bench.zig"),
        .target = target,
        .optimize = optimize,
    });
    bench_mod.addImport("kiki_lang", lang.lang);
    const bench_exe = b.addExecutable(.{ .name = "bench", .root_module = bench_mod });
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.addPassthruArgs();
    const bench_step = b.step("bench", "Run the scale benchmark (100,000-row table; see tool/bench.zig)");
    bench_step.dependOn(&run_bench.step);

    // Compile-only verification for targets and binaries not built by default (wasm32 + bench).
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    const wasm = createLangModules(b, wasm_target, optimize, false);
    const wasm_check_mod = b.createModule(.{
        .root_source_file = b.path("tool/check_wasm.zig"),
        .target = wasm_target,
        .optimize = optimize,
    });
    wasm_check_mod.addImport("kiki_lang", wasm.lang);
    const wasm_obj = b.addObject(.{
        .name = "kiki_lang_wasm",
        .root_module = wasm_check_mod,
    });

    const check_step = b.step("check", "Compile-check bench and wasm32-freestanding library");
    check_step.dependOn(&bench_exe.step);
    check_step.dependOn(&wasm_obj.step);
}

const LangModules = struct {
    render: *std.Build.Module,
    presentation: *std.Build.Module,
    kh: *std.Build.Module,
    lang: *std.Build.Module,
};

fn createLangModules(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    export_public: bool,
) LangModules {
    const kh_dep = b.dependency("kh", .{ .target = target, .optimize = optimize });
    const render_opts: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/render_protocol.zig"),
        .target = target,
        .optimize = optimize,
    };
    const pres_opts: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/presentation.zig"),
        .target = target,
        .optimize = optimize,
    };
    const lang_opts: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
    };
    const mods: LangModules = .{
        .render = if (export_public) b.addModule("kiki_render", render_opts) else b.createModule(render_opts),
        .presentation = if (export_public) b.addModule("kiki_presentation", pres_opts) else b.createModule(pres_opts),
        .kh = kh_dep.module("kh"),
        .lang = if (export_public) b.addModule("kiki_lang", lang_opts) else b.createModule(lang_opts),
    };
    wireLangImports(b, mods.lang, mods);
    return mods;
}

fn wireLangImports(b: *std.Build, mod: *std.Build.Module, mods: LangModules) void {
    mod.addImport("kiki_render", mods.render);
    mod.addImport("kiki_presentation", mods.presentation);
    mod.addImport("kh", mods.kh);
    addStdEmbeds(b, mod);
}

/// Builds a test binary on tool/test_runner.zig and returns the step that runs it. That runner keeps
/// the testing allocator's leak and use-after-free checks but records allocation stack traces only
/// when `stack_traces` is set, which is most of a debug test run's time otherwise. Dependents pass
/// `dep.path("tool/test_runner.zig")` from their kiki_lang dependency.
pub fn addTestRun(
    b: *std.Build,
    runner: std.Build.LazyPath,
    stack_traces: bool,
    options: std.Build.TestOptions,
) *std.Build.Step.Run {
    var test_options = options;
    test_options.test_runner = .{ .path = runner, .mode = .server };
    const run = b.addRunArtifact(b.addTest(test_options));
    if (stack_traces) run.setEnvironmentVariable("KIKI_TEST_STACK_TRACES", "1");
    return run;
}

fn addStdEmbeds(b: *std.Build, mod: *std.Build.Module) void {
    inline for (.{ "prelude", "string", "math", "list", "dict", "option", "parse", "date", "time", "duration", "io", "files", "path", "table", "format", "ui", "schedule", "random", "finance" }) |name| {
        const embed_name = b.fmt("std/{s}.ki", .{name});
        const path = b.pathJoin(&.{ "std", b.fmt("{s}.ki", .{name}) });
        mod.addAnonymousImport(embed_name, .{ .root_source_file = b.path(path) });
    }
    addDocChapterEmbeds(b, mod);
}

// User-facing doc chapters are embedded so ide/form_doc.zig can extract hover and completion docs.
fn addDocChapterEmbeds(b: *std.Build, mod: *std.Build.Module) void {
    inline for (.{ "dev-tour", "type", "table", "query", "chart", "markup", "ui", "effect", "program" }) |name| {
        const embed_name = b.fmt("doc/{s}.ki", .{name});
        const path = b.pathJoin(&.{ "doc", b.fmt("{s}.ki", .{name}) });
        mod.addAnonymousImport(embed_name, .{ .root_source_file = b.path(path) });
    }
}

// Discover every .ki file under doc/, std/, and test/ (recursively) and generate a `ki_corpus`
// module for tests that sweep the entire corpus (formatter idempotence).
fn addKiCorpusModule(b: *std.Build, mod: *std.Build.Module) void {
    var all: std.ArrayList(KiSuite) = .empty;
    defer all.deinit(b.allocator);
    inline for (.{ "doc", "std", "test" }) |root| {
        var suites = collectKiSuites(b, root);
        defer suites.deinit(b.allocator);
        all.appendSlice(b.allocator, suites.items) catch @panic("out of memory");
    }

    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(b.allocator);
    src.appendSlice(b.allocator, "pub const File = struct { path: []const u8, source: []const u8 };\npub const files = [_]File{\n") catch @panic("out of memory");
    for (all.items) |suite| {
        const line = b.fmt("    .{{ .path = \"{s}\", .source = @embedFile(\"{s}\") }},\n", .{ suite.path, suite.path });
        src.appendSlice(b.allocator, line) catch @panic("out of memory");
    }
    src.appendSlice(b.allocator, "};\n") catch @panic("out of memory");

    const wf = b.addWriteFiles();
    const corpus_mod = b.createModule(.{
        .root_source_file = wf.add("ki_corpus.zig", src.items),
    });
    for (all.items) |suite| {
        corpus_mod.addAnonymousImport(suite.path, .{ .root_source_file = b.path(suite.path) });
    }
    mod.addImport("ki_corpus", corpus_mod);
}

// Every in-language suite under test/, doc/, and std/ runs through the public CLI, the way a user
// runs it, so this gate pins argument parsing, process exit status, stdout flushing, doc examples,
// and stdlib doctests together.
fn addCliKiSuiteTests(b: *std.Build, exe: *std.Build.Step.Compile, test_step: *std.Build.Step) void {
    inline for (.{ "test", "doc", "std" }) |root| {
        var suites = collectKiSuites(b, root);
        defer suites.deinit(b.allocator);
        for (suites.items) |suite| {
            const run = b.addRunArtifact(exe);
            run.addArgs(&.{ "test", suite.path });
            test_step.dependOn(&run.step);
        }
    }
}

// End-to-end `kiki run` integration tests for CLI programs (args, stdin, CSV read, stdout).
fn addCliRunTests(b: *std.Build, exe: *std.Build.Step.Compile, test_step: *std.Build.Step) void {
    const cases = [_]struct {
        args: []const []const u8,
        stdin: ?[]const u8 = null,
        stdout: []const u8,
    }{
        .{
            .args = &.{ "run", "test/cli/csv-report.ki" },
            .stdout = "average age: 27.5\n|Name| Alice Bob\n",
        },
        .{
            .args = &.{ "run", "test/cli/grep-lines.ki", "--", "test/data/logs.txt" },
            .stdin = "error\n",
            .stdout = "error payment timeout\nerror payment timeout\n",
        },
        .{
            .args = &.{ "run", "test/cli/fib.ki" },
            .stdin = "10\n",
            .stdout = "89\n",
        },
    };
    for (cases) |case| {
        const run = b.addRunArtifact(exe);
        run.addArgs(case.args);
        if (case.stdin) |bytes| run.setStdIn(.{ .bytes = bytes });
        run.expectStdOutEqual(case.stdout);
        test_step.dependOn(&run.step);
    }
}

const KiSuite = struct {
    embed_name: []const u8,
    path: []const u8,
};

fn collectKiSuites(b: *std.Build, root: []const u8) std.ArrayList(KiSuite) {
    const io = b.graph.io;
    var out: std.ArrayList(KiSuite) = .empty;
    b.dependOnDirectoryContents(b.path(root));
    var dir = b.root.openDir(io, root, .{ .iterate = true }) catch |err| {
        std.debug.panic("failed to open {s}/: {}", .{ root, err });
    };
    defer dir.close(io);
    var walker = dir.walk(b.allocator) catch |err| {
        std.debug.panic("failed to walk {s}/: {}", .{ root, err });
    };
    defer walker.deinit();
    while (walker.next(io) catch |err| {
        std.debug.panic("failed to read {s}/: {}", .{ root, err });
    }) |entry| {
        if (entry.kind == .directory) b.dependOnDirectoryContents(b.path(b.pathJoin(&.{ root, entry.path })));
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".ki")) continue;
        out.append(b.allocator, .{
            .embed_name = b.graph.dupeString(entry.path),
            .path = b.pathJoin(&.{ root, entry.path }),
        }) catch |err| {
            std.debug.panic("failed to record ki suite: {}", .{err});
        };
    }
    return out;
}
