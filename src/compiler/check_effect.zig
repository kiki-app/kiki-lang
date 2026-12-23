//! Effects: performing and handling them, file and table reads, writes and table mutations, host
//! collections, tasks and the thunks that defer them. These are methods of the checker's
//! `Builder`.

const std = @import("std");
const check_match = @import("check_match.zig");
const check_projection = @import("check_projection.zig");
const check_table = @import("check_table.zig");
const check = @import("check.zig");

const Builder = check.Builder;
const Local = check.Local;
const native = @import("../runtime/native.zig");
const files_tables = @import("../runtime/files_tables.zig");
const HostCollection = check.HostCollection;
const sym = @import("../base/symbol.zig");
const typed = @import("../ir/typed.zig");
const symbol_table = @import("../base/symbol_table.zig");
const infer = @import("infer.zig");
const core = @import("../ir/core.zig");
const Error = check.Error;
const builtin_effects = @import("builtin_effects.zig");
const Atom = check.Atom;

/// Performing !tag payload suspends to the nearest handler; the expression's value is
/// whatever the handler resumes. The tag's operation signature lives in the effect row
/// entry and unifies between perform and handle sites.
pub fn checkPerform(
    self: *Builder,
    origin: Atom,
    tag_symbol: symbol_table.SymbolId,
    args: []const core.NodeId,
) Error!typed.NodeId {
    if (args.len > 1) {
        try self.addDiagnostic(.arity_mismatch, origin);
        return self.errorNode(origin);
    }
    var payload_node: typed.NodeId = typed.missing_node;
    var payload_ref = self.void_ref;
    if (args.len == 1) {
        payload_node = try self.checkNode(args[0]);
        payload_ref = self.refOf(payload_node);
        if (self.isBlocked(payload_ref)) return self.errorNode(origin);
    }

    // A built-in effect is answered by Zig code, so its signature is declared, not inferred;
    // a user effect's reply is whatever its handlers resume with.
    const reply = if (builtin_effects.find(tag_symbol)) |kind| switch (kind) {
        .internal => {
            try self.addDiagnostic(.internal_effect, origin);
            return self.errorNode(origin);
        },
        .fixed => |signature| blk: {
            if (!try check_match.unifyOrPair(self, try shapeRef(self, signature.payload), payload_ref, origin)) return self.errorNode(origin);
            break :blk try shapeRef(self, signature.reply);
        },
    } else try self.engine.fresh(.none);
    const op_ty = try self.engine.funcWith(&.{payload_ref}, reply, try self.engine.freshEffects());
    const name_id = try self.types.internName(self.symbols.name(tag_symbol));
    if (!try extendEffects(self, name_id, op_ty, origin)) return self.errorNode(origin);
    return self.addTyped(.{ .tag = .perform, .a = payload_node, .b = tag_symbol }, origin, reply);
}

fn shapeRef(self: *Builder, shape: builtin_effects.Shape) Error!infer.Ref {
    return switch (shape) {
        .void => self.void_ref,
        .string => self.engine.concrete(.string),
        .bytes => self.engine.concrete(.bytes),
        .date => self.engine.concrete(.date),
        .timestamp => self.engine.concrete(.timestamp),
        .optional_string => self.engine.optionalOf(try self.engine.concrete(.string)),
        .string_list => self.engine.listOf(try self.engine.concrete(.string)),
        .host_request => self.engine.recordOf(&.{
            .{ .name = try self.types.internName("op"), .ref = try self.engine.concrete(.string) },
            .{ .name = try self.types.internName("payload"), .ref = try self.engine.concrete(.string) },
        }),
        .write_request => self.engine.recordOf(&.{
            .{ .name = try self.types.internName("path"), .ref = try self.engine.concrete(.string) },
            .{ .name = try self.types.internName("data"), .ref = try self.engine.concrete(.bytes) },
        }),
    };
}

/// `read-table path`. With no written type the table's columns come from the file
/// (`dataColumnsTable`): it can be shown and counted, and using a column asks for the type.
pub fn checkReadTable(self: *Builder, origin: Atom, args: []const core.NodeId) Error!typed.NodeId {
    return checkRead(self, .read_table, origin, args, try dataColumnsTable(self));
}

/// A table whose columns are decided by data, not by a written type.
fn dataColumnsTable(self: *Builder) Error!infer.Ref {
    return self.engine.tableOf(try self.engine.openRecordOf(&.{}, try self.engine.freshDataTail()));
}

/// The read under a cast, if the cast's operand is one: `:|Name = string| read-table ...`.
pub fn readVerbAt(self: *Builder, value_node: core.NodeId) ?StdVerb {
    const node = self.core_tree.node(value_node);
    if (node.tag != .apply) return null;
    const parts = node.apply(self.core_tree);
    const verb = stdVerb(self, self.core_tree.node(parts.callee), parts.args.len) orelse return null;
    return switch (verb) {
        .read_table, .parse_table => verb,
        else => null,
    };
}

/// A read whose type is written: the read produces that table, and a named type brands it.
pub fn checkTypedRead(self: *Builder, verb: StdVerb, value_node: core.NodeId, target_ref: infer.Ref, origin: Atom) Error!typed.NodeId {
    const parts = self.core_tree.node(value_node).apply(self.core_tree);
    const read_origin = self.core_tree.nodeOrigin(value_node);
    if (self.engine.isNominal(target_ref)) {
        const unfolded = self.engine.unfoldNominalDeep(target_ref) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        if (unfolded == null or self.engine.tableRow(unfolded.?) == null) {
            try self.addDiagnosticFull(.invalid_cast, origin, .{ .type_pair = .{
                .lhs = try self.engine.resolveFresh(try dataColumnsTable(self), .generalize),
                .rhs = try self.engine.resolveFresh(target_ref, .generalize),
            } }, null);
            return self.errorNode(origin);
        }
        const read = try checkRead(self, verb, read_origin, parts.args, unfolded.?);
        if (self.isErrorNode(read)) return read;
        return self.addTyped(.{ .tag = .brand_cast, .a = read }, origin, target_ref);
    }
    if ((self.engine.tableRow(target_ref)) == null) {
        try self.addDiagnosticFull(.invalid_cast, origin, .{ .type_pair = .{
            .lhs = try self.engine.resolveFresh(try dataColumnsTable(self), .generalize),
            .rhs = try self.engine.resolveFresh(target_ref, .generalize),
        } }, null);
        return self.errorNode(origin);
    }
    return checkRead(self, verb, read_origin, parts.args, target_ref);
}

