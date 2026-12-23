//! Chart schema, validation, and spec serialization: one declarative table of marks,
//! channels, options, and defaults shared by the checker and the JSON spec writer.

const std = @import("std");
const check = @import("check.zig");
const lower = @import("lower.zig");
const lower_query = @import("lower_query.zig");
const decimal_mod = @import("../runtime/decimal.zig");
const obj_mod = @import("../runtime/object.zig");
const sym = @import("../base/symbol.zig");
const ssa = @import("../ir/ssa.zig");
const plan_mod = @import("../ir/plan.zig");
const typed = @import("../ir/typed.zig");
const type_abi = @import("../runtime/type_abi.zig");
const type_table = @import("../runtime/type_table.zig");
const infer = @import("infer.zig");
const diagnostic = @import("diagnostic.zig");
const source_mod = @import("../base/source.zig");

const Atom = source_mod.Atom;
const CheckBuilder = check.Builder;
const LowerBuilder = lower.Builder;
const LowerError = lower.Error;
pub const Error = std.mem.Allocator.Error;

const chart_row_index_column = "\x00row";

// Declarative chart schema: marks, channels, options

const ChartFamily = enum { cartesian, histogram, density, heatmap, pie };

const DefaultStrategy = enum { none, xy, x_only, quantitative_x };

const Channel = enum {
    x,
    y,
    y1,
    y2,
    color,
    size,
    text,
    facet,
    x_facet,
    y_facet,

    fn fromName(name: []const u8) ?Channel {
        inline for (channel_names) |entry| {
            if (std.mem.eql(u8, name, entry.name)) return entry.channel;
        }
        return null;
    }
};

const channel_names = [_]struct { name: []const u8, channel: Channel }{
    .{ .name = "x", .channel = .x },
    .{ .name = "y", .channel = .y },
    .{ .name = "y1", .channel = .y1 },
    .{ .name = "y2", .channel = .y2 },
    .{ .name = "color", .channel = .color },
    .{ .name = "size", .channel = .size },
    .{ .name = "text", .channel = .text },
    .{ .name = "facet", .channel = .facet },
    .{ .name = "x-facet", .channel = .x_facet },
    .{ .name = "y-facet", .channel = .y_facet },
};

const ChannelSet = std.EnumSet(Channel);

const standard_channels = ChannelSet.initMany(&.{ .x, .y, .color, .size, .text, .facet, .x_facet, .y_facet });
const band_channels = ChannelSet.initMany(&.{ .x, .y1, .y2, .color, .size, .text, .facet, .x_facet, .y_facet });
const density_channels = ChannelSet.initMany(&.{ .x, .color, .facet, .x_facet, .y_facet });
const xy_channels = ChannelSet.initMany(&.{ .x, .y });

const MarkSpec = struct {
    family: ChartFamily,
    defaults: DefaultStrategy = .none,
    allowed_channels: ChannelSet = standard_channels,
    expr_channels: ChannelSet = standard_channels,
    required_channels: ChannelSet = .empty,
    require_any_of: ChannelSet = .empty,
    single_layer_only: bool = false,
};

fn markSpec(mark: sym.Symbol) MarkSpec {
    return switch (mark) {
        .bar, .line, .area, .point => .{ .family = .cartesian, .defaults = .xy },
        .pie => .{ .family = .pie, .defaults = .xy, .single_layer_only = true },
        .box => .{ .family = .cartesian, .required_channels = xy_channels },
        .heatmap => .{ .family = .heatmap, .required_channels = ChannelSet.initMany(&.{ .x, .y, .color }) },
        .rule => .{ .family = .cartesian, .expr_channels = xy_channels, .require_any_of = xy_channels },
        .band => .{
            .family = .cartesian,
            .defaults = .x_only,
            .allowed_channels = band_channels,
            .expr_channels = band_channels,
            .required_channels = ChannelSet.initMany(&.{ .y1, .y2 }),
        },
        .histogram => .{
            .family = .histogram,
            .defaults = .quantitative_x,
            .allowed_channels = ChannelSet.initOne(.x),
            .expr_channels = ChannelSet.initOne(.x),
        },
        .density => .{
            .family = .density,
            .defaults = .quantitative_x,
            .allowed_channels = density_channels,
            .expr_channels = density_channels,
        },
        else => unreachable,
    };
}

const ChannelConstraint = enum { renderable, numeric, quantitative };

fn channelConstraint(mark: sym.Symbol, channel: Channel, horizontal_bar: bool) ChannelConstraint {
    return switch (channel) {
        .x => switch (mark) {
            .histogram, .density => .quantitative,
            .rule => .numeric,
            .bar => if (horizontal_bar) .numeric else .renderable,
            else => .renderable,
        },
        .y => if (mark == .heatmap or (mark == .bar and horizontal_bar)) .renderable else .numeric,
        .y1, .y2, .size => .numeric,
        .color => if (mark == .heatmap) .numeric else .renderable,
        .text, .facet, .x_facet, .y_facet => .renderable,
    };
}

const OptionKind = enum { int_range, text, one_of, boolean, number, positive_number, unit_number };

const OptionInfo = struct {
    name: []const u8,
    kind: OptionKind,
    min: i64 = 0,
    max: i64 = 0,
    choices: []const []const u8 = &.{},
    marks: []const sym.Symbol = &.{},

    fn allowsMark(self: OptionInfo, mark: sym.Symbol) bool {
        if (self.marks.len == 0) return true;
        for (self.marks) |allowed| {
            if (allowed == mark) return true;
        }
        return false;
    }
};

const chart_options = [_]OptionInfo{
    .{ .name = "width", .kind = .int_range, .min = 320, .max = 960 },
    .{ .name = "height", .kind = .int_range, .min = 160, .max = 720 },
    .{ .name = "title", .kind = .text },
    .{ .name = "subtitle", .kind = .text },
    .{ .name = "palette", .kind = .one_of, .choices = &.{ "default", "sequential", "diverging", "warm", "cool" } },
    .{ .name = "legend", .kind = .boolean },
    .{ .name = "x-min", .kind = .number },
    .{ .name = "x-max", .kind = .number },
    .{ .name = "y-min", .kind = .number },
    .{ .name = "y-max", .kind = .number },
    .{ .name = "x-label", .kind = .text },
    .{ .name = "y-label", .kind = .text },
};

