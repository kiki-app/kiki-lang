//! Enforces the kiki-lang layer DAG and test registration in `src/test.zig`.
//!
//!   base/ (plus standalone modules render_protocol.zig and presentation.zig)
//!     -> runtime/ -> ir/ -> compiler/ -> workspace/ -> render/ and ide/

const std = @import("std");

const Layer = enum {
    base,
    runtime,
    ir,
    compiler,
    workspace,
    render,
    ide,

    fn fromDir(name: []const u8) ?Layer {
        return std.meta.stringToEnum(Layer, name);
    }

    fn mayImport(from: Layer, to: Layer) bool {
        return switch (from) {
            .base => to == .base,
            .runtime => to == .base or to == .runtime,
            .ir => to == .base or to == .runtime or to == .ir,
            .compiler => to == .base or to == .runtime or to == .ir or to == .compiler,
            .workspace => to != .render and to != .ide,
            .render => to != .ide,
            .ide => to != .render,
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const io = init.io;

    var stderr_buf: [4096]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(io, &stderr_buf);
    defer stderr_writer.interface.flush() catch {};
    const stderr = &stderr_writer.interface;

    var src_dir = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
    defer src_dir.close(io);

    const test_manifest = try src_dir.readFileAlloc(io, "test.zig", allocator, .unlimited);

    var walker = try src_dir.walk(allocator);
    defer walker.deinit();

    var intra_graph = std.StringHashMap(std.ArrayList([]const u8)).init(allocator);

    var errors: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;

        const rel = try normalizePath(allocator, entry.path);
        const contents = try src_dir.readFileAlloc(io, entry.path, allocator, .unlimited);

        errors += try checkImports(allocator, rel, contents, &intra_graph, stderr);
        errors += try checkTestRegistration(allocator, rel, contents, test_manifest, stderr);
    }

    errors += try checkIntraLayerCycles(allocator, &intra_graph, stderr);

    if (errors > 0) {
        stderr.flush() catch {};
        std.process.exit(1);
    }
}

fn checkImports(
    allocator: std.mem.Allocator,
    rel: []const u8,
    contents: []const u8,
    intra_graph: *std.StringHashMap(std.ArrayList([]const u8)),
    stderr: *std.Io.Writer,
) !usize {
    const is_presentation_facade = std.mem.eql(u8, rel, "presentation.zig");
    const is_presentation_leaf = std.mem.startsWith(u8, rel, "presentation/");
    const no_local_imports = std.mem.eql(u8, rel, "render_protocol.zig") or
        std.mem.eql(u8, rel, "base/symbol.zig");
    const from_layer = layerOf(rel);

    var errors: usize = 0;
    var line_no: usize = 1;
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |raw_line| : (line_no += 1) {
        const line = stripLineComment(raw_line);
        var pos: usize = 0;
        while (std.mem.findPos(u8, line, pos, "@import(\"")) |hit| {
            const start = hit + "@import(\"".len;
            const end = std.mem.findScalarPos(u8, line, start, '"') orelse break;
            pos = end + 1;
            const target = line[start..end];
            if (std.mem.eql(u8, target, "std") or std.mem.eql(u8, target, "builtin")) continue;

            if (is_presentation_facade) {
                if (std.mem.startsWith(u8, target, "presentation/") and std.mem.endsWith(u8, target, ".zig")) continue;
                try stderr.print("src/{s}:{d}: error: presentation facade may only import presentation/*.zig (@import(\"{s}\"))\n", .{ rel, line_no, target });
                errors += 1;
                continue;
            }
            if (is_presentation_leaf) {
                if (std.mem.endsWith(u8, target, ".zig") and std.mem.findScalar(u8, target, '/') == null) continue;
                try stderr.print("src/{s}:{d}: error: presentation leaf must stay self-contained (@import(\"{s}\"))\n", .{ rel, line_no, target });
                errors += 1;
                continue;
            }
            if (no_local_imports) {
                try stderr.print("src/{s}:{d}: error: must not import other modules (@import(\"{s}\"))\n", .{ rel, line_no, target });
                errors += 1;
                continue;
            }
            const from = from_layer orelse continue;
            if (!std.mem.endsWith(u8, target, ".zig")) {
                // Named package imports (`kiki_presentation`, `kiki_render`, `kh`, embedded `.ki`):
                // enforce layer constraints on cross-module packages too.
                if (std.mem.eql(u8, target, "kiki_render")) {
                    if (from != .render and from != .workspace) {
                        try stderr.print("src/{s}:{d}: error: layer `{s}` must not import \"{s}\"\n", .{ rel, line_no, @tagName(from), target });
                        errors += 1;
                    }
                } else if (std.mem.eql(u8, target, "kiki_presentation")) {
                    if (from == .base or from == .ir) {
                        try stderr.print("src/{s}:{d}: error: layer `{s}` must not import \"{s}\"\n", .{ rel, line_no, @tagName(from), target });
                        errors += 1;
                    }
                } else if (std.mem.eql(u8, target, "kh")) {
                    if (from != .ide and from != .render) {
                        try stderr.print("src/{s}:{d}: error: layer `{s}` must not import \"{s}\"\n", .{ rel, line_no, @tagName(from), target });
                        errors += 1;
                    }
                }
                continue;
            }
            if (!std.mem.startsWith(u8, target, "../")) {
                if (enforcesAcyclicLayer(from) and !isTestFile(rel) and std.mem.findScalar(u8, target, '/') == null) {
                    const target_rel = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ @tagName(from), target });
                    if (!isTestFile(target_rel) and !(isRuntimeObjectCluster(rel) and isRuntimeObjectCluster(target_rel))) {
                        const entry = try intra_graph.getOrPut(rel);
                        if (!entry.found_existing) entry.value_ptr.* = .empty;
                        try entry.value_ptr.append(allocator, target_rel);
                    }
                }
                continue;
            }

            const rest = target["../".len..];
            const slash = std.mem.findScalar(u8, rest, '/');
            const to = if (slash) |idx| Layer.fromDir(rest[0..idx]) else null;
            if (to == null or !from.mayImport(to.?)) {
                try stderr.print("src/{s}:{d}: error: layer `{s}` must not import \"{s}\"\n", .{ rel, line_no, @tagName(from), target });
                errors += 1;
            }
        }
    }
    return errors;
}