/// `read-table path` (a file read, the `!read` effect) or `parse-table text` (pure), as a
/// table of type `result`.
fn checkRead(self: *Builder, verb: StdVerb, origin: Atom, args: []const core.NodeId, result: infer.Ref) Error!typed.NodeId {
    if (args.len != 1) {
        try self.addDiagnostic(.arity_mismatch, origin);
        return self.errorNode(origin);
    }
    const payload_node = try self.checkNode(args[0]);
    const payload_ref = self.refOf(payload_node);
    if (self.isBlocked(payload_ref)) return self.errorNode(origin);
    const text_ref = try self.engine.concrete(.string);
    if (!try check_match.unifyOrPair(self, text_ref, payload_ref, origin)) return self.errorNode(origin);
    if (verb == .read_table) {
        const bytes_reply = try self.engine.concrete(.bytes);
        const op_ty = try self.engine.funcWith(&.{text_ref}, bytes_reply, try self.engine.freshEffects());
        const name_id = try self.types.internName(self.symbols.name(sym.Symbol.read.value()));
        if (!try extendEffects(self, name_id, op_ty, origin)) return self.errorNode(origin);
    }
    const tag: typed.NodeTag = if (verb == .read_table) .read_table else .parse_table;
    return self.addTyped(.{ .tag = tag, .a = payload_node }, origin, result);
}

/// `list.concat xs` joins a list of sequences of one kind into one: tables
/// append their rows, lists their elements, strings their text. The element type is the
/// result type, so a list of same-typed tables joins to a table of that type.
pub fn checkConcatAll(self: *Builder, origin: Atom, arg: core.NodeId) Error!typed.NodeId {
    const list = try self.checkNode(arg);
    const list_ref = self.refOf(list);
    if (self.isBlocked(list_ref)) return self.errorNode(origin);
    const elem = try self.engine.fresh(.sequenceable);
    if (!try check_match.unifyOrPair(self, try self.engine.listOf(elem), list_ref, self.core_tree.nodeOrigin(arg))) return self.errorNode(origin);
    return self.addTyped(.{ .tag = .concat_all, .a = list }, origin, elem);
}

/// `parse-table text`: read-table's parser over an in-memory string; no effect, the same
/// table, so host replies (io.host, read-url) become ordinary tables.
pub fn checkParseTable(self: *Builder, origin: Atom, args: []const core.NodeId) Error!typed.NodeId {
    return checkRead(self, .parse_table, origin, args, try dataColumnsTable(self));
}

/// `table.of records`: splits an in-memory list of records into a read-only table; the
/// in-document sibling of parse-table for data assembled as values. Pure: no effect row.
/// The rows must share one closed, non-empty record type; the result row is exactly that
/// type, so column order follows the records' written field order.
pub fn checkTableOf(self: *Builder, origin: Atom, args: []const core.NodeId) Error!typed.NodeId {
    if (args.len != 1) {
        try self.addDiagnostic(.arity_mismatch, origin);
        return self.errorNode(origin);
    }
    const rows_node = try self.checkNode(args[0]);
    if (self.isErrorNode(rows_node)) return self.errorNode(origin);
    const rows_ref = self.refOf(rows_node);
    const elem_ref = (self.engine.listElem(rows_ref)) orelse {
        try self.addDiagnostic(.type_mismatch, self.core_tree.nodeOrigin(args[0]));
        return self.errorNode(origin);
    };
    const row_ty = try self.engine.resolveFresh(elem_ref, .generalize);
    const closed_row = switch (self.types.get(row_ty)) {
        .record => |rec| rec.tail == .none and rec.fields.len > 0,
        else => false,
    };
    if (!closed_row) {
        try self.addDiagnostic(.type_mismatch, self.core_tree.nodeOrigin(args[0]));
        return self.errorNode(origin);
    }
    const result = try self.engine.tableOf(elem_ref);
    return self.addTyped(.{ .tag = .table_of, .a = rows_node }, origin, result);
}

/// Scoped guard for a task thunk. Write verbs and `task` are lazy: their arguments are
/// checked under the thunk's own effect row and evaluate only when the task runs, so an
/// io.read-file argument is a deferred read, not a reactive dependency of the building cell,
/// and `return` cannot escape across the thunk boundary.
pub const TaskThunkScope = struct {
    frame: check.FrameGuard,

    pub fn begin(builder: *Builder) Error!TaskThunkScope {
        return .{ .frame = check.FrameGuard.begin(builder, try builder.engine.freshEffects(), 0) };
    }

    pub fn end(self: TaskThunkScope, builder: *Builder) void {
        self.frame.end(builder);
    }
};

/// Wraps payload in perform tag, closes a niladic fn over the thunk's effect row, and
/// brands it Task void: the reified fn -> void !io.
fn finishTaskThunk(
    self: *Builder,
    origin: Atom,
    tag: sym.Symbol,
    payload_node: typed.NodeId,
) Error!typed.NodeId {
    return finishTaskThunkWithPayloadType(self, origin, tag, payload_node, self.refOf(payload_node));
}

/// Internal task capabilities may carry a typed runtime envelope while exposing one stable,
/// opaque operation signature to the effect row. This lets a task append different schemas
/// without making the compiler envelope part of the Kiki type system.
fn finishTaskThunkWithPayloadType(
    self: *Builder,
    origin: Atom,
    tag: sym.Symbol,
    payload_node: typed.NodeId,
    payload_ref: infer.Ref,
) Error!typed.NodeId {
    const op_ty = try self.engine.funcWith(
        &.{payload_ref},
        self.void_ref,
        try self.engine.freshEffects(),
    );
    const name_id = try self.types.internName(self.symbols.name(tag.value()));
    if (!try extendEffects(self, name_id, op_ty, origin)) return self.errorNode(origin);
    const perform_node = try self.addTyped(
        .{ .tag = .perform, .a = payload_node, .b = tag.value() },
        origin,
        self.void_ref,
    );
    return wrapTaskThunk(self, origin, perform_node, self.void_ref);
}

