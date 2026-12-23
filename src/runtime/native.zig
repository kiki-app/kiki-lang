//! Native function registry and comptime boxed dispatcher.
//!
//! Each entry maps a stable id (array index) to a Zig core function in a domain module
//! (`native_string.zig`, `native_math.zig`, `native_table.zig`, `native_dict.zig`,
//! `native_view.zig`, `native_parse.zig`). Public signatures and docs for stdlib natives live
//! in `std/*.ki`; internal entries carry fallback signatures here.

const std = @import("std");

const obj = @import("object.zig");
const decimal = @import("decimal.zig");
const temporal = @import("temporal.zig");
const native_ctx = @import("native_ctx.zig");

const str = @import("native_string.zig");
const math = @import("native_math.zig");
const tbl = @import("native_table.zig");
const dict = @import("native_dict.zig");
const view = @import("native_view.zig");
const parse = @import("native_parse.zig");

pub const CallError = error{ OutOfMemory, NativeFailed, EffectRaised };
pub const Fn = *const fn (*native_ctx.NativeContext, [*]const obj.Value) CallError!obj.Value;

pub const Native = struct {
    short_name: []const u8,
    key: []const u8,
    aliases: []const []const u8 = &.{},
    // Fallback Kiki type text for internal rows. Source-owned std rows leave this blank;
    // Workspace.internNativeSignatures reads their public type from embedded std source.
    signature: []const u8,
    func: Fn,
    // Derived from the core's Zig signature at comptime, for the runtime that has only the id:
    // arity is the value-argument count (excluding the injected *VM/Allocator); ret_dt is
    // the storage DataType the boxed result occupies; vectorizable is false for composite
    // returns, which the batch interpreter cannot lay out as a column (see vm.batchNative).
    arity: u8,
    ret_dt: obj.DataType,
    vectorizable: bool,
    // True when the native can return a non-OOM error (domain failure or raised effect) on
    // well-typed inputs, so speculative blending and dead-code elimination must preserve calls.
    may_fail: bool = false,
    // When set, lowering injects the static TypeId of this user-argument index as a hidden
    // trailing argument (the call-site type witness).
    witness: ?u8 = null,
};