const layer_options = [_]OptionInfo{
    .{ .name = "stack", .kind = .boolean, .marks = &.{ .bar, .area } },
    .{ .name = "orient", .kind = .one_of, .choices = &.{ "vertical", "horizontal" }, .marks = &.{.bar} },
    .{ .name = "bins", .kind = .int_range, .min = 1, .max = 100, .marks = &.{.histogram} },
    .{ .name = "bandwidth", .kind = .positive_number, .marks = &.{.density} },
    .{ .name = "opacity", .kind = .unit_number },
    .{ .name = "label", .kind = .text, .marks = &.{.rule} },
};

fn optionIndex(name: []const u8) ?usize {
    for (chart_options, 0..) |info, index| {
        if (std.mem.eql(u8, name, info.name)) return index;
    }
    return null;
}

fn layerOptionInfo(name: []const u8) ?OptionInfo {
    for (layer_options) |info| {
        if (std.mem.eql(u8, name, info.name)) return info;
    }
    return null;
}

// Public mark & channel queries

/// Strips a compose disambiguation suffix (`line#2` -> `line`).
pub fn baseMarkName(name: []const u8) []const u8 {
    return if (std.mem.findScalar(u8, name, '#')) |idx| name[0..idx] else name;
}

/// The mark a `chart.compose` body entry names, or null. Body entries stay bare, so this
/// reads the one body-entry list rather than the `chart.<mark>` head spelling.
pub fn markForName(name: []const u8) ?sym.Symbol {
    inline for (sym.chart_body_entries) |mark| {
        if (std.mem.eql(u8, name, @tagName(mark))) return mark;
    }
    return null;
}

pub fn isChartOption(name: []const u8) bool {
    return optionIndex(name) != null or std.mem.eql(u8, name, "caption");
}

pub fn isLayerOption(mark: ?sym.Symbol, name: []const u8) bool {
    const info = layerOptionInfo(name) orelse return false;
    return mark == null or info.allowsMark(mark.?);
}

pub fn isChartVerb(verb: sym.Symbol) bool {
    return sym.isChartMark(verb);
}

pub fn chartEntryIsDataLayer(name: []const u8) bool {
    const mark = markForName(name) orelse return false;
    return mark != .caption;
}

/// Whether a channel's non-column value is evaluated per row into a computed column. A rule's
/// literal position stays in the static spec; any other expression is a computed column, like
/// every data channel.
pub fn chartComputedChannel(mark: []const u8, channel: []const u8, is_literal: bool) bool {
    const mark_sym = markForName(mark) orelse return false;
    if (mark_sym == .caption) return false;
    const ch = Channel.fromName(channel) orelse return false;
    if (mark_sym == .rule and is_literal) return false;
    return markSpec(mark_sym).expr_channels.contains(ch);
}

// Shared default resolution (checker validation, scale checks, JSON writer)

const DefaultField = union(enum) {
    none,
    row_index,
    field: type_table.Field,
    ambiguous: diagnostic.Args,
    missing,

    fn resolvedType(self: DefaultField) ?type_table.TypeId {
        return switch (self) {
            .row_index => .int,
            .field => |f| f.ty,
            else => null,
        };
    }
};

const ResolvedDefaults = struct {
    x: DefaultField = .none,
    y: DefaultField = .none,
};

fn resolveLayerDefaults(
    types: *const type_table.Table,
    mark: sym.Symbol,
    row_fields: []const type_table.Field,
    has_x: bool,
    has_y: bool,
    explicit_x: ?u32,
) ResolvedDefaults {
    switch (markSpec(mark).defaults) {
        .none => return .{},
        .quantitative_x => {
            if (has_x) return .{};
            return .{ .x = pickUniqueField(types, .quantitative, row_fields, null) };
        },
        .x_only => {
            if (has_x) return .{};
            if (row_fields.len == 0) return .{ .x = .missing };
            const field = preferredXField(types, row_fields) orelse row_fields[0];
            return .{ .x = .{ .field = field } };
        },
        .xy => {
            var out: ResolvedDefaults = .{};
            var x_name = explicit_x;
            if (!has_x) {
                if (preferredXField(types, row_fields)) |field| {
                    out.x = .{ .field = field };
                    x_name = field.name;
                } else if (shouldUseRowIndexDefault(types, row_fields)) {
                    out.x = .row_index;
                    x_name = null;
                } else if (row_fields.len > 0) {
                    out.x = .{ .field = row_fields[0] };
                    x_name = row_fields[0].name;
                } else {
                    out.x = .missing;
                }
            }
            if (!has_y) {
                var picked = pickUniqueField(types, .numeric, row_fields, x_name);
                if (picked == .missing and x_name != null) {
                    picked = pickUniqueField(types, .numeric, row_fields, null);
                }
                out.y = picked;
            }
            return out;
        },
    }
}

fn preferredXField(types: *const type_table.Table, fields: []const type_table.Field) ?type_table.Field {
    var temporal_field: ?type_table.Field = null;
    var temporal_count: usize = 0;
    var numeric_count: usize = 0;
    var dimension_field: ?type_table.Field = null;
    var dimension_count: usize = 0;
    for (fields) |field| {
        const base = unwrapOptional(types, field.ty);
        if (base.isTemporal()) {
            temporal_field = field;
            temporal_count += 1;
        }
        if (types.entails(.numeric, base)) {
            numeric_count += 1;
        } else if (typeIsRenderable(types, field.ty, 0)) {
            dimension_field = field;
            dimension_count += 1;
        }
    }
    if (temporal_count == 1) return temporal_field;
    if (numeric_count == 1 and dimension_count == 1) return dimension_field;
    return null;
}

fn shouldUseRowIndexDefault(types: *const type_table.Table, fields: []const type_table.Field) bool {
    return fields.len == 1 and types.entails(.numeric, unwrapOptional(types, fields[0].ty));
}

