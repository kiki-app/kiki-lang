//! Projections: a record body under a row scope (select, group, table columns), buttons and
//! links in fields, and column presentation. These are methods of the checker's `Builder`.

const std = @import("std");
const check_query = @import("check_query.zig");
const check = @import("check.zig");

const Builder = check.Builder;
const validCurrencyCode = check.validCurrencyCode;
const decimal_mod = @import("../runtime/decimal.zig");
const presentation_mod = @import("kiki_presentation");
const symbol_table = @import("../base/symbol_table.zig");
const Error = check.Error;
const Atom = check.Atom;
const ProjectionMode = Builder.ProjectionMode;
const native = @import("../runtime/native.zig");
const value_format = @import("../runtime/value_format.zig");
const typed = @import("../ir/typed.zig");
const infer = @import("infer.zig");
const core = @import("../ir/core.zig");

pub fn checkProjection(self: *Builder, node_id: core.NodeId, mode: ProjectionMode) Error!typed.NodeId {
    const node = self.core_tree.node(node_id);
    if (node.tag != .record) return self.checkNode(node_id);
    return checkRecordFields(self, node_id, mode);
}

/// Seeds a projection with every column of the row scope, as picks, so `extend` can replace
/// or add to them and `select -Name` can drop from them. Null when the row is open: its
/// columns are not known here, so there is nothing to begin with.
pub fn seedRowColumns(
    self: *Builder,
    fields: *std.ArrayList(infer.FieldRef),
    children: *std.ArrayList(typed.NodeId),
    origin: Atom,
) Error!bool {
    const scope = self.lexical.row_scopes.items[self.lexical.row_scopes.items.len - 1];
    var row_fields: std.ArrayList(infer.FieldRef) = .empty;
    defer row_fields.deinit(self.allocator);
    const tail = (try self.engine.collectRow(scope.row, &row_fields)) orelse return false;
    if (tail == .open) return false;
    for (row_fields.items) |row_field| {
        const symbol = try self.symbols.intern(self.types.name(row_field.name));
        const column = try check_query.checkColumn(self, scope, symbol, origin);
        if (self.isErrorNode(column)) return false;
        check_query.markPick(self, column);
        try fields.append(self.allocator, .{ .name = row_field.name, .ref = self.refOf(column) });
        try children.append(self.allocator, column);
    }
    return true;
}

/// `select -A -B`: the row's columns except those named. Every field must be a drop.
fn checkDropProjection(self: *Builder, rec: core.Node.Record, origin: Atom) Error!typed.NodeId {
    var fields: std.ArrayList(infer.FieldRef) = .empty;
    defer fields.deinit(self.allocator);
    var children: std.ArrayList(typed.NodeId) = .empty;
    defer children.deinit(self.allocator);
    if (!try seedRowColumns(self, &fields, &children, origin)) {
        try self.addDiagnostic(.projection_open_row, origin);
        return self.errorNode(origin);
    }
    var blocked = false;
    for (0..rec.count()) |i| {
        const field = rec.get(i);
        if (field.value == core.missing_node or self.core_tree.node(field.value).tag != .column_drop) {
            try self.addDiagnostic(.select_drop_mixed, origin);
            blocked = true;
            continue;
        }
        const name_id = try self.types.internName(self.symbols.name(field.symbol));
        const index = for (fields.items, 0..) |existing, index| {
            if (existing.name == name_id) break index;
        } else {
            try self.addDiagnosticFull(.unknown_field, self.core_tree.nodeOrigin(field.value), .{ .symbol = field.symbol }, null);
            blocked = true;
            continue;
        };
        _ = fields.orderedRemove(index);
        _ = children.orderedRemove(index);
    }
    if (blocked) return self.errorNode(origin);
    if (fields.items.len == 0) {
        try self.addDiagnostic(.select_needs_column, origin);
        return self.errorNode(origin);
    }
    return self.addTypedRecord(children.items, fields.items, origin, try self.engine.recordOf(fields.items));
}

pub fn checkRecordFields(self: *Builder, node_id: core.NodeId, mode: ProjectionMode) Error!typed.NodeId {
    return checkRecordFieldsWithExpected(self, node_id, mode, null);
}