fn tableMutationPayload(
    self: *Builder,
    origin: Atom,
    target: typed.NodeId,
    rows: typed.NodeId,
    patch: ?typed.NodeId,
    row_ty: typed.TypeId,
) Error!typed.NodeId {
    const int_ref = try self.engine.concrete(.int);
    const row_type = try self.addTyped(typed.literalNode(@backingInt(row_ty)), origin, int_ref);
    var fields: [4]infer.FieldRef = undefined;
    var fields_len: usize = 0;
    fields[fields_len] = .{ .name = try self.types.internName("target"), .ref = self.refOf(target) };
    fields_len += 1;
    fields[fields_len] = .{ .name = try self.types.internName("rows"), .ref = self.refOf(rows) };
    fields_len += 1;
    if (patch) |patch_node| {
        fields[fields_len] = .{ .name = try self.types.internName("patch"), .ref = self.refOf(patch_node) };
        fields_len += 1;
    }
    fields[fields_len] = .{ .name = try self.types.internName("row-type"), .ref = int_ref };
    fields_len += 1;
    const rec_ty = try self.engine.recordOf(fields[0..fields_len]);
    var vals: [4]typed.NodeId = undefined;
    var vals_len: usize = 0;
    vals[vals_len] = target;
    vals_len += 1;
    vals[vals_len] = rows;
    vals_len += 1;
    if (patch) |patch_node| {
        vals[vals_len] = patch_node;
        vals_len += 1;
    }
    vals[vals_len] = row_type;
    vals_len += 1;
    return self.addTypedRecord(vals[0..vals_len], fields[0..fields_len], origin, rec_ty);
}

pub const TableMutationKind = enum { insert, delete, update };

fn internalEnvelopeRef(self: *Builder, label: []const u8) Error!infer.Ref {
    const name_id = try self.types.internName(label);
    const nominal_id = try self.types.internNominal(.{ .module = 0, .binding = name_id }, label);
    const id = try self.types.intern(.{ .named = nominal_id });
    if (self.types.nominalBody(nominal_id) == .none) self.types.setNominalBody(nominal_id, .void);
    return self.engine.concrete(id);
}

fn tableMutationRef(self: *Builder) Error!infer.Ref {
    return internalEnvelopeRef(self, "<table-mutation>");
}

pub fn checkTableMutation(self: *Builder, origin: Atom, args: []const core.NodeId, kind: TableMutationKind) Error!typed.NodeId {
    const arity: usize = if (kind == .update) 3 else 2;
    if (args.len != arity) {
        try self.addDiagnostic(.arity_mismatch, origin);
        return self.errorNode(origin);
    }
    const thunk = try TaskThunkScope.begin(self);
    defer thunk.end(self);
    const target = try self.checkNode(args[0]);
    const rows = try self.checkNode(args[1]);
    const patch = if (kind == .update) try self.checkNode(args[2]) else typed.missing_node;
    if (self.isErrorNode(target) or self.isErrorNode(rows) or
        (kind == .update and self.isErrorNode(patch)))
    {
        return self.errorNode(origin);
    }
    // A host collection read or a table literal is a concrete type; the mutation reads
    // its shape through the graph like any inferred table.
    const row_ref = (self.engine.tableRow(self.refOf(target))) orelse {
        try self.addDiagnostic(.type_mismatch, self.core_tree.nodeOrigin(args[0]));
        return self.errorNode(origin);
    };
    // Provider tables carry write facts on their (concrete) row type: derived insert
    // and update input types and delete authority. A table without facts keeps the
    // literal semantics: the full row inserts, every field updates, delete allowed.
    // Generalizing resolution reads the row without defaulting open inference vars;
    // a still-open row resolves to a var-tailed type that simply has no facts.
    const facts = check_table.tableFactsForTarget(self, target, try self.engine.resolveFreshTableRow(row_ref, .generalize));
    // The row the write is checked against and its payload formats by: the table's
    // row, with any optional column the write fills with a plain value narrowed to
    // that value's type (writeRow). Null when the write does not fit.
    const write_row: ?infer.Ref = switch (kind) {
        .insert => blk: {
            if (facts != null and facts.?.insert_row == null) {
                try self.addDiagnostic(.type_mismatch, self.core_tree.nodeOrigin(args[0]));
                break :blk null;
            }
            const incoming_row = (self.engine.tableRow(self.refOf(rows))) orelse
                (self.engine.listElem(self.refOf(rows))) orelse {
                try self.addDiagnostic(.type_mismatch, self.core_tree.nodeOrigin(args[1]));
                break :blk null;
            };
            if (facts) |f| {
                // Instantiated, not concrete: the field list must be visible to
                // judge which fields the row may leave out.
                break :blk try checkInsertRow(self, try self.instantiate(f.insert_row.?), incoming_row, self.core_tree.nodeOrigin(args[1]));
            }
            const expected = try writeRow(self, row_ref, incoming_row);
            if (!try check_match.unifyOrPair(self, expected, incoming_row, self.core_tree.nodeOrigin(args[1]))) break :blk null;
            break :blk expected;
        },
        .delete => blk: {
            if (self.engine.tableRow(self.refOf(rows)) == null) {
                try self.addDiagnostic(.type_mismatch, self.core_tree.nodeOrigin(args[1]));
                break :blk null;
            }
            if (facts != null and !facts.?.can_delete) {
                try self.addDiagnostic(.type_mismatch, self.core_tree.nodeOrigin(args[0]));
                break :blk null;
            }
            break :blk row_ref;
        },
        .update => blk: {
            if (facts != null and facts.?.update_row == null) {
                try self.addDiagnostic(.type_mismatch, self.core_tree.nodeOrigin(args[0]));
                break :blk null;
            }
            if (self.engine.tableRow(self.refOf(rows)) == null) {
                try self.addDiagnostic(.type_mismatch, self.core_tree.nodeOrigin(args[1]));
                break :blk null;
            }
            const updatable_row = if (facts) |f|
                try self.engine.concrete(f.update_row.?)
            else
                row_ref;
            break :blk try checkUpdatePatch(self, updatable_row, patch, self.core_tree.nodeOrigin(args[2]));
        },
    };
    const checked = write_row orelse return self.errorNode(origin);
    const payload = try tableMutationPayload(
        self,
        origin,
        target,
        rows,
        if (kind == .update) patch else null,
        try self.engine.resolveFreshTableRow(checked, .default_all),
    );
    const tag: sym.Symbol = switch (kind) {
        .insert => .@"table-insert",
        .delete => .@"table-delete",
        .update => .@"table-update",
    };
    return finishTaskThunkWithPayloadType(self, origin, tag, payload, try tableMutationRef(self));
}

