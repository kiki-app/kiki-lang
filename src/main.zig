const std = @import("std");
const build_options = @import("build_options");
const kiki = @import("kiki_lang");

const source_mod = kiki.source;
const workspace_mod = kiki.workspace;
const render = kiki.render;
const diagnostic = kiki.compiler.diagnostic;
const parse = kiki.compiler.parse;
const format = kiki.compiler.format;

const usage =
    \\kiki — evaluate and render kiki documents.
    \\
    \\Usage:
    \\  kiki [command] [file|-] [flags]
    \\
    \\A file argument of "-" reads from stdin. The working directory is the workspace: a file's
    \\module path is its path from there, and `import "a/b"` and `read "a/b.csv"` resolve there
    \\too, so run a page from the root its imports are written against.
    \\
    \\Commands:
    \\  kiki        [file|-]        Render the evaluated file as a document.
    \\    --output <format>         Output format: text (default) or html.
    \\
    \\  kiki run    [file|-]        Evaluate the file and run its `main` task.
    \\                              Program args follow `--`.
    \\
    \\  kiki test   [file|dir|-]... Run assert and example tests in files or directories.
    \\    --verbose                 Print passing files and assertion counts.
    \\
    \\  kiki format [file|dir|-]... Format files, or every .ki file in directories, in place.
    \\    --stdout                  Print formatted output instead of overwriting (single file).
    \\    --check                   Exit non-zero if any file would change, listing them without writing.
    \\
    \\  kiki debug  [file|-]        Generate a debug report.
    \\    --stage <list>            Stages to include: source, syntax, core, typed, lower, inline,
    \\                              blend, kernel, optimize, bytecode, cells, output.
    \\                              Comma-list of names or lo..hi ranges (e.g. syntax..typed,bytecode).
    \\                              Defaults to source..output.
    \\
    \\  kiki help, --help, -h       Print this help message.
    \\  kiki version, --version, -V Print version information.
    \\
;

const Command = enum {
    render,
    @"test",
    format,
    debug,
    run,
    help,
    version,
};

const ParseProblem = struct {
    kind: enum {
        unknown_flag,
        missing_flag_value,
        invalid_output,
    },
    detail: []const u8,

    fn write(self: ParseProblem, writer: *std.Io.Writer) !void {
        switch (self.kind) {
            .unknown_flag => try writer.print("error: unknown flag '{s}'\n", .{self.detail}),
            .missing_flag_value => try writer.print("error: missing value for '{s}'\n", .{self.detail}),
            .invalid_output => try writer.print("error: invalid --output '{s}' (expected 'text' or 'html')\n", .{self.detail}),
        }
    }
};

const Options = struct {
    command: Command = .render,
    file: []const u8 = "-",
    files: []const []const u8 = &.{},
    program_args: []const []const u8 = &.{},
    stdout: bool = false,
    check: bool = false,
    verbose: bool = false,
    output: []const u8 = "text",
    stage: []const u8 = "source..output",
};

pub fn main(init: std.process.Init) void {
    const allocator = init.arena.allocator();
    const io = init.io;

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
    const stdout = &stdout_writer.interface;

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(io, &stderr_buffer);
    const stderr = &stderr_writer.interface;

    const ok = runCli(allocator, io, init.minimal.args, init.environ_map, stdout, stderr) catch |err| blk: {
        writeGenericError(stderr, err) catch {};
        break :blk false;
    };
    stdout.flush() catch {};
    stderr.flush() catch {};
    if (!ok) std.process.exit(1);
}

