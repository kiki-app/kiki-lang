//! Generic template monomorphization and type substitution (`Builder` methods).

const std = @import("std");
const lower = @import("lower.zig");
const format_flow = @import("format_flow.zig");
const ssa = @import("../ir/ssa.zig");
const typed = @import("../ir/typed.zig");
const module_mod = @import("module.zig");
const source_mod = @import("../base/source.zig");

const Atom = source_mod.Atom;
const Builder = lower.Builder;
const Error = lower.Error;
const Template = lower.Template;
const SubstPair = lower.SubstPair;

pub fn instantiationPairs(self: *const Builder, node: typed.Node) ?[]const u32 {
    return node.instantiationPairs(self.typed_tree);
}

pub fn templateFor(self: *const Builder, module: module_mod.ModuleId, symbol: u32) ?Template {
    for (self.templates) |template| {
        if (template.module == module and template.symbol == symbol) return template;
    }
    return null;
}

pub fn lowerTemplateRef(self: *Builder, node_id: typed.NodeId) Error!ssa.ValueId {
    const node = self.typed_tree.node(node_id);
    const ref = node.templateRef();
    const template = self.templateFor(ref.module, ref.symbol) orelse return error.Unsupported;
    const pairs = self.instantiationPairs(node) orelse return error.Unsupported;
    return self.lowerTemplateMono(template, pairs, self.typed_tree.nodeOrigin(node_id));
}

const max_mono_depth: usize = 64;

pub fn lowerTemplateMono(self: *Builder, template: Template, raw_pairs: []const u32, origin: Atom) Error!ssa.ValueId {
    const mod_guard = lower.ModuleGuard.begin(self, template.tree, template.module);
    defer mod_guard.end(self);
    return self.lowerMono(template.module, template.symbol, template.value, raw_pairs, origin) catch |err| {
        // Anchor template lowering failures to the instantiation site in the caller's module
        // so diagnostic locations always resolve against the cell's source.
        if (err == error.Unsupported and mod_guard.old_module == self.module) {
            if (self.fail) |*f| {
                if (f.module != self.module) {
                    f.module = self.module;
                    f.origin = origin;
                }
            }
        }
        return err;
    };
}

/// Lowers a generic def at a concrete instantiation: the use site's substitution maps
/// the def's quantified vars to types (composed through any active substitution), and
/// the def's body lowers under it into a fresh child function, cached per signature.
pub fn lowerMono(
    self: *Builder,
    module: module_mod.ModuleId,
    symbol: u32,
    value_node: typed.NodeId,
    raw_pairs: []const u32,
    origin: Atom,
) Error!ssa.ValueId {
    return lowerMonoWithFormatHash(self, module, symbol, value_node, raw_pairs, 0, origin);
}