/// The row a write is checked against: `expected` with each optional field the incoming row
/// fills with a value that cannot be empty narrowed to that value's type, the way an `if` arm
/// lifts into an optional result. A literal `5` or a `:string` parameter fits a `:int?` or
/// `:string?` column; `null` or an optional value still meets the optional itself, and an
/// unconstrained value keeps the column's type to infer from. The narrowed row is also what the
/// payload formats by, so each cell is written from the value as it is.
fn writeRow(self: *Builder, expected: infer.Ref, incoming: infer.Ref) Error!infer.Ref {
    var given: std.ArrayList(infer.FieldRef) = .empty;
    defer given.deinit(self.allocator);
    if ((try self.engine.collectRow(incoming, &given)) == null or given.items.len == 0) return expected;
    var fields: std.ArrayList(infer.FieldRef) = .empty;
    defer fields.deinit(self.allocator);
    const expected_tail = (try self.engine.collectRow(expected, &fields)) orelse return expected;
    if (fields.items.len == 0) return expected;
    var narrowed = false;
    for (fields.items) |*field| {
        const value = for (given.items) |g| {
            if (g.name == field.name) break g.ref;
        } else continue;
        const inner = (self.engine.optionalInner(field.ref)) orelse continue;
        if (self.engine.isUnconstrained(value) or self.engine.optionalInner(value) != null) continue;
        field.ref = inner;
        narrowed = true;
    }
    if (!narrowed) return expected;
    const tail_ref = switch (expected_tail) {
        .closed => infer.no_tail,
        .open => |tail| tail,
    };
    return self.engine.openRecordOf(fields.items, tail_ref);
}

const RecordSubsetOptions = struct {
    require_non_empty: bool = false,
    require_non_optional_fields: bool = false,
    narrow_optionals: bool = true,
};

/// Checks that `actual_row` is a closed record whose fields are a subset of `target_row`
/// (with optional-field narrowing via `writeRow` when enabled). Returns the checked target
/// row, or null when a diagnostic was reported.
fn checkRecordSubset(
    self: *Builder,
    target_row: infer.Ref,
    actual_row: infer.Ref,
    origin: Atom,
    opts: RecordSubsetOptions,
) Error!?infer.Ref {
    var provided: std.ArrayList(infer.FieldRef) = .empty;
    defer provided.deinit(self.allocator);
    const tail = (try self.engine.collectRow(actual_row, &provided)) orelse {
        try self.addDiagnostic(.type_mismatch, origin);
        return null;
    };
    if (tail != .closed or (opts.require_non_empty and provided.items.len == 0)) {
        try self.addDiagnostic(.type_mismatch, origin);
        return null;
    }
    if (opts.require_non_optional_fields) {
        var expected: std.ArrayList(infer.FieldRef) = .empty;
        defer expected.deinit(self.allocator);
        if ((try self.engine.collectRow(target_row, &expected)) == null) {
            try self.addDiagnostic(.type_mismatch, origin);
            return null;
        }
        for (expected.items) |field| {
            const present = for (provided.items) |given| {
                if (given.name == field.name) break true;
            } else false;
            if (present or self.engine.optionalInner(field.ref) != null) continue;
            try self.addDiagnosticFull(.type_mismatch, origin, .{ .type_pair = .{
                .lhs = try self.engine.resolveFresh(target_row, .generalize),
                .rhs = try self.engine.resolveFresh(actual_row, .generalize),
            } }, null);
            return null;
        }
    }
    const checked = if (opts.narrow_optionals) try writeRow(self, target_row, actual_row) else target_row;
    const open_provided = try self.engine.openRecordOf(provided.items, try self.engine.fresh(.none));
    if (!try check_match.unifyOrPair(self, checked, open_provided, origin)) return null;
    return checked;
}

/// An insert into a table with write facts: the incoming row may leave out a defaulted
/// (optional) field of the insert row, and every field it does carry must fit (writeRow).
/// Returns the row the insert is checked against, or null when it does not fit.
fn checkInsertRow(self: *Builder, expected_row: infer.Ref, incoming_row: infer.Ref, origin: Atom) Error!?infer.Ref {
    return checkRecordSubset(self, expected_row, incoming_row, origin, .{ .require_non_optional_fields = true });
}

/// A patch is a closed record whose every field exists in the target row with a fitting
/// type (writeRow). Row polymorphism does the containment check: the target row must absorb an open
/// record of the patch's fields, constraining still-open patch values (a lambda parameter)
/// instead of defaulting them.
/// Returns the row the update is checked against, or null when it does not fit.
fn checkUpdatePatch(self: *Builder, row_ref: infer.Ref, patch: typed.NodeId, origin: Atom) Error!?infer.Ref {
    return checkRecordSubset(self, row_ref, self.refOf(patch), origin, .{ .require_non_empty = true });
}

/// The member name of a `<module>.<member>` call on an unshadowed std module. Compiler-owned
/// verbs (table mutation, files.list) intercept here before ordinary member resolution.
fn stdMemberName(self: *Builder, callee: core.Node, module_name: []const u8) ?[]const u8 {
    if (callee.tag != .field_access) return null;
    const access = callee.fieldAccess();
    const receiver = self.core_tree.node(access.receiver);
    if (receiver.tag != .name_ref) return null;
    const alias = receiver.nameRef();
    if (self.resolver.bindings.get(alias) != null or self.localRef(alias) != null or self.stdModule(alias) == null) return null;
    if (!std.mem.eql(u8, self.symbols.name(alias), module_name)) return null;
    return self.symbols.name(access.member);
}

fn tableMemberName(self: *Builder, callee: core.Node) ?[]const u8 {
    return stdMemberName(self, callee, "table");
}

/// The verbs the checker types itself, because their arguments carry a schema, defer to a
/// task, or join sequences of one kind.
/// Each is recognized only where its name still means the std verb: a binding or local of
/// the same name shadows it, like any other name.
pub const StdVerb = enum {
    table_insert,
    table_delete,
    table_update,
    table_selection,
    table_of,
    files_list,
    files_search,
    read_table,
    parse_table,
    concat_all,
    write_file,
    task,
    print,
    ui_reset,
};

pub fn stdVerb(self: *Builder, callee: core.Node, arg_count: usize) ?StdVerb {
    if (tableMemberName(self, callee)) |member| {
        if (std.mem.eql(u8, member, "insert")) return .table_insert;
        if (std.mem.eql(u8, member, "delete")) return .table_delete;
        if (std.mem.eql(u8, member, "update")) return .table_update;
        if (std.mem.eql(u8, member, "selection")) return .table_selection;
        if (std.mem.eql(u8, member, "of")) return .table_of;
        return null;
    }
    // Joining a whole list is its own name: the language has no overloading by arity, so
    // `concat a b` stays the one meaning of `concat`.
    if (stdMemberName(self, callee, "list")) |member| {
        if (arg_count == 1 and std.mem.eql(u8, member, "concat")) return .concat_all;
        return null;
    }
    if (stdMemberName(self, callee, "files")) |member| {
        if (std.mem.eql(u8, member, "list")) return .files_list;
        if (std.mem.eql(u8, member, "search")) return .files_search;
        return null;
    }
    if (stdMemberName(self, callee, "ui")) |member| {
        if (std.mem.eql(u8, member, "reset")) return .ui_reset;
        return null;
    }
    if (callee.tag != .name_ref) return null;
    const symbol = callee.nameRef();
    if (self.resolver.bindings.get(symbol) != null or self.localRef(symbol) != null) return null;
    if (symbol == sym.Symbol.@"read-table".value()) return .read_table;
    if (symbol == sym.Symbol.@"parse-table".value()) return .parse_table;
    if (symbol == sym.Symbol.@"write-file".value()) return .write_file;
    if (symbol == sym.Symbol.task.value()) return .task;
    if (arg_count == 1 and std.mem.eql(u8, self.symbols.name(symbol), "print")) return .print;
    if (std.mem.eql(u8, self.symbols.name(symbol), "reset")) return .ui_reset;
    return null;
}

