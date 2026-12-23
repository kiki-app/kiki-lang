//! Document evaluation, CLI rendering, and `.ki` test/example runner.

const std = @import("std");
const source_mod = @import("../base/source.zig");
const workspace_mod = @import("../workspace/workspace.zig");
const diagnostic = @import("../compiler/diagnostic.zig");
const render = @import("render.zig");

pub const EvaluatedDoc = struct {
    allocator: std.mem.Allocator,
    host_io: ?std.Io,
    workspace: workspace_mod.Workspace,
    source_file: source_mod.Source,
    artifact: workspace_mod.Artifact,
    runtime: diagnostic.List,

    pub fn init(
        eval: *EvaluatedDoc,
        allocator: std.mem.Allocator,
        io: ?std.Io,
        path: []const u8,
        source: []const u8,
    ) !void {
        eval.allocator = allocator;
        eval.host_io = io;
        eval.workspace = try workspace_mod.Workspace.initOwned(allocator);
        errdefer eval.workspace.deinit();
        if (eval.host_io) |*real| eval.workspace.setHostIo(real);

        const file = try eval.workspace.repo.createFile(path, 0o100644);
        try file.insert(0, source);
        eval.source_file = file.asConst();

        eval.artifact = try eval.workspace.update(&eval.source_file);
        errdefer eval.artifact.deinit(allocator);
        try eval.workspace.runToIdle();

        eval.runtime = .empty;
        errdefer eval.runtime.deinit(allocator);
        try eval.workspace.collectRuntimeDiagnostics(&eval.artifact, &eval.runtime);
    }

    pub fn deinit(eval: *EvaluatedDoc) void {
        eval.runtime.deinit(eval.allocator);
        eval.artifact.deinit(eval.allocator);
        eval.workspace.deinit();
    }
};

pub fn renderSource(
    allocator: std.mem.Allocator,
    io: ?std.Io,
    source: []const u8,
    output_format: []const u8,
    writer: *std.Io.Writer,
) !void {
    return renderSourceAtPath(allocator, io, "render.ki", source, output_format, writer);
}

pub fn renderSourceAtPath(
    allocator: std.mem.Allocator,
    io: ?std.Io,
    path: []const u8,
    source: []const u8,
    output_format: []const u8,
    writer: *std.Io.Writer,
) !void {
    var eval: EvaluatedDoc = undefined;
    try eval.init(allocator, io, path, source);
    defer eval.deinit();
    try render.renderDocument(&eval.workspace, source, &eval.source_file, &eval.artifact, eval.runtime.items, output_format, writer);
}

/// Evaluates `source` at `path`, writes rendered output to `writer`, and reports any unclaimed
/// compile or runtime errors to `errors` in `<display_path>:<line>:<col>: error: ...` format.
/// Returns the number of reported errors.
pub fn renderCliAtPath(
    allocator: std.mem.Allocator,
    io: ?std.Io,
    path: []const u8,
    display_path: []const u8,
    source: []const u8,
    output_format: []const u8,
    writer: *std.Io.Writer,
    errors: *std.Io.Writer,
) !usize {
    var eval: EvaluatedDoc = undefined;
    try eval.init(allocator, io, path, source);
    defer eval.deinit();
    try render.renderDocument(&eval.workspace, source, &eval.source_file, &eval.artifact, eval.runtime.items, output_format, writer);
    return writeCliErrors(&eval, display_path, errors);
}

fn writeCliErrors(eval: *const EvaluatedDoc, display_path: []const u8, errors: *std.Io.Writer) !usize {
    var lists: [6][]const diagnostic.Diagnostic = undefined;
    lists[0..5].* = eval.artifact.stageDiagnostics();
    lists[5] = eval.runtime.items;
    const ctx = eval.workspace.diagnosticContext();
    var count: usize = 0;
    for (lists) |list| {
        for (list) |item| {
            if (item.severity != .@"error") continue;
            if (try eval.artifact.diagnosticClaimedByExpectation(&eval.source_file, item)) continue;
            count += 1;
            try diagnostic.formatCliDiagnostic(display_path, item, ctx, &eval.source_file, &eval.artifact.parse.tree, errors);
        }
    }
    return count;
}