pub fn checkRecordFieldsWithExpected(
    self: *Builder,
    node_id: core.NodeId,
    mode: ProjectionMode,
    expected_row: ?infer.Ref,
) Error!typed.NodeId {
    const node = self.core_tree.node(node_id);
    const origin = self.core_tree.nodeOrigin(node_id);
    if (node.rowTail() != core.missing_node) {
        try self.addDiagnostic(.invalid_row_tail, origin);
        return self.errorNode(origin);
    }
    const rec = node.record(self.core_tree);
    const is_select = mode == .select or mode == .record_select or mode == .view_table;
    const is_extend = mode == .extend or mode == .record_extend;
    const is_table_projection = mode == .select or mode == .extend or mode == .view_table;
    const projection = mode != .record;
    if (is_select and rec.count() > 0 and rec.get(0).value != core.missing_node and
        self.core_tree.node(rec.get(0).value).tag == .column_drop)
    {
        return checkDropProjection(self, rec, origin);
    }
    var expected_fields: std.ArrayList(infer.FieldRef) = .empty;
    defer expected_fields.deinit(self.allocator);
    if (expected_row) |row_ref| {
        if (!projection) {
            _ = try self.engine.collectRowOf(.record, row_ref, &expected_fields);
        }
    }
    var fields: std.ArrayList(infer.FieldRef) = .empty;
    defer fields.deinit(self.allocator);
    var children: std.ArrayList(typed.NodeId) = .empty;
    defer children.deinit(self.allocator);
    // extend begins with the row: every column as a pick, which a spec field may replace in
    // place; a name the row lacks is appended.
    var seeded: usize = 0;
    if (is_extend) {
        if (!try seedRowColumns(self, &fields, &children, origin)) {
            try self.addDiagnostic(.projection_open_row, origin);
            return self.errorNode(origin);
        }
        seeded = fields.items.len;
    }
    var replaced_seeded = try self.allocator.alloc(bool, seeded);
    defer self.allocator.free(replaced_seeded);
    @memset(replaced_seeded, false);
    // A projection field binds its name for the rest of the projection, so a later field
    // reads the projected value: bindings win over columns, as everywhere else. Each
    // field becomes a scope binding and its record slot a name_ref to it.
    var bindings: std.ArrayList(typed.NodeId) = .empty;
    defer bindings.deinit(self.allocator);
    const scope_base = self.lexical.locals.items.len;
    defer self.lexical.locals.shrinkRetainingCapacity(scope_base);

    var blocked = false;
    for (0..rec.count()) |i| {
        const field = rec.get(i);
        const symbol = field.symbol;
        const field_origin = if (field.value == core.missing_node) origin else self.core_tree.nodeOrigin(field.value);
        if (field.value != core.missing_node and self.core_tree.node(field.value).tag == .column_drop) {
            try self.addDiagnostic(if (is_select) .select_drop_mixed else .drop_outside_select, field_origin);
            blocked = true;
            continue;
        }
        const pun = self.core_tree.isPun(field.value);
        if (is_extend and pun) {
            try self.addDiagnosticFull(.extend_bare_column, origin, .{ .symbol = symbol }, null);
            blocked = true;
            continue;
        }
        const seeded_expr = field.value != core.missing_node and self.core_tree.node(field.value).tag == .column_seed;
        const raw_value = if (seeded_expr) self.core_tree.node(field.value).a else field.value;
        const name_id = if (symbol == 0) 0 else try self.types.internName(self.symbols.name(symbol));
        if (seeded_expr and self.lexical.row_scopes.items.len > 0) {
            const scope = self.lexical.row_scopes.items[self.lexical.row_scopes.items.len - 1];
            const projected_earlier = for (self.lexical.locals.items[scope_base..]) |local| {
                if (local.symbol == symbol) break true;
            } else false;
            if (!projected_earlier) {
                const outer_binding = self.localRef(symbol) != null or self.resolver.bindings.get(symbol) != null;
                if (outer_binding) {
                    try self.addDiagnosticFull(.unknown_field, field_origin, .{ .symbol = symbol }, null);
                    blocked = true;
                    continue;
                }
                if ((try self.rowFieldType(scope.row, name_id, symbol, field_origin)) == null) {
                    blocked = true;
                    continue;
                }
            }
        }
        const field_expected: ?infer.Ref = if (!projection and !pun and expected_fields.items.len > 0) blk: {
            if (name_id != 0) {
                for (expected_fields.items) |ef| {
                    if (ef.name == name_id) break :blk ef.ref;
                }
            } else if (i < expected_fields.items.len and expected_fields.items[i].name == 0) {
                break :blk expected_fields.items[i].ref;
            }
            break :blk null;
        } else null;
        // A pun field reads the binding of the same name; in a projection, a column's pun is
        // a pick.
        var value = if (pun) pick: {
            const read = try self.checkName(symbol, field_origin);
            if (projection) check_query.markPick(self, read);
            break :pick read;
        } else if (is_table_projection)
            try checkProjectionDataValue(self, raw_value)
        else if (field_expected) |exp_ref|
            try self.checkWithExpected(raw_value, exp_ref)
        else
            try self.checkNode(raw_value);
        if (projection and symbol != 0 and !pun and !self.isErrorNode(value)) bind: {
            // Only data-shaped computed fields bind: a pun already reads the column, and a
            // `:view` column in `view.table` is display output rather than data for later columns.
            // A direct presentation binds its logical operand, so later fields read the
            // undecorated value.
            if (mode == .view_table and self.engine.peekConcrete(self.refOf(value)) == .view) break :bind;
            const bound = typedPresentationOperand(self, value);
            // A value that just reads the same-named input column (a formatted pick like
            // (Price |> usd)) binds nothing the row scope doesn't already resolve; keeping the
            // column read lets task closures capture the row, not the value. When the field name
            // itself was inferred from that seed, the column passes on under its own name, so
            // column rename follows it too.
            const bound_node = self.typed_tree.node(bound);
            if (self.lexical.row_scopes.items.len > 0) {
                const scope = self.lexical.row_scopes.items[self.lexical.row_scopes.items.len - 1];
                if (bound_node.tag == .load_field and bound_node.a == scope.value and
                    bound_node.b == name_id)
                {
                    if (seeded_expr and bound != value) check_query.markPick(self, bound);
                    break :bind;
                }
            }
            try bindings.append(self.allocator, try self.addTyped(.{ .tag = .binding, .a = symbol, .b = bound }, field_origin, self.void_ref));
            try self.lexical.locals.append(self.allocator, .{ .symbol = symbol, .ref = self.refOf(bound), .is_projection = true, .fn_depth = self.lexical.fn_depth });
            const name_ref = try self.addTyped(.{ .tag = .name_ref, .a = typed.missing_node, .b = symbol }, field_origin, self.refOf(bound));
            value = try rebaseTypedPresentation(self, value, name_ref, field_origin);
        }
        try children.append(self.allocator, value);
        if (self.isErrorNode(value)) {
            blocked = true;
            continue;
        }
        if (name_id != 0) {
            for (fields.items[seeded..]) |existing| {
                if (existing.name == name_id) {
                    try self.addDiagnosticFull(.duplicate_field, field_origin, .{ .symbol = symbol }, null);
                    blocked = true;
                    break;
                }
            }
            // An extend field named like a row column replaces that column where it sits.
            const replaced = for (fields.items[0..seeded], 0..) |existing, index| {
                if (existing.name == name_id) break index;
            } else null;
            if (replaced) |index| {
                if (replaced_seeded[index]) {
                    try self.addDiagnosticFull(.duplicate_field, field_origin, .{ .symbol = symbol }, null);
                    blocked = true;
                    _ = children.pop();
                    continue;
                }
                replaced_seeded[index] = true;
                fields.items[index] = .{ .name = name_id, .ref = self.refOf(value) };
                children.items[index] = children.pop().?;
                continue;
            }
        }
        try fields.append(self.allocator, .{ .name = name_id, .ref = self.refOf(value) });
    }
    if (blocked) return self.errorNode(origin);

    const record = try self.addTypedRecord(children.items, fields.items, origin, try self.engine.recordOf(fields.items));
    if (bindings.items.len == 0) return record;

    // The scope makes each field's value an ordinary local: lowering registers the
    // bindings and later name_refs resolve to the already-lowered values, so downstream
    // passes see plain scoped code ending in the projection record.
    try bindings.append(self.allocator, record);
    const scope_handle = self.typed_tree.extra.begin();
    defer scope_handle.drop();
    try scope_handle.pushSlice(self.allocator, bindings.items);
    const scope_range = try scope_handle.commit(self.allocator);
    return self.addTyped(.{ .tag = .scope, .a = scope_range.start, .b = scope_range.len }, origin, self.refOf(record));
}

