//! Tests for stdlib lazy loading, native signatures, and doc lookup.

const std = @import("std");
const value_format = @import("../runtime/value_format.zig");
const check = @import("../compiler/check.zig");
const lower = @import("../compiler/lower.zig");
const cell_mod = @import("../compiler/cell.zig");
const native = @import("../runtime/native.zig");
const obj_mod = @import("../runtime/object.zig");
const std_registry = @import("../compiler/std_registry.zig");
const workspace_mod = @import("../workspace/workspace.zig");
const helpers = @import("helpers.zig");

const Workspace = workspace_mod.Workspace;
const CellStatus = workspace_mod.CellStatus;
const std_modules = workspace_mod.std_modules;
const stdModuleSource = workspace_mod.stdModuleSource;
const stdNativeSignatureForEntry = workspace_mod.stdNativeSignatureForEntry;
const addTestSource = helpers.addTestSource;
const updateAndRun = helpers.updateAndRun;
const hasDiagnostic = helpers.hasDiagnostic;

test "docFor reads the prose paragraph immediately above a def" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(
        &workspace,
        "# Math\nGeneral notes about the section.\n\nAdds one to its argument.\n> inc = fn x -> x + 1\n",
    );
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var doc = (try workspace.docFor(&artifact, &source, std.testing.allocator, "inc")).?;
    defer doc.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("Adds one to its argument.", doc.summary);
    try std.testing.expect(doc.origin == .def);
}

test "docFor uses only the last prose paragraph before a def" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(
        &workspace,
        "Returns x + 1.\n\nPreserves integer type.\nWorks in pipelines.\n> inc = fn x -> x + 1\n",
    );
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var doc = (try workspace.docFor(&artifact, &source, std.testing.allocator, "inc")).?;
    defer doc.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("Preserves integer type.", doc.summary);
    try std.testing.expectEqualStrings("Works in pipelines.", doc.body);
}

test "docFor ignores a heading sitting directly above a def" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "## Helpers\n> inc = fn x -> x + 1\n");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expect((try workspace.docFor(&artifact, &source, std.testing.allocator, "inc")) == null);
}

test "docFor reads docs from imported user modules" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const a = try workspace.repo.createFile("a.ki", 0o100644);
    try a.insert(0,
        \\Adds one across modules.
        \\More detail.
        \\> export inc = fn :int x -> x + 1
    );
    const b = try workspace.repo.createFile("b.ki", 0o100644);
    try b.insert(0, "> a = import \"a\"\n> a.inc 41\n");
    const source = b.asConst();

    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var doc = (try workspace.docFor(&artifact, &source, std.testing.allocator, "inc")).?;
    defer doc.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Adds one across modules.", doc.summary);
    try std.testing.expectEqualStrings("More detail.", doc.body);
}

test "prose written in an imported module keeps its words" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const a = try workspace.repo.createFile("a.ki", 0o100644);
    try a.insert(0,
        \\> export footer = ~
        \\  Thank you,
        \\  The office
        \\
        \\> export letter = fn who -> ~
        \\  Dear \(who),
        \\
        \\  Welcome.
        \\
        \\  \(footer)
        \\
    );
    const b = try workspace.repo.createFile("b.ki", 0o100644);
    try b.insert(0, "> a = import \"a\"\n> show (a.letter \"Ann\")\n");
    const source = b.asConst();

    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    const bits = workspace.cellValue(artifact.cells.items[1].id).?;
    try std.testing.expectEqualStrings(
        "Dear Ann,\n\nWelcome.\n\nThank you,\nThe office",
        obj_mod.ptrFromInt(*obj_mod.StringObject, bits).asSlice(),
    );
}

