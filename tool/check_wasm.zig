//! Compile-check entry point for `wasm32-freestanding` (`zig build check`).
//! References the main public subsystems so Zig analyzes them for freestanding wasm.

const std = @import("std");
const kiki_lang = @import("kiki_lang");

export fn _kiki_wasm_check() usize {
    var ws = kiki_lang.Workspace.initOwned(std.heap.wasm_allocator) catch return 1;
    defer ws.deinit();
    const file = ws.repo.createFile("check.ki", 0o100644) catch return 2;
    file.insert(0, "> 1 + 2") catch return 3;
    const src = file.asConst();
    var artifact = ws.update(&src) catch return 4;
    defer artifact.deinit(std.heap.wasm_allocator);
    _ = ws.run(1000) catch return 5;
    _ = kiki_lang.face.attaches("> 1 + 2", &artifact, artifact.cells.items[0]);
    _ = kiki_lang.face.reads(&artifact, artifact.cells.items[0]);
    _ = &kiki_lang.ide.analyze;
    _ = &kiki_lang.ide.Index.build;
    _ = &kiki_lang.ide.Index.hover;
    _ = &kiki_lang.render.renderDocument;
    _ = &kiki_lang.table_mutation.place;
    _ = &kiki_lang.layout.build;
    _ = &kiki_lang.ide.reference.classify;
    return artifact.cells.items.len;
}