fn rejectProjectionWidget(self: *Builder, checked: typed.NodeId, node_id: core.NodeId) Error!typed.NodeId {
    if (self.isErrorNode(checked)) return checked;
    if (self.engine.widgetRow(self.refOf(checked)) == null) return checked;
    const origin = self.core_tree.nodeOrigin(node_id);
    try self.addDiagnostic(.state_table_column, origin);
    return self.errorNode(origin);
}

/// Widgets are scalar interaction declarations, not row values. A projection must therefore
/// remain data-shaped: durable mutable values come from backed columns, while transient row
/// choice is sampled explicitly by `table.selection` inside a task.
fn checkProjectionDataValue(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
    return rejectProjectionWidget(self, try self.checkNode(node_id), node_id);
}

/// The state a checked read names: a state def's name reads as `perform !name` over its
/// spec record's default. Null for anything else, a local of the same name included.
pub fn stateReadSymbol(self: *const Builder, node_id: typed.NodeId) ?symbol_table.SymbolId {
    const node = self.typed_tree.node(node_id);
    if (node.tag != .perform) return null;
    const payload = self.typed_tree.node(node.a);
    const reads_def = switch (payload.tag) {
        .name_ref => true,
        .load_field => self.typed_tree.node(payload.access().receiver).tag == .name_ref,
        else => false,
    };
    if (!reads_def) return null;
    const def = self.resolver.checked_defs.get(node.b) orelse return null;
    return if (def.param_elem != .none) node.b else null;
}

/// The state or named source control a checked read names: either a state def's `perform` read
/// or a top-level def whose RHS is a seated source control (`toggle`, `slider`, `choice`,
/// `date-picker`, `short-text`, `long-text`). Null for anything else.
pub fn controlReadSymbol(self: *const Builder, node_id: typed.NodeId) ?symbol_table.SymbolId {
    if (stateReadSymbol(self, node_id)) |symbol| return symbol;
    const node = self.typed_tree.node(node_id);
    if (node.tag != .name_ref or node.a == typed.missing_node) return null;
    const def = self.resolver.checked_defs.get(node.b) orelse return null;
    const decorated = check.nodeDecoratedControl(&self.typed_tree, self.symbols, def.value) orelse return null;
    if (decorated.seat == null) return null;
    return switch (decorated.spec.control) {
        .toggle, .date_picker, .slider, .choice, .text, .long_text => node.b,
        else => null,
    };
}

pub fn isNativeNamed(self: *const Builder, callee: typed.NodeId, short_name: []const u8) bool {
    const node = self.typed_tree.node(callee);
    return node.tag == .native_ref and node.nativeId() == native.lookupShort(short_name).?;
}

