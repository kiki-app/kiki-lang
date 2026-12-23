//! Root unit and integration test manifest for `kiki-lang`.
//! Every source file with inline tests is referenced here (verified by `tool/check_layers.zig`).

const std = @import("std");

test {
    // Public module facade and standalone modules.
    _ = @import("lib.zig");
    std.testing.refAllDecls(@import("kiki_render"));
    std.testing.refAllDecls(@import("kiki_presentation"));

    // Base & algorithms.
    std.testing.refAllDecls(@import("base/csv.zig"));
    std.testing.refAllDecls(@import("base/extra.zig"));
    std.testing.refAllDecls(@import("base/interner.zig"));
    std.testing.refAllDecls(@import("base/refined.zig"));
    std.testing.refAllDecls(@import("base/diagnostic_code.zig"));
    std.testing.refAllDecls(@import("base/identifier.zig"));
    std.testing.refAllDecls(@import("base/mem_store.zig"));
    std.testing.refAllDecls(@import("base/path.zig"));
    std.testing.refAllDecls(@import("base/source.zig"));
    std.testing.refAllDecls(@import("base/symbol.zig"));
    std.testing.refAllDecls(@import("base/symbol_table.zig"));

    // Runtime.
    std.testing.refAllDecls(@import("runtime/asm.zig"));
    std.testing.refAllDecls(@import("runtime/bytecode.zig"));
    std.testing.refAllDecls(@import("runtime/decimal.zig"));
    std.testing.refAllDecls(@import("runtime/fiber_tree.zig"));
    std.testing.refAllDecls(@import("runtime/files_tables.zig"));
    std.testing.refAllDecls(@import("runtime/host_tables.zig"));
    std.testing.refAllDecls(@import("runtime/key.zig"));
    std.testing.refAllDecls(@import("runtime/native.zig"));
    std.testing.refAllDecls(@import("runtime/native_ctx.zig"));
    std.testing.refAllDecls(@import("runtime/object.zig"));
    std.testing.refAllDecls(@import("runtime/object_dict.zig"));
    std.testing.refAllDecls(@import("runtime/object_ops.zig"));
    std.testing.refAllDecls(@import("runtime/object_table.zig"));
    std.testing.refAllDecls(@import("runtime/object_test.zig"));
    std.testing.refAllDecls(@import("runtime/object_vector.zig"));
    std.testing.refAllDecls(@import("runtime/page_memory.zig"));
    std.testing.refAllDecls(@import("runtime/scheduler.zig"));
    std.testing.refAllDecls(@import("runtime/scheduler_effects.zig"));
    std.testing.refAllDecls(@import("runtime/scheduler_params.zig"));
    std.testing.refAllDecls(@import("runtime/scheduler_reads.zig"));
    std.testing.refAllDecls(@import("runtime/scheduler_tasks.zig"));
    std.testing.refAllDecls(@import("runtime/scheduler_test.zig"));
    std.testing.refAllDecls(@import("runtime/table_ops.zig"));
    std.testing.refAllDecls(@import("runtime/table_parse.zig"));
    std.testing.refAllDecls(@import("runtime/table_view.zig"));
    std.testing.refAllDecls(@import("runtime/temporal.zig"));
    std.testing.refAllDecls(@import("runtime/test.zig"));
    std.testing.refAllDecls(@import("runtime/type_abi.zig"));
    std.testing.refAllDecls(@import("runtime/type_table.zig"));
    std.testing.refAllDecls(@import("runtime/value.zig"));
    std.testing.refAllDecls(@import("runtime/value_format.zig"));
    std.testing.refAllDecls(@import("runtime/vector_ops.zig"));
    std.testing.refAllDecls(@import("runtime/view_html.zig"));
    std.testing.refAllDecls(@import("runtime/vm.zig"));
    std.testing.refAllDecls(@import("runtime/vm_batch.zig"));
    std.testing.refAllDecls(@import("runtime/vm_fiber.zig"));
    std.testing.refAllDecls(@import("runtime/vm_kernels.zig"));

    // IR.
    std.testing.refAllDecls(@import("ir/core.zig"));
    std.testing.refAllDecls(@import("ir/debug.zig"));
    std.testing.refAllDecls(@import("ir/plan.zig"));
    std.testing.refAllDecls(@import("ir/ssa.zig"));
    std.testing.refAllDecls(@import("ir/ssa_cfg.zig"));
    std.testing.refAllDecls(@import("ir/ssa_format.zig"));
    std.testing.refAllDecls(@import("ir/ssa_verify.zig"));
    std.testing.refAllDecls(@import("ir/syntax.zig"));
    std.testing.refAllDecls(@import("ir/typed.zig"));

    // Compiler.
    std.testing.refAllDecls(@import("compiler/blend.zig"));
    std.testing.refAllDecls(@import("compiler/builtin_effects.zig"));
    std.testing.refAllDecls(@import("compiler/cell.zig"));
    std.testing.refAllDecls(@import("compiler/chart.zig"));
    std.testing.refAllDecls(@import("compiler/check.zig"));
    std.testing.refAllDecls(@import("compiler/check_effect.zig"));
    std.testing.refAllDecls(@import("compiler/check_match.zig"));
    std.testing.refAllDecls(@import("compiler/check_projection.zig"));
    std.testing.refAllDecls(@import("compiler/check_query.zig"));
    std.testing.refAllDecls(@import("compiler/check_table.zig"));
    std.testing.refAllDecls(@import("compiler/check_type.zig"));
    std.testing.refAllDecls(@import("compiler/const_bake.zig"));
    std.testing.refAllDecls(@import("compiler/context.zig"));
    std.testing.refAllDecls(@import("compiler/desugar.zig"));
    std.testing.refAllDecls(@import("compiler/diagnostic.zig"));
    std.testing.refAllDecls(@import("compiler/doc.zig"));
    std.testing.refAllDecls(@import("compiler/emit.zig"));
    std.testing.refAllDecls(@import("compiler/format.zig"));
    std.testing.refAllDecls(@import("compiler/infer.zig"));
    std.testing.refAllDecls(@import("compiler/inline.zig"));
    std.testing.refAllDecls(@import("compiler/language_item.zig"));
    std.testing.refAllDecls(@import("compiler/lower.zig"));
    std.testing.refAllDecls(@import("compiler/lower_match.zig"));
    std.testing.refAllDecls(@import("compiler/lower_mono.zig"));
    std.testing.refAllDecls(@import("compiler/lower_query.zig"));
    std.testing.refAllDecls(@import("compiler/lower_table.zig"));
    std.testing.refAllDecls(@import("compiler/module.zig"));
    std.testing.refAllDecls(@import("compiler/optimize.zig"));
    std.testing.refAllDecls(@import("compiler/parse.zig"));
    std.testing.refAllDecls(@import("compiler/pipeline.zig"));
    std.testing.refAllDecls(@import("compiler/plan_lower.zig"));
    std.testing.refAllDecls(@import("compiler/plan_opt.zig"));
    std.testing.refAllDecls(@import("compiler/format_flow.zig"));
    std.testing.refAllDecls(@import("compiler/regalloc.zig"));
    std.testing.refAllDecls(@import("compiler/row_text.zig"));
    std.testing.refAllDecls(@import("compiler/scanner.zig"));
    std.testing.refAllDecls(@import("compiler/std_registry.zig"));

    // Workspace, render, and IDE.
    std.testing.refAllDecls(@import("workspace/artifact.zig"));
    std.testing.refAllDecls(@import("workspace/authoring_planner.zig"));
    std.testing.refAllDecls(@import("workspace/column_uses.zig"));
    std.testing.refAllDecls(@import("workspace/compile_job.zig"));
    std.testing.refAllDecls(@import("workspace/debug_report.zig"));
    std.testing.refAllDecls(@import("workspace/files_provider.zig"));
    std.testing.refAllDecls(@import("workspace/module_graph.zig"));
    std.testing.refAllDecls(@import("workspace/runtime_session.zig"));
    std.testing.refAllDecls(@import("workspace/source_codec.zig"));
    std.testing.refAllDecls(@import("workspace/source_edit.zig"));
    std.testing.refAllDecls(@import("workspace/table_mutation.zig"));
    std.testing.refAllDecls(@import("workspace/table_plan.zig"));
    std.testing.refAllDecls(@import("workspace/workspace.zig"));
    std.testing.refAllDecls(@import("render/face.zig"));
    std.testing.refAllDecls(@import("render/layout.zig"));
    std.testing.refAllDecls(@import("render/output.zig"));
    std.testing.refAllDecls(@import("render/render.zig"));
    std.testing.refAllDecls(@import("render/runner.zig"));
    std.testing.refAllDecls(@import("ide/form_doc.zig"));
    std.testing.refAllDecls(@import("ide/ide.zig"));
    std.testing.refAllDecls(@import("ide/ide_test.zig"));
    std.testing.refAllDecls(@import("ide/reference.zig"));

    // Integration suites.
    std.testing.refAllDecls(@import("tests/check_test.zig"));
    std.testing.refAllDecls(@import("tests/format_test.zig"));
    std.testing.refAllDecls(@import("tests/host_tasks_test.zig"));
    std.testing.refAllDecls(@import("tests/io_files_test.zig"));
    std.testing.refAllDecls(@import("tests/lower_test.zig"));
    std.testing.refAllDecls(@import("tests/query_ssa_test.zig"));
    std.testing.refAllDecls(@import("tests/render_ui_test.zig"));
    std.testing.refAllDecls(@import("tests/ssa_passes_test.zig"));
    std.testing.refAllDecls(@import("tests/table_mutation_test.zig"));
    std.testing.refAllDecls(@import("tests/workspace_host_test.zig"));
    std.testing.refAllDecls(@import("tests/workspace_incremental_test.zig"));
    std.testing.refAllDecls(@import("tests/workspace_std_test.zig"));
}