pub const TestSummary = struct {
    failures: usize = 0,
    assertions: usize = 0,
};

/// Runs the document and reports assert results: failing diagnostics with locations, then a
/// one-line summary. Returns the failure count.
pub fn testSource(
    allocator: std.mem.Allocator,
    io: ?std.Io,
    source: []const u8,
    writer: *std.Io.Writer,
) !usize {
    return testSourceAtPath(allocator, io, "test.ki", source, writer);
}

pub fn testSourceAtPath(
    allocator: std.mem.Allocator,
    io: ?std.Io,
    path: []const u8,
    source: []const u8,
    writer: *std.Io.Writer,
) !usize {
    const summary = try testCliAtPath(allocator, io, path, path, source, writer);
    if (summary.failures > 0) {
        try writer.print("fail: {d} failures, {d} assertions\n", .{ summary.failures, summary.assertions });
    }
    return summary.failures;
}

/// Evaluates `source` at workspace `path` and reports test failures using `display_path`.
/// Does not write a trailing summary line so multi-file callers can print one aggregate summary.
pub fn testCliAtPath(
    allocator: std.mem.Allocator,
    io: ?std.Io,
    path: []const u8,
    display_path: []const u8,
    source: []const u8,
    writer: *std.Io.Writer,
) !TestSummary {
    var eval: EvaluatedDoc = undefined;
    try eval.init(allocator, io, path, source);
    defer eval.deinit();

    var lists: [6][]const diagnostic.Diagnostic = undefined;
    lists[0..5].* = eval.artifact.stageDiagnostics();
    lists[5] = eval.runtime.items;

    const tree = &eval.artifact.parse.tree;
    const ctx = eval.workspace.diagnosticContext();
    var failures: usize = 0;
    for (lists) |list| {
        for (list) |item| {
            if (item.severity != .@"error") continue;
            if (try eval.artifact.diagnosticClaimedForTest(&eval.source_file, ctx.symbols, &lists, item)) continue;
            failures += 1;
            try writer.writeAll("fail ");
            try diagnostic.formatCliDiagnostic(display_path, item, ctx, &eval.source_file, tree, writer);
        }
    }

    var asserts: usize = 0;
    for (eval.artifact.cells.items) |cell| {
        switch (cell.kind) {
            .expect => asserts += 1,
            .expect_error, .expect_effect => {
                asserts += 1;
                // A missing error/effect name is already reported as a parse diagnostic above.
                if (cell.expect_symbol == 0) continue;
                if (try eval.artifact.expectationSatisfied(&eval.source_file, ctx.symbols, &lists, cell)) continue;
                failures += 1;
                const loc: diagnostic.Location = .{
                    .module = eval.artifact.module,
                    .atom = if (cell.expect_origin != source_mod.Atom.root) cell.expect_origin else cell.origin,
                };
                try writer.print("fail {s}:", .{display_path});
                try diagnostic.formatLineCol(loc, &eval.source_file, tree, writer);
                const expected_name = tree.symbols.name(cell.expect_symbol);
                if (cell.kind == .expect_effect) {
                    try writer.print(": error: expected effect !{s}", .{expected_name});
                } else {
                    try writer.print(": error: expected error {s}", .{expected_name});
                }
                if (try eval.artifact.firstErrorInCell(&eval.source_file, &lists, cell)) |got| {
                    if (got.code == .unhandled_effect) {
                        switch (got.args) {
                            .symbol => |id| try writer.print(", got !{s}\n", .{ctx.symbols.name(id)}),
                            else => {
                                try writer.writeAll(", got ");
                                try diagnostic.formatDescription(got, ctx, writer);
                                try writer.writeByte('\n');
                            },
                        }
                    } else {
                        try writer.print(", got error {s} (", .{@tagName(got.code)});
                        try diagnostic.formatDescription(got, ctx, writer);
                        try writer.writeAll(")\n");
                    }
                } else {
                    try writer.print(", got no {s}\n", .{cell.expectationNoun().?});
                }
            },
            .expr, .splice => {},
        }
    }

    // Count nested `=>` assertions inside `do`, scopes, or functions that are not top-level
    // `.expect` cells so summaries never report `0 assertions` when a nested check runs.
    if (eval.artifact.check) |*checked| {
        for (checked.tree.nodes.items, 0..) |node, idx| {
            if (node.tag != .expect) continue;
            const origin = checked.tree.nodeOrigin(@intCast(idx));
            const is_top_expect = for (eval.artifact.cells.items) |cell| {
                if (cell.kind == .expect and cell.origin == origin) break true;
            } else false;
            if (!is_top_expect) asserts += 1;
        }
    }

    if (tree.nodeTag(tree.root) == .document) {
        for (tree.extras(tree.root)) |child| {
            if (tree.nodeTag(child) != .example) continue;
            asserts += 1;
            const sp = tree.nodeSpan(child);
            if (try exampleMismatch(allocator, io, source[sp.start..sp.end()])) |message| {
                defer allocator.free(message);
                failures += 1;
                const loc: diagnostic.Location = .{
                    .module = eval.artifact.module,
                    .atom = tree.nodeAtom(child),
                };
                try writer.print("fail {s}:", .{display_path});
                try diagnostic.formatLineCol(loc, &eval.source_file, tree, writer);
                try writer.print(": {s}\n", .{message});
            }
        }
    }

    return .{ .failures = failures, .assertions = asserts };
}

