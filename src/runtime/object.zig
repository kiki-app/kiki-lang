//! Runtime heap objects: header, strings, views, variants, closures, and re-exports of
//! columnar vectors (`object_vector.zig`), tables (`object_table.zig`), and object ops (`object_ops.zig`).

const std = @import("std");
const bytecode_mod = @import("bytecode.zig");
const Prototype = bytecode_mod.Prototype;
pub const SlotKind = bytecode_mod.SlotKind;
const vector_mod = @import("object_vector.zig");
const table_mod = @import("object_table.zig");
const dict_mod = @import("object_dict.zig");
const ops_mod = @import("object_ops.zig");

/// An untagged 64-bit VM slot. The compiler or containing schema supplies its type.
/// Booleans use 0/1; pointer addresses are zero-extended on 32-bit targets.
/// The layout and calling convention match u64, including for native callbacks.
pub const Value = packed struct(u64) {
    bits: u64,

    pub fn fromInt(value: i64) Value {
        return .{ .bits = @bitCast(value) };
    }

    pub fn asInt(self: Value) i64 {
        return @bitCast(self.bits);
    }

    pub fn fromFloat(value: f64) Value {
        return .{ .bits = @bitCast(value) };
    }

    pub fn asFloat(self: Value) f64 {
        return @bitCast(self.bits);
    }

    pub fn fromBool(value: bool) Value {
        return .{ .bits = @intFromBool(value) };
    }

    pub fn asBool(self: Value) bool {
        return self.bits != 0;
    }

    pub fn fromObject(value: *anyopaque) Value {
        return .{ .bits = @intFromPtr(value) };
    }

    pub fn asObject(self: Value) *anyopaque {
        return @ptrFromInt(@as(usize, @intCast(self.bits)));
    }
};

pub fn ptrFromInt(comptime T: type, bits: u64) T {
    return @ptrFromInt(@as(usize, @intCast(bits)));
}

pub fn intFromPtr(ptr: anytype) u64 {
    return @intCast(@intFromPtr(ptr));
}

// Columnar sequences & accessors (object_vector.zig)
pub const Vector = vector_mod.Vector;
pub const Chunk = vector_mod.Chunk;
pub const Column = vector_mod.Column;
pub const Piece = vector_mod.Piece;
pub const SeqRef = vector_mod.SeqRef;
pub const SeqCursor = vector_mod.SeqCursor;
pub const VectorAccessor = vector_mod.VectorAccessor;
pub const InputAccessor = vector_mod.InputAccessor;
pub const Reducer = vector_mod.Reducer;
pub const CountMode = vector_mod.CountMode;
pub const backingBytes = vector_mod.backingBytes;
pub const vectorStringSlice = vector_mod.vectorStringSlice;
pub const writeVectorString = vector_mod.writeVectorString;
pub const copyVectorElement = vector_mod.copyVectorElement;
pub const borrowedFromPieces = vector_mod.borrowedFromPieces;
pub const splitString = vector_mod.splitString;
pub const lineString = vector_mod.lineString;
pub const wordString = vector_mod.wordString;
pub const charString = vector_mod.charString;
pub const joinStrings = vector_mod.joinStrings;
pub const concatColumns = vector_mod.concatColumns;
pub const densifyChunks = vector_mod.densifyChunks;
pub const seqInfo = vector_mod.seqInfo;
pub const seqIsNullable = vector_mod.seqIsNullable;
pub const seqResolve = vector_mod.seqResolve;
pub const seqElement = vector_mod.seqElement;
pub const seqString = vector_mod.seqString;

// Tables, schemas, records (object_table.zig)
pub const no_column_lineage = table_mod.no_column_lineage;
pub const TableSource = table_mod.TableSource;
pub const Table = table_mod.Table;
pub const TableColumn = table_mod.TableColumn;
pub const max_table_columns = table_mod.max_table_columns;
pub const FieldMeta = table_mod.FieldMeta;
pub const Schema = table_mod.Schema;
pub const Record = table_mod.Record;
pub const DictMeta = dict_mod.DictMeta;
pub const DictObject = dict_mod.DictObject;

