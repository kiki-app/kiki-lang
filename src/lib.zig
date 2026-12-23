//! Public API surface for embedding `kiki-lang`.

pub const source = @import("base/source.zig");
pub const path = @import("base/path.zig");
pub const syntax = @import("ir/syntax.zig");
pub const render_protocol = @import("kiki_render");
pub const presentation = @import("kiki_presentation");

/// Grammar epoch for breaking syntax changes.
pub const lang_version = syntax.lang_version;

// Primary embedder entry points.
pub const Workspace = workspace.Workspace;
pub const Artifact = workspace.Artifact;
pub const Host = runtime.scheduler.Host;
pub const MemStore = source.MemStore;
pub const FileStore = source.FileStore;

pub const workspace = @import("workspace/workspace.zig");
pub const source_edit = @import("workspace/source_edit.zig");
pub const table_mutation = @import("workspace/table_mutation.zig");
pub const files_provider = @import("workspace/files_provider.zig");

pub const output = @import("render/output.zig");
pub const face = @import("render/face.zig");
pub const layout = @import("render/layout.zig");
pub const render = @import("render/render.zig");
pub const table_text = @import("render/table_text.zig");

pub const ide = @import("ide/ide.zig");

pub const algorithm = struct {
    pub const csv = @import("base/csv.zig");
};

pub const compiler = struct {
    pub const cell = @import("compiler/cell.zig");
    pub const context = @import("compiler/context.zig");
    pub const diagnostic = @import("compiler/diagnostic.zig");
    pub const doc = @import("compiler/doc.zig");
    pub const format = @import("compiler/format.zig");
    pub const parse = @import("compiler/parse.zig");
    pub const row_text = @import("compiler/row_text.zig");
};

pub const runtime = struct {
    pub const decimal = @import("runtime/decimal.zig");
    pub const object = @import("runtime/object.zig");
    pub const RuntimeError = @import("runtime/vm.zig").RuntimeError;
    pub const scheduler = @import("runtime/scheduler.zig");
    pub const table_parse = @import("runtime/table_parse.zig");
    pub const table_view = @import("runtime/table_view.zig");
    pub const temporal = @import("runtime/temporal.zig");
    pub const type_table = @import("runtime/type_table.zig");
    pub const value_format = @import("runtime/value_format.zig");
};
