//! Parameter store: owns reactive control overrides, text validation, and rejected drafts.
//!
//! Decoupled from `Scheduler` and `VM`: mutating methods return a `ParamInvalidation` describing
//! any slot bump and displaced durable object so the reactive graph can apply the invalidation
//! through a narrow hook.

const std = @import("std");
const presentation_mod = @import("kiki_presentation");
const bytecode = @import("bytecode.zig");
const decimal_mod = @import("decimal.zig");
const obj_mod = @import("object.zig");
const type_table = @import("type_table.zig");
const value_format = @import("value_format.zig");
const refined = @import("../base/refined.zig");
const source_mod = @import("../base/source.zig");

pub const CellId = bytecode.CellId;

/// Producer-owned result of a parameter submission. Invalid text is retained as a draft while
/// formulas continue to read the last committed typed value.
pub const ParamSubmitResult = enum { accepted, invalid, unknown };

pub const ParamDraft = struct {
    text: []const u8,
    message: []const u8,
};

pub const OwnedParamDraft = struct {
    text: []u8,
    message: []u8,
};

/// The `(face a)` decoration a state def's default carries, registered by the workspace so the
/// submit codec can validate against it: slider bounds as decimal bits, choice options as
/// newline-separated text owned by `ParamStore` when non-empty.
pub const ParamDecoration = struct {
    control: presentation_mod.Control = .inferred,
    min_bits: u64 = 0,
    max_bits: u64 = 0,
    options: []const u8 = "",
};

/// A parameter is one `state` def of one page: the page's module and the def's symbol. Two
/// pages of a workspace may each define a state of the same name; each keeps its own value.
pub const ParamKey = struct {
    module: source_mod.ModuleId,
    symbol: u32,

    /// The parameter a read of `!symbol` reaches from `cell_id`. A state read is compiled only
    /// where its def is in scope, the def's own page, so the reading cell names the page.
    pub fn ofRead(cell_id: CellId, symbol: u32) ParamKey {
        return .{ .module = @as(source_mod.CellId, @bitCast(cell_id)).module, .symbol = symbol };
    }
};

pub const ParamState = struct {
    slot: u16,
    elem: type_table.TypeId,
    decoration: ParamDecoration = .{},
    override: ?u64 = null,
    override_is_object: bool = false,
    draft: ?OwnedParamDraft = null,
};

/// Invalidation side effect reported back to `Scheduler` when a parameter override or type
/// changes: the slot whose version must bump and any displaced durable string object to retire.
pub const ParamInvalidation = struct {
    slot: u16,
    bump_slot: bool = true,
    refire_readers: bool = true,
    displaced_object: ?*anyopaque = null,
};

pub const SubmitOutcome = struct {
    result: ParamSubmitResult,
    invalidation: ?ParamInvalidation = null,
};

pub fn decorationOptionsContain(options: []const u8, text: []const u8) bool {
    if (options.len == 0) return false;
    var it = std.mem.splitScalar(u8, options, '\n');
    while (it.next()) |option| {
        if (std.mem.eql(u8, option, text)) return true;
    }
    return false;
}

pub fn requiredMessage(spec: value_format.RuntimeWidgetView) []const u8 {
    return if (spec.required_message.len > 0) spec.required_message else "This field is required.";
}

pub fn overrideObject(param: ParamState) ?*anyopaque {
    // A string, email, url, or nominal string override holds a durable string object.
    const is_text = param.override_is_object or switch (param.elem) {
        .string, .email, .url => true,
        else => false,
    };
    if (!is_text) return null;
    const bits = param.override orelse return null;
    if (!obj_mod.isHeapBits(bits)) return null;
    return obj_mod.ptrFromInt(*anyopaque, bits);
}