// Refcounting, slicing, hashing, equality, promotion (object_ops.zig)
pub const SliceError = ops_mod.SliceError;
pub const EqualityMode = ops_mod.EqualityMode;
pub const PromoteMemo = ops_mod.PromoteMemo;
pub const isHeapBits = ops_mod.isHeapBits;
pub const retain = ops_mod.retain;
pub const retainFor = ops_mod.retainFor;
pub const release = ops_mod.release;
pub const releaseTracked = ops_mod.releaseTracked;
pub const exclusiveBytes = ops_mod.exclusiveBytes;
pub const sliceTail = ops_mod.sliceTail;
pub const sliceRange = ops_mod.sliceRange;
pub const hashValue = ops_mod.hashValue;
pub const hashElement = ops_mod.hashElement;
pub const valuesEqual = ops_mod.valuesEqual;
pub const reactiveValuesEqual = ops_mod.reactiveValuesEqual;
pub const compareValues = ops_mod.compareValues;
pub const compareElements = ops_mod.compareElements;
pub const equalElements = ops_mod.equalElements;
pub const equalObject = ops_mod.equalObject;
pub const promote = ops_mod.promote;

// Core Object Definitions
pub const ObjectType = enum(u8) {
    string,
    closure,
    table,
    column,
    vector,
    schema,
    record,
    variant,
    view,
    dict,
};

pub const Owner = enum(u8) {
    fiber,
    durable,
};

/// Sentinel refcount for static/immortal objects (e.g. static empty schemas): retain and release
/// treat them as no-ops so read-only memory is never mutated or freed.
pub const immortal_refcount: u32 = std.math.maxInt(u32);

/// Bump-allocated heap owned by one fiber. Objects allocated from `FiberHeap.allocator()` are
/// stamped `.owner = .fiber`, skip reference counting completely, and are reclaimed in bulk when
/// the fiber ends via `deinit()`. Durable objects allocated from any other allocator are stamped
/// `.owner = .durable` and managed by reference counting.
pub const FiberHeap = struct {
    arena: std.heap.ArenaAllocator,

    pub fn init(child_allocator: std.mem.Allocator) FiberHeap {
        return .{ .arena = std.heap.ArenaAllocator.init(child_allocator) };
    }

    pub fn deinit(self: *FiberHeap) void {
        self.arena.deinit();
    }

    pub fn allocator(self: *FiberHeap) std.mem.Allocator {
        return .{
            .ptr = &self.arena,
            .vtable = &fiber_heap_vtable,
        };
    }

    const fiber_heap_vtable: std.mem.Allocator.VTable = .{
        .alloc = fiberAlloc,
        .resize = fiberResize,
        .remap = fiberRemap,
        .free = fiberFree,
    };

    fn fiberAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const arena: *std.heap.ArenaAllocator = @ptrCast(@alignCast(ctx));
        return arena.allocator().rawAlloc(len, alignment, ret_addr);
    }

    fn fiberResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const arena: *std.heap.ArenaAllocator = @ptrCast(@alignCast(ctx));
        return arena.allocator().rawResize(memory, alignment, new_len, ret_addr);
    }

    fn fiberRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const arena: *std.heap.ArenaAllocator = @ptrCast(@alignCast(ctx));
        return arena.allocator().rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn fiberFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const arena: *std.heap.ArenaAllocator = @ptrCast(@alignCast(ctx));
        arena.allocator().rawFree(memory, alignment, ret_addr);
    }
};

pub inline fn isFiberAllocator(a: std.mem.Allocator) bool {
    return a.vtable == &FiberHeap.fiber_heap_vtable;
}

pub inline fn ownerFor(a: std.mem.Allocator) Owner {
    return if (isFiberAllocator(a)) .fiber else .durable;
}

pub const ObjectHeader = extern struct {
    refcount: u32 = 1,
    type_tag: ObjectType,
    owner: Owner = .durable,
    /// 1-based `PageMemory` slot in the originating `MemoryLedger`; 0 means untracked.
    memory_slot: u16 = 0,
};

pub const DataType = enum(u8) {
    int64,
    float64,
    boolean,
    string,
    record,
    /// A language variant value as raw register bits: either an odd tagged nullary value or an
    /// even heap Variant pointer. Unlike .record, this storage class must not impose pointer
    /// alignment on its cells.
    variant,
    decimal,

    /// Whether non-null cells of this storage type carry a heap object reference.
    pub inline fn isObject(self: DataType) bool {
        return self == .string or self == .record or self == .variant;
    }
};