fn pickUniqueField(
    types: *const type_table.Table,
    kind: enum { numeric, quantitative },
    fields: []const type_table.Field,
    excluded_name: ?u32,
) DefaultField {
    var first: ?type_table.Field = null;
    var args: diagnostic.Args = .{ .type_names = .{} };
    for (fields) |field| {
        if (excluded_name) |name| if (field.name == name) continue;
        const base = unwrapOptional(types, field.ty);
        const matches = switch (kind) {
            .numeric => types.entails(.numeric, base),
            .quantitative => types.entails(.numeric, base) or base.isTemporal(),
        };
        if (!matches) continue;
        if (first == null) first = field;
        if (args.type_names.len < args.type_names.items.len) {
            args.type_names.items[args.type_names.len] = field.name;
            args.type_names.len += 1;
        }
    }
    if (args.type_names.len == 0) return .missing;
    if (args.type_names.len == 1) return .{ .field = first.? };
    return .{ .ambiguous = args };
}

// Checker validation

const DomainBounds = struct {
    x_min: ?typed.NodeId = null,
    x_max: ?typed.NodeId = null,
    y_min: ?typed.NodeId = null,
    y_max: ?typed.NodeId = null,

    fn record(self: *DomainBounds, name: []const u8, value: typed.NodeId) void {
        if (std.mem.eql(u8, name, "x-min")) self.x_min = value;
        if (std.mem.eql(u8, name, "x-max")) self.x_max = value;
        if (std.mem.eql(u8, name, "y-min")) self.y_min = value;
        if (std.mem.eql(u8, name, "y-max")) self.y_max = value;
    }

    fn validate(self: DomainBounds, b: *CheckBuilder, origin: Atom) Error!bool {
        if (!try validateBoundPair(b, self.x_min, self.x_max, origin)) return false;
        return validateBoundPair(b, self.y_min, self.y_max, origin);
    }
};

const LayerScales = struct {
    x: ?type_table.TypeId = null,
    y: ?type_table.TypeId = null,
    y1: ?type_table.TypeId = null,
    y2: ?type_table.TypeId = null,
};

pub fn validateChartSpec(b: *CheckBuilder, verb: sym.Symbol, spec: typed.NodeId, origin: Atom, row_ref: infer.Ref) Error!bool {
    const row_fields = (try cloneTableRowFields(b, row_ref, origin)) orelse return false;
    defer b.allocator.free(row_fields);

    if (verb != .compose) {
        return (try validateChartLayer(b, verb, spec, row_fields, origin, true)) != null;
    }

    const fields = (try cloneNodeRecordFields(b, spec, origin)) orelse return false;
    defer b.allocator.free(fields);

    const spec_node = b.typed_tree.node(spec);
    const values = b.typed_tree.extra.slice(spec_node.range());
    var active_family: ?ChartFamily = null;
    var data_layer_count: usize = 0;
    var x_scale: ?type_table.TypeId = null;
    var y_scale: ?type_table.TypeId = null;
    var bounds: DomainBounds = .{};

    for (values, 0..) |value, wi| {
        const field = fields[spec_node.recordSlot(&b.typed_tree, wi)];
        const entry_name = b.types.name(field.name);
        if (optionIndex(entry_name)) |index| {
            if (!try validateOption(b, chart_options[index], value, origin)) return false;
            bounds.record(entry_name, value);
            continue;
        }
        const mark = markForName(baseMarkName(entry_name)) orelse {
            try b.addDiagnostic(.chart_unsupported_mark, origin);
            return false;
        };
        if (mark == .caption) {
            if (!try validateTextOption(b, value, origin)) return false;
            continue;
        }
        const mspec = markSpec(mark);
        data_layer_count += 1;
        if ((active_family != null and active_family.? != mspec.family) or
            (mspec.single_layer_only and data_layer_count > 1))
        {
            try b.addDiagnostic(.chart_incompatible_layers, origin);
            return false;
        }
        active_family = mspec.family;

        const scales = (try validateChartLayer(b, mark, value, row_fields, origin, false)) orelse return false;
        if (scales.x) |ty| if (!try validateScaleType(b, &x_scale, ty, origin)) return false;
        if (scales.y) |ty| if (!try validateScaleType(b, &y_scale, ty, origin)) return false;
        if (scales.y1) |ty| if (!try validateScaleType(b, &y_scale, ty, origin)) return false;
        if (scales.y2) |ty| if (!try validateScaleType(b, &y_scale, ty, origin)) return false;
    }
    if (!try bounds.validate(b, origin)) return false;
    if (data_layer_count == 0 and !try validateDefaults(b, .bar, false, false, null, row_fields, origin)) return false;
    return true;
}