fn runCli(
    allocator: std.mem.Allocator,
    io: std.Io,
    raw_args: std.process.Args,
    environ_map: *std.process.Environ.Map,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !bool {
    const args = try raw_args.toSlice(allocator);
    var problem: ?ParseProblem = null;
    const options = parseArgsDetailed(allocator, args, &problem) catch |err| {
        if (problem) |p| {
            try p.write(stderr);
        } else {
            try stderr.print("error: {s}\n", .{@errorName(err)});
        }
        try stderr.print("\n{s}", .{usage});
        return false;
    };

    switch (options.command) {
        .help => {
            try stdout.writeAll(usage);
            return true;
        },
        .version => {
            try stdout.print("kiki {s}\n", .{build_options.version});
            return true;
        },
        .render => return renderCommand(allocator, io, options, stdout, stderr),
        .debug => return debugCommand(allocator, io, options, stdout, stderr),
        .@"test" => {
            const result = try testCommand(allocator, io, options, stdout, stderr);
            return result.ok and result.failures == 0;
        },
        .format => return formatCommand(allocator, io, options, stdout, stderr),
        .run => return runCommand(allocator, io, environ_map, options, stdout, stderr),
    }
}

fn writeGenericError(stderr: *std.Io.Writer, err: anyerror) !void {
    try stderr.print("error: {s}\n", .{describeError(err)});
}

fn writePathError(stderr: *std.Io.Writer, verb: []const u8, path: []const u8, err: anyerror) !void {
    try stderr.print("error: cannot {s} '{s}': {s}\n", .{ verb, path, describeError(err) });
}

fn describeError(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "file not found",
        error.AccessDenied => "permission denied",
        error.IsDir => "is a directory",
        error.NotDir => "not a directory",
        error.NameTooLong => "path name too long",
        error.OutOfMemory => "out of memory",
        else => @errorName(err),
    };
}

fn runCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *std.process.Environ.Map,
    options: Options,
    writer: *std.Io.Writer,
    errors: *std.Io.Writer,
) !bool {
    const source = readInput(allocator, io, options.file) catch |err| {
        try writePathError(errors, "read", options.file, err);
        return false;
    };
    defer allocator.free(source);

    var workspace = try workspace_mod.Workspace.initOwned(allocator);
    defer workspace.deinit();
    workspace.setHostIo(&io);
    workspace.env().print_sink = writer;
    workspace.env().process_args = options.program_args;
    workspace.env().setEnvCallback(osEnvCallback, environ_map);

    var stdin_buffer: [4096]u8 = undefined;
    var stdin_reader = std.Io.File.stdin().reader(io, &stdin_buffer);
    workspace.env().stdin_source = &stdin_reader.interface;

    const file = try workspace.repo.createFile(inputRepoPath(options.file, "main.ki"), 0o100644);
    try file.insert(0, source);
    const src = file.asConst();

    var artifact = try workspace.update(&src);
    defer artifact.deinit(allocator);
    try workspace.runToIdle();

    // What went wrong goes to stderr and fails the command, so a script can tell. A page that
    // does not compile is not run: its errors are the answer.
    var compile_errors: usize = 0;
    const ctx = workspace.diagnosticContext();
    for (artifact.stageDiagnostics()) |stage| {
        for (stage) |item| {
            if (item.severity != .@"error") continue;
            compile_errors += 1;
            try diagnostic.formatCliDiagnostic(options.file, item, ctx, &src, &artifact.parse.tree, errors);
        }
    }
    if (compile_errors > 0) return false;
    var found = false;
    var ok = true;
    for (artifact.cells.items) |cell| {
        if (cell.name == 0) continue;
        if (std.mem.eql(u8, workspace.symbols.name(cell.name), "main")) {
            found = true;
            if (try workspace.runMain(cell.id) == .not_task) {
                try errors.writeAll("error: `main` is not a task\n");
                ok = false;
            } else if (workspace.taskFailure(cell.id)) |failure| {
                if (failure.tag == .unhandled_effect and failure.message.len == 0) {
                    try errors.print("error: unhandled effect !{s}\n", .{workspace.symbols.name(@intCast(failure.payload[0].bits))});
                } else {
                    try errors.print("error: {s}\n", .{failure.description()});
                }
                ok = false;
            }
        }
    }
    if (!found) {
        try errors.writeAll("error: no `main` def\n");
        ok = false;
    }

    // Structural table tasks edit the workspace source. A file-backed run commits that updated
    // source to the file as one final write; stdin remains intentionally ephemeral.
    if (!std.mem.eql(u8, options.file, "-")) {
        const updated = try src.render(allocator);
        defer allocator.free(updated);
        if (!std.mem.eql(u8, source, updated)) {
            std.Io.Dir.cwd().writeFile(io, .{ .sub_path = options.file, .data = updated }) catch |err| {
                try writePathError(errors, "write", options.file, err);
                return false;
            };
        }
    }
    return ok;
}