pub const VectorEncoding = enum(u8) {
    flat,
    constant,
    // A flat array of StringViews whose out-of-line bytes live in a separate refcounted owner
    // object rather than this vector's trailing buffer: the zero-copy result of split and friends,
    // sharing the source's bytes. Inline views (<=12 B) never touch the owner. (string data_type only)
    borrowed,
};

// String Models
// Layout (16B): [len: u32] [prefix: [4]u8] [inline_data: [8]u8 or offset: u32]
pub const StringView = extern struct {
    len: u32,
    prefix: [4]u8,
    payload: extern union {
        inline_data: [8]u8,
        offset: u32,
    },

    pub fn asSlice(self: *const StringView, backing_buffer: [*]const u8) []const u8 {
        if (self.len <= 12) {
            const ptr = @as([*]const u8, @ptrCast(&self.prefix));
            return ptr[0..self.len];
        } else {
            return backing_buffer[self.payload.offset .. self.payload.offset + self.len];
        }
    }

    pub fn initInline(bytes: []const u8) StringView {
        std.debug.assert(bytes.len <= 12);
        var self: StringView = undefined;
        self.len = @as(u32, @intCast(bytes.len));

        const prefix_len = @min(bytes.len, 4);
        @memcpy(self.prefix[0..prefix_len], bytes[0..prefix_len]);
        if (prefix_len < 4) {
            @memset(self.prefix[prefix_len..4], 0);
        }

        const inline_len = bytes.len - prefix_len;
        if (inline_len > 0) {
            @memcpy(self.payload.inline_data[0..inline_len], bytes[prefix_len..]);
        }
        if (inline_len < 8) {
            @memset(self.payload.inline_data[inline_len..8], 0);
        }
        return self;
    }

    pub fn initOutOfLine(bytes: []const u8, offset: u32) StringView {
        std.debug.assert(bytes.len > 12);
        var self: StringView = undefined;
        self.len = @as(u32, @intCast(bytes.len));

        @memcpy(self.prefix[0..4], bytes[0..4]);
        self.payload.offset = offset;
        return self;
    }
};

// Layout: [header (8B)] [len (8B)] [bytes: [len]u8 (trailing)]
pub const StringObject = extern struct {
    header: ObjectHeader,
    len: usize,

    pub fn bytesPtr(self: *const StringObject) [*]const u8 {
        const self_ptr = @as([*]const u8, @ptrCast(self));
        const offset = @sizeOf(StringObject);
        return @as([*]const u8, @ptrCast(@alignCast(self_ptr + offset)));
    }

    pub fn asSlice(self: *const StringObject) []const u8 {
        return self.bytesPtr()[0..self.len];
    }

    pub fn bytesSliceMut(self: *StringObject) []u8 {
        return @constCast(self.bytesPtr())[0..self.len];
    }

    /// Allocates a `StringObject` of `len` uninitialized trailing bytes so string-building
    /// natives can write directly into the object without a temporary buffer copy.
    pub fn allocUninitialized(allocator: std.mem.Allocator, len: usize) !*StringObject {
        const total_size = std.math.add(usize, @sizeOf(StringObject), len) catch return error.OutOfMemory;
        const alloc_bytes = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(8), total_size);
        const self = @as(*StringObject, @ptrCast(@alignCast(alloc_bytes.ptr)));
        self.* = .{
            .header = .{ .type_tag = .string, .owner = ownerFor(allocator) },
            .len = len,
        };
        return self;
    }

    pub fn init(allocator: std.mem.Allocator, bytes: []const u8) !*StringObject {
        const self = try allocUninitialized(allocator, bytes.len);
        @memcpy(self.bytesSliceMut(), bytes);
        return self;
    }
};