fn validateChartLayer(
    b: *CheckBuilder,
    mark: sym.Symbol,
    layer: typed.NodeId,
    row_fields: []const type_table.Field,
    origin: Atom,
    allow_options: bool,
) Error!?LayerScales {
    const fields = (try cloneNodeRecordFields(b, layer, origin)) orelse return null;
    defer b.allocator.free(fields);

    const mspec = markSpec(mark);
    const layer_node = b.typed_tree.node(layer);
    const values = b.typed_tree.extra.slice(layer_node.range());

    var horizontal_bar = false;
    if (mark == .bar) {
        for (values, 0..) |value, wi| {
            const field = fields[layer_node.recordSlot(&b.typed_tree, wi)];
            if (std.mem.eql(u8, b.types.name(field.name), "orient")) {
                const info = layerOptionInfo("orient").?;
                if (!try validateOption(b, info, value, origin)) return null;
                horizontal_bar = std.mem.eql(u8, (try chartStringOption(b, value, origin)) orelse return null, "horizontal");
            }
        }
    }

    var present: ChannelSet = .empty;
    var explicit_x: ?u32 = null;
    var scales: LayerScales = .{};
    var bounds: DomainBounds = .{};

    for (values, 0..) |value, wi| {
        const field = fields[layer_node.recordSlot(&b.typed_tree, wi)];
        const name = b.types.name(field.name);
        if (allow_options) {
            if (optionIndex(name)) |index| {
                if (!try validateOption(b, chart_options[index], value, origin)) return null;
                bounds.record(name, value);
                continue;
            }
            if (std.mem.eql(u8, name, "caption")) {
                if (!try validateTextOption(b, value, origin)) return null;
                continue;
            }
        }
        if (layerOptionInfo(name)) |opt| {
            if (!opt.allowsMark(mark)) {
                try b.addDiagnostic(.chart_unknown_channel, origin);
                return null;
            }
            // Bar `orient` was already validated in the pre-scan above.
            if (!(mark == .bar and std.mem.eql(u8, name, "orient"))) {
                if (!try validateOption(b, opt, value, origin)) return null;
            }
            continue;
        }
        const ch = Channel.fromName(name) orelse {
            try b.addDiagnostic(.chart_unknown_channel, origin);
            return null;
        };
        if (!mspec.allowed_channels.contains(ch)) {
            try b.addDiagnostic(.chart_unknown_channel, origin);
            return null;
        }
        present.insert(ch);

        const value_node = b.typed_tree.node(value);
        if (value_node.tag != .load_field and !mspec.expr_channels.contains(ch)) {
            try b.addDiagnostic(.unsupported_query, origin);
            return null;
        }
        const ty = try b.engine.resolveFresh(b.refOf(value), .default_all);
        if (!typeSatisfies(b.types, ty, channelConstraint(mark, ch, horizontal_bar))) {
            try b.addDiagnostic(.chart_channel_type_mismatch, origin);
            return null;
        }
        switch (ch) {
            .x => {
                scales.x = ty;
                if (value_node.tag == .load_field) explicit_x = value_node.fieldName().name;
            },
            .y => scales.y = ty,
            .y1 => scales.y1 = ty,
            .y2 => scales.y2 = ty,
            else => {},
        }
    }

    if (allow_options and !try bounds.validate(b, origin)) return null;

    const required = if (mark == .bar and horizontal_bar) xy_channels else mspec.required_channels;
    if (!required.subsetOf(present)) {
        try b.addDiagnostic(.chart_missing_channel, origin);
        return null;
    }
    if (mspec.require_any_of.count() > 0 and mspec.require_any_of.intersectWith(present).count() == 0) {
        try b.addDiagnostic(.chart_missing_channel, origin);
        return null;
    }

    const defaults = resolveLayerDefaults(b.types, mark, row_fields, present.contains(.x), present.contains(.y), explicit_x);
    if (!try checkResolvedDefaults(b, defaults, origin)) return null;
    if (scales.x == null) scales.x = defaults.x.resolvedType();
    if (scales.y == null) scales.y = defaults.y.resolvedType();
    return scales;
}

fn validateDefaults(
    b: *CheckBuilder,
    mark: sym.Symbol,
    has_x: bool,
    has_y: bool,
    explicit_x: ?u32,
    row_fields: []const type_table.Field,
    origin: Atom,
) Error!bool {
    const defaults = resolveLayerDefaults(b.types, mark, row_fields, has_x, has_y, explicit_x);
    return checkResolvedDefaults(b, defaults, origin);
}

fn checkResolvedDefaults(b: *CheckBuilder, defaults: ResolvedDefaults, origin: Atom) Error!bool {
    for ([_]DefaultField{ defaults.x, defaults.y }) |entry| {
        switch (entry) {
            .none, .row_index => {},
            .field => |field| {
                if (!typeIsRenderable(b.types, field.ty, 0)) {
                    try b.addDiagnostic(.chart_channel_type_mismatch, origin);
                    return false;
                }
            },
            .ambiguous => |args| {
                try b.addDiagnosticFull(.chart_ambiguous_default, origin, args, null);
                return false;
            },
            .missing => {
                try b.addDiagnostic(.chart_missing_channel, origin);
                return false;
            },
        }
    }
    return true;
}

fn validateScaleType(b: *CheckBuilder, scale: *?type_table.TypeId, ty: type_table.TypeId, origin: Atom) Error!bool {
    const base = unwrapOptional(b.types, ty);
    if (scale.*) |existing| {
        const compatible = existing == base or (b.types.entails(.numeric, existing) and b.types.entails(.numeric, base));
        if (!compatible) {
            try b.addDiagnostic(.chart_incompatible_layers, origin);
            return false;
        }
    } else {
        scale.* = base;
    }
    return true;
}

fn cloneTableRowFields(b: *CheckBuilder, ref: infer.Ref, origin: Atom) Error!?[]type_table.Field {
    const ty = try b.engine.resolveFreshTableRow(ref, .default_all);
    const fields = switch (b.types.get(ty)) {
        .record => |record| record.fields,
        else => {
            try b.addDiagnostic(.unsupported_query, origin);
            return null;
        },
    };
    return try b.allocator.dupe(type_table.Field, fields);
}

fn cloneRecordFields(b: *CheckBuilder, ref: infer.Ref, origin: Atom) Error!?[]type_table.Field {
    const ty = try b.engine.resolveFresh(ref, .default_all);
    const fields = switch (b.types.get(ty)) {
        .record => |record| record.fields,
        else => {
            try b.addDiagnostic(.unsupported_query, origin);
            return null;
        },
    };
    return try b.allocator.dupe(type_table.Field, fields);
}

fn cloneNodeRecordFields(b: *CheckBuilder, node_id: typed.NodeId, origin: Atom) Error!?[]type_table.Field {
    if (b.typed_tree.node(node_id).tag != .record) {
        try b.addDiagnostic(.unsupported_query, origin);
        return null;
    }
    return cloneRecordFields(b, b.refOf(node_id), origin);
}

// Option validators