pub const entries = [_]Native{
    define("length", "std/prelude.length", str.length, .{}),
    define("concat", "std/prelude.concat", str.concat, .{ .vectorizable = false }),
    define("take", "std/prelude.take", str.seqTake, .{ .vectorizable = false }),
    define("drop", "std/prelude.drop", str.seqDrop, .{ .vectorizable = false }),
    define("slice", "std/prelude.slice", str.seqSlice, .{ .vectorizable = false }),
    define("__concat_all", "__concat_all", str.concatAll, .{ .signature = "(fn [seq] seq -> seq)", .vectorizable = false }),
    define("show", "std/prelude.show", view.show, .{ .witness = 0, .may_fail = false }),
    define("split", "std/string.split", str.split, .{}),
    define("lines", "std/string.lines", str.lines, .{}),
    define("words", "std/string.words", str.words, .{}),
    define("chars", "std/string.chars", str.chars, .{}),
    define("string-length", "std/string.length", str.stringLength, .{}),
    define("string-byte-length", "std/string.byte-length", str.stringByteLength, .{}),
    define("trim", "std/string.trim", str.trim, .{}),
    define("to-upper", "std/string.to-upper", str.toUpper, .{}),
    define("to-lower", "std/string.to-lower", str.toLower, .{}),
    define("replace", "std/string.replace", str.replace, .{}),
    define("join", "std/string.join", str.join, .{}),
    define("contains", "std/string.contains", str.contains, .{}),
    define("starts-with", "std/string.starts-with", str.startsWith, .{}),
    define("ends-with", "std/string.ends-with", str.endsWith, .{}),
    define("index-of", "std/string.index-of", str.indexOf, .{ .vectorizable = false }),
    define("last-index-of", "std/string.last-index-of", str.lastIndexOf, .{ .vectorizable = false }),
    define("slice", "std/string.slice", str.sliceString, .{}),
    define("repeat", "std/string.repeat", str.repeat, .{}),
    define("pad-start", "std/string.pad-start", str.padStart, .{}),
    define("pad-end", "std/string.pad-end", str.padEnd, .{}),
    define("trim-start", "std/string.trim-start", str.trimStart, .{}),
    define("trim-end", "std/string.trim-end", str.trimEnd, .{}),
    define("url-encode", "std/string.url-encode", str.urlEncode, .{}),
    define("floor", "std/math.floor", decimal.floor, .{}),
    define("ceil", "std/math.ceil", decimal.ceil, .{}),
    define("round", "std/math.round", decimal.round, .{}),
    // Polymorphic numeric math entries: typechecked against std/math.ki and dispatched by
    // lowering (`specializeNumeric`) to the typed `__*_int`/`__*_float`/`__*_decimal` natives
    // below so math never passes a runtime TypeId witness.
    define("abs", "std/math.abs", math.unspecializedNumeric, .{ .vectorizable = false, .may_fail = false }),
    define("min", "std/math.min", math.unspecializedNumeric, .{ .vectorizable = false, .may_fail = false }),
    define("max", "std/math.max", math.unspecializedNumeric, .{ .vectorizable = false, .may_fail = false }),
    define("sign", "std/math.sign", math.unspecializedNumeric, .{ .vectorizable = false, .may_fail = false }),
    define("round-to", "std/math.round-to", decimal.roundTo, .{}),
    define("sqrt", "std/math.sqrt", math.unspecializedNumeric, .{ .vectorizable = false, .may_fail = true }),
    define("pow", "std/math.pow", math.unspecializedNumeric, .{ .vectorizable = false, .may_fail = true }),
    define("ln", "std/math.ln", math.unspecializedNumeric, .{ .vectorizable = false, .may_fail = true }),
    define("exp", "std/math.exp", math.unspecializedNumeric, .{ .vectorizable = false, .may_fail = true }),
    define("log10", "std/math.log10", math.unspecializedNumeric, .{ .vectorizable = false, .may_fail = true }),
    define("__abs_int", "__abs_int", math.absInt, .{ .signature = "(fn int -> int)" }),
    define("__abs_float", "__abs_float", math.absFloat, .{ .signature = "(fn float -> float)" }),
    define("__abs_decimal", "__abs_decimal", math.absDecimal, .{ .signature = "(fn decimal -> decimal)" }),
    define("__min_int", "__min_int", math.minInt, .{ .signature = "(fn int int -> int)" }),
    define("__min_float", "__min_float", math.minFloat, .{ .signature = "(fn float float -> float)" }),
    define("__min_decimal", "__min_decimal", math.minDecimal, .{ .signature = "(fn decimal decimal -> decimal)" }),
    define("__max_int", "__max_int", math.maxInt, .{ .signature = "(fn int int -> int)" }),
    define("__max_float", "__max_float", math.maxFloat, .{ .signature = "(fn float float -> float)" }),
    define("__max_decimal", "__max_decimal", math.maxDecimal, .{ .signature = "(fn decimal decimal -> decimal)" }),
    define("__sign_int", "__sign_int", math.signInt, .{ .signature = "(fn int -> int)" }),
    define("__sign_float", "__sign_float", math.signFloat, .{ .signature = "(fn float -> float)" }),
    define("__sign_decimal", "__sign_decimal", math.signDecimal, .{ .signature = "(fn decimal -> decimal)" }),
    define("__sqrt_float", "__sqrt_float", math.sqrtFloat, .{ .signature = "(fn float -> float)" }),
    define("__sqrt_decimal", "__sqrt_decimal", math.sqrtDecimal, .{ .signature = "(fn decimal -> decimal)" }),
    define("__pow_int", "__pow_int", math.powInt, .{ .signature = "(fn int int -> int)" }),
    define("__pow_float", "__pow_float", math.powFloat, .{ .signature = "(fn float float -> float)" }),
    define("__pow_decimal", "__pow_decimal", math.powDecimal, .{ .signature = "(fn decimal decimal -> decimal)" }),
    define("__ln_float", "__ln_float", math.lnFloat, .{ .signature = "(fn float -> float)" }),
    define("__ln_decimal", "__ln_decimal", math.lnDecimal, .{ .signature = "(fn decimal -> decimal)" }),
    define("__exp_float", "__exp_float", math.expFloat, .{ .signature = "(fn float -> float)" }),
    define("__exp_decimal", "__exp_decimal", math.expDecimal, .{ .signature = "(fn decimal -> decimal)" }),
    define("__log10_float", "__log10_float", math.log10Float, .{ .signature = "(fn float -> float)" }),
    define("__log10_decimal", "__log10_decimal", math.log10Decimal, .{ .signature = "(fn decimal -> decimal)" }),
    define("sin", "std/math.sin", math.sin, .{}),
    define("cos", "std/math.cos", math.cos, .{}),
    define("tan", "std/math.tan", math.tan, .{}),
    define("atan2", "std/math.atan2", math.atan2, .{}),
    define("gcd", "std/math.gcd", math.gcd, .{}),
    define("div", "std/math.div", math.div, .{}),
    define("range", "std/list.range", str.range, .{}),
    define("list-take", "std/list.take", str.listTake, .{}),
    define("list-drop", "std/list.drop", str.listDrop, .{}),
    define("list-slice", "std/list.slice", str.listSlice, .{}),
    define("dict-from-lists", "std/dict.from-lists", dict.dictFromLists, .{ .vectorizable = false }),
    define("__dict_empty", "std/dict.__empty", dict.dictEmpty, .{ .signature = "(fn [a] -> (dict a b))", .vectorizable = false }),
    define("dict-size", "std/dict.size", dict.dictSize, .{}),
    define("dict-has", "std/dict.has", dict.dictHas, .{}),
    define("dict-get", "std/dict.get", dict.dictGet, .{ .vectorizable = false }),
    define("dict-set", "std/dict.set", dict.dictSet, .{ .vectorizable = false }),
    define("dict-remove", "std/dict.remove", dict.dictRemove, .{ .vectorizable = false }),
    define("dict-merge", "std/dict.merge", dict.dictMerge, .{ .vectorizable = false }),
    define("dict-keys", "std/dict.keys", dict.dictKeys, .{ .vectorizable = false }),
    define("dict-values", "std/dict.values", dict.dictValues, .{ .vectorizable = false }),
    define("random-uniforms", "std/random.uniforms", math.randomUniforms, .{}),
    define("random-normals", "std/random.normals", math.randomNormals, .{}),
    define("random-ints", "std/random.ints", math.randomInts, .{}),
    define("year", "std/date.year", temporal.yearOf, .{}),
    define("month", "std/date.month", temporal.monthOf, .{}),
    define("day", "std/date.day", temporal.dayOf, .{}),
    define("weekday", "std/date.weekday", temporal.weekdayOf, .{}),
    define("quarter", "std/date.quarter", temporal.quarterOf, .{}),
    define("date-of", "std/date.of", math.dateOf, .{}),
    define("add-days", "std/date.add-days", math.addDays, .{}),
    define("add-workdays", "std/date.add-workdays", temporal.addWorkdays, .{}),
    define("add-months", "std/date.add-months", temporal.addMonths, .{}),
    define("add-years", "std/date.add-years", math.addYears, .{}),
    define("months-between", "std/date.months-between", temporal.monthsBetween, .{}),
    define("days-in-month", "std/date.days-in-month", temporal.daysInMonth, .{}),
    define("week-start", "std/date.week-start", temporal.weekStart, .{}),
    define("month-start", "std/date.month-start", temporal.monthStart, .{}),
    define("month-end", "std/date.month-end", temporal.monthEnd, .{}),
    define("duration-days", "std/duration.days", temporal.durationDays, .{}),
    define("duration-hours", "std/duration.hours", temporal.durationHours, .{}),
    define("duration-minutes", "std/duration.minutes", temporal.durationMinutes, .{}),
    define("duration-seconds", "std/duration.seconds", temporal.durationSeconds, .{}),
    define("hour", "std/time.hour", temporal.hourOf, .{}),
    define("minute", "std/time.minute", temporal.minuteOf, .{}),
    define("second", "std/time.second", temporal.secondOf, .{}),
    define("ts-date", "std/time.date-of", math.timestampDateUtc, .{}),
    define("ts-time", "std/time.time-of", math.timestampTimeUtc, .{}),
    define("bold", "std/ui.bold", view.viewMark(.bold), .{}),
    define("italic", "std/ui.italic", view.viewMark(.italic), .{}),
    define("backtick", "std/ui.backtick", view.viewMark(.backtick), .{}),
    define("dim", "std/ui.dim", view.viewMark(.dim), .{}),
    define("underline", "std/ui.underline", view.viewMark(.underline), .{}),
    define("strikethrough", "std/ui.strikethrough", view.viewMark(.strikethrough), .{}),
    define("success", "std/ui.success", view.viewMark(.success), .{}),
    define("warning", "std/ui.warning", view.viewMark(.warning), .{}),
    define("danger", "std/ui.danger", view.viewMark(.danger), .{}),
    define("info", "std/ui.info", view.viewMark(.info), .{}),
    define("plain", "std/ui.plain", view.presentationIdentity, .{ .vectorizable = false }),
    define("check-format", "std/format.check", view.presentationIdentity, .{ .vectorizable = false }),
    define("size-format", "std/format.size", view.presentationIdentity, .{ .vectorizable = false }),
    define("progress-format", "std/format.progress", view.presentationIdentity, .{ .vectorizable = false }),
    define("weekday-format", "std/format.weekday", view.presentationIdentity, .{ .vectorizable = false }),
    define("slider", "std/ui.slider", view.unsupportedSliderConstructor, .{}),
    define("percent", "std/format.percent", view.unsupportedPresentationConstructor, .{}),
    define("date-format", "std/format.date", view.unsupportedPresentationConstructor, .{}),
    define("time-format", "std/format.time", view.unsupportedPresentationConstructor, .{}),
    define("timestamp-format", "std/format.timestamp", view.unsupportedPresentationConstructor, .{}),
    define("number-format", "std/format.number", view.unsupportedNumberConstructor, .{}),
    define("decimal-format", "std/format.decimal", view.unsupportedNumberConstructor, .{}),
    define("signed-number-format", "std/format.signed-number", view.unsupportedNumberConstructor, .{}),
    define("compact-format", "std/format.compact", view.unsupportedPresentationConstructor, .{}),
    define("money-format", "std/format.money", view.unsupportedPresentationConstructor, .{}),
    define("date-picker", "std/ui.date-picker", view.presentationIdentity, .{ .vectorizable = false }),
    define("toggle", "std/ui.toggle", view.presentationIdentity, .{ .vectorizable = false }),
    define("short-text", "std/ui.short-text", view.presentationIdentity, .{ .vectorizable = false }),
    define("long-text", "std/ui.long-text", view.presentationIdentity, .{ .vectorizable = false }),
    define("rich-text", "std/ui.rich-text", view.presentationIdentity, .{ .vectorizable = false }),
    define("choice", "std/ui.choice", view.unsupportedPresentationConstructor, .{}),
    define("link", "std/ui.link", view.viewParamMark(.link), .{}),
    define("code", "std/ui.code", view.viewParamMark(.code), .{}),
    define("callout", "std/ui.callout", view.viewMark(.callout), .{}),
    define("image", "std/ui.image", view.viewParamMark(.image), .{}),
    define("heading", "std/ui.heading", view.heading, .{}),
    define("col", "std/ui.col", view.colGroup, .{}),
    define("row", "std/ui.row", view.rowGroup, .{}),
    define("grid", "std/ui.grid", view.grid, .{}),
    define("tag", "std/ui.tag", view.tagView, .{}),
    define("input", "std/ui.input", view.inputUnplaced, .{}),
    define("field", "std/ui.field", view.fieldUnplaced, .{}),
    define("hint", "std/ui.hint", view.viewAfterParamMark(.hint), .{}),
    define("required", "std/ui.required", view.requiredWidget, .{}),
    define("button", "std/ui.button", view.viewAfterParamMark(.button), .{}),
    define("schedule-view", "std/schedule.schedule-view", view.viewAfterParamMark(.schedule), .{}),
    define("disabled", "std/ui.disabled", view.viewAfterParamMark(.disabled), .{}),
    define("confirm", "std/ui.confirm", view.viewAfterParamMark(.confirm), .{}),
    define("to-text", "std/ui.to-text", view.viewToText, .{ .may_fail = false }),
    define("to-html", "std/ui.to-html", view.viewToHtml, .{ .may_fail = false }),
    define("__view_value", "__view_value", view.viewValue, .{ .signature = "(fn int int int int -> view)" }),
    define("__view_value_list", "__view_value_list", view.viewValueList, .{ .signature = "(fn int int -> view)" }),
    define("__view_leaves", "__view_leaves", view.viewLeaves, .{ .signature = "(fn int int -> [view])" }),
    define("__view_control", "__view_control", view.viewControl, .{ .signature = "(fn int int -> view)" }),
    define("__view_field", "__view_field", view.viewParamMark(.field), .{ .signature = "(fn string view -> view)" }),
    define("__choice_options", "__choice_options", view.choiceOptions, .{ .signature = "(fn [a] int -> string)" }),
    define("__face_choice_options", "__face_choice_options", view.faceChoiceOptions, .{ .signature = "(fn string -> string)", .may_fail = false }),
    define("__in", "__in", str.listContains, .{ .signature = "(fn [a] a -> bool)" }),
    define("__present_text", "__present_text", view.presentText, .{ .signature = "(fn a int string -> string)", .may_fail = false }),
    define("__state_options", "__state_options", view.stateOptions, .{ .signature = "(fn a string -> a)" }),
    define("__view_empty", "__view_empty", view.viewEmpty, .{ .signature = "(fn -> view)" }),
    define("__view_span", "__view_span", view.viewSpan, .{ .signature = "(fn int int int string -> view)" }),
    define("__view_child", "__view_child", view.viewChild, .{ .signature = "(fn view int int -> view)" }),
    define("__view_str", "__view_str", view.viewStr, .{ .signature = "(fn string int int -> view)" }),
    define("__view_scalar", "__view_scalar", view.viewScalar, .{ .signature = "(fn int int int int int string -> view)" }),
    define("__view_join", "__view_join", view.viewJoin, .{ .signature = "(fn view view -> view)" }),
    define("__table_view", "__table_view", view.tableView, .{ .signature = "(fn a int -> view)" }),
    define("__board_view", "__board_view", view.boardView, .{ .signature = "(fn a int string -> view)" }),
    define("__calendar_view", "__calendar_view", view.calendarView, .{ .signature = "(fn a int string -> view)" }),
    define("to-csv", "std/table.to-csv", tbl.toCsv, .{ .aliases = &.{"std/io.to-csv"}, .witness = 0 }),
    define("columns", "std/table.columns", tbl.tableColumns, .{ .witness = 0 }),
    define("next-code", "std/table.next-code", tbl.nextCode, .{}),
    define("label", "std/table.label", view.unsupportedPresentationConstructor, .{}),
    define("__chart", "__chart", tbl.chart, .{ .signature = "(fn a string int -> string)" }),
    define("__json_string", "__json_string", tbl.jsonString, .{ .signature = "(fn string -> string)" }),
    define("encode", "std/io.encode", str.copyString, .{}),
    define("decode", "std/io.decode", str.copyString, .{}),
    define("size", "std/io.size", str.byteSize, .{}),
    define("parse-int", "std/parse.int", parse.parseInt, .{}),
    define("parse-float", "std/parse.float", parse.parseFloat, .{}),
    define("parse-decimal", "std/parse.decimal", parse.parseDecimal, .{}),
    define("parse-bool", "std/parse.bool", parse.parseBool, .{}),
    define("parse-date", "std/parse.date", parse.parseDate, .{}),
    define("parse-date-with", "std/parse.date-with", parse.parseDateWith, .{}),
    define("parse-time", "std/parse.time", parse.parseTime, .{}),
    define("parse-timestamp", "std/parse.timestamp", parse.parseTimestamp, .{}),
    define("parse-duration", "std/parse.duration", parse.parseDuration, .{}),
    define("parse-email", "std/parse.email", parse.parseEmail, .{}),
    define("parse-url", "std/parse.url", parse.parseUrl, .{}),
    define("__without_seat", "__without_seat", view.withoutSeatIntrinsic, .{ .signature = "(fn int -> int)", .may_fail = false }),
    define("__merge_presentation", "__merge_presentation", view.mergePresentationIntrinsic, .{ .signature = "(fn int int -> int)", .may_fail = false }),
    define("__table_compact", "__table_compact", tbl.tableCompactIntrinsic, .{ .signature = "(fn int int -> int)", .may_fail = false }),
    define("__table_gather", "__table_gather", tbl.tableGatherIntrinsic, .{ .signature = "(fn int int -> int)", .may_fail = false }),
    define("__table_distinct", "__table_distinct", tbl.tableDistinctIntrinsic, .{ .signature = "(fn int -> int)", .may_fail = false }),
    define("__table_row_keys", "__table_row_keys", tbl.tableRowKeysIntrinsic, .{ .signature = "(fn int -> int)", .may_fail = false }),
};