pub fn lowerMonoWithFormatHash(
    self: *Builder,
    module: module_mod.ModuleId,
    symbol: u32,
    value_node: typed.NodeId,
    raw_pairs: []const u32,
    format_hash: u64,
    origin: Atom,
) Error!ssa.ValueId {
    if (self.recursion.items.len >= max_mono_depth) {
        return self.unsupported(.cell_lowering_unsupported, origin);
    }

    var pairs: std.ArrayList(SubstPair) = .empty;
    defer pairs.deinit(self.allocator);
    var index: usize = 0;
    while (index + 1 < raw_pairs.len) : (index += 2) {
        try pairs.append(self.allocator, .{
            .index = raw_pairs[index],
            .ty = try self.substTy(@fromBackingInt(raw_pairs[index + 1])),
        });
    }

    const subst_guard = lower.SubstGuard.begin(self, pairs.items);
    defer subst_guard.end(self);

    const signature = try self.substituteType(self.typed_tree.node(value_node).ty);
    // A cached function is reusable where its captures are in scope; one lowered inside
    // another query row captured reads hoisted there, so this site lowers its own.
    var cached = self.mono_cache.items.len;
    while (cached > 0) {
        cached -= 1;
        const entry = self.mono_cache.items[cached];
        if (entry.module != module or entry.symbol != symbol or entry.ty != signature or entry.format_hash != format_hash) continue;
        if (try self.recloseAt(entry.function, signature, origin)) |closure| return closure;
    }

    const fn_target = value_node;
    const target_tag = self.typed_tree.node(fn_target).tag;
    const is_fn_def = target_tag == .@"fn" or target_tag == .multi_fn;

    const self_guard = lower.MonoSelfGuard.begin(self, if (is_fn_def)
        .{ .module = module, .symbol = symbol, .signature = signature, .function = 0 }
    else
        null);
    defer self_guard.end(self);

    const value = try self.lowerNode(value_node);
    // The cache (and its hit path above) is a function cache: a generic fn lowers to a
    // closure over a fresh child function, keyed by signature. A generic *value*: a
    // literal with an all-null column, an empty list: has no child function; it simply
    // re-lowers per instantiation, each a constant under that use's substitution.
    const codes = self.program.functions.items[self.current_function].codes.items;
    if (is_fn_def and value < codes.len) {
        const op = codes[value];
        if (op.tag == .closure) {
            try self.mono_cache.append(self.allocator, .{
                .module = module,
                .symbol = symbol,
                .ty = signature,
                .format_hash = format_hash,
                .function = @intCast(op.data),
            });
        }
    }
    return value;
}

/// Lowers a call's callee, specializing polymorphic/template/local functions when any call
/// argument carries a static value format (e.g. `ui.metric "Net" net`).
pub fn lowerCallCallee(
    self: *Builder,
    callee_id: typed.NodeId,
    args: []const typed.NodeId,
    origin: Atom,
) Error!ssa.ValueId {
    if (args.len == 0) return self.lowerNode(callee_id);
    var arg_shapes: std.ArrayList(format_flow.ShapeId) = .empty;
    defer arg_shapes.deinit(self.allocator);
    var any_format = false;
    var hasher = std.hash.Wyhash.init(0x666d74);
    for (args) |arg| {
        const res = try self.resolveNodeFormatShape(arg);
        const imported = if (res.shape != format_flow.no_shape) blk: {
            any_format = true;
            res.table.hashShape(&hasher, res.shape);
            break :blk try self.format_table.importFrom(self.allocator, res.table, res.shape);
        } else blk: {
            hasher.update(&.{0});
            break :blk format_flow.no_shape;
        };
        try arg_shapes.append(self.allocator, imported);
    }
    if (!any_format) return self.lowerNode(callee_id);
    const fmt_hash = hasher.final();

    const callee_node = self.typed_tree.node(callee_id);
    switch (callee_node.tag) {
        .template_ref => {
            const ref = callee_node.templateRef();
            const template = self.templateFor(ref.module, ref.symbol) orelse return error.Unsupported;
            const pairs = instantiationPairs(self, callee_node) orelse return error.Unsupported;
            const template_fn = template.tree.node(template.value);
            if (template_fn.tag != .@"fn") return self.lowerNode(callee_id);
            const params = template_fn.fnParams(template.tree);
            if (params.len != arg_shapes.items.len) return self.lowerNode(callee_id);
            const saved_env = self.format_env.items.len;
            defer self.format_env.shrinkRetainingCapacity(saved_env);
            for (params, arg_shapes.items) |param_sym, shape| {
                try self.format_env.append(self.allocator, .{ .symbol = param_sym, .shape = shape });
            }
            const mod_guard = lower.ModuleGuard.begin(self, template.tree, template.module);
            defer mod_guard.end(self);
            return lowerMonoWithFormatHash(self, template.module, template.symbol, template.value, pairs, fmt_hash, origin);
        },
        .@"fn" => {
            const params = callee_node.fnParams(self.typed_tree);
            if (params.len != arg_shapes.items.len) return self.lowerNode(callee_id);
            const saved_env = self.format_env.items.len;
            defer self.format_env.shrinkRetainingCapacity(saved_env);
            for (params, arg_shapes.items) |param_sym, shape| {
                try self.format_env.append(self.allocator, .{ .symbol = param_sym, .shape = shape });
            }
            return self.lowerNode(callee_id);
        },
        .name_ref => {
            const ref = callee_node.nameRef();
            if (ref.value == typed.missing_node or self.typed_tree.node(ref.value).tag != .@"fn") {
                return self.lowerNode(callee_id);
            }
            const params = self.typed_tree.node(ref.value).fnParams(self.typed_tree);
            if (params.len != arg_shapes.items.len) return self.lowerNode(callee_id);
            const pairs = instantiationPairs(self, callee_node) orelse &.{};
            const saved_env = self.format_env.items.len;
            defer self.format_env.shrinkRetainingCapacity(saved_env);
            for (params, arg_shapes.items) |param_sym, shape| {
                try self.format_env.append(self.allocator, .{ .symbol = param_sym, .shape = shape });
            }
            return lowerMonoWithFormatHash(self, self.tree_module, ref.symbol, ref.value, pairs, fmt_hash, origin);
        },
        else => return self.lowerNode(callee_id),
    }
}