fn formatCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: Options,
    writer: *std.Io.Writer,
    errors: *std.Io.Writer,
) !bool {
    if (options.check and options.stdout) {
        try errors.writeAll("error: --check and --stdout cannot be combined\n");
        return false;
    }
    const default_targets = [_][]const u8{"-"};
    const targets = if (options.files.len == 0) default_targets[0..] else options.files;
    if (options.stdout and targets.len > 1) {
        try errors.writeAll("error: --stdout accepts only a single file\n");
        return false;
    }

    var unformatted: usize = 0;
    for (targets) |target| {
        if (std.mem.eql(u8, target, "-")) {
            const source = readInput(allocator, io, target) catch |err| {
                try writePathError(errors, "read", target, err);
                return false;
            };
            defer allocator.free(source);
            var formatted: std.Io.Writer.Allocating = .init(allocator);
            defer formatted.deinit();
            try formatSource(allocator, source, &formatted.writer);
            if (options.check) {
                if (!std.mem.eql(u8, source, formatted.written())) unformatted += 1;
            } else {
                try writer.writeAll(formatted.written());
            }
            continue;
        }

        const stat = std.Io.Dir.cwd().statFile(io, target, .{}) catch |err| {
            try writePathError(errors, "open", target, err);
            return false;
        };
        switch (stat.kind) {
            .directory => {
                if (options.stdout) {
                    try errors.print("error: --stdout cannot format directory '{s}'\n", .{target});
                    return false;
                }
                unformatted += formatDirectory(allocator, io, target, options.check, writer) catch |err| {
                    try writePathError(errors, "format", target, err);
                    return false;
                };
            },
            .file => {
                const changed = formatFile(allocator, io, target, options.check, options.stdout, writer) catch |err| {
                    try writePathError(errors, "format", target, err);
                    return false;
                };
                if (changed) unformatted += 1;
            },
            else => {
                try errors.print("error: '{s}' is not a regular file or directory\n", .{target});
                return false;
            },
        }
    }
    return !(options.check and unformatted > 0);
}

fn formatDirectory(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    check: bool,
    writer: *std.Io.Writer,
) !usize {
    var paths: std.ArrayList([]u8) = .empty;
    defer {
        for (paths.items) |p| allocator.free(p);
        paths.deinit(allocator);
    }
    try collectKiFiles(allocator, io, path, &paths);

    var unformatted: usize = 0;
    for (paths.items) |file_path| {
        if (try formatFile(allocator, io, file_path, check, false, writer)) unformatted += 1;
    }
    return unformatted;
}

fn collectKiFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    out: *std.ArrayList([]u8),
) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);

    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".ki")) continue;
        if (shouldSkipRelPath(entry.path)) continue;
        try out.append(allocator, try std.Io.Dir.path.join(allocator, &.{ path, entry.path }));
    }
    std.mem.sort([]u8, out.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
}

/// Skips dot-directories (`.git`, `.zig-cache`, ...) and standard build/output directories
/// when walking a directory tree for `kiki format` and `kiki test`.
pub fn shouldSkipRelPath(rel_path: []const u8) bool {
    const last_sep = std.mem.lastIndexOfAny(u8, rel_path, "/\\") orelse return false;
    var it = std.mem.tokenizeAny(u8, rel_path[0..last_sep], "/\\");
    while (it.next()) |dir_name| {
        if (dir_name.len == 0) continue;
        if (dir_name[0] == '.') return true;
        if (std.mem.eql(u8, dir_name, "node_modules") or
            std.mem.eql(u8, dir_name, "zig-out") or
            std.mem.eql(u8, dir_name, "dist") or
            std.mem.eql(u8, dir_name, "build") or
            std.mem.eql(u8, dir_name, "target"))
        {
            return true;
        }
    }
    return false;
}