test "every native signature parses into a scheme that renders back to its text" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    // Rendering each interned scheme must round-trip to the native's effective type text: source
    // declarations for source-owned std rows, registry fallback for bootstrap/internal rows.
    for (native.entries, 0..) |entry, id| {
        var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer buf.deinit();
        try workspace.types.format(workspace.native_schemes[id], &buf.writer);
        const signature = stdNativeSignatureForEntry(&workspace.modules.registry, entry) orelse entry.signature;
        const expected = try std.testing.allocator.print(":{s}", .{signature});
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, buf.written());
    }
}

test "source-owned std native declarations resolve by implementation key" {
    var registry = try std_registry.Registry.init(std.testing.allocator, &.{});
    defer registry.deinit();
    for (registry.modules.items) |module| {
        for (module.exports) |item| {
            if (item.signature.len == 0) continue;
            const key = try std.testing.allocator.print("std/{s}.{s}", .{ module.alias, item.name });
            defer std.testing.allocator.free(key);
            try std.testing.expect(native.lookupKey(key) != null);
        }
    }
}

test "ordinary source native declarations resolve by backend short name" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> export year = :(fn date -> int) native
        \\> year 2025-06-18
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(cell_mod.CellStatus.ok, artifact.cells.items[0].status);
    try std.testing.expectEqual(@as(?u64, 2025), workspace.cellValue(artifact.cells.items[1].id));
}

test "directly opened std sources resolve natives by canonical module key" {
    const cases = [_]struct {
        path: []const u8,
        alias: []const u8,
    }{
        .{ .path = "std/date.ki", .alias = "date" },
        .{ .path = "std/time.ki", .alias = "time" },
        .{ .path = "std/format.ki", .alias = "format" },
    };

    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    for (cases) |case| {
        const file = try workspace.repo.createFile(case.path, 0o100644);
        try file.insert(0, stdModuleSource(case.alias).?);
        const source = file.asConst();
        var artifact = try updateAndRun(&workspace, &source);
        defer artifact.deinit(std.testing.allocator);

        try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
        try std.testing.expectEqual(@as(usize, 0), artifact.lower.?.diagnostics.items.len);
        const module = workspace.modules.std_module_files.get(file.id);
        try std.testing.expect(module != null);
        try std.testing.expectEqualStrings(case.alias, workspace.symbols.name(module.?));
    }
}

test "ordinary files cannot claim canonical std native keys" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> export parse = :(fn string -> date !parse-error) native
    );
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expect(hasDiagnostic(&artifact, .unknown_name));
}

test "every native is source-owned or internal" {
    for (native.entries) |entry| {
        if (std.mem.startsWith(u8, entry.key, "std/")) {
            for (entry.aliases) |alias| {
                try std.testing.expect(std.mem.startsWith(u8, alias, "std/"));
            }
        } else {
            try std.testing.expect(std.mem.startsWith(u8, entry.short_name, "__"));
        }
    }
}

test "source-owned std native signatures live in std source" {
    var registry = try std_registry.Registry.init(std.testing.allocator, &.{});
    defer registry.deinit();
    for (native.entries) |entry| {
        if (stdNativeSignatureForEntry(&registry, entry)) |signature| {
            try std.testing.expect(signature.len > 0);
            try std.testing.expectEqualStrings("", entry.signature);
        } else {
            try std.testing.expect(entry.signature.len > 0);
        }
    }
}

test "embedded std export lookup is derived from std source declarations" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();
    for (std_modules) |module| {
        const exports = workspace.modules.registry.module(module.alias) orelse return error.BadStdExportDeclaration;
        // A module of compiler-owned verbs (files) is documentation-only: no source exports.
        if (!std.mem.eql(u8, module.alias, "files")) try std.testing.expect(exports.exports.len > 0);
        for (exports.exports) |item| {
            const found = workspace.modules.stdModuleSpecByExport(item.name) orelse return error.BadStdExportDeclaration;
            try std.testing.expect(workspace.modules.registry.hasExport(found.alias, item.name));
        }
    }
    try std.testing.expect(workspace.modules.stdModuleSpecByExport("not-a-std-export") == null);
}