pub fn exampleMismatch(allocator: std.mem.Allocator, io: ?std.Io, raw: []const u8) anyerror!?[]u8 {
    const header = std.mem.findScalar(u8, raw, '\n') orelse return try allocator.dupe(u8, "example missing '=>' divider");
    const format = switch (parseExampleFormat(raw[0..header])) {
        .ok => |fmt| fmt,
        .unknown => |bad| return try allocator.print("unknown example format '{s}'", .{bad}),
    };
    const body = raw[header + 1 ..];
    const indent = commonIndent(body);

    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(allocator);

    var target = &input;
    var split = false;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        const text = dedent(line, indent);
        if (!split and std.mem.eql(u8, std.mem.trimEnd(u8, text, " \t\r"), "=>")) {
            split = true;
            target = &expected;
            continue;
        }
        if (target.items.len != 0) try target.append(allocator, '\n');
        try target.appendSlice(allocator, text);
    }
    if (!split) return try allocator.dupe(u8, "example missing '=>' divider");

    var rendered: std.Io.Writer.Allocating = .init(allocator);
    defer rendered.deinit();
    try renderSource(allocator, io, input.items, format, &rendered.writer);

    const want = std.mem.trimEnd(u8, expected.items, " \t\r\n");
    const got = std.mem.trimEnd(u8, rendered.written(), " \t\r\n");
    if (std.mem.eql(u8, want, got)) return null;
    return try allocator.print("example failed\nexpected:\n{s}\ngot:\n{s}", .{ want, got });
}

const ExampleFormat = union(enum) {
    ok: []const u8,
    unknown: []const u8,
};

/// The backend an example renders with: a > example html header pins the structured
/// output of that backend; a bare > example (or > example text) defaults to text.
fn parseExampleFormat(header_line: []const u8) ExampleFormat {
    const after = std.mem.find(u8, header_line, "example") orelse return .{ .ok = "text" };
    const rest = std.mem.trim(u8, header_line[after + "example".len ..], " \t\r");
    if (rest.len == 0 or std.mem.eql(u8, rest, "text")) return .{ .ok = "text" };
    if (std.mem.eql(u8, rest, "html")) return .{ .ok = "html" };
    return .{ .unknown = rest };
}

fn commonIndent(body: []const u8) usize {
    var min: ?usize = null;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        var lead: usize = 0;
        while (lead < line.len and (line[lead] == ' ' or line[lead] == '\t')) lead += 1;
        if (lead == line.len) continue;
        if (min == null or lead < min.?) min = lead;
    }
    return min orelse 0;
}

fn dedent(line: []const u8, indent: usize) []const u8 {
    var i: usize = 0;
    while (i < indent and i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    return line[i..];
}