/// A host-collection read: a reactive typed provider table served by the host executor.
/// The perform payload is the collection id; the runtime resolves it to the registered op,
/// schema, and facts, and stamps the host source with interned row keys.
pub fn checkHostCollectionRead(self: *Builder, origin: Atom, collection: HostCollection) Error!typed.NodeId {
    const table_ty = try self.types.intern(.{ .table = collection.row_ty });
    const result_ref = try self.engine.concrete(table_ty);
    const int_ref = try self.engine.concrete(.int);
    const op_ty = try self.engine.funcWith(&.{int_ref}, result_ref, try self.engine.freshEffects());
    if (!try extendEffects(self, collection.effect_name, op_ty, origin)) return self.errorNode(origin);
    const payload = try self.addTyped(typed.literalNode(collection.id), origin, int_ref);
    return self.addTyped(
        .{ .tag = .perform, .a = payload, .b = sym.Symbol.@"host-table".value() },
        origin,
        result_ref,
    );
}

/// `files.list path`: a compiler-owned collection verb. The result is the concrete
/// folder provider table (typed columns, files-executor source, and write facts) built
/// directly by the scheduler when the effect is serviced, never an encoded blob.
pub fn checkListFiles(self: *Builder, origin: Atom, args: []const core.NodeId) Error!typed.NodeId {
    if (args.len != 1) {
        try self.addDiagnostic(.arity_mismatch, origin);
        return self.errorNode(origin);
    }
    const payload = try self.checkNode(args[0]);
    const payload_ref = self.refOf(payload);
    if (self.isBlocked(payload_ref)) return self.errorNode(origin);
    const path_ref = try self.engine.concrete(.string);
    if (!try check_match.unifyOrPair(self, path_ref, payload_ref, origin)) return self.errorNode(origin);
    const row_ty = try files_tables.registerFacts(self.types);
    const table_ty = try self.types.intern(.{ .table = row_ty });
    const result_ref = try self.engine.concrete(table_ty);
    const op_ty = try self.engine.funcWith(&.{path_ref}, result_ref, try self.engine.freshEffects());
    const name_id = try self.types.internName(self.symbols.name(sym.Symbol.@"list-files".value()));
    if (!try extendEffects(self, name_id, op_ty, origin)) return self.errorNode(origin);
    return self.addTyped(
        .{ .tag = .perform, .a = payload, .b = sym.Symbol.@"list-files".value() },
        origin,
        result_ref,
    );
}

/// `files.search pattern [options]`: a compiler-owned collection verb over the workspace.
/// The result is a read-only typed match table served by the host-registered search executor
/// (a host without one serves no matches). `options` is a record naming any subset of
/// {scope: string, regex: bool, layer: string}; the payload record carries pattern and
/// options for the scheduler to decode by field name.
pub fn checkFilesSearch(self: *Builder, origin: Atom, args: []const core.NodeId) Error!typed.NodeId {
    if (args.len < 1 or args.len > 2) {
        try self.addDiagnostic(.arity_mismatch, origin);
        return self.errorNode(origin);
    }
    const pattern = try self.checkNode(args[0]);
    const pattern_ref = self.refOf(pattern);
    if (self.isBlocked(pattern_ref)) return self.errorNode(origin);
    const string_ref = try self.engine.concrete(.string);
    if (!try check_match.unifyOrPair(self, string_ref, pattern_ref, origin)) return self.errorNode(origin);

    var options = typed.missing_node;
    if (args.len == 2) {
        options = try self.checkNode(args[1]);
        if (self.isErrorNode(options)) return self.errorNode(origin);
        const options_origin = self.core_tree.nodeOrigin(args[1]);
        const allowed_row = try self.engine.recordOf(&.{
            .{ .name = try self.types.internName("scope"), .ref = string_ref },
            .{ .name = try self.types.internName("regex"), .ref = try self.engine.concrete(.bool) },
            .{ .name = try self.types.internName("layer"), .ref = string_ref },
        });
        if ((try checkRecordSubset(self, allowed_row, self.refOf(options), options_origin, .{ .narrow_optionals = false })) == null) {
            return self.errorNode(origin);
        }
    }

    var fields: [2]infer.FieldRef = undefined;
    var fields_len: usize = 0;
    fields[fields_len] = .{ .name = try self.types.internName("pattern"), .ref = pattern_ref };
    fields_len += 1;
    if (options != typed.missing_node) {
        fields[fields_len] = .{ .name = try self.types.internName("options"), .ref = self.refOf(options) };
        fields_len += 1;
    }
    const rec_ty = try self.engine.recordOf(fields[0..fields_len]);
    var vals: [2]typed.NodeId = undefined;
    var vals_len: usize = 0;
    vals[vals_len] = pattern;
    vals_len += 1;
    if (options != typed.missing_node) {
        vals[vals_len] = options;
        vals_len += 1;
    }
    const payload = try self.addTypedRecord(vals[0..vals_len], fields[0..fields_len], origin, rec_ty);

    const row_ty = try files_tables.searchRowType(self.types);
    const table_ty = try self.types.intern(.{ .table = row_ty });
    const result_ref = try self.engine.concrete(table_ty);
    const envelope = try internalEnvelopeRef(self, "<search-files>");
    const op_ty = try self.engine.funcWith(&.{envelope}, result_ref, try self.engine.freshEffects());
    const name_id = try self.types.internName(self.symbols.name(sym.Symbol.@"search-files".value()));
    if (!try extendEffects(self, name_id, op_ty, origin)) return self.errorNode(origin);
    return self.addTyped(
        .{ .tag = .perform, .a = payload, .b = sym.Symbol.@"search-files".value() },
        origin,
        result_ref,
    );
}