fn validateOption(b: *CheckBuilder, info: OptionInfo, value: typed.NodeId, origin: Atom) Error!bool {
    switch (info.kind) {
        .text => return validateTextOption(b, value, origin),
        .boolean => {
            if (b.typed_tree.node(value).tag != .literal) {
                try b.addDiagnostic(.unsupported_query, origin);
                return false;
            }
            const ty = try b.engine.resolveFresh(b.refOf(value), .default_all);
            if (ty == .bool) return true;
            try b.addDiagnostic(.chart_option_type_mismatch, origin);
            return false;
        },
        .one_of => {
            const text = (try chartStringOption(b, value, origin)) orelse return false;
            for (info.choices) |choice| {
                if (std.mem.eql(u8, text, choice)) return true;
            }
            try b.addDiagnostic(.chart_option_type_mismatch, origin);
            return false;
        },
        .int_range => {
            const lit = unwrapNumericLiteral(b, value) orelse {
                try b.addDiagnostic(.unsupported_query, origin);
                return false;
            };
            const ty = try b.engine.resolveFresh(b.refOf(value), .default_all);
            if (ty != .int) {
                try b.addDiagnostic(.chart_option_type_mismatch, origin);
                return false;
            }
            const n = signedIntValue(b, lit) orelse {
                try b.addDiagnostic(.chart_option_type_mismatch, origin);
                return false;
            };
            if (n < info.min or n > info.max) {
                try b.addDiagnostic(.chart_option_type_mismatch, origin);
                return false;
            }
            return true;
        },
        .number, .positive_number, .unit_number => {
            const lit = unwrapNumericLiteral(b, value) orelse {
                try b.addDiagnostic(.unsupported_query, origin);
                return false;
            };
            const ty = try b.engine.resolveFresh(b.refOf(value), .default_all);
            const n = chartLiteralNumber(b, lit, ty) orelse {
                try b.addDiagnostic(.chart_option_type_mismatch, origin);
                return false;
            };
            const ok = switch (info.kind) {
                .number => true,
                .positive_number => n > 0,
                .unit_number => n >= 0 and n <= 1,
                else => unreachable,
            };
            if (!ok) {
                try b.addDiagnostic(.chart_option_type_mismatch, origin);
                return false;
            }
            return true;
        },
    }
}

fn validateTextOption(b: *CheckBuilder, value: typed.NodeId, origin: Atom) Error!bool {
    const ty = try b.engine.resolveFresh(b.refOf(value), .default_all);
    if (ty == .string) return true;
    if (ty == .view and b.typed_tree.node(value).tag == .literal) return true;
    try b.addDiagnostic(.chart_option_type_mismatch, origin);
    return false;
}

fn chartStringOption(b: *CheckBuilder, value: typed.NodeId, origin: Atom) Error!?[]const u8 {
    const node = b.typed_tree.node(value);
    if (node.tag != .literal) {
        try b.addDiagnostic(.unsupported_query, origin);
        return null;
    }
    const ty = try b.engine.resolveFresh(b.refOf(value), .default_all);
    if (ty != .string) {
        try b.addDiagnostic(.chart_option_type_mismatch, origin);
        return null;
    }
    return b.symbols.name(@intCast(node.literalValue()));
}

fn validateBoundPair(b: *CheckBuilder, min_id: ?typed.NodeId, max_id: ?typed.NodeId, origin: Atom) Error!bool {
    const min_node_id = min_id orelse return true;
    const max_node_id = max_id orelse return true;
    const min_value = (try chartOptionNumber(b, min_node_id, origin)) orelse return false;
    const max_value = (try chartOptionNumber(b, max_node_id, origin)) orelse return false;
    if (min_value >= max_value) {
        try b.addDiagnostic(.chart_option_type_mismatch, origin);
        return false;
    }
    return true;
}

fn chartOptionNumber(b: *CheckBuilder, value: typed.NodeId, origin: Atom) Error!?f64 {
    const lit = unwrapNumericLiteral(b, value) orelse {
        try b.addDiagnostic(.chart_option_type_mismatch, origin);
        return null;
    };
    const ty = try b.engine.resolveFresh(b.refOf(value), .default_all);
    return chartLiteralNumber(b, lit, ty) orelse {
        try b.addDiagnostic(.chart_option_type_mismatch, origin);
        return null;
    };
}

const SignedLiteral = struct {
    id: typed.NodeId,
    negated: bool,
};

fn unwrapNumericLiteral(b: *const CheckBuilder, value: typed.NodeId) ?SignedLiteral {
    var cur = value;
    var negated = false;
    while (true) {
        const node = b.typed_tree.node(cur);
        switch (node.tag) {
            .literal => return .{ .id = cur, .negated = negated },
            .neg => {
                negated = !negated;
                cur = node.a;
            },
            else => return null,
        }
    }
}

fn signedIntValue(b: *const CheckBuilder, lit: SignedLiteral) ?i64 {
    const raw: i64 = @bitCast(b.typed_tree.node(lit.id).literalValue());
    if (!lit.negated) return raw;
    if (raw == std.math.minInt(i64)) return null;
    return -raw;
}

fn isUnzonkedIntLiteral(b: *const CheckBuilder, id: typed.NodeId) bool {
    return std.mem.indexOfScalar(typed.NodeId, b.zonk_table.int_literals.items, id) != null;
}

fn chartLiteralNumber(b: *const CheckBuilder, lit: SignedLiteral, ty: type_table.TypeId) ?f64 {
    const node = b.typed_tree.node(lit.id);
    const raw_number: f64 = switch (b.types.get(ty)) {
        .prim => |prim| switch (prim) {
            .int => return @floatFromInt(signedIntValue(b, lit) orelse return null),
            .float => blk: {
                if (isUnzonkedIntLiteral(b, lit.id)) {
                    break :blk @floatFromInt(@as(i64, @bitCast(node.literalValue())));
                }
                const value: f64 = @bitCast(node.literalValue());
                break :blk if (std.math.isFinite(value)) value else return null;
            },
            .decimal => blk: {
                if (isUnzonkedIntLiteral(b, lit.id)) {
                    const int_val: i64 = @bitCast(node.literalValue());
                    _ = decimal_mod.fromInt(int_val) orelse return null;
                    break :blk @floatFromInt(int_val);
                }
                break :blk decimal_mod.toFloat(node.literalValue());
            },
            else => return null,
        },
        else => return null,
    };
    return if (lit.negated) -raw_number else raw_number;
}

fn unwrapOptional(types: *const type_table.Table, ty: type_table.TypeId) type_table.TypeId {
    var cur = types.unfolded(ty);
    while (types.get(cur) == .optional) {
        cur = types.unfolded(types.get(cur).optional);
    }
    return cur;
}

fn typeSatisfies(types: *const type_table.Table, ty: type_table.TypeId, constraint: ChannelConstraint) bool {
    const base = unwrapOptional(types, ty);
    return switch (constraint) {
        .renderable => typeIsRenderable(types, base, 0),
        .numeric => types.entails(.numeric, base),
        .quantitative => types.entails(.numeric, base) or base.isTemporal(),
    };
}