pub fn typedPresentationOperand(self: *const Builder, node_id: typed.NodeId) typed.NodeId {
    var current = node_id;
    while (true) {
        const node = self.typed_tree.node(current);
        if (node.tag != .column_presentation) return current;
        current = node.a;
    }
}

fn rebaseTypedPresentation(
    self: *Builder,
    node_id: typed.NodeId,
    operand: typed.NodeId,
    origin: Atom,
) Error!typed.NodeId {
    const node = self.typed_tree.node(node_id);
    if (node.tag != .column_presentation) return operand;
    const inner = try rebaseTypedPresentation(self, node.a, operand, origin);
    return self.addTyped(.{ .tag = node.tag, .a = inner, .b = node.b, .c = node.c }, origin, self.refOf(node_id));
}

fn validateTypedPresentationChain(
    self: *Builder,
    node_id: typed.NodeId,
    origin: Atom,
) Error!bool {
    var state: PresentationChainState = .{};
    accumulateTypedPresentation(self, node_id, &state) catch {
        try self.addDiagnostic(.presentation_conflict, origin);
        return false;
    };
    return true;
}

const PresentationChainState = struct {
    spec: presentation_mod.Spec = .{},
    /// Static encoded bytes accumulated so far (if any), for payload-level conflict detection.
    bytes_buf: [2 * presentation_mod.program_max_len]u8 = undefined,
    bytes_len: usize = 0,
};

fn accumulateTypedPresentation(
    self: *const Builder,
    node_id: typed.NodeId,
    state: *PresentationChainState,
) presentation_mod.MergeError!void {
    const node = self.typed_tree.node(node_id);
    switch (node.tag) {
        .column_presentation => {
            try accumulateTypedPresentation(self, node.a, state);
            try accumulateFaceNode(self, node.b, state);
        },
        else => {},
    }
}

fn accumulateFaceNode(
    self: *const Builder,
    node_id: typed.NodeId,
    state: *PresentationChainState,
) presentation_mod.MergeError!void {
    if (check.staticFaceSymbol(&self.typed_tree, node_id) != 0) {
        const bytes = self.symbols.name(check.staticFaceSymbol(&self.typed_tree, node_id));
        const overlay_spec = presentation_mod.spec(bytes);
        state.spec = try presentation_mod.mergeSpec(state.spec, overlay_spec);
        if (state.bytes_len == 0) {
            if (bytes.len <= state.bytes_buf.len) {
                @memcpy(state.bytes_buf[0..bytes.len], bytes);
                state.bytes_len = bytes.len;
            }
        } else {
            var tmp: [2 * presentation_mod.program_max_len]u8 = undefined;
            const joined = try presentation_mod.compose(&tmp, state.bytes_buf[0..state.bytes_len], bytes);
            if (joined.len <= state.bytes_buf.len) {
                @memcpy(state.bytes_buf[0..joined.len], joined);
                state.bytes_len = joined.len;
            }
        }
        return;
    }
    const node = self.typed_tree.node(node_id);
    switch (node.tag) {
        .name_ref => if (node.a != typed.missing_node) try accumulateFaceNode(self, node.a, state),
        .face_value => {
            const code = self.typed_tree.node(node.a);
            if (code.tag != .literal) return;
            state.spec = try presentation_mod.mergeSpec(
                state.spec,
                presentation_mod.Spec.fromBits(code.literalValue()),
            );
        },
        .face_merge => {
            try accumulateFaceNode(self, node.a, state);
            try accumulateFaceNode(self, node.b, state);
        },
        else => {},
    }
}

pub const ColumnPresentationConstructor = enum(u8) {
    percent,
    date_pattern,
    time_pattern,
    timestamp_pattern,
    number,
    decimal,
    signed_number,
    compact,
    money,
    slider,
    choice_options,
    label,
};

const NativePresentationHints = struct {
    column_spec: [native.entries.len]?u64,
    constructor: [native.entries.len]?ColumnPresentationConstructor,
};

/// Compile-time lookup tables mapping native ids to checker presentation hints,
/// keeping compile-time presentation metadata out of the runtime native registry.
const native_presentation_hints: NativePresentationHints = blk: {
    @setEvalBranchQuota(50000);
    var hints: NativePresentationHints = .{
        .column_spec = @splat(null),
        .constructor = @splat(null),
    };
    const spec_rows = [_]struct { []const u8, presentation_mod.Spec }{
        .{ "std/ui.plain", .{ .control = .none } },
        .{ "std/format.check", .{ .format = .check } },
        .{ "std/format.size", .{ .format = .size } },
        .{ "std/format.progress", .{ .format = .progress } },
        .{ "std/format.weekday", .{ .format = .weekday } },
        .{ "std/ui.date-picker", .{ .control = .date_picker } },
        .{ "std/ui.toggle", .{ .control = .toggle } },
        .{ "std/ui.short-text", .{ .control = .text } },
        .{ "std/ui.long-text", .{ .control = .long_text } },
        .{ "std/ui.rich-text", .{ .control = .rich_text } },
    };
    for (spec_rows) |row| {
        const id = native.lookupKey(row[0]) orelse @compileError("unknown spec native key: " ++ row[0]);
        hints.column_spec[id] = row[1].bits();
    }
    const ctor_rows = [_]struct { []const u8, ColumnPresentationConstructor }{
        .{ "std/ui.slider", .slider },
        .{ "std/format.percent", .percent },
        .{ "std/format.date", .date_pattern },
        .{ "std/format.time", .time_pattern },
        .{ "std/format.timestamp", .timestamp_pattern },
        .{ "std/format.number", .number },
        .{ "std/format.decimal", .decimal },
        .{ "std/format.signed-number", .signed_number },
        .{ "std/format.compact", .compact },
        .{ "std/format.money", .money },
        .{ "std/ui.choice", .choice_options },
        .{ "std/table.label", .label },
    };
    for (ctor_rows) |row| {
        const id = native.lookupKey(row[0]) orelse @compileError("unknown ctor native key: " ++ row[0]);
        hints.constructor[id] = row[1];
    }
    break :blk hints;
};