fn formatFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    check: bool,
    to_stdout: bool,
    writer: *std.Io.Writer,
) !bool {
    const source = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited);
    defer allocator.free(source);

    var formatted: std.Io.Writer.Allocating = .init(allocator);
    defer formatted.deinit();
    try formatSource(allocator, source, &formatted.writer);

    const changed = !std.mem.eql(u8, source, formatted.written());
    if (to_stdout) {
        try writer.writeAll(formatted.written());
    } else if (check) {
        if (changed) try writer.print("{s}\n", .{path});
    } else if (changed) {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = formatted.written() });
    }
    return changed;
}

fn formatSource(allocator: std.mem.Allocator, source: []const u8, writer: *std.Io.Writer) !void {
    var diagnostics: diagnostic.List = .empty;
    defer diagnostics.deinit(allocator);
    var tree = try parse.parseRaw(allocator, source, &diagnostics);
    defer tree.deinit();

    try format.formatDocument(allocator, &tree, source, writer);
}

fn parseArgs(allocator: std.mem.Allocator, args: []const []const u8) !Options {
    return parseArgsDetailed(allocator, args, null);
}

fn parseArgsDetailed(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    problem: ?*?ParseProblem,
) !Options {
    var options: Options = .{};
    var files: std.ArrayList([]const u8) = .empty;
    errdefer files.deinit(allocator);
    var index: usize = 1;
    var file_set = false;

    if (index < args.len and !isFlag(args[index])) {
        if (std.meta.stringToEnum(Command, args[index])) |command| {
            if (command != .render) {
                options.command = command;
                index += 1;
            }
        }
    }

    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--")) {
            if (options.command != .run) {
                if (problem) |p| p.* = .{ .kind = .unknown_flag, .detail = arg };
                return error.UnknownFlag;
            }
            index += 1;
            options.program_args = args[index..];
            break;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            options.command = .help;
            break;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            options.command = .version;
            break;
        } else if (std.mem.eql(u8, arg, "--stdout")) {
            options.stdout = true;
        } else if (std.mem.eql(u8, arg, "--check")) {
            options.check = true;
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            options.verbose = true;
        } else if (std.mem.eql(u8, arg, "--output")) {
            index += 1;
            if (index >= args.len) {
                if (problem) |p| p.* = .{ .kind = .missing_flag_value, .detail = arg };
                return error.MissingFlagValue;
            }
            const value = args[index];
            if (!std.mem.eql(u8, value, "text") and !std.mem.eql(u8, value, "html")) {
                if (problem) |p| p.* = .{ .kind = .invalid_output, .detail = value };
                return error.InvalidOutput;
            }
            options.output = value;
        } else if (std.mem.eql(u8, arg, "--stage")) {
            index += 1;
            if (index >= args.len) {
                if (problem) |p| p.* = .{ .kind = .missing_flag_value, .detail = arg };
                return error.MissingFlagValue;
            }
            options.stage = args[index];
        } else if (isFlag(arg)) {
            if (problem) |p| p.* = .{ .kind = .unknown_flag, .detail = arg };
            return error.UnknownFlag;
        } else {
            options.file = arg;
            try files.append(allocator, arg);
            file_set = true;
        }
    }

    options.files = try files.toOwnedSlice(allocator);
    if (options.command == .render and !file_set) options.command = .help;

    return options;
}

fn osEnvCallback(context: ?*anyopaque, _: std.mem.Allocator, name: []const u8) anyerror!workspace_mod.EnvResult {
    const environ_map: *std.process.Environ.Map = @ptrCast(@alignCast(context.?));
    const value = environ_map.get(name) orelse return .missing;
    return .{ .borrowed = value };
}

fn renderCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: Options,
    writer: *std.Io.Writer,
    errors: *std.Io.Writer,
) !bool {
    const source = readInput(allocator, io, options.file) catch |err| {
        try writePathError(errors, "read", options.file, err);
        return false;
    };
    defer allocator.free(source);

    const err_count = try render.renderCliAtPath(
        allocator,
        io,
        inputRepoPath(options.file, "render.ki"),
        options.file,
        source,
        options.output,
        writer,
        errors,
    );
    return err_count == 0;
}