test "docFor reads prelude source docs for prelude natives" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> 1 + 1\n");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var doc = (try workspace.docFor(&artifact, &source, std.testing.allocator, "length")).?;
    defer doc.deinit(std.testing.allocator);

    try std.testing.expect(doc.origin == .def);
    try std.testing.expectEqualStrings(
        "Return the length of a sequence (Unicode code points in a string, elements in a list, or rows in a table).",
        doc.summary,
    );
    try std.testing.expectEqual(@as(usize, 0), workspace.modules.stdModuleLoadCount());
}

test "docFor lazily reads source-owned std docs" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> 1 + 1\n");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), workspace.modules.stdModuleLoadCount());

    var doc = (try workspace.docFor(&artifact, &source, std.testing.allocator, "trim")).?;
    defer doc.deinit(std.testing.allocator);

    try std.testing.expect(doc.origin == .def);
    try std.testing.expect(doc.location != null);
    try std.testing.expectEqualStrings("Remove leading and trailing whitespace.", doc.summary);
    try std.testing.expectEqual(@as(usize, 1), workspace.modules.stdModuleLoadCount());
    try std.testing.expect(workspace.stdModuleLoaded("string"));
    try std.testing.expect(!workspace.stdModuleLoaded("math"));
}

test "docFor reads loaded source-owned std module docs" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> string.trim \" hi \"\n");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    var doc = (try workspace.docFor(&artifact, &source, std.testing.allocator, "trim")).?;
    defer doc.deinit(std.testing.allocator);

    try std.testing.expect(doc.origin == .def);
    try std.testing.expect(doc.location != null);
    try std.testing.expectEqualStrings("Remove leading and trailing whitespace.", doc.summary);
    try std.testing.expectEqual(@as(usize, 1), workspace.modules.stdModuleLoadCount());
    try std.testing.expect(workspace.stdModuleLoaded("string"));
    try std.testing.expect(!workspace.stdModuleLoaded("math"));
}

test "workspace init does not load std modules" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    try std.testing.expectEqual(@as(usize, 0), workspace.modules.stdModuleLoadCount());
    try std.testing.expect(!workspace.stdModuleLoaded("string"));
    try std.testing.expect(!workspace.stdModuleLoaded("math"));
}

test "workspace loads tiny prelude without loading qualified std modules" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> length [1 2 3]\n> show 42");
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 0), workspace.modules.stdModuleLoadCount());
    try std.testing.expectEqual(@as(?u64, 3), workspace.cellValue(artifact.cells.items[0].id));

    var doc = (try workspace.docFor(&artifact, &source, std.testing.allocator, "show")).?;
    defer doc.deinit(std.testing.allocator);
    try std.testing.expect(doc.origin == .def);
    try std.testing.expectEqualStrings("Render any value to its string form.", doc.summary);
}

test "workspace none std load policy keeps std source disabled" {
    var workspace = try Workspace.initOwnedWithOptions(std.testing.allocator, .{ .std_load_policy = .none });
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> string.trim \" hi \"\n> s = import \"std/string\"");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), workspace.modules.stdModuleLoadCount());
    try std.testing.expect(hasDiagnostic(&artifact, .unknown_name));
    try std.testing.expect(hasDiagnostic(&artifact, .unresolved_import));
}

test "workspace all_std load policy compiles every std module by request" {
    var workspace = try Workspace.initOwnedWithOptions(std.testing.allocator, .{ .std_load_policy = .all_std });
    defer workspace.deinit();

    try std.testing.expectEqual(@as(usize, std_modules.len), workspace.modules.stdModuleLoadCount());
    try std.testing.expectEqual(@as(usize, std_modules.len), workspace.modules.std_module_views.items.len);
    for (std_modules) |module| {
        try std.testing.expect(workspace.stdModuleLoaded(module.alias));
    }
}