pub fn nativeColumnPresentationById(native_id: u16) ?u64 {
    return native_presentation_hints.column_spec[native_id];
}

pub fn nativeColumnPresentationConstructor(
    self: *const Builder,
    callee: typed.NodeId,
) ?ColumnPresentationConstructor {
    const node = self.typed_tree.node(callee);
    if (node.tag != .native_ref) return null;
    return native_presentation_hints.constructor[node.nativeId()];
}

fn pushExtraSlice(self: *Builder, items: []const typed.NodeId) Error!u32 {
    const payload = self.typed_tree.extra.begin();
    defer payload.drop();
    try payload.push(self.allocator, @intCast(items.len));
    try payload.pushSlice(self.allocator, items);
    return (try payload.commit(self.allocator)).start + 1;
}

fn constantString(self: *Builder, node_id: typed.NodeId) ?[]const u8 {
    const node = self.typed_tree.node(node_id);
    if (node.tag != .literal or self.engine.peekConcrete(self.refOf(node_id)) != .string) return null;
    return self.symbols.name(@intCast(node.literalValue()));
}

pub fn internStaticFace(
    self: *Builder,
    spec: presentation_mod.Spec,
    payloads: []const presentation_mod.Payload,
) Error!?symbol_table.SymbolId {
    var buffer: [presentation_mod.program_max_len]u8 = undefined;
    const bytes = presentation_mod.build(&buffer, spec, payloads) catch return null;
    return try self.symbols.intern(bytes);
}