/// The stable id of a native by backend short name.
pub fn lookupShort(name: []const u8) ?u16 {
    for (entries, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.short_name, name)) return @intCast(index);
    }
    return null;
}

/// The stable id of a native by implementation key, or null when no such native exists.
pub fn lookupKey(key: []const u8) ?u16 {
    for (entries, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.key, key)) return @intCast(index);
        for (entry.aliases) |alias| {
            if (std.mem.eql(u8, alias, key)) return @intCast(index);
        }
    }
    return null;
}

pub const NumericKind = enum { int, float, decimal };

const NumericSpec = struct {
    poly: u16,
    int_id: ?u16,
    float_id: u16,
    decimal_id: u16,
};

const numeric_specs: [9]NumericSpec = blk: {
    @setEvalBranchQuota(50_000);
    break :blk .{
        .{ .poly = lookupShort("abs").?, .int_id = lookupShort("__abs_int").?, .float_id = lookupShort("__abs_float").?, .decimal_id = lookupShort("__abs_decimal").? },
        .{ .poly = lookupShort("min").?, .int_id = lookupShort("__min_int").?, .float_id = lookupShort("__min_float").?, .decimal_id = lookupShort("__min_decimal").? },
        .{ .poly = lookupShort("max").?, .int_id = lookupShort("__max_int").?, .float_id = lookupShort("__max_float").?, .decimal_id = lookupShort("__max_decimal").? },
        .{ .poly = lookupShort("sign").?, .int_id = lookupShort("__sign_int").?, .float_id = lookupShort("__sign_float").?, .decimal_id = lookupShort("__sign_decimal").? },
        .{ .poly = lookupShort("pow").?, .int_id = lookupShort("__pow_int").?, .float_id = lookupShort("__pow_float").?, .decimal_id = lookupShort("__pow_decimal").? },
        .{ .poly = lookupShort("sqrt").?, .int_id = null, .float_id = lookupShort("__sqrt_float").?, .decimal_id = lookupShort("__sqrt_decimal").? },
        .{ .poly = lookupShort("ln").?, .int_id = null, .float_id = lookupShort("__ln_float").?, .decimal_id = lookupShort("__ln_decimal").? },
        .{ .poly = lookupShort("exp").?, .int_id = null, .float_id = lookupShort("__exp_float").?, .decimal_id = lookupShort("__exp_decimal").? },
        .{ .poly = lookupShort("log10").?, .int_id = null, .float_id = lookupShort("__log10_float").?, .decimal_id = lookupShort("__log10_decimal").? },
    };
};