/// A :view value: a mark plus an ordered list of item references. Authored text is referenced
/// (span/cell), never copied; computed content materializes (string/view).
pub const Mark = enum(u32) {
    none,
    bold,
    italic,
    code,
    dim,
    underline,
    strikethrough,
    link,
    bullet,
    ordered,
    heading,
    callout,
    image,
    col,
    row,
    grid,
    button,
    disabled,
    confirm,
    // `backtick`: the inline code chip; typography only. `code` above is the semantic form:
    // its param names the language and its body highlights through kiki-highlight.
    backtick,
    // Semantic tones: status color the theme owns (success green, warning amber, danger red,
    // info blue). Appended so existing wire indices keep their meaning.
    success,
    warning,
    danger,
    info,
    /// A value leaf's format: the param is its presentation program (a string object). The
    /// presentation pass attaches it where a formatted value reaches a view.
    format,
    /// A scheduled task view (`std/schedule.every`): param is the erased task closure handle,
    /// child item is the structured spec string (`label\nevery\nday\nminutes\ndescription`).
    schedule,
    /// A labelled control view (`std/ui.field`): param is the label string object.
    field,
    /// Help text attached to a control view (`std/ui.hint`): param is the hint string object.
    hint,
    /// Table presentation views (`view.table`, `view.board`, `view.calendar`): items[0] is
    /// `.object` holding `*Table` + its `TypeId`; `board_view` and `calendar_view` carry the
    /// axis column name `*StringObject` in `param`.
    table_view,
    board_view,
    calendar_view,

    pub fn isContainer(self: Mark) bool {
        return self == .col or self == .row or self == .grid;
    }

    pub fn isTableView(self: Mark) bool {
        return self == .table_view or self == .board_view or self == .calendar_view;
    }
};

pub const ViewItemKind = enum(u8) {
    span, // a=start atom bits, b=byte length, origin=*StringObject text, len=module: authored text with source provenance
    cell, // a=cell atom bits: an inline escape, resolved to its value at render
    string, // a=*StringObject: a materialized text leaf; origin/len may map it to source
    view, // a=*ViewObject: a nested marked sequence; origin/len may map it to source
    value, // a=value bits, b=TypeId: a computed value; origin/len may map it to source. When `holds` is set, a is an object pointer (an optional's box, a list, a record) the item owns
    object, // a=owned object ptr, b=TypeId, origin/len=producer atom/module: chart/table leaf
    control, // origin/len=the state def's cell atom/module: that state's control, placed here
};

pub const ViewItem = extern struct {
    kind: u8,
    /// A `.value` item whose bits are an object: the item holds a reference to it, and it is
    /// released, made durable and promoted with the view like any other child object.
    holds: u8 = 0,
    padding: [6]u8 = @splat(0),
    a: u64 = 0,
    b: u64 = 0,
    origin: u64 = 0,
    len: u64 = 0,

    pub fn itemKind(self: ViewItem) ViewItemKind {
        return @fromBackingInt(self.kind);
    }

    /// The object a value item holds, if its value lives on the heap.
    pub fn heldValue(self: ViewItem) ?*anyopaque {
        if (self.itemKind() != .value or self.holds == 0 or self.a == 0) return null;
        return ptrFromInt(*anyopaque, self.a);
    }

    /// The words of a span item.
    pub fn spanText(self: ViewItem) []const u8 {
        if (self.origin == 0) return "";
        return ptrFromInt(*StringObject, self.origin).asSlice();
    }

    /// The module a span item was written in; only there do its atoms name source positions.
    pub fn spanModule(self: ViewItem) u32 {
        return @intCast(self.len);
    }
};

pub const ViewObject = extern struct {
    header: ObjectHeader,
    mark: u32,
    param: u64, // mark argument: a url *StringObject, a heading level, a grid track count
    tags: u64, // 0 or a *StringObject of space-separated theme tags
    count: usize,

    pub fn fromBits(bits: u64) ?*ViewObject {
        if (bits == 0) return null;
        const header = ptrFromInt(*ObjectHeader, bits);
        if (header.type_tag != .view) return null;
        return ptrFromInt(*ViewObject, bits);
    }

    pub fn markKind(self: *const ViewObject) Mark {
        return @fromBackingInt(self.mark);
    }

    pub fn paramText(self: *const ViewObject) []const u8 {
        if (self.param == 0) return "";
        return ptrFromInt(*StringObject, self.param).asSlice();
    }

    pub fn tagsText(self: *const ViewObject) []const u8 {
        if (self.tags == 0) return "";
        return ptrFromInt(*StringObject, self.tags).asSlice();
    }

    pub fn itemsPtr(self: *ViewObject) [*]ViewItem {
        const base = @as([*]u8, @ptrCast(self)) + @sizeOf(ViewObject);
        return @ptrCast(@alignCast(base));
    }

    pub fn items(self: *ViewObject) []ViewItem {
        return self.itemsPtr()[0..self.count];
    }

    pub fn hasAction(self: *const ViewObject) bool {
        const mark = self.markKind();
        if (mark == .button or mark == .schedule or mark == .field or mark == .hint) return true;
        for (@constCast(self).items()) |item| {
            if (item.itemKind() == .control) return true;
            if (item.itemKind() != .view) continue;
            if (mark.isContainer() or mark == .disabled or mark == .confirm) {
                if (fromBits(item.a)) |child| {
                    if (child.hasAction()) return true;
                }
            }
        }
        return false;
    }

    pub fn init(allocator: std.mem.Allocator, mark: Mark, param: u64, item_list: []const ViewItem) !*ViewObject {
        const total = @sizeOf(ViewObject) + item_list.len * @sizeOf(ViewItem);
        const bytes = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(8), total);
        errdefer allocator.free(bytes);
        const self: *ViewObject = @ptrCast(@alignCast(bytes.ptr));
        self.* = .{
            .header = .{ .type_tag = .view, .owner = ownerFor(allocator) },
            .mark = @backingInt(mark),
            .param = param,
            .tags = 0,
            .count = item_list.len,
        };
        @memcpy(self.items(), item_list);
        return self;
    }
};