/// Builds a first-class `.face_value` node from a presentation constructor and its config
/// arguments (e.g. `format.money "USD"`, `slider 0 1 0.01`, `choice ["a" "b"]`, `label "Price"`).
pub fn buildFaceValue(
    self: *Builder,
    constructor: ColumnPresentationConstructor,
    config_args: []const typed.NodeId,
    result: infer.Ref,
    origin: Atom,
) Error!typed.NodeId {
    const expected_arity: usize = switch (constructor) {
        .number, .decimal, .signed_number => 2,
        .slider => 3,
        else => 1,
    };
    if (config_args.len != expected_arity) {
        try self.addDiagnostic(.presentation_parameter_invalid, origin);
        return self.errorNode(origin);
    }
    var payload_start_plus_one: u32 = 0;
    var static_face_sym: symbol_table.SymbolId = 0;
    const spec: presentation_mod.Spec = switch (constructor) {
        .percent => blk: {
            const digits = constantInt(self, config_args[0]) orelse {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            };
            if (digits < 0 or digits > 6) {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            }
            const s: presentation_mod.Spec = .{ .format = .percent, .format_arg = @intCast(digits) };
            static_face_sym = (try internStaticFace(self, s, &.{})) orelse {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            };
            break :blk s;
        },
        .date_pattern, .time_pattern, .timestamp_pattern => blk: {
            const pattern = constantString(self, config_args[0]) orelse {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            };
            const kind: presentation_mod.TemporalKind = switch (constructor) {
                .date_pattern => .date,
                .time_pattern => .time,
                .timestamp_pattern => .timestamp,
                else => unreachable,
            };
            const s: presentation_mod.Spec = .{
                .format = switch (kind) {
                    .date => .date,
                    .time => .time,
                    .timestamp => .timestamp,
                },
                .format_arg = 1,
            };
            static_face_sym = (try internStaticFace(self, s, &.{.{ .text = pattern }})) orelse {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            };
            break :blk s;
        },
        .number, .decimal, .signed_number => blk: {
            const minimum = constantInt(self, config_args[0]) orelse {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            };
            const maximum = constantInt(self, config_args[1]) orelse {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            };
            if (minimum < 0 or maximum < minimum or maximum > 6) {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            }
            const options: presentation_mod.NumberOptions = .{
                .min_fraction = @intCast(minimum),
                .max_fraction = @intCast(maximum),
                .grouping = constructor != .decimal,
                .always_sign = constructor == .signed_number,
            };
            const s: presentation_mod.Spec = .{ .format = .number, .format_arg = options.bits() };
            static_face_sym = (try internStaticFace(self, s, &.{})) orelse {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            };
            break :blk s;
        },
        .compact => blk: {
            const digits = constantInt(self, config_args[0]) orelse {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            };
            if (digits < 0 or digits > 3) {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            }
            const options: presentation_mod.NumberOptions = .{ .max_fraction = @intCast(digits), .compact = true };
            const s: presentation_mod.Spec = .{ .format = .number, .format_arg = options.bits() };
            static_face_sym = (try internStaticFace(self, s, &.{})) orelse {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            };
            break :blk s;
        },
        .money => blk: {
            const currency = constantString(self, config_args[0]) orelse {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            };
            if (!validCurrencyCode(currency)) {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            }
            const s: presentation_mod.Spec = .{
                .format = .money,
                .format_arg = presentation_mod.currencyFractionDigits(currency),
            };
            static_face_sym = (try internStaticFace(self, s, &.{.{ .text = currency }})) orelse {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            };
            break :blk s;
        },
        .label => blk: {
            const text = constantString(self, config_args[0]) orelse {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            };
            if (text.len == 0 or text.len > presentation_mod.label_max_len) {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            }
            const s: presentation_mod.Spec = .{ .labeled = true };
            static_face_sym = (try internStaticFace(self, s, &.{.{ .text = text }})) orelse {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            };
            break :blk s;
        },
        .slider => blk: {
            const minimum = constantDecimalBits(self, config_args[0]) orelse {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            };
            const maximum = constantDecimalBits(self, config_args[1]) orelse {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            };
            const step = constantDecimalBits(self, config_args[2]) orelse {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            };
            const zero = decimal_mod.fromInt(0).?;
            if (decimal_mod.compare(minimum, maximum) != .lt or
                decimal_mod.compare(step, zero) != .gt)
            {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            }
            const s: presentation_mod.Spec = .{ .control = .slider };
            static_face_sym = (try internStaticFace(self, s, &.{
                .{ .bits = minimum },
                .{ .bits = maximum },
                .{ .bits = step },
            })) orelse {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            };
            break :blk s;
        },
        .choice_options => blk: {
            const face_elem = self.engine.faceInner(result) orelse {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            };
            const resolved_elem = try self.engine.resolveFresh(face_elem, .generalize);
            if (self.types.get(resolved_elem) != .@"var" and !value_format.isChoiceAdmissible(self.types, resolved_elem)) {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            }
            // Options written out as constant literals/variants are checked and joined here. Any
            // other list is data: the argument itself is the payload, joined when it is evaluated.
            const list_node = self.typed_tree.node(config_args[0]);
            const written_out = list_node.tag == .list and for (self.typed_tree.extra.slice(list_node.range())) |option_id| {
                if (!isConstantChoiceOption(self, option_id)) break false;
            } else true;
            if (!written_out) {
                payload_start_plus_one = try pushExtraSlice(self, config_args[0..1]);
                break :blk .{ .control = .choice };
            }
            // The extra slice borrows tree storage that adding nodes may reallocate: copy first.
            const option_ids = try self.allocator.dupe(u32, self.typed_tree.extra.slice(list_node.range()));
            defer self.allocator.free(option_ids);
            if (option_ids.len == 0 or option_ids.len > presentation_mod.choice_max_options) {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            }
            const elem_ty = try self.engine.resolveFresh(face_elem, .default);
            var joined: std.ArrayList(u8) = .empty;
            defer joined.deinit(self.allocator);
            var seen: std.ArrayList([]u8) = .empty;
            defer {
                for (seen.items) |item| self.allocator.free(item);
                seen.deinit(self.allocator);
            }
            var item_buf: std.Io.Writer.Allocating = .init(self.allocator);
            defer item_buf.deinit();
            for (option_ids, 0..) |option_id, index| {
                item_buf.clearRetainingCapacity();
                if (!try formatConstantChoiceOption(self, option_id, &item_buf.writer)) {
                    try self.addDiagnostic(.presentation_parameter_invalid, origin);
                    return self.errorNode(origin);
                }
                const text = item_buf.written();
                if (text.len == 0 or std.mem.findAny(u8, text, "\n\t") != null) {
                    try self.addDiagnostic(.presentation_parameter_invalid, origin);
                    return self.errorNode(origin);
                }
                for (seen.items) |prev| {
                    if (value_format.choiceOptionMatches(self.types, elem_ty, prev, text)) {
                        try self.addDiagnostic(.presentation_parameter_invalid, origin);
                        return self.errorNode(origin);
                    }
                }
                try seen.append(self.allocator, try self.allocator.dupe(u8, text));
                if (index > 0) try joined.append(self.allocator, '\n');
                try joined.appendSlice(self.allocator, text);
            }
            if (joined.items.len > presentation_mod.choice_max_encoded_len) {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            }
            const s: presentation_mod.Spec = .{ .control = .choice, .control_arg = @intCast(option_ids.len) };
            static_face_sym = (try internStaticFace(self, s, &.{.{ .text = joined.items }})) orelse {
                try self.addDiagnostic(.presentation_parameter_invalid, origin);
                return self.errorNode(origin);
            };
            break :blk s;
        },
    };
    const code = try self.addTyped(
        typed.literalNode(spec.bits()),
        origin,
        try self.engine.concrete(.int),
    );
    return self.addTyped(
        .{
            .tag = .face_value,
            .a = code,
            .b = payload_start_plus_one,
            .c = static_face_sym,
        },
        origin,
        result,
    );
}