test "workspace resolves host-supplied std modules like built-ins" {
    const host_source =
        \\# std/testhost
        \\
        \\Doubles a number.
        \\> export double = fn x -> x * 2
        \\
    ;
    var workspace = try Workspace.initOwnedWithOptions(std.testing.allocator, .{
        .host_modules = &.{.{ .path = "std/testhost", .alias = "testhost", .source = host_source }},
    });
    defer workspace.deinit();

    var ambient_std: usize = 0;
    for (std_modules) |m| {
        if (m.ambient) ambient_std += 1;
    }
    try std.testing.expectEqual(ambient_std + 1, workspace.modules.std_alias_views.items.len);
    try std.testing.expectEqual(@as(usize, 0), workspace.modules.stdModuleLoadCount());

    const source = try addTestSource(&workspace, "> testhost.double 21\n");
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(?u64, 42), workspace.cellValue(artifact.cells.items[0].id));
    try std.testing.expect(workspace.stdModuleLoaded("testhost"));
    try std.testing.expect(!workspace.stdModuleLoaded("math"));
}

test "a non-ambient host module resolves only through an explicit import" {
    const host_source =
        \\# std/testhost
        \\
        \\Doubles a number.
        \\> export double = fn x -> x * 2
        \\
    ;
    var workspace = try Workspace.initOwnedWithOptions(std.testing.allocator, .{
        .host_modules = &.{.{ .path = "std/testhost", .alias = "testhost", .source = host_source, .ambient = false }},
    });
    defer workspace.deinit();

    var ambient_std: usize = 0;
    for (std_modules) |m| {
        if (m.ambient) ambient_std += 1;
    }
    try std.testing.expectEqual(ambient_std, workspace.modules.std_alias_views.items.len);

    const bare = try addTestSource(&workspace, "> testhost.double 21\n");
    var bare_artifact = try workspace.compileSource(&bare);
    defer bare_artifact.deinit(std.testing.allocator);
    try std.testing.expect(hasDiagnostic(&bare_artifact, .unknown_name));
    try std.testing.expect(!workspace.stdModuleLoaded("testhost"));

    const imported = try addTestSource(&workspace, "> t = import \"std/testhost\"\n> t.double 21\n");
    var artifact = try updateAndRun(&workspace, &imported);
    defer artifact.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(?u64, 42), workspace.cellValue(artifact.cells.items[1].id));
}

test "workspace all_std load policy includes host-supplied modules" {
    const host_source =
        \\# std/testhost
        \\
        \\The answer.
        \\> export answer = 42
        \\
    ;
    var workspace = try Workspace.initOwnedWithOptions(std.testing.allocator, .{
        .std_load_policy = .all_std,
        .host_modules = &.{.{ .path = "std/testhost", .alias = "testhost", .source = host_source }},
    });
    defer workspace.deinit();

    try std.testing.expectEqual(std_modules.len + 1, workspace.modules.stdModuleLoadCount());
    try std.testing.expect(workspace.stdModuleLoaded("testhost"));
}

test "workspace resolves implicit string std module lazily" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> string.trim \" hi \"");
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), workspace.modules.stdModuleLoadCount());
    try std.testing.expect(workspace.stdModuleLoaded("string"));
    try std.testing.expect(!workspace.stdModuleLoaded("list"));
    const bits = workspace.cellValue(artifact.cells.items[0].id).?;
    var buf: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try value_format.formatValue(&workspace.types, .string, bits, .utc, &writer);
    try std.testing.expectEqualStrings("\"hi\"", writer.buffered());
}

test "workspace resolves only promoted std exports as bare globals" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> trim \" hi \"\n> range 0 3");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expect(hasDiagnostic(&artifact, .unknown_name));
    try std.testing.expectEqual(@as(usize, 1), workspace.modules.stdModuleLoadCount());
    try std.testing.expect(workspace.stdModuleLoaded("list"));
    try std.testing.expect(!workspace.stdModuleLoaded("string"));
}