fn debugCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: Options,
    writer: *std.Io.Writer,
    errors: *std.Io.Writer,
) !bool {
    const stages = workspace_mod.parseStages(options.stage) catch {
        try errors.print("error: invalid --stage \"{s}\"\n", .{options.stage});
        return false;
    };

    const source = readInput(allocator, io, options.file) catch |err| {
        try writePathError(errors, "read", options.file, err);
        return false;
    };
    defer allocator.free(source);

    var compiled = try compileSource(allocator, &io, inputRepoPath(options.file, "main.ki"), source);
    defer compiled.deinit();

    try compiled.workspace.formatDebug(&compiled.artifact, &compiled.source, stages, writer);
    return true;
}

const TestRunResult = struct {
    ok: bool = true,
    failures: usize = 0,
};

fn testCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: Options,
    writer: *std.Io.Writer,
    errors: *std.Io.Writer,
) !TestRunResult {
    const default_targets = [_][]const u8{"-"};
    const targets = if (options.files.len == 0) default_targets[0..] else options.files;

    var total: render.TestSummary = .{};
    var file_count: usize = 0;
    var failed_files: usize = 0;

    for (targets) |target| {
        if (std.mem.eql(u8, target, "-")) {
            const source = readInput(allocator, io, target) catch |err| {
                try writePathError(errors, "read", target, err);
                return .{ .ok = false };
            };
            defer allocator.free(source);
            const summary = try render.testCliAtPath(allocator, io, "test.ki", "test.ki", source, writer);
            file_count += 1;
            total.failures += summary.failures;
            total.assertions += summary.assertions;
            if (summary.failures > 0) {
                failed_files += 1;
            } else if (options.verbose) {
                try writer.print("pass - ({d} assertions)\n", .{summary.assertions});
            }
            continue;
        }

        const stat = std.Io.Dir.cwd().statFile(io, target, .{}) catch |err| {
            try writePathError(errors, "open", target, err);
            return .{ .ok = false };
        };
        switch (stat.kind) {
            .directory => {
                var paths: std.ArrayList([]u8) = .empty;
                defer {
                    for (paths.items) |p| allocator.free(p);
                    paths.deinit(allocator);
                }
                collectKiFiles(allocator, io, target, &paths) catch |err| {
                    try writePathError(errors, "read", target, err);
                    return .{ .ok = false };
                };
                for (paths.items) |file_path| {
                    const summary = testFile(allocator, io, file_path, options.verbose, writer) catch |err| {
                        try writePathError(errors, "read", file_path, err);
                        return .{ .ok = false };
                    };
                    file_count += 1;
                    total.failures += summary.failures;
                    total.assertions += summary.assertions;
                    if (summary.failures > 0) failed_files += 1;
                }
            },
            .file => {
                const summary = testFile(allocator, io, target, options.verbose, writer) catch |err| {
                    try writePathError(errors, "read", target, err);
                    return .{ .ok = false };
                };
                file_count += 1;
                total.failures += summary.failures;
                total.assertions += summary.assertions;
                if (summary.failures > 0) failed_files += 1;
            },
            else => {
                try errors.print("error: '{s}' is not a regular file or directory\n", .{target});
                return .{ .ok = false };
            },
        }
    }

    if (total.failures > 0) {
        if (file_count > 1) {
            try writer.print("fail: {d} failures across {d}/{d} files ({d} assertions)\n", .{ total.failures, failed_files, file_count, total.assertions });
        } else {
            try writer.print("fail: {d} failures, {d} assertions\n", .{ total.failures, total.assertions });
        }
    } else if (options.verbose) {
        if (file_count > 1) {
            try writer.print("ok: {d} files, {d} assertions\n", .{ file_count, total.assertions });
        } else {
            try writer.print("ok: {d} assertions\n", .{total.assertions});
        }
    }
    return .{ .ok = true, .failures = total.failures };
}