pub const ParamStore = struct {
    allocator: std.mem.Allocator,
    entries: std.AutoHashMap(ParamKey, ParamState),

    pub fn init(allocator: std.mem.Allocator) ParamStore {
        return .{
            .allocator = allocator,
            .entries = std.AutoHashMap(ParamKey, ParamState).init(allocator),
        };
    }

    pub fn deinit(self: *ParamStore) void {
        var it = self.entries.valueIterator();
        while (it.next()) |param| {
            if (overrideObject(param.*)) |object| obj_mod.release(object, self.allocator);
            if (param.draft) |draft| self.freeDraft(draft);
            if (param.decoration.options.len > 0) self.allocator.free(param.decoration.options);
        }
        self.entries.deinit();
    }

    /// Registers a parameter def. A recompile of the page keeps an existing override when the
    /// element type is unchanged; an element-type change drops the old override/draft and
    /// returns an invalidation for its previous slot.
    pub fn register(
        self: *ParamStore,
        key: ParamKey,
        slot: u16,
        elem: type_table.TypeId,
        decoration: ParamDecoration,
    ) !?ParamInvalidation {
        var owned_decoration = decoration;
        if (decoration.options.len > 0) {
            owned_decoration.options = try self.allocator.dupe(u8, decoration.options);
        }
        errdefer if (owned_decoration.options.len > 0) self.allocator.free(owned_decoration.options);

        const entry = try self.entries.getOrPut(key);
        if (!entry.found_existing) {
            entry.value_ptr.* = .{ .slot = slot, .elem = elem, .decoration = owned_decoration };
            return null;
        }
        const param = entry.value_ptr;
        if (param.decoration.options.len > 0) self.allocator.free(param.decoration.options);
        var inv: ?ParamInvalidation = null;
        if (param.elem != elem) {
            inv = .{
                .slot = param.slot,
                .bump_slot = true,
                .refire_readers = false,
                .displaced_object = overrideObject(param.*),
            };
            param.override = null;
            param.override_is_object = false;
            if (param.draft) |draft| self.freeDraft(draft);
            param.draft = null;
        }
        param.slot = slot;
        param.elem = elem;
        param.decoration = owned_decoration;
        return inv;
    }

    pub fn unregister(self: *ParamStore, key: ParamKey) ?*anyopaque {
        const removed = self.entries.fetchRemove(key) orelse return null;
        const param = removed.value;
        const displaced = overrideObject(param);
        if (param.draft) |draft| self.freeDraft(draft);
        if (param.decoration.options.len > 0) self.allocator.free(param.decoration.options);
        return displaced;
    }

    pub fn usesSlot(self: *const ParamStore, slot: u16) bool {
        var it = self.entries.valueIterator();
        while (it.next()) |param| {
            if (param.slot == slot) return true;
        }
        return false;
    }

    /// Parses and validates a host-submitted override. Rejection stores the submitted draft and
    /// a producer-authored message without invalidating readers of the last committed value.
    pub fn setOverrideText(
        self: *ParamStore,
        key: ParamKey,
        text: []const u8,
        types: ?*const type_table.Table,
        widget: ?value_format.RuntimeWidgetView,
    ) !SubmitOutcome {
        const param = self.entries.get(key) orelse return .{ .result = .unknown };
        const elem = if (types) |t| t.unfolded(param.elem) else param.elem;
        const trimmed = std.mem.trim(u8, text, " \t");
        if (widget) |spec| {
            if (spec.required and trimmed.len == 0) {
                try self.setDraft(key, text, requiredMessage(spec));
                return .{ .result = .invalid };
            }
        }
        var allocated_object = false;
        const bits: u64 = switch (elem) {
            .int, .float, .decimal, .date, .time, .timestamp, .duration, .bool => value_format.parseScalarBits(elem, trimmed) orelse {
                try self.setDraft(key, text, invalidScalarMessage(elem));
                return .{ .result = .invalid };
            },
            .string => blk: {
                const str = try obj_mod.StringObject.init(self.allocator, text);
                allocated_object = true;
                break :blk obj_mod.intFromPtr(str);
            },
            .email, .url => blk: {
                const valid = if (elem == .email) refined.isValidEmail(trimmed) else refined.isValidUrl(trimmed);
                if (!valid) {
                    try self.setDraft(key, text, if (elem == .email) "Enter an email address." else "Enter a web address.");
                    return .{ .result = .invalid };
                }
                const str = try obj_mod.StringObject.init(self.allocator, trimmed);
                allocated_object = true;
                break :blk obj_mod.intFromPtr(str);
            },
            else => blk: {
                const t = types orelse return .{ .result = .unknown };
                if (!value_format.isNullaryVariant(t, elem)) return .{ .result = .unknown };
                const tag = value_format.nullaryVariantTag(t, elem, trimmed) orelse {
                    try self.setDraft(key, text, "Choose one of the available options.");
                    return .{ .result = .invalid };
                };
                break :blk (@as(u64, tag) << 1) | 1;
            },
        };
        const decoration = param.decoration;
        if (decoration.control == .slider) {
            const submitted: ?u64 = switch (elem) {
                .int => decimal_mod.fromInt(@as(i64, @bitCast(bits))),
                .decimal => bits,
                else => null,
            };
            if (submitted) |submitted_bits| {
                if (decimal_mod.compare(submitted_bits, decoration.min_bits) == .lt or
                    decimal_mod.compare(submitted_bits, decoration.max_bits) == .gt)
                {
                    try self.setDraft(key, text, "Enter a value within the slider range.");
                    return .{ .result = .invalid };
                }
            }
        }
        const options = if (widget) |spec| spec.options orelse decoration.options else decoration.options;
        if (decoration.control == .choice) {
            const candidate = if (elem == .string) text else trimmed;
            const listed = if (types) |t|
                value_format.choiceOptionsContain(t, elem, options, candidate)
            else
                decorationOptionsContain(options, candidate);
            if (!listed) {
                if (allocated_object) obj_mod.release(obj_mod.ptrFromInt(*anyopaque, bits), self.allocator);
                try self.setDraft(key, text, "Choose one of the available options.");
                return .{ .result = .invalid };
            }
        }
        return .{
            .result = .accepted,
            .invalidation = self.setOverrideWithKind(key, bits, allocated_object),
        };
    }

    pub fn setOverride(self: *ParamStore, key: ParamKey, bits: u64) ?ParamInvalidation {
        return self.setOverrideWithKind(key, bits, false);
    }

    fn setOverrideWithKind(self: *ParamStore, key: ParamKey, bits: u64, is_object: bool) ?ParamInvalidation {
        const param = self.entries.getPtr(key) orelse return null;
        const displaced = overrideObject(param.*);
        param.override = bits;
        param.override_is_object = is_object;
        self.clearDraft(key);
        return .{
            .slot = param.slot,
            .bump_slot = true,
            .refire_readers = true,
            .displaced_object = displaced,
        };
    }

    pub fn clearOverride(self: *ParamStore, key: ParamKey) ?ParamInvalidation {
        const param = self.entries.getPtr(key) orelse return null;
        const displaced = overrideObject(param.*);
        const had_override = param.override != null;
        const had_draft = param.draft != null;
        param.override = null;
        param.override_is_object = false;
        self.clearDraft(key);
        if (!had_override and !had_draft and displaced == null) return null;
        return .{
            .slot = param.slot,
            .bump_slot = had_override or had_draft,
            .refire_readers = had_override,
            .displaced_object = displaced,
        };
    }

    pub fn overrideOf(self: *const ParamStore, key: ParamKey) ?u64 {
        return (self.entries.get(key) orelse return null).override;
    }

    pub fn slotOf(self: *const ParamStore, key: ParamKey) ?u16 {
        return (self.entries.get(key) orelse return null).slot;
    }

    pub fn draftOf(self: *const ParamStore, key: ParamKey) ?ParamDraft {
        const draft = (self.entries.get(key) orelse return null).draft orelse return null;
        return .{ .text = draft.text, .message = draft.message };
    }

    pub fn draftForEffect(self: *const ParamStore, cell_id: CellId, effect_id: u64) ?ParamDraft {
        const symbol = std.math.cast(u32, effect_id) orelse return null;
        return self.draftOf(ParamKey.ofRead(cell_id, symbol));
    }

    pub fn setDraft(self: *ParamStore, key: ParamKey, text: []const u8, message: []const u8) !void {
        const param = self.entries.getPtr(key) orelse return;
        const owned_text = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(owned_text);
        const owned_message = try self.allocator.dupe(u8, message);
        errdefer self.allocator.free(owned_message);
        if (param.draft) |old| self.freeDraft(old);
        param.draft = .{ .text = owned_text, .message = owned_message };
    }

    pub fn clearDraft(self: *ParamStore, key: ParamKey) void {
        const param = self.entries.getPtr(key) orelse return;
        if (param.draft) |old| self.freeDraft(old);
        param.draft = null;
    }

    pub fn freeDraft(self: *ParamStore, draft: OwnedParamDraft) void {
        self.allocator.free(draft.text);
        self.allocator.free(draft.message);
    }

    /// Records the empty-submission rejection for a required parameter whose current value:
    /// the host's override, else the declared default: is an empty string.
    pub fn rejectUnmetRequirement(
        self: *ParamStore,
        key: ParamKey,
        widget: ?value_format.RuntimeWidgetView,
    ) !void {
        const param = self.entries.get(key) orelse return;
        switch (param.elem) {
            .string, .email, .url => {},
            else => return,
        }
        const spec = widget orelse return;
        if (!spec.required) return;
        const bits = param.override orelse spec.default_bits;
        const current = if (bits != 0 and obj_mod.isHeapBits(bits) and
            obj_mod.ptrFromInt(*obj_mod.ObjectHeader, bits).type_tag == .string)
            obj_mod.ptrFromInt(*obj_mod.StringObject, bits).asSlice()
        else
            "";
        if (std.mem.trim(u8, current, " \t").len != 0) return;
        try self.setDraft(key, current, requiredMessage(spec));
    }

    /// Answers a state read that no handler in the fiber took: resumes with the parameter's
    /// override (copying string overrides into the fiber arena), else the payload default.
    pub fn resumeValue(
        self: *const ParamStore,
        cell_id: CellId,
        effect_id: u64,
        payload: u64,
        fiber_heap: std.mem.Allocator,
    ) !?u64 {
        const symbol: u32 = std.math.cast(u32, effect_id) orelse return null;
        const param = self.entries.get(ParamKey.ofRead(cell_id, symbol)) orelse return null;
        if (param.override) |bits| {
            if (overrideObject(param)) |object| {
                const str: *obj_mod.StringObject = @ptrCast(@alignCast(object));
                const copy = try obj_mod.StringObject.init(fiber_heap, str.asSlice());
                return obj_mod.intFromPtr(copy);
            }
            return bits;
        }
        return payload;
    }
};

fn invalidScalarMessage(elem: type_table.TypeId) []const u8 {
    return switch (elem) {
        .int => "Enter a whole number.",
        .float => "Enter a number.",
        .decimal => "Enter a decimal number.",
        .date => "Enter a valid date.",
        .time => "Enter a valid time.",
        .timestamp => "Enter a valid timestamp.",
        .duration => "Enter a valid duration.",
        .bool => "Choose true or false.",
        else => "Enter a valid value.",
    };
}