fn typeIsRenderable(types: *const type_table.Table, ty: type_table.TypeId, depth: u8) bool {
    if (depth > 16) return false;
    return switch (types.get(unwrapOptional(types, ty))) {
        .prim => |prim| switch (prim) {
            .none, .void, .chart, .dynamic, .data => false,
            else => true,
        },
        .named, .named_app => blk: {
            const body = types.namedBody(unwrapOptional(types, ty));
            if (body == .none) break :blk false;
            break :blk typeIsRenderable(types, body, depth + 1);
        },
        else => false,
    };
}

// Chart lowering & JSON spec serialization

const ComputedChartColumn = struct {
    layer_index: usize,
    channel: []const u8,
    value: typed.NodeId,
    ty: typed.TypeId,
};

const ChartSpecBuilder = struct {
    lowerer: *LowerBuilder,
    origin: Atom,
    buf: std.Io.Writer.Allocating,
    parts: std.ArrayList(ssa.ValueId) = .empty,

    fn init(lowerer: *LowerBuilder, origin: Atom) ChartSpecBuilder {
        return .{
            .lowerer = lowerer,
            .origin = origin,
            .buf = .init(lowerer.allocator),
        };
    }

    fn deinit(self: *ChartSpecBuilder) void {
        self.buf.deinit();
        self.parts.deinit(self.lowerer.allocator);
    }

    fn writer(self: *ChartSpecBuilder) *std.Io.Writer {
        return &self.buf.writer;
    }

    fn emitDynamicString(self: *ChartSpecBuilder, node_id: typed.NodeId) LowerError!void {
        if (self.buf.written().len > 0) {
            try self.parts.append(self.lowerer.allocator, try self.lowerer.emitConstString(self.buf.written(), self.origin));
            self.buf.clearRetainingCapacity();
        }
        const value = try self.lowerer.lowerNode(node_id);
        const quoted = try self.lowerer.emitNative("__json_string", &.{value}, self.lowerer.typed_tree.nodeOrigin(node_id));
        try self.parts.append(self.lowerer.allocator, quoted);
    }

    fn finish(self: *ChartSpecBuilder) LowerError!ssa.ValueId {
        if (self.parts.items.len == 0) {
            return self.lowerer.emitConstString(self.buf.written(), self.origin);
        }
        if (self.buf.written().len > 0) {
            try self.parts.append(self.lowerer.allocator, try self.lowerer.emitConstString(self.buf.written(), self.origin));
            self.buf.clearRetainingCapacity();
        }
        var acc = self.parts.items[0];
        for (self.parts.items[1..]) |part| {
            acc = try self.lowerer.emitNative("concat", &.{ acc, part }, self.origin);
        }
        return acc;
    }
};

pub fn lowerChart(l: *LowerBuilder, table: ssa.ValueId, items: []const typed.NodeId, node_id: typed.NodeId, verb: sym.Symbol) LowerError!ssa.ValueId {
    const origin = l.typed_tree.nodeOrigin(node_id);
    const table_ty = l.types.unfolded(try l.substTy(l.typed_tree.node(items[0]).ty));
    const projected = try lowerChartComputedColumns(l, table, items[1], verb, table_ty, origin);
    const chart_table = if (projected) |p| p.table else table;
    const chart_table_ty = if (projected) |p| p.table_ty else table_ty;
    var spec: ChartSpecBuilder = .init(l, origin);
    defer spec.deinit();
    writeChartSpec(l, &spec, verb, items[1], table_ty) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    const spec_value = try spec.finish();
    const table_ty_value = try l.emitConst(@backingInt(chart_table_ty), origin);
    return l.emitNative("__chart", &.{ chart_table, spec_value, table_ty_value }, origin);
}

fn formatComputedColumnName(writer: *std.Io.Writer, layer_index: usize, channel: []const u8) std.Io.Writer.Error!void {
    try writer.print("computed-{d}-", .{layer_index + 1});
    try writeJsonStringContents(writer, channel);
}

fn lowerChartComputedColumns(
    l: *LowerBuilder,
    table: ssa.ValueId,
    spec_id: typed.NodeId,
    verb: sym.Symbol,
    raw_table_ty: typed.TypeId,
    origin: Atom,
) LowerError!?struct { table: ssa.ValueId, table_ty: typed.TypeId } {
    const table_ty = l.types.unfolded(raw_table_ty);
    if (l.types.get(table_ty) != .table) return null;
    const row_ty = l.types.unfolded(l.types.get(table_ty).table);
    if (l.types.get(row_ty) != .record) return null;
    // Copied out of type-table storage: the interning below may reallocate it.
    const row_fields = try l.allocator.dupe(
        type_table.Field,
        l.types.get(row_ty).record.fields,
    );
    defer l.allocator.free(row_fields);

    var computed: std.ArrayList(ComputedChartColumn) = .empty;
    defer computed.deinit(l.allocator);
    try collectComputedChartColumns(l, spec_id, verb, &computed);
    if (computed.items.len == 0) return null;

    var fields: std.ArrayList(type_table.Field) = .empty;
    defer fields.deinit(l.allocator);
    try fields.appendSlice(l.allocator, row_fields);
    for (computed.items) |column| {
        const col_ty = try l.substTy(column.ty);
        if (type_abi.dataTypeFor(l.types, col_ty) == null) {
            return l.unsupported(.field_storage_unsupported, l.typed_tree.nodeOrigin(column.value));
        }
        const name = try l.allocator.print("computed-{d}-{s}", .{ column.layer_index + 1, column.channel });
        defer l.allocator.free(name);
        try fields.append(l.allocator, .{
            .name = try l.types.internName(name),
            .ty = col_ty,
        });
    }
    if (fields.items.len > obj_mod.max_table_columns) return l.unsupported(.record_width_exceeds_limit, origin);
    const written_ty = try l.types.intern(.{ .record = .{ .fields = fields.items, .ordered = true } });
    const projected_table_ty = try l.types.intern(.{ .table = written_ty });

    const written_rec = l.types.get(written_ty).record;
    const row_param: LowerBuilder.ClosureParam = .{ .symbol = sym.Symbol.@"$row".value(), .ty = row_ty };
    var pb = lower_query.PlanBuilder.init(l.allocator);
    defer pb.deinit();
    const scan = try pb.addScan(table, table_ty, origin);

    var cols = try std.ArrayList(plan_mod.ProjectCol).initCapacity(l.allocator, row_fields.len + computed.items.len);
    defer cols.deinit(l.allocator);

    for (row_fields, 0..) |_, index| {
        cols.appendAssumeCapacity(.{
            .out_slot = @intCast(written_rec.canonicalSlot(index)),
            .value = .{ .pick = @intCast(l.types.canonicalIndex(row_fields, index)) },
        });
    }
    for (computed.items, 0..) |column, offset| {
        const col_origin = l.typed_tree.nodeOrigin(column.value);
        cols.appendAssumeCapacity(.{
            .out_slot = @intCast(written_rec.canonicalSlot(row_fields.len + offset)),
            .value = .{ .expr = try pb.addRowExpr(l, &.{row_param}, column.value, col_origin) },
        });
    }

    const cols_range = try pb.plan.addProjectCols(l.allocator, cols.items);
    const root = try pb.plan.addNode(l.allocator, .{
        .project = .{
            .input = scan,
            .cols = cols_range,
            .result_ty = projected_table_ty,
        },
    }, origin);
    const projection = try pb.finish(l, root, projected_table_ty, origin);
    return .{ .table = projection, .table_ty = projected_table_ty };
}