/// Applies a `:(face T)` descriptor to either another `:(face U)` (composing them into
/// `.face_merge`) or a value of type `T` / `T?` (attaching `.column_presentation`).
pub fn applyFaceToArg(
    self: *Builder,
    face_node: typed.NodeId,
    arg_node: typed.NodeId,
    origin: Atom,
) Error!typed.NodeId {
    const face_elem = self.engine.faceInner(self.refOf(face_node)) orelse {
        try self.addDiagnostic(.type_mismatch, origin);
        return self.errorNode(origin);
    };
    const arg_ref = self.refOf(arg_node);

    // Face |> Face composition: merge two descriptors of compatible element types.
    if (self.engine.faceInner(arg_ref)) |arg_face_elem| {
        self.engine.unify(arg_face_elem, face_elem) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try self.addDiagnosticFull(.type_mismatch, origin, .{ .type_pair = .{
                    .lhs = try self.engine.resolveFresh(self.refOf(face_node), .generalize),
                    .rhs = try self.engine.resolveFresh(arg_ref, .generalize),
                } }, null);
                return self.errorNode(origin);
            },
        };
        const base_sym = check.staticFaceSymbol(&self.typed_tree, arg_node);
        const overlay_sym = check.staticFaceSymbol(&self.typed_tree, face_node);
        var merged_sym: symbol_table.SymbolId = 0;
        if (base_sym != 0 and overlay_sym != 0) {
            var buf: [2 * presentation_mod.program_max_len]u8 = undefined;
            const joined = presentation_mod.compose(&buf, self.symbols.name(base_sym), self.symbols.name(overlay_sym)) catch {
                try self.addDiagnostic(.presentation_conflict, origin);
                return self.errorNode(origin);
            };
            merged_sym = try self.symbols.intern(joined);
        } else {
            var state: PresentationChainState = .{};
            accumulateFaceNode(self, arg_node, &state) catch {
                try self.addDiagnostic(.presentation_conflict, origin);
                return self.errorNode(origin);
            };
            accumulateFaceNode(self, face_node, &state) catch {
                try self.addDiagnostic(.presentation_conflict, origin);
                return self.errorNode(origin);
            };
        }
        return self.addTyped(
            .{
                .tag = .face_merge,
                .a = arg_node,
                .b = face_node,
                .c = merged_sym,
            },
            origin,
            arg_ref,
        );
    }

    // Face applied to a value: lifts pointwise over T?, widens int -> decimal/float,
    // and validates that the stacked presentation chain has no conflicts.
    var final_arg = arg_node;
    if (self.engine.optionalInner(arg_ref)) |inner| {
        if (self.engine.optionalInner(face_elem) == null) {
            if (!try self.tryUnify(face_elem, inner)) {
                const widened_ok = blk: {
                    if (self.engine.peekConcrete(inner) == .int) {
                        const target = self.engine.peekConcrete(face_elem);
                        if (target == .decimal or target == .float) {
                            const widened_opt = try self.engine.optionalOf(face_elem);
                            final_arg = try self.addTyped(
                                .{ .tag = .widen_cast, .a = arg_node },
                                origin,
                                widened_opt,
                            );
                            break :blk true;
                        }
                    }
                    break :blk false;
                };
                if (!widened_ok) {
                    try self.addDiagnosticFull(.type_mismatch, origin, .{ .type_pair = .{
                        .lhs = try self.engine.resolveFresh(face_elem, .generalize),
                        .rhs = try self.engine.resolveFresh(inner, .generalize),
                    } }, null);
                    return self.errorNode(origin);
                }
            }
        } else if (!try self.tryUnify(face_elem, arg_ref)) {
            try self.addDiagnosticFull(.type_mismatch, origin, .{ .type_pair = .{
                .lhs = try self.engine.resolveFresh(face_elem, .generalize),
                .rhs = try self.engine.resolveFresh(arg_ref, .generalize),
            } }, null);
            return self.errorNode(origin);
        }
    } else if (!try self.tryUnify(face_elem, arg_ref)) {
        if (try self.tryCoerce(face_elem, arg_node, origin, .none)) |adapted| {
            if (self.isErrorNode(adapted)) return self.errorNode(origin);
            final_arg = adapted;
        } else {
            try self.addDiagnosticFull(.type_mismatch, origin, .{ .type_pair = .{
                .lhs = try self.engine.resolveFresh(face_elem, .generalize),
                .rhs = try self.engine.resolveFresh(arg_ref, .generalize),
            } }, null);
            return self.errorNode(origin);
        }
    }

    const decorated = try self.addTyped(
        .{
            .tag = .column_presentation,
            .a = final_arg,
            .b = face_node,
            .c = 0,
        },
        origin,
        self.refOf(final_arg),
    );
    if (!try validateTypedPresentationChain(self, decorated, origin)) return self.errorNode(origin);
    return decorated;
}

/// Extracts an exact decimal constructor argument after numeric coercion. Presentation
/// constructors are compile-time capabilities, so accepting an arbitrary runtime expression
/// here would make table metadata row-dependent. Literal negation remains a literal form.
fn constantDecimalBits(self: *Builder, node_id: typed.NodeId) ?u64 {
    const node = self.typed_tree.node(node_id);
    return switch (node.tag) {
        .literal => switch (self.engine.peekConcrete(self.refOf(node_id)) orelse return null) {
            .decimal => node.literalValue(),
            .int => decimal_mod.fromInt(@bitCast(node.literalValue())),
            else => null,
        },
        .widen_cast => constantDecimalBits(self, node.a),
        .neg => if (constantDecimalBits(self, node.a)) |value| decimal_mod.negate(value) else null,
        else => null,
    };
}