const dict_constructor_ids: [2]u16 = blk: {
    @setEvalBranchQuota(20_000);
    break :blk .{ lookupShort("dict-from-lists").?, lookupShort("__dict_empty").? };
};

pub fn isDictConstructor(id: u16) bool {
    return id == dict_constructor_ids[0] or id == dict_constructor_ids[1];
}

pub fn isNumericPoly(id: u16) bool {
    for (numeric_specs) |spec| {
        if (spec.poly == id) return true;
    }
    return false;
}

/// Maps a polymorphic `std/math` native id to its concrete typed implementation id.
pub fn specializeNumeric(id: u16, kind: NumericKind) ?u16 {
    for (numeric_specs) |spec| {
        if (spec.poly != id) continue;
        return switch (kind) {
            .int => spec.int_id,
            .float => spec.float_id,
            .decimal => spec.decimal_id,
        };
    }
    return null;
}

/// Whether the native entry at `id` may fail or raise an effect on well-typed inputs.
pub fn mayFail(id: u16) bool {
    return if (id < entries.len) entries[id].may_fail else true;
}

fn coreCanFail(comptime core: anytype) bool {
    const RawRet = @typeInfo(@TypeOf(core)).@"fn".return_type.?;
    const eu = switch (@typeInfo(RawRet)) {
        .error_union => |info| info,
        else => return false,
    };
    return eu.error_set != std.mem.Allocator.Error and eu.error_set != error{};
}