test "workspace imports source-owned std string natives lazily" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> s = import "std/string"
        \\> s.trim " hi "
        \\> string.is-blank "   "
        \\> s.is-non-blank " hi "
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 0), artifact.lower.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 1), workspace.modules.stdModuleLoadCount());
    const bits = workspace.cellValue(artifact.cells.items[1].id).?;
    var buf: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try value_format.formatValue(&workspace.types, .string, bits, .utc, &writer);
    try std.testing.expectEqualStrings("\"hi\"", writer.buffered());
    try std.testing.expectEqual(@as(?u64, 1), workspace.cellValue(artifact.cells.items[2].id));
    try std.testing.expectEqual(@as(?u64, 1), workspace.cellValue(artifact.cells.items[3].id));
}

test "workspace resolves effectful Kiki-authored std io helpers lazily" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const data = try workspace.repo.createFile("test/data/hello.txt", 0o100644);
    try data.insert(0, "hello");

    const source = try addTestSource(&workspace,
        \\> type-of (fn path -> io.read-file path)
        \\> io.read-text "test/data/hello.txt"
        \\> main = fn -> io.read-text "test/data/hello.txt"
        \\> type-of (fn name -> io.env name)
        \\> type-of (fn -> io.host "list-repos" "")
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 0), artifact.lower.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 1), workspace.modules.stdModuleLoadCount());

    try std.testing.expect(workspace.cellValue(artifact.cells.items[0].id) != null);
    const bits = workspace.cellValue(artifact.cells.items[1].id).?;
    var buf: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try value_format.formatValue(&workspace.types, .string, bits, .utc, &writer);
    try std.testing.expectEqualStrings("\"hello\"", writer.buffered());
    try std.testing.expect(workspace.cellValue(artifact.cells.items[2].id) != null);
    try std.testing.expect(workspace.cellValue(artifact.cells.items[3].id) != null);
    try std.testing.expect(workspace.cellValue(artifact.cells.items[4].id) != null);
}

test "workspace resolves source-owned std math natives and helpers lazily" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> math.abs (0 - 5)\n> math.clamp 15 0 10\n> m = import \"std/math\"\n> m.gcd 12 18\n> m.clamp (0 - 5) 0 10");
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 0), artifact.lower.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 1), workspace.modules.stdModuleLoadCount());
    try std.testing.expectEqual(@as(?u64, 5), workspace.cellValue(artifact.cells.items[0].id));
    try std.testing.expectEqual(@as(?u64, 10), workspace.cellValue(artifact.cells.items[1].id));
    try std.testing.expectEqual(@as(?u64, 6), workspace.cellValue(artifact.cells.items[3].id));
    try std.testing.expectEqual(@as(?u64, 0), workspace.cellValue(artifact.cells.items[4].id));
}

test "workspace resolves source-owned std list natives lazily" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> length [1 2 3]
        \\> list.is-empty []
        \\> list.is-non-empty [1]
        \\> l = import "std/list"
        \\> length (l.range 1 5)
        \\> l.is-empty (l.range 2 2)
        \\> l.singleton "hi"
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 0), artifact.lower.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 1), workspace.modules.stdModuleLoadCount());
    try std.testing.expectEqual(@as(?u64, 3), workspace.cellValue(artifact.cells.items[0].id));
    try std.testing.expectEqual(@as(?u64, 1), workspace.cellValue(artifact.cells.items[1].id));
    try std.testing.expectEqual(@as(?u64, 1), workspace.cellValue(artifact.cells.items[2].id));
    try std.testing.expectEqual(@as(?u64, 4), workspace.cellValue(artifact.cells.items[4].id));
    try std.testing.expectEqual(@as(?u64, 1), workspace.cellValue(artifact.cells.items[5].id));
    const singleton_bits = workspace.cellValue(artifact.cells.items[6].id).?;
    var singleton_buf: [32]u8 = undefined;
    var singleton_writer: std.Io.Writer = .fixed(&singleton_buf);
    try value_format.formatValue(&workspace.types, artifact.cells.items[6].ty, singleton_bits, .utc, &singleton_writer);
    try std.testing.expectEqualStrings("[\"hi\"]", singleton_writer.buffered());

    var doc = (try workspace.docFor(&artifact, &source, std.testing.allocator, "range")).?;
    defer doc.deinit(std.testing.allocator);
    try std.testing.expect(doc.origin == .def);
    try std.testing.expectEqualStrings("Return ascending integers from `a` (inclusive) to `b` (exclusive).", doc.summary);
}