/// Selection is an interaction read inside an already-lazy task, not another task constructor.
/// Its reply retains the target's exact table type; the scheduler supplies the invocation's
/// captured row domain when the perform is reached.
pub fn checkTableSelection(self: *Builder, origin: Atom, args: []const core.NodeId) Error!typed.NodeId {
    if (args.len != 1) {
        try self.addDiagnostic(.arity_mismatch, origin);
        return self.errorNode(origin);
    }
    const target = try self.checkNode(args[0]);
    if (self.isErrorNode(target)) return self.errorNode(origin);
    const target_ref = self.refOf(target);
    if ((try self.tableRowOf(target_ref)) == null) {
        try self.addDiagnostic(.type_mismatch, self.core_tree.nodeOrigin(args[0]));
        return self.errorNode(origin);
    }

    const envelope = try internalEnvelopeRef(self, "<table-selection>");
    const op_ty = try self.engine.funcWith(&.{envelope}, envelope, try self.engine.freshEffects());
    const name_id = try self.types.internName(self.symbols.name(sym.Symbol.@"table-selection".value()));
    if (!try extendEffects(self, name_id, op_ty, origin)) return self.errorNode(origin);
    return self.addTyped(
        .{ .tag = .perform, .a = target, .b = sym.Symbol.@"table-selection".value() },
        origin,
        target_ref,
    );
}

/// Closes a niladic fn over body and the current (thunk) effect row and brands it Task result:
/// the reified fn -> void !row, tagged with the phantom result the task
/// produces (void for the write verbs, the body's type for `task expr`).
fn wrapTaskThunk(self: *Builder, origin: Atom, body_node: typed.NodeId, result_ref: infer.Ref) Error!typed.NodeId {
    const fn_ref = try self.engine.funcWith(&.{}, self.void_ref, self.lexical.current_effects);
    const handle = self.typed_tree.extra.begin();
    defer handle.drop();
    const range = try handle.commit(self.allocator);
    const fn_node = try self.addTyped(
        .{ .tag = .@"fn", .a = body_node, .b = range.start, .c = 0 },
        origin,
        fn_ref,
    );
    return self.addTyped(.{ .tag = .brand_cast, .a = fn_node }, origin, try self.engine.taskOf(result_ref));
}

/// task expr reifies any expression into a task: the body evaluates when the task runs,
/// performing whatever effects it performs: the general form the write verbs specialize.
pub fn checkTask(self: *Builder, origin: Atom, args: []const core.NodeId) Error!typed.NodeId {
    if (args.len != 1) {
        try self.addDiagnostic(.arity_mismatch, origin);
        return self.errorNode(origin);
    }
    const thunk = try TaskThunkScope.begin(self);
    defer thunk.end(self);
    const body_node = if (self.core_tree.node(args[0]).tag == .list)
        try checkTaskBatch(self, args[0])
    else
        try self.checkNode(args[0]);
    if (self.isErrorNode(body_node)) return self.errorNode(origin);
    return wrapTaskThunk(self, origin, body_node, self.refOf(body_node));
}

/// `task [a b]` composes a batch: the runner forces each element in order and discards its
/// result, so tasks of different result types compose: a table mutation followed by a host
/// verb that replies with feedback text. The batch types as `[Task void]`. A list with any
/// non-task element keeps ordinary homogeneous list typing (`task [1 2]` stays a task whose
/// result is a list of ints).
fn checkTaskBatch(self: *Builder, list_id: core.NodeId) Error!typed.NodeId {
    const origin = self.core_tree.nodeOrigin(list_id);
    var children: std.ArrayList(typed.NodeId) = .empty;
    defer children.deinit(self.allocator);

    var blocked = false;
    var all_tasks = true;
    for (self.core_tree.extras(list_id)) |child| {
        const checked = try self.checkNode(child);
        try children.append(self.allocator, checked);
        if (self.isErrorNode(checked)) {
            blocked = true;
            continue;
        }
        if (!refExpectsTask(self, self.refOf(checked))) all_tasks = false;
    }
    if (blocked) return self.errorNode(origin);
    const elem = if (all_tasks and children.items.len > 0)
        try self.engine.taskOf(self.void_ref)
    else
        (try check_table.shapeHomogeneousValues(self, children.items, null, origin, .type_mismatch)) orelse
            return self.errorNode(origin);

    const handle = self.typed_tree.extra.begin();
    defer handle.drop();
    try handle.pushSlice(self.allocator, children.items);
    const range = try handle.commit(self.allocator);
    return self.addTyped(.{ .tag = .list, .a = range.start, .b = range.len }, origin, try self.engine.listOf(elem));
}

/// The !write payload: a {path, data} record the execution handler unpacks by field name.
fn taskPayloadRecord(
    self: *Builder,
    origin: Atom,
    path_node: typed.NodeId,
    data_node: typed.NodeId,
) Error!typed.NodeId {
    const fields = [_]infer.FieldRef{
        .{ .name = try self.types.internName("path"), .ref = self.refOf(path_node) },
        .{ .name = try self.types.internName("data"), .ref = self.refOf(data_node) },
    };
    const rec_ty = try self.engine.recordOf(&fields);
    return self.addTypedRecord(&.{ path_node, data_node }, &fields, origin, rec_ty);
}

/// Synthesizes an application of a registry native to already-checked argument nodes.
fn applyNative(self: *Builder, name: []const u8, args: []const typed.NodeId, origin: Atom) Error!typed.NodeId {
    const native_id = native.lookupShort(name).?;
    const callee = try self.checkNativeRef(native_id, origin);
    var arg_refs: std.ArrayList(infer.Ref) = .empty;
    defer arg_refs.deinit(self.allocator);
    for (args) |arg| try arg_refs.append(self.allocator, self.refOf(arg));
    const result = try self.engine.fresh(.none);
    const shape = try self.engine.funcWith(arg_refs.items, result, self.lexical.current_effects);
    if (!try check_match.unifyOrPair(self, self.refOf(callee), shape, origin)) return self.errorNode(origin);
    const handle = self.typed_tree.extra.begin();
    defer handle.drop();
    try handle.pushSlice(self.allocator, args);
    const range = try handle.commit(self.allocator);
    return self.addTyped(.{ .tag = .apply, .a = callee, .b = range.start, .c = range.len }, origin, result);
}

/// Task absorption: an argument position expecting `:(task _)` checks its expression under a
/// task thunk's effect row and reifies it, so `button "Save" (write-file "out.txt" "ok")` needs
/// no explicit task wrapper. A body producing a task chains when run; a string result streams as
/// the run's reply.
pub fn refExpectsTask(self: *Builder, ref: infer.Ref) bool {
    return self.engine.taskResult(ref) != null;
}

pub fn absorbTaskArg(self: *Builder, arg: core.NodeId) Error!typed.NodeId {
    const origin = self.core_tree.nodeOrigin(arg);
    const thunk = try TaskThunkScope.begin(self);
    defer thunk.end(self);
    const body_node = try self.checkNode(arg);
    if (self.isErrorNode(body_node)) return self.errorNode(origin);
    return wrapTaskThunk(self, origin, body_node, self.refOf(body_node));
}