const DefineOpts = struct {
    aliases: []const []const u8 = &.{},
    signature: []const u8 = "",
    vectorizable: ?bool = null,
    may_fail: ?bool = null,
    witness: ?u8 = null,
};

fn unwrapReturn(comptime Ret: type) type {
    return switch (@typeInfo(Ret)) {
        .error_union => |eu| eu.payload,
        else => Ret,
    };
}

fn define(
    comptime short_name: []const u8,
    comptime key: []const u8,
    comptime core: anytype,
    comptime opts: DefineOpts,
) Native {
    @setEvalBranchQuota(10000);
    const RawRet = @typeInfo(@TypeOf(core)).@"fn".return_type.?;
    const Ret = unwrapReturn(RawRet);
    const default_vectorizable = Ret != *obj.Vector and Ret != *obj.Column and Ret != *obj.ViewObject and Ret != *obj.Table;
    return .{
        .short_name = short_name,
        .key = key,
        .aliases = opts.aliases,
        .signature = opts.signature,
        .func = boxedDispatch(short_name, core),
        .arity = coreArity(core),
        .ret_dt = returnDataType(Ret),
        .vectorizable = opts.vectorizable orelse default_vectorizable,
        .may_fail = opts.may_fail orelse coreCanFail(core),
        .witness = opts.witness,
    };
}