fn collectComputedChartColumns(
    l: *LowerBuilder,
    spec_id: typed.NodeId,
    verb: sym.Symbol,
    out: *std.ArrayList(ComputedChartColumn),
) LowerError!void {
    if (verb == .compose) {
        const spec_ty = l.types.unfolded(try l.substTy(l.typed_tree.node(spec_id).ty));
        const fields = try l.allocator.dupe(type_table.Field, switch (l.types.get(spec_ty)) {
            .record => |r| r.fields,
            else => return error.Unsupported,
        });
        defer l.allocator.free(fields);
        const spec_node = l.typed_tree.node(spec_id);
        const values = l.typed_tree.extra.slice(spec_node.range());
        var layer_index: usize = 0;
        for (values, 0..) |layer_id, wi| {
            const field = fields[spec_node.recordSlot(l.typed_tree, wi)];
            const mark = baseMarkName(l.types.name(field.name));
            if (!chartEntryIsDataLayer(mark)) continue;
            try collectComputedChartLayerColumns(l, layer_id, mark, layer_index, out);
            layer_index += 1;
        }
    } else {
        try collectComputedChartLayerColumns(l, spec_id, @tagName(verb), 0, out);
    }
}

fn collectComputedChartLayerColumns(
    l: *LowerBuilder,
    layer_id: typed.NodeId,
    mark: []const u8,
    layer_index: usize,
    out: *std.ArrayList(ComputedChartColumn),
) LowerError!void {
    const layer = l.typed_tree.node(layer_id);
    const layer_ty = l.types.unfolded(try l.substTy(layer.ty));
    const fields = switch (l.types.get(layer_ty)) {
        .record => |r| r.fields,
        else => return error.Unsupported,
    };
    const values = l.typed_tree.extra.slice(layer.range());
    for (values, 0..) |value, wi| {
        const field = fields[layer.recordSlot(l.typed_tree, wi)];
        const channel = l.types.name(field.name);
        const value_tag = l.typed_tree.node(value).tag;
        if (!chartComputedChannel(mark, channel, value_tag == .literal)) continue;
        if (value_tag == .load_field) continue;
        try out.append(l.allocator, .{
            .layer_index = layer_index,
            .channel = channel,
            .value = value,
            .ty = l.typed_tree.node(value).ty,
        });
    }
}

const WriteError = LowerError || std.Io.Writer.Error;

fn writeChartSpec(l: *LowerBuilder, sink: *ChartSpecBuilder, verb: sym.Symbol, spec_id: typed.NodeId, table_ty: typed.TypeId) WriteError!void {
    const writer = sink.writer();
    try writer.writeAll("{\"layers\":[");
    var caption: ?typed.NodeId = null;
    var option_values: [chart_options.len]?typed.NodeId = @splat(null);
    const spec_node = l.typed_tree.node(spec_id);
    const spec_ty = l.types.unfolded(try l.substTy(spec_node.ty));
    const fields = l.types.get(spec_ty).record.fields;
    const values = l.typed_tree.extra.slice(spec_node.range());
    if (verb == .compose) {
        var first = true;
        var layer_index: usize = 0;
        for (values, 0..) |layer_id, wi| {
            const field = fields[spec_node.recordSlot(l.typed_tree, wi)];
            const raw_name = l.types.name(field.name);
            if (optionIndex(raw_name)) |index| {
                option_values[index] = layer_id;
                continue;
            }
            const mark_name = baseMarkName(raw_name);
            const mark_sym = markForName(mark_name) orelse continue;
            if (mark_sym == .caption) {
                caption = layer_id;
                continue;
            }
            if (!first) try writer.writeByte(',');
            first = false;
            try writeChartLayer(l, sink, mark_sym, layer_id, table_ty, false, layer_index);
            layer_index += 1;
        }
        if (first) {
            try writeChartLayer(l, sink, .bar, spec_id, table_ty, true, 0);
        }
    } else {
        for (values, 0..) |value, wi| {
            const field = fields[spec_node.recordSlot(l.typed_tree, wi)];
            const name = l.types.name(field.name);
            if (std.mem.eql(u8, name, "caption")) {
                caption = value;
                continue;
            }
            if (optionIndex(name)) |index| option_values[index] = value;
        }
        try writeChartLayer(l, sink, verb, spec_id, table_ty, true, 0);
    }
    try writer.writeByte(']');

    var any_option = false;
    for (option_values) |value| {
        if (value != null) any_option = true;
    }
    if (any_option) {
        try writer.writeAll(",\"options\":{");
        var first_option = true;
        for (chart_options, option_values) |info, maybe| {
            const value_id = maybe orelse continue;
            if (!first_option) try writer.writeByte(',');
            first_option = false;
            try writer.print("\"{s}\":", .{info.name});
            try writeOptionValue(l, sink, info.kind, value_id);
        }
        try writer.writeByte('}');
    }
    if (caption) |caption_id| {
        try writer.writeAll(",\"caption\":");
        try writeTextOptionValue(l, sink, caption_id);
    }
    try writer.writeByte('}');
}