pub fn checkWriteFile(self: *Builder, origin: Atom, args: []const core.NodeId) Error!typed.NodeId {
    if (args.len != 2) {
        try self.addDiagnostic(.arity_mismatch, origin);
        return self.errorNode(origin);
    }
    const thunk = try TaskThunkScope.begin(self);
    defer thunk.end(self);
    const path_node = try self.checkNode(args[0]);
    const data_node = try self.checkNode(args[1]);
    if (self.isErrorNode(path_node) or self.isErrorNode(data_node)) return self.errorNode(origin);
    const string_ref = try self.engine.concrete(.string);
    if (!try check_match.unifyOrPair(self, string_ref, self.refOf(path_node), origin)) return self.errorNode(origin);
    const bytes_ref = try self.engine.concrete(.bytes);
    if (!try check_match.unifyOrPair(self, bytes_ref, self.refOf(data_node), origin)) return self.errorNode(origin);
    const payload = try taskPayloadRecord(self, origin, path_node, data_node);
    return finishTaskThunk(self, origin, .write, payload);
}

/// print x accepts any value. Like the write verbs it is lazy: the argument evaluates when
/// the task runs, is rendered there by show (the same formatter cells use), and the string
/// performs !stdout.
pub fn checkPrint(self: *Builder, origin: Atom, args: []const core.NodeId) Error!typed.NodeId {
    if (args.len != 1) {
        try self.addDiagnostic(.arity_mismatch, origin);
        return self.errorNode(origin);
    }
    const thunk = try TaskThunkScope.begin(self);
    defer thunk.end(self);
    const value_node = try self.checkNode(args[0]);
    if (self.isErrorNode(value_node)) return self.errorNode(origin);
    const payload = try applyNative(self, "show", &.{value_node}, origin);
    if (self.isErrorNode(payload)) return self.errorNode(origin);
    return finishTaskThunk(self, origin, .stdout, payload);
}

/// `reset s` / `ui.reset s`: builds a `Task void` that clears any session override and
/// validation draft on the page's `state` def `s`, restoring its default value. Probing `s`
/// in its own scope verifies it names a state without adding `!s` to the caller or task
/// effect row, so a Reset button neither re-runs when `s` changes nor blocks on an invalid draft.
pub fn checkUiReset(self: *Builder, origin: Atom, args: []const core.NodeId) Error!typed.NodeId {
    if (args.len != 1) {
        try self.addDiagnostic(.arity_mismatch, origin);
        return self.errorNode(origin);
    }
    const state_symbol = blk: {
        const probe = try TaskThunkScope.begin(self);
        defer probe.end(self);
        const checked = try self.checkNode(args[0]);
        if (self.isErrorNode(checked)) return self.errorNode(origin);
        break :blk check_projection.stateReadSymbol(self, checked) orelse {
            try self.addDiagnostic(.reset_needs_state, origin);
            return self.errorNode(origin);
        };
    };
    const thunk = try TaskThunkScope.begin(self);
    defer thunk.end(self);
    const packed_key: u64 = (@as(u64, self.env.module) << 32) | @as(u64, state_symbol);
    const payload = try self.addTyped(
        typed.literalNode(packed_key),
        origin,
        try self.engine.concrete(.int),
    );
    return finishTaskThunkWithPayloadType(
        self,
        origin,
        .@"reset-state",
        payload,
        try internalEnvelopeRef(self, "ResetState"),
    );
}

/// Adds an effect entry to the ambient row, unifying with an existing entry's
/// operation signature when the tag is already present.
pub fn extendEffects(self: *Builder, name_id: u32, op_ty: infer.Ref, origin: Atom) Error!bool {
    const extension = try self.engine.openRecordOf(
        &.{.{ .name = name_id, .ref = op_ty }},
        try self.engine.freshEffectTail(),
    );
    if (!try check_match.unifyOrPair(self, self.lexical.current_effects, extension, origin)) return false;
    return true;
}

/// Registers an abort-only trap effect (`!null` or `!div-by-zero`) on the ambient row.
/// A handler cannot resume it with a stand-in because one scope may mix raising sites of
/// different types sharing the same row entry, so the signature is `void -> void`.
pub fn registerTrapEffect(self: *Builder, tag: sym.Symbol, origin: Atom) Error!bool {
    const name_id = try self.types.internName(self.symbols.name(tag.value()));
    const op_ty = try self.engine.funcWith(
        &.{self.void_ref},
        self.void_ref,
        try self.engine.freshEffects(),
    );
    return extendEffects(self, name_id, op_ty, origin);
}

/// handle !tag p -> body scopes over rest: the rest is checked under a row extended
/// with the tag (discharged here, so it never escapes), and the handler body sees the
/// payload param plus a resume continuation typed reply -> result.
pub fn checkHandle(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
    const node = self.core_tree.node(node_id);
    const origin = self.core_tree.nodeOrigin(node_id);
    const parts = node.handle(self.core_tree);
    if (builtin_effects.find(parts.tag)) |kind| {
        if (kind == .internal) {
            try self.addDiagnostic(.internal_effect, origin);
            return self.errorNode(origin);
        }
    }
    const name_id = try self.types.internName(self.symbols.name(parts.tag));

    const payload = try self.engine.fresh(.none);
    const reply = try self.engine.fresh(.none);
    const op_ty = try self.engine.funcWith(&.{payload}, reply, try self.engine.freshEffects());

    const outer = self.lexical.current_effects;
    const rest_effects = try self.engine.freshEffects();
    const rest = blk: {
        const effects_guard = check.EffectsGuard.begin(self, rest_effects);
        defer effects_guard.end(self);
        break :blk try self.checkNode(parts.rest);
    };
    if (!self.isErrorNode(rest)) {
        try warnUnusedHandle(self, parts.tag, name_id, rest_effects, origin);
    }
    const inner = try self.engine.openRecordOf(
        &.{.{ .name = name_id, .ref = op_ty }},
        outer,
    );
    if (!try check_match.unifyOrPair(self, rest_effects, inner, origin)) return self.errorNode(origin);
    const result = self.refOf(rest);

    // Handler bodies compile as their own closure/frame, so isolate `fn_depth` and clear
    // `current_return_ref` BEFORE binding this handler's `resume`: that way an outer handler's
    // `resume` cannot escape into a nested handler body, while this handler's own `resume` works.
    const frame_guard = check.FrameGuard.begin(self, self.lexical.current_effects, 0);
    defer frame_guard.end(self);
    const scope_base = self.lexical.locals.items.len;
    defer self.lexical.locals.shrinkRetainingCapacity(scope_base);
    if (parts.param != 0) {
        try self.lexical.locals.append(self.allocator, .{ .symbol = parts.param, .ref = payload, .is_param = true });
    }
    const resume_ty = try self.engine.funcWith(&.{reply}, result, try self.engine.freshEffects());
    try self.lexical.locals.append(self.allocator, .{
        .symbol = parts.resume_symbol,
        .ref = resume_ty,
        .is_resume = true,
        .abort_only = builtin_effects.isAbortOnly(parts.tag),
        .fn_depth = self.lexical.fn_depth,
    });
    var body = try self.checkNode(parts.body);
    if (self.isErrorNode(rest) or self.isErrorNode(body)) return self.errorNode(origin);
    // An aborting handler's body becomes the handle expression's value, so it must match the
    // handled block's type: unless that block is void (a statement or => check scoped under a
    // with-style handle), where the value is discarded. Forcing a non-void abort body to match
    // void there is a false mismatch, so only unify when the result is actually consumed.
    if (self.engine.peekConcrete(result) != .void) {
        body = (try self.checkAgainst(result, body, origin, .type_mismatch, false)) orelse
            return self.errorNode(origin);
    }

    const handle = self.typed_tree.extra.begin();
    defer handle.drop();
    try handle.pushSlice(self.allocator, &.{ parts.tag, parts.param, body, rest, 0 });
    const range = try handle.commit(self.allocator);
    try self.zonk_table.handle_payloads.append(self.allocator, .{ .range = range, .ref = payload, .scope = self.currentDefScope() });
    return self.addTyped(.{ .tag = .handle, .a = range.start, .b = range.len }, origin, result);
}