fn checkTestRegistration(
    allocator: std.mem.Allocator,
    rel: []const u8,
    contents: []const u8,
    test_manifest: []const u8,
    stderr: *std.Io.Writer,
) !usize {
    if (std.mem.eql(u8, rel, "test.zig") or
        std.mem.eql(u8, rel, "render_protocol.zig") or
        std.mem.eql(u8, rel, "presentation.zig") or
        std.mem.startsWith(u8, rel, "presentation/") or
        std.mem.eql(u8, rel, "main.zig"))
    {
        return 0;
    }
    if (!hasInlineTests(contents)) return 0;

    const needle = try std.fmt.allocPrint(allocator, "@import(\"{s}\")", .{rel});
    if (std.mem.find(u8, test_manifest, needle) != null) return 0;

    try stderr.print("error: src/{s} contains tests but is not registered in src/test.zig\n", .{rel});
    return 1;
}

fn hasInlineTests(contents: []const u8) bool {
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimStart(u8, raw_line, " \t");
        if (std.mem.startsWith(u8, line, "test \"") or std.mem.startsWith(u8, line, "test {")) return true;
    }
    return false;
}

fn layerOf(rel: []const u8) ?Layer {
    const slash = std.mem.findScalar(u8, rel, '/') orelse return null;
    return Layer.fromDir(rel[0..slash]);
}

fn stripLineComment(line: []const u8) []const u8 {
    return if (std.mem.find(u8, line, "//")) |idx| line[0..idx] else line;
}

fn normalizePath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, path);
    for (out) |*byte| {
        if (byte.* == '\\') byte.* = '/';
    }
    return out;
}

/// Layers enforced free of intra-layer import cycles.
fn enforcesAcyclicLayer(layer: Layer) bool {
    return layer == .runtime or layer == .ir or layer == .workspace or layer == .ide;
}

fn isTestFile(rel: []const u8) bool {
    return std.mem.endsWith(u8, rel, "_test.zig") or std.mem.endsWith(u8, rel, "/test.zig");
}

/// The runtime heap object model (`object*.zig`) and `bytecode.zig` (`ClosureObject <-> Prototype`)
/// form one cohesive mutually-recursive value cluster split across files for readability.
fn isRuntimeObjectCluster(rel: []const u8) bool {
    return std.mem.eql(u8, rel, "runtime/bytecode.zig") or
        std.mem.eql(u8, rel, "runtime/object.zig") or
        std.mem.startsWith(u8, rel, "runtime/object_");
}

const VisitColor = enum { unvisited, visiting, visited };

fn checkIntraLayerCycles(
    allocator: std.mem.Allocator,
    graph: *const std.StringHashMap(std.ArrayList([]const u8)),
    stderr: *std.Io.Writer,
) !usize {
    var colors = std.StringHashMap(VisitColor).init(allocator);
    var path: std.ArrayList([]const u8) = .empty;
    var errors: usize = 0;

    var it = graph.keyIterator();
    while (it.next()) |node_ptr| {
        const node = node_ptr.*;
        if ((colors.get(node) orelse .unvisited) != .unvisited) continue;
        errors += try dfsCycle(allocator, graph, node, &colors, &path, stderr);
    }
    return errors;
}

fn dfsCycle(
    allocator: std.mem.Allocator,
    graph: *const std.StringHashMap(std.ArrayList([]const u8)),
    node: []const u8,
    colors: *std.StringHashMap(VisitColor),
    path: *std.ArrayList([]const u8),
    stderr: *std.Io.Writer,
) !usize {
    try colors.put(node, .visiting);
    try path.append(allocator, node);
    defer _ = path.pop();

    var errors: usize = 0;
    if (graph.get(node)) |neighbors| {
        for (neighbors.items) |next| {
            const color = colors.get(next) orelse .unvisited;
            if (color == .visiting) {
                try stderr.print("error: intra-layer import cycle:", .{});
                var printing = false;
                for (path.items) |step| {
                    if (std.mem.eql(u8, step, next)) printing = true;
                    if (printing) try stderr.print(" src/{s} ->", .{step});
                }
                try stderr.print(" src/{s}\n", .{next});
                errors += 1;
            } else if (color == .unvisited) {
                errors += try dfsCycle(allocator, graph, next, colors, path, stderr);
            }
        }
    }

    try colors.put(node, .visited);
    return errors;
}