fn coreArity(comptime core: anytype) u8 {
    var n: u8 = 0;
    inline for (@typeInfo(@TypeOf(core)).@"fn".param_types) |param_type| {
        const P = param_type.?;
        if (P != std.mem.Allocator and P != *native_ctx.NativeContext) n += 1;
    }
    return n;
}

fn returnDataType(comptime Ret: type) obj.DataType {
    return switch (Ret) {
        i64 => .int64,
        f64 => .float64,
        bool => .boolean,
        u64 => .decimal,
        *obj.StringObject => .string,
        *obj.Record, *obj.ViewObject, *obj.Table, *obj.DictObject => .record,
        *obj.Vector, *obj.Column => .int64,
        else => @compileError("native: unsupported return type " ++ @typeName(Ret)),
    };
}

fn boxedDispatch(comptime short_name: []const u8, comptime core: anytype) Fn {
    const Gen = struct {
        fn call(vm: *native_ctx.NativeContext, args: [*]const obj.Value) CallError!obj.Value {
            const info = @typeInfo(@TypeOf(core)).@"fn";
            var call_args: std.meta.ArgsTuple(@TypeOf(core)) = undefined;
            comptime var src: usize = 0;
            inline for (info.param_types, 0..) |param_type, i| {
                const P = param_type.?;
                if (P == std.mem.Allocator) {
                    call_args[i] = vm.heap();
                } else if (P == *native_ctx.NativeContext) {
                    call_args[i] = vm;
                } else {
                    call_args[i] = readArg(P, args[src]) catch {
                        vm.fail("{s}: invalid argument", .{short_name});
                        return error.NativeFailed;
                    };
                    src += 1;
                }
            }
            const raw_res = @call(.auto, core, call_args);
            if (@typeInfo(@TypeOf(raw_res)) == .error_union) {
                const unwrapped = raw_res catch |err| switch (@as(anyerror, err)) {
                    error.OutOfMemory => {
                        if (vm.pending_failure == null) vm.fail("{s}: out of memory", .{short_name});
                        return error.OutOfMemory;
                    },
                    error.EffectRaised => return error.EffectRaised,
                    else => return error.NativeFailed,
                };
                return boxResult(unwrapped);
            }
            return boxResult(raw_res);
        }
    };
    return &Gen.call;
}