fn constantInt(self: *Builder, node_id: typed.NodeId) ?i64 {
    const node = self.typed_tree.node(node_id);
    if (node.tag != .literal or self.engine.peekConcrete(self.refOf(node_id)) != .int)
        return null;
    return @bitCast(node.literalValue());
}

/// Whether `node_id` is a statically written choice option (a scalar literal, negated numeric
/// literal, widened numeric literal, nullary variant tag, or nominal wrapper around one).
fn isConstantChoiceOption(self: *Builder, node_id: typed.NodeId) bool {
    const node = self.typed_tree.node(node_id);
    return switch (node.tag) {
        .literal => blk: {
            if (self.engine.peekConcrete(self.refOf(node_id))) |concrete| {
                break :blk switch (concrete) {
                    .string, .email, .url, .int, .decimal, .float, .bool, .date, .time, .timestamp, .duration => true,
                    else => false,
                };
            }
            if (self.engine.peekUnbound(self.refOf(node_id))) |info| {
                break :blk info.constraint.num;
            }
            break :blk false;
        },
        .variant => node.a == typed.missing_node,
        .neg, .widen_cast, .brand_cast => isConstantChoiceOption(self, node.a),
        else => false,
    };
}

/// Formats a statically written scalar/variant node into its canonical choice text, returning
/// false when the node is not a constant choice value (e.g. null, computed expression).
pub fn formatConstantChoiceOption(self: *Builder, node_id: typed.NodeId, writer: *std.Io.Writer) Error!bool {
    const node = self.typed_tree.node(node_id);
    switch (node.tag) {
        .brand_cast, .wrap_cast => return formatConstantChoiceOption(self, node.a, writer),
        .variant => {
            if (node.a != typed.missing_node) return false;
            writer.writeByte('\'') catch return error.OutOfMemory;
            writer.writeAll(self.types.name(node.b)) catch return error.OutOfMemory;
            return true;
        },
        .literal => {
            const ty = self.types.unfolded(try self.engine.resolveFresh(self.refOf(node_id), .default));
            switch (ty) {
                .string, .email, .url => {
                    writer.writeAll(self.symbols.name(@intCast(node.literalValue()))) catch return error.OutOfMemory;
                    return true;
                },
                .int, .decimal, .float, .bool, .date, .time, .timestamp, .duration => {
                    value_format.formatPlain(self.types, ty, node.literalValue(), .utc, writer) catch return error.OutOfMemory;
                    return true;
                },
                else => return false,
            }
        },
        .widen_cast => {
            const target = self.types.unfolded(try self.engine.resolveFresh(self.refOf(node_id), .default));
            const bits = constantNumericBits(self, node.a, target) orelse return false;
            value_format.formatPlain(self.types, target, bits, .utc, writer) catch return error.OutOfMemory;
            return true;
        },
        .neg => {
            const target = self.types.unfolded(try self.engine.resolveFresh(self.refOf(node_id), .default));
            const inner = constantNumericBits(self, node.a, target) orelse return false;
            const negated: u64 = switch (target) {
                .int => blk: {
                    const value: i64 = @bitCast(inner);
                    if (value == std.math.minInt(i64)) return false;
                    break :blk @bitCast(-value);
                },
                .decimal => decimal_mod.negate(inner),
                .float => @bitCast(-@as(f64, @bitCast(inner))),
                else => return false,
            };
            value_format.formatPlain(self.types, target, negated, .utc, writer) catch return error.OutOfMemory;
            return true;
        },
        else => return false,
    }
}

fn constantNumericBits(self: *Builder, node_id: typed.NodeId, target: typed.TypeId) ?u64 {
    const node = self.typed_tree.node(node_id);
    return switch (node.tag) {
        .brand_cast => constantNumericBits(self, node.a, target),
        .widen_cast => constantNumericBits(self, node.a, target),
        .neg => blk: {
            const inner = constantNumericBits(self, node.a, target) orelse break :blk null;
            break :blk switch (target) {
                .int => {
                    const v: i64 = @bitCast(inner);
                    if (v == std.math.minInt(i64)) break :blk null;
                    break :blk @bitCast(-v);
                },
                .decimal => decimal_mod.negate(inner),
                .float => @bitCast(-@as(f64, @bitCast(inner))),
                else => null,
            };
        },
        .literal => blk: {
            const src = self.engine.peekConcrete(self.refOf(node_id)) orelse
                if (self.engine.peekUnbound(self.refOf(node_id))) |info|
                    (if (info.constraint.num) typed.TypeId.int else break :blk null)
                else
                    break :blk null;
            const bits = node.literalValue();
            if (src == target) break :blk bits;
            break :blk switch (target) {
                .decimal => if (src == .int) decimal_mod.fromInt(@bitCast(bits)) else null,
                .float => switch (src) {
                    .int => @bitCast(@as(f64, @floatFromInt(@as(i64, @bitCast(bits))))),
                    .decimal => @bitCast(decimal_mod.toFloat(bits)),
                    else => null,
                },
                else => null,
            };
        },
        else => null,
    };
}