test "workspace resolves Kiki-authored std option templates lazily" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> option.is-null (:int? null)
        \\> option.is-present (:int? 5)
        \\> o = import "std/option"
        \\> o.default (:int? null) 7
        \\> o.default (:string? "ok") "fallback"
        \\> option.coalesce (:int? null) (:int? 9)
        \\> o.coalesce (:string? "ok") (:string? "fallback")
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 0), artifact.lower.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 1), workspace.modules.stdModuleLoadCount());
    try std.testing.expectEqual(@as(?u64, 1), workspace.cellValue(artifact.cells.items[0].id));
    try std.testing.expectEqual(@as(?u64, 1), workspace.cellValue(artifact.cells.items[1].id));
    try std.testing.expectEqual(@as(?u64, 7), workspace.cellValue(artifact.cells.items[3].id));

    const bits = workspace.cellValue(artifact.cells.items[4].id).?;
    var buf: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try value_format.formatValue(&workspace.types, .string, bits, .utc, &writer);
    try std.testing.expectEqualStrings("\"ok\"", writer.buffered());

    const coalesced_int_bits = workspace.cellValue(artifact.cells.items[5].id).?;
    var coalesced_int_buf: [32]u8 = undefined;
    var coalesced_int_writer: std.Io.Writer = .fixed(&coalesced_int_buf);
    try value_format.formatValue(&workspace.types, artifact.cells.items[5].ty, coalesced_int_bits, .utc, &coalesced_int_writer);
    try std.testing.expectEqualStrings("9", coalesced_int_writer.buffered());

    const coalesced_bits = workspace.cellValue(artifact.cells.items[6].id).?;
    var coalesced_buf: [32]u8 = undefined;
    var coalesced_writer: std.Io.Writer = .fixed(&coalesced_buf);
    try value_format.formatValue(&workspace.types, artifact.cells.items[6].ty, coalesced_bits, .utc, &coalesced_writer);
    try std.testing.expectEqualStrings("\"ok\"", coalesced_writer.buffered());

    var doc = (try workspace.docFor(&artifact, &source, std.testing.allocator, "default")).?;
    defer doc.deinit(std.testing.allocator);
    try std.testing.expect(doc.origin == .def);
    try std.testing.expectEqualStrings("Return the optional's value, or `fallback` when it is `null`.", doc.summary);
}

test "workspace resolves source-owned std date natives lazily" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> date.year 2025-06-18\n> d = import \"std/date\"\n> d.weekday 2025-06-18");
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 1), workspace.modules.stdModuleLoadCount());
    try std.testing.expectEqual(@as(?u64, 2025), workspace.cellValue(artifact.cells.items[0].id));
    try std.testing.expectEqual(@as(?u64, 2), workspace.cellValue(artifact.cells.items[2].id));
}