fn readArg(comptime T: type, value: obj.Value) error{InvalidArg}!T {
    return switch (T) {
        i64 => value.asInt(),
        f64 => value.asFloat(),
        bool => value.asBool(),
        u64 => value.bits,
        []const u8 => blk: {
            if (!obj.isHeapBits(value.bits)) return error.InvalidArg;
            const header = obj.ptrFromInt(*obj.ObjectHeader, value.bits);
            if (header.type_tag != .string) return error.InvalidArg;
            break :blk @as(*obj.StringObject, @ptrCast(@alignCast(header))).asSlice();
        },
        *obj.StringObject => blk: {
            if (!obj.isHeapBits(value.bits)) return error.InvalidArg;
            const header = obj.ptrFromInt(*obj.ObjectHeader, value.bits);
            if (header.type_tag != .string) return error.InvalidArg;
            break :blk @ptrCast(@alignCast(header));
        },
        *obj.Record => blk: {
            if (!obj.isHeapBits(value.bits)) return error.InvalidArg;
            const header = obj.ptrFromInt(*obj.ObjectHeader, value.bits);
            if (header.type_tag != .record) return error.InvalidArg;
            break :blk @ptrCast(@alignCast(header));
        },
        else => @compileError("native: unsupported parameter type " ++ @typeName(T)),
    };
}

fn boxResult(result: anytype) obj.Value {
    return switch (@TypeOf(result)) {
        i64 => obj.Value.fromInt(result),
        f64 => obj.Value.fromFloat(result),
        bool => obj.Value.fromBool(result),
        u64 => .{ .bits = result },
        *obj.StringObject => obj.Value.fromObject(result),
        *obj.Record => obj.Value.fromObject(result),
        *obj.ViewObject => obj.Value.fromObject(result),
        *obj.Vector, *obj.Column, *obj.Table, *obj.DictObject => obj.Value.fromObject(result),
        else => @compileError("native: unsupported return type " ++ @typeName(@TypeOf(result))),
    };
}