/// Warns when `handle !tag` wraps an expression that statically never performs `!tag` and
/// does not invoke an enclosing parameter/continuation or recursive member whose effect row could
/// supply it. When a near-matching effect is performed in the handled block, suggests that tag.
fn warnUnusedHandle(
    self: *Builder,
    tag_symbol: symbol_table.SymbolId,
    name_id: u32,
    rest_effects: infer.Ref,
    origin: Atom,
) Error!void {
    var fields: std.ArrayList(infer.FieldRef) = .empty;
    defer fields.deinit(self.allocator);
    const tail = (try self.engine.collectRowOf(.record, rest_effects, &fields)) orelse return;
    for (fields.items) |field| {
        if (field.name == name_id) return;
    }
    if (tail == .open) {
        const tail_root = tail.open;
        for (self.lexical.locals.items) |local| {
            if ((local.is_param or local.is_resume) and self.engine.occursIn(tail_root, local.ref)) return;
        }
        for (self.resolver.group_stack.items) |member| {
            if (member.seed) |seed| {
                if (self.engine.occursIn(tail_root, seed)) return;
            }
        }
    }
    if (check.findClosestField(self.types, self.symbols.name(tag_symbol), fields.items)) |suggestion| {
        try self.addWarning(.unused_effect_handler, origin, .{ .symbol_hint = .{
            .symbol = tag_symbol,
            .suggestion = suggestion,
        } });
    } else {
        try self.addWarning(.unused_effect_handler, origin, .{ .symbol = tag_symbol });
    }
}

/// Applying the handler-scope resume binding continues the suspended computation.
pub fn checkResume(
    self: *Builder,
    origin: Atom,
    local: Local,
    args: []const core.NodeId,
) Error!typed.NodeId {
    if (args.len != 1) {
        try self.addDiagnostic(.arity_mismatch, origin);
        return self.errorNode(origin);
    }
    // Built-in trap effects (!div-by-zero, !null, !parse-error) have no single stand-in that
    // fits every raising site in one scope, so there is nothing to resume with.
    if (local.abort_only) {
        try self.addDiagnostic(.abort_only_effect, origin);
        return self.errorNode(origin);
    }
    const arg = try self.checkNode(args[0]);
    const arg_ref = self.refOf(arg);
    if (self.isBlocked(arg_ref)) return self.errorNode(origin);

    const result = try self.engine.fresh(.none);
    const shape = try self.engine.funcWith(&.{arg_ref}, result, try self.engine.freshEffects());
    if (!try check_match.unifyOrPair(self, local.ref, shape, origin)) return self.errorNode(origin);
    return self.addTyped(.{ .tag = .@"resume", .a = arg, .b = local.symbol }, origin, result);
}

pub fn resumeLocal(self: *Builder, symbol: symbol_table.SymbolId) ?Local {
    var index = self.lexical.locals.items.len;
    while (index > 0) {
        index -= 1;
        const local = self.lexical.locals.items[index];
        if (local.symbol == symbol) return if (local.is_resume) local else null;
    }
    return null;
}

/// Each pair becomes its own expect node and its own cell, so name refs inside a
/// pair attribute dependencies to that pair's cell.
pub fn checkExpectValue(self: *Builder, node_id: core.NodeId) Error!typed.NodeId {
    const node = self.core_tree.node(node_id);
    const origin = self.core_tree.nodeOrigin(node_id);
    const items = self.core_tree.extra.slice(node.range());

    var pairs: std.ArrayList(typed.NodeId) = .empty;
    defer pairs.deinit(self.allocator);

    var index: usize = 0;
    while (index + 1 < items.len) : (index += 2) {
        const pair_origin = self.core_tree.nodeOrigin(items[index]);
        const old_cell = self.current_cell;
        self.current_cell = self.cellIdForOrigin(pair_origin);
        defer self.current_cell = old_cell;

        const got = try self.checkNode(items[index]);
        const expected = try self.checkNode(items[index + 1]);
        if (self.isErrorNode(got) or self.isErrorNode(expected)) continue;

        const got_ref = self.refOf(got);
        const expected_ref = self.refOf(expected);
        const operand = try self.engine.fresh(.equatable);
        if (!try check_match.unifyRefsWithCode(self, operand, got_ref, pair_origin, .unsupported_binary_operator)) continue;
        if (!try check_match.unifyRefsWithCode(self, operand, expected_ref, pair_origin, .unsupported_binary_operator)) continue;

        try pairs.append(self.allocator, try self.addTyped(.{ .tag = .expect, .a = got, .b = expected }, pair_origin, operand));
    }

    const handle = self.typed_tree.extra.begin();
    defer handle.drop();
    try handle.pushSlice(self.allocator, pairs.items);
    const range = try handle.commit(self.allocator);
    return self.addTyped(.{ .tag = .expect_value, .a = range.start, .b = range.len }, origin, self.void_ref);
}