fn testFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    verbose: bool,
    writer: *std.Io.Writer,
) !render.TestSummary {
    const source = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited);
    defer allocator.free(source);

    const summary = try render.testCliAtPath(
        allocator,
        io,
        inputRepoPath(path, "test.ki"),
        path,
        source,
        writer,
    );
    if (verbose and summary.failures == 0) {
        try writer.print("pass {s} ({d} assertions)\n", .{ path, summary.assertions });
    }
    return summary;
}

const Compiled = struct {
    source: source_mod.Source,
    workspace: workspace_mod.Workspace,
    artifact: workspace_mod.Artifact,

    pub fn deinit(self: *Compiled) void {
        self.artifact.deinit(self.workspace.allocator);
        self.workspace.deinit();
        self.* = undefined;
    }
};

fn compileSource(allocator: std.mem.Allocator, io: *const std.Io, path: []const u8, bytes: []const u8) !Compiled {
    var workspace = try workspace_mod.Workspace.initOwned(allocator);
    errdefer workspace.deinit();
    workspace.setHostIo(io);
    workspace.record_passes = true;

    const file = try workspace.repo.createFile(path, 0o100644);
    try file.insert(0, bytes);
    const source = file.asConst();

    var artifact = try workspace.update(&source);
    errdefer artifact.deinit(allocator);
    try workspace.runToIdle();

    return .{
        .source = source,
        .workspace = workspace,
        .artifact = artifact,
    };
}

/// The CLI evaluates a source inside an ephemeral workspace. Preserve a safe relative input path
/// so known std files retain their module identity; stdin, absolute paths, and parent traversal use
/// a command-specific synthetic name instead of leaking host filesystem structure into the repo.
fn inputRepoPath(file: []const u8, fallback: []const u8) []const u8 {
    if (std.mem.eql(u8, file, "-") or std.Io.Dir.path.isAbsolute(file)) return fallback;
    var normalized = file;
    while (std.mem.startsWith(u8, normalized, "./")) normalized = normalized[2..];
    if (normalized.len == 0 or
        std.mem.eql(u8, normalized, "..") or
        std.mem.startsWith(u8, normalized, "../") or
        std.mem.find(u8, normalized, "/../") != null or
        std.mem.endsWith(u8, normalized, "/.."))
    {
        return fallback;
    }
    return normalized;
}

fn readInput(allocator: std.mem.Allocator, io: std.Io, file: []const u8) ![]u8 {
    if (std.mem.eql(u8, file, "-")) {
        var reader = std.Io.File.stdin().reader(io, &.{});
        return reader.interface.allocRemaining(allocator, .unlimited);
    }
    return std.Io.Dir.cwd().readFileAlloc(io, file, allocator, .unlimited);
}

pub fn moduleNameFromFile(file: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, file, "-")) return null;
    const base = std.Io.Dir.path.basename(file);
    const stem = std.Io.Dir.path.stem(base);
    return if (stem.len == 0) null else stem;
}

fn isFlag(arg: []const u8) bool {
    return arg.len > 1 and arg[0] == '-';
}

test "run command splits program args after boundary" {
    const options = try parseArgs(std.testing.allocator, &.{ "kiki", "run", "tool.ki", "--", "input.csv", "--literal" });
    defer std.testing.allocator.free(options.files);
    try std.testing.expectEqual(Command.run, options.command);
    try std.testing.expectEqualStrings("tool.ki", options.file);
    try std.testing.expectEqual(@as(usize, 2), options.program_args.len);
    try std.testing.expectEqualStrings("input.csv", options.program_args[0]);
    try std.testing.expectEqualStrings("--literal", options.program_args[1]);
}

test "help and version flags work standalone and after subcommands" {
    inline for (.{
        &[_][]const u8{ "kiki", "--help" },
        &[_][]const u8{ "kiki", "-h" },
        &[_][]const u8{ "kiki", "help" },
        &[_][]const u8{ "kiki", "test", "--help" },
        &[_][]const u8{ "kiki", "format", "-h" },
    }) |argv| {
        const options = try parseArgs(std.testing.allocator, argv);
        defer std.testing.allocator.free(options.files);
        try std.testing.expectEqual(Command.help, options.command);
    }
    inline for (.{
        &[_][]const u8{ "kiki", "--version" },
        &[_][]const u8{ "kiki", "-V" },
        &[_][]const u8{ "kiki", "version" },
    }) |argv| {
        const options = try parseArgs(std.testing.allocator, argv);
        defer std.testing.allocator.free(options.files);
        try std.testing.expectEqual(Command.version, options.command);
    }
}