fn writeChartLayer(
    l: *LowerBuilder,
    sink: *ChartSpecBuilder,
    mark: sym.Symbol,
    layer_id: typed.NodeId,
    table_ty: typed.TypeId,
    skip_options: bool,
    layer_index: usize,
) WriteError!void {
    const writer = sink.writer();
    const mark_name = @tagName(mark);
    try writer.writeAll("{\"mark\":\"");
    try writeJsonStringContents(writer, mark_name);
    try writer.writeByte('"');

    const layer = l.typed_tree.node(layer_id);
    const layer_ty = l.types.unfolded(try l.substTy(layer.ty));
    const fields = l.types.get(layer_ty).record.fields;
    const values = l.typed_tree.extra.slice(layer.range());
    var explicit_x: ?u32 = null;
    var has_x = false;
    var has_y = false;

    for (values, 0..) |value, wi| {
        const field = fields[layer.recordSlot(l.typed_tree, wi)];
        const channel = l.types.name(field.name);
        if (skip_options and (optionIndex(channel) != null or std.mem.eql(u8, channel, "caption"))) continue;
        const value_node = l.typed_tree.node(value);
        if (std.mem.eql(u8, channel, "x")) has_x = true;
        if (std.mem.eql(u8, channel, "y")) has_y = true;

        try writer.writeAll(",\"");
        try writeJsonStringContents(writer, channel);
        try writer.writeAll("\":");

        if (value_node.tag == .load_field) {
            const field_name = value_node.fieldName().name;
            if (std.mem.eql(u8, channel, "x")) explicit_x = field_name;
            try writer.writeByte('"');
            try writeJsonStringContents(writer, l.types.name(field_name));
            try writer.writeByte('"');
        } else if (chartComputedChannel(mark_name, channel, value_node.tag == .literal)) {
            try writer.writeByte('"');
            try formatComputedColumnName(writer, layer_index, channel);
            try writer.writeByte('"');
        } else if (mark == .rule and (std.mem.eql(u8, channel, "x") or std.mem.eql(u8, channel, "y")) and value_node.tag == .literal) {
            try writeNumericLiteral(l, writer, value_node);
        } else if (layerOptionInfo(channel)) |opt| {
            if (opt.allowsMark(mark) and (opt.kind == .text or value_node.tag == .literal)) {
                try writeOptionValue(l, sink, opt.kind, value);
            } else {
                try writer.writeAll("null");
            }
        } else {
            try writer.writeAll("null");
        }
    }

    const resolved_table_ty = l.types.unfolded(try l.substTy(table_ty));
    if (l.types.get(resolved_table_ty) == .table) {
        const row_ty = l.types.unfolded(l.types.get(resolved_table_ty).table);
        if (l.types.get(row_ty) == .record) {
            const defaults = resolveLayerDefaults(l.types, mark, l.types.get(row_ty).record.fields, has_x, has_y, explicit_x);
            try writeDefaultChannel(l, writer, "x", defaults.x);
            try writeDefaultChannel(l, writer, "y", defaults.y);
        }
    }
    try writer.writeByte('}');
}

fn writeDefaultChannel(l: *const LowerBuilder, writer: *std.Io.Writer, channel: []const u8, entry: DefaultField) std.Io.Writer.Error!void {
    const col: []const u8 = switch (entry) {
        .row_index => chart_row_index_column,
        .field => |f| l.types.name(f.name),
        else => return,
    };
    try writer.print(",\"{s}\":\"", .{channel});
    try writeJsonStringContents(writer, col);
    try writer.writeByte('"');
}

fn writeOptionValue(l: *LowerBuilder, sink: *ChartSpecBuilder, kind: OptionKind, value_id: typed.NodeId) WriteError!void {
    const writer = sink.writer();
    const node = l.typed_tree.node(value_id);
    switch (kind) {
        .int_range, .number, .positive_number, .unit_number => {
            if (node.tag != .literal) {
                try writer.writeAll("null");
                return;
            }
            try writeNumericLiteral(l, writer, node);
        },
        .text => try writeTextOptionValue(l, sink, value_id),
        .one_of => try writeStringLiteral(l, writer, value_id),
        .boolean => {
            if (node.tag == .literal and node.ty == .bool) {
                try writer.writeAll(if (node.literalValue() == 0) "false" else "true");
            } else {
                try writer.writeAll("null");
            }
        },
    }
}

fn writeTextOptionValue(l: *LowerBuilder, sink: *ChartSpecBuilder, node_id: typed.NodeId) WriteError!void {
    const node = l.typed_tree.node(node_id);
    if (node.tag == .literal and (node.ty == .string or node.ty == .view)) {
        try writeStringLiteral(l, sink.writer(), node_id);
        return;
    }
    try sink.emitDynamicString(node_id);
}

fn writeNumericLiteral(l: *const LowerBuilder, writer: *std.Io.Writer, node: typed.Node) std.Io.Writer.Error!void {
    switch (l.types.get(node.ty)) {
        .prim => |prim| switch (prim) {
            .int => try writer.print("{d}", .{@as(i64, @bitCast(node.literalValue()))}),
            .float => {
                const value: f64 = @bitCast(node.literalValue());
                if (std.math.isFinite(value)) try writer.print("{d}", .{value}) else try writer.writeAll("null");
            },
            .decimal => try decimal_mod.format(node.literalValue(), writer),
            else => try writer.writeAll("null"),
        },
        else => try writer.writeAll("null"),
    }
}

fn writeStringLiteral(l: *const LowerBuilder, writer: *std.Io.Writer, node_id: typed.NodeId) std.Io.Writer.Error!void {
    const node = l.typed_tree.node(node_id);
    if (node.tag != .literal or (node.ty != .string and node.ty != .view)) {
        try writer.writeAll("null");
        return;
    }
    try writer.writeByte('"');
    try writeJsonStringContents(writer, l.symbols.name(@intCast(node.literalValue())));
    try writer.writeByte('"');
}

fn writeJsonStringContents(writer: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    try std.json.Stringify.encodeJsonStringChars(bytes, .{}, writer);
}