pub const Variant = extern struct {
    header: ObjectHeader,
    tag: u32,
    payload_kind: SlotKind = .bits,
    padding: [3]u8 = @splat(0),
    payload: u64,

    pub fn init(
        allocator: std.mem.Allocator,
        tag: u32,
        payload_kind: SlotKind,
        payload: u64,
    ) !*Variant {
        const self = try allocator.create(Variant);
        self.* = .{
            .header = .{ .type_tag = .variant, .owner = ownerFor(allocator) },
            .tag = tag,
            .payload_kind = payload_kind,
            .payload = payload,
        };
        return self;
    }

    pub fn payloadIsHeap(self: *const Variant) bool {
        return self.payload_kind == .object and self.payload != 0 and (self.payload & 1) == 0;
    }
};

// Closure Model
// Layout: [header (8B)] [proto (8B)] [captures_len (8B)]
//         [captures: [captures_len]u64 (trailing)]
pub const ClosureObject = extern struct {
    header: ObjectHeader,
    proto: *const Prototype,
    captures_len: usize,

    pub fn capturesPtr(self: *ClosureObject) [*]u64 {
        const self_ptr = @as([*]u8, @ptrCast(self));
        const offset = @sizeOf(ClosureObject);
        return @as([*]u64, @ptrCast(@alignCast(self_ptr + offset)));
    }

    pub inline fn captureKind(self: *const ClosureObject, index: usize) SlotKind {
        return if (index < self.proto.capture_kinds.len) self.proto.capture_kinds[index] else .bits;
    }

    pub inline fn captureIsObject(self: *const ClosureObject, index: usize) bool {
        return self.captureKind(index) == .object;
    }

    pub fn alloc(
        allocator: std.mem.Allocator,
        proto: *const Prototype,
        captures_len: usize,
    ) !*ClosureObject {
        const total_size = @sizeOf(ClosureObject) + captures_len * @sizeOf(u64);
        const bytes = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(8), total_size);
        errdefer allocator.free(bytes);

        const owner = ownerFor(allocator);
        const self = @as(*ClosureObject, @ptrCast(@alignCast(bytes.ptr)));
        self.* = .{
            .header = .{ .type_tag = .closure, .owner = owner },
            .proto = proto,
            .captures_len = captures_len,
        };
        if (owner == .durable) @constCast(proto).retain();
        return self;
    }

    pub fn init(
        allocator: std.mem.Allocator,
        proto: *const Prototype,
        captures: []const u64,
    ) !*ClosureObject {
        const self = try alloc(allocator, proto, captures.len);
        const dest_captures = self.capturesPtr();
        @memcpy(dest_captures[0..captures.len], captures[0..captures.len]);
        return self;
    }
};

pub fn viewParamIsObject(p: *ViewObject) bool {
    return p.mark == @backingInt(Mark.link) or p.mark == @backingInt(Mark.image) or
        p.mark == @backingInt(Mark.button) or p.mark == @backingInt(Mark.disabled) or
        p.mark == @backingInt(Mark.confirm) or p.mark == @backingInt(Mark.code) or
        p.mark == @backingInt(Mark.format) or p.mark == @backingInt(Mark.schedule) or
        p.mark == @backingInt(Mark.field) or p.mark == @backingInt(Mark.hint) or
        p.mark == @backingInt(Mark.board_view) or p.mark == @backingInt(Mark.calendar_view);
}

// Value Hashing & Durable Promotion