test "unknown short flags and invalid output formats fail cleanly while bare dash stays stdin" {
    var problem: ?ParseProblem = null;
    try std.testing.expectError(error.UnknownFlag, parseArgsDetailed(std.testing.allocator, &.{ "kiki", "-x" }, &problem));
    try std.testing.expect(problem != null);
    try std.testing.expectEqualStrings("-x", problem.?.detail);

    problem = null;
    try std.testing.expectError(error.InvalidOutput, parseArgsDetailed(std.testing.allocator, &.{ "kiki", "a.ki", "--output", "pdf" }, &problem));
    try std.testing.expect(problem != null);
    try std.testing.expectEqualStrings("pdf", problem.?.detail);

    const stdin_opts = try parseArgs(std.testing.allocator, &.{ "kiki", "-" });
    defer std.testing.allocator.free(stdin_opts.files);
    try std.testing.expectEqual(Command.render, stdin_opts.command);
    try std.testing.expectEqualStrings("-", stdin_opts.file);
}

test "format command collects multiple targets and --check" {
    const options = try parseArgs(std.testing.allocator, &.{ "kiki", "format", "--check", "a.ki", "b.ki", "dir" });
    defer std.testing.allocator.free(options.files);
    try std.testing.expectEqual(Command.format, options.command);
    try std.testing.expect(options.check);
    try std.testing.expectEqual(@as(usize, 3), options.files.len);
    try std.testing.expectEqualStrings("a.ki", options.files[0]);
    try std.testing.expectEqualStrings("b.ki", options.files[1]);
    try std.testing.expectEqualStrings("dir", options.files[2]);
}

test "test command collects multiple targets, accepts --verbose, and rejects unknown flags" {
    const options = try parseArgs(std.testing.allocator, &.{ "kiki", "test", "--verbose", "a.ki", "test/" });
    defer std.testing.allocator.free(options.files);
    try std.testing.expectEqual(Command.@"test", options.command);
    try std.testing.expect(options.verbose);
    try std.testing.expectEqual(@as(usize, 2), options.files.len);
    try std.testing.expectEqualStrings("a.ki", options.files[0]);
    try std.testing.expectEqualStrings("test/", options.files[1]);
    try std.testing.expectError(error.UnknownFlag, parseArgs(std.testing.allocator, &.{ "kiki", "test", "--time", "a.ki" }));
}

test "directory walk skips dot and build directories" {
    try std.testing.expect(shouldSkipRelPath(".git/hooks/a.ki"));
    try std.testing.expect(shouldSkipRelPath(".zig-cache/o/a.ki"));
    try std.testing.expect(shouldSkipRelPath("app/dist/assets/x/a.ki"));
    try std.testing.expect(shouldSkipRelPath("node_modules/pkg/a.ki"));
    try std.testing.expect(shouldSkipRelPath("zig-out/bin/a.ki"));
    try std.testing.expect(!shouldSkipRelPath("examples/books.ki"));
    try std.testing.expect(!shouldSkipRelPath("index.ki"));
}

test "CLI input paths preserve safe workspace identity" {
    try std.testing.expectEqualStrings("std/date.ki", inputRepoPath("std/date.ki", "render.ki"));
    try std.testing.expectEqualStrings("std/date.ki", inputRepoPath("./std/date.ki", "render.ki"));
    try std.testing.expectEqualStrings("render.ki", inputRepoPath("-", "render.ki"));
    try std.testing.expectEqualStrings("render.ki", inputRepoPath("../std/date.ki", "render.ki"));
    try std.testing.expectEqualStrings("render.ki", inputRepoPath("/tmp/std/date.ki", "render.ki"));
}