test "workspace resolves source-owned std parse natives by implementation key" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> parse.time \"23:59:59\"\n> p = import \"std/parse\"\n> p.duration \"90m\"");
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 1), workspace.modules.stdModuleLoadCount());

    const time_bits = workspace.cellValue(artifact.cells.items[0].id).?;
    var time_buf: [32]u8 = undefined;
    var time_writer: std.Io.Writer = .fixed(&time_buf);
    try value_format.formatValue(&workspace.types, .time, time_bits, .utc, &time_writer);
    try std.testing.expectEqualStrings("23:59:59", time_writer.buffered());

    const duration_bits = workspace.cellValue(artifact.cells.items[2].id).?;
    var duration_buf: [32]u8 = undefined;
    var duration_writer: std.Io.Writer = .fixed(&duration_buf);
    try value_format.formatValue(&workspace.types, .duration, duration_bits, .utc, &duration_writer);
    try std.testing.expectEqualStrings("1h30m", duration_writer.buffered());

    var doc = (try workspace.docFor(&artifact, &source, std.testing.allocator, "time")).?;
    defer doc.deinit(std.testing.allocator);
    try std.testing.expect(doc.origin == .def);
    try std.testing.expectEqualStrings("Parse a clock time.", doc.summary);
}

test "workspace resolves source-owned std io and table natives lazily" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> io.size (io.encode "hi")
        \\> i = import "std/io"
        \\> i.decode (io.encode "ok")
        \\> roster = |Name Age| Alice 30 Bob 25
        \\> table.to-csv roster
        \\> t = import "std/table"
        \\> t.to-csv roster
        \\> type-of (io.write-table "out.csv" roster)
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 2), workspace.modules.stdModuleLoadCount());
    try std.testing.expect(workspace.stdModuleLoaded("io"));
    try std.testing.expect(workspace.stdModuleLoaded("table"));
    try std.testing.expect(!workspace.stdModuleLoaded("string"));
    try std.testing.expectEqual(@as(?u64, 2), workspace.cellValue(artifact.cells.items[0].id));
    try std.testing.expect(workspace.cellValue(artifact.cells.items[7].id) != null);
    const bits = workspace.cellValue(artifact.cells.items[2].id).?;
    var buf: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try value_format.formatValue(&workspace.types, .string, bits, .utc, &writer);
    try std.testing.expectEqualStrings("\"ok\"", writer.buffered());
}

test "workspace resolves source-owned std prose natives lazily" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace,
        \\> type-of (ui.bold ~ loud) => :view
        \\> p = import "std/ui"
        \\> type-of (p.link "https://example.com" ~ site) => :view
    );
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(usize, 1), workspace.modules.stdModuleLoadCount());

    var doc = (try workspace.docFor(&artifact, &source, std.testing.allocator, "bold")).?;
    defer doc.deinit(std.testing.allocator);
    try std.testing.expect(doc.origin == .def);
    try std.testing.expectEqualStrings(
        "Mark a view as bold.",
        doc.summary,
    );
}

test "workspace resolves prose verbs unqualified through the open module" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> image (:url \"foo/aa.jpg\") ~ caption");
    var artifact = try workspace.compileSource(&source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expect(!hasDiagnostic(&artifact, .unknown_name));
    try std.testing.expectEqual(@as(usize, 1), workspace.modules.stdModuleLoadCount());
    try std.testing.expect(workspace.stdModuleLoaded("ui"));
}

test "workspace leaves a local binding to shadow an open prose verb" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> bold = 3\n> bold + 1");
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), artifact.check.?.diagnostics.items.len);
    try std.testing.expectEqual(@as(?u64, 4), workspace.cellValue(artifact.cells.items[1].id));
}

test "workspace local binding shadows implicit std module alias" {
    var workspace = try Workspace.initOwned(std.testing.allocator);
    defer workspace.deinit();

    const source = try addTestSource(&workspace, "> string = {trim = \"local\"}\n> string.trim");
    var artifact = try updateAndRun(&workspace, &source);
    defer artifact.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), workspace.modules.stdModuleLoadCount());
    const bits = workspace.cellValue(artifact.cells.items[1].id).?;
    var buf: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try value_format.formatValue(&workspace.types, .string, bits, .utc, &writer);
    try std.testing.expectEqualStrings("\"local\"", writer.buffered());
}