/// When the function being built is the body of the generic def currently in mono_self,
/// record a recursion frame mapping the def's self-reference to this child function, so the
/// frame is live while the body lowers. Returns whether a frame was pushed (the caller pops
/// it once the body is done). Consumes mono_self so nested fns don't reclaim it.
pub fn claimRecursion(self: *Builder, child: u32) Error!bool {
    const frame = self.mono_self orelse return false;
    self.mono_self = null;
    try self.recursion.append(self.allocator, .{
        .module = frame.module,
        .symbol = frame.symbol,
        .signature = frame.signature,
        .function = child,
    });
    return true;
}

/// A closure over the already-lowered `function`, its captures read from the locals bound in
/// the current function. Null when one of them is not in scope here.
pub fn recloseAt(self: *Builder, function: u32, closure_ty: typed.TypeId, origin: Atom) Error!?ssa.ValueId {
    const symbols = self.closure_captures.get(function) orelse &.{};
    var values: std.ArrayList(u32) = .empty;
    defer values.deinit(self.allocator);
    for (symbols) |symbol| {
        const value = self.localValue(symbol) catch |err| switch (err) {
            error.Unsupported => return null,
            else => return err,
        } orelse return null;
        try values.append(self.allocator, value);
    }
    const start = try self.addExtra(values.items);
    return try self.program.addOp(self.current_function, .{
        .tag = .closure,
        .b = start,
        .c = @intCast(values.items.len),
        .data = function,
    }, origin, closure_ty);
}

pub fn recursionFor(self: *const Builder, module: module_mod.ModuleId, symbol: u32, signature: typed.TypeId) ?u32 {
    var index = self.recursion.items.len;
    while (index > 0) {
        index -= 1;
        const frame = self.recursion.items[index];
        if (frame.module == module and frame.symbol == symbol and frame.signature == signature) return frame.function;
    }
    return null;
}

pub fn defIsGeneric(self: *const Builder, symbol: u32) bool {
    for (self.checked_defs) |def| {
        if (def.symbol == symbol) return self.types.hasMonoTypeVar(def.ty);
    }
    return false;
}

pub fn typeHasVar(self: *const Builder, ty: typed.TypeId) bool {
    return self.types.hasMonoTypeVar(ty);
}

/// Applies the active monomorphization substitution to `ty`, returning `ty` unchanged when
/// no substitution is active.
pub fn substTy(self: *Builder, ty: typed.TypeId) Error!typed.TypeId {
    if (self.subst == null) return ty;
    return self.substituteType(ty);
}

/// Maps quantified vars through the active instantiation via `type_table.Table.substituteTypePairs`.
pub fn substituteType(self: *Builder, ty: typed.TypeId) Error!typed.TypeId {
    const pairs = self.subst orelse return ty;
    return self.types.substituteTypePairs(ty, pairs);
}
