//! Columnar sequence objects: Vector, Column (with inline Chunks), accessors, and string bridges.

const std = @import("std");
const obj = @import("object.zig");

const ObjectHeader = obj.ObjectHeader;
const DataType = obj.DataType;
const VectorEncoding = obj.VectorEncoding;
const Value = obj.Value;
const StringView = obj.StringView;
const StringObject = obj.StringObject;
const Record = obj.Record;
const ownerFor = obj.ownerFor;
const isHeapBits = obj.isHeapBits;
const retainFor = obj.retainFor;
const release = obj.release;
const ptrFromInt = obj.ptrFromInt;
const intFromPtr = obj.intFromPtr;

// Collection & Schema Layouts
// Layout: [header (8B)] [encoding (1B)] [data_type (1B)] [nullable (1B)] [padding (1B)]
//         [len (4B)] [null_count (4B)] [extra (8B)]
//         [data or indices: trailing] [backing character buffer: trailing (for string vectors)]
//         [validity bitmap: trailing when nullable != 0]
pub const Vector = extern struct {
    header: ObjectHeader,
    encoding: VectorEncoding,
    data_type: DataType,
    nullable: u8 = 0,
    padding: u8 = 0,
    len: u32,
    null_count: u32 = 0,
    extra: extern union {
        constant: Value,
        /// A flat string vector's out-of-line byte buffer: its capacity, and how much of it
        /// writes have claimed so far (the next out-of-line string lands at `string_buffer_used`).
        flat: extern struct { string_buffer_len: u32, string_buffer_used: u32 = 0 },
        borrowed: *ObjectHeader, // owner of the out-of-line bytes (.borrowed encoding)
    },

    pub fn dataPtr(self: *Vector, comptime T: type) [*]T {
        const self_ptr = @as([*]u8, @ptrCast(self));
        const data_start = self_ptr + @sizeOf(Vector);
        return @as([*]T, @ptrCast(@alignCast(data_start)));
    }

    pub fn stringBufferPtr(self: *Vector) [*]u8 {
        const self_ptr = @as([*]u8, @ptrCast(self));
        const offset = @sizeOf(Vector) + @as(usize, self.len) * @sizeOf(StringView);
        return @as([*]u8, @ptrCast(@alignCast(self_ptr + offset)));
    }

    pub fn validityWordCount(len: u32) usize {
        return (@as(usize, len) + 63) / 64;
    }

    pub fn validityByteLen(len: u32) usize {
        return validityWordCount(len) * @sizeOf(u64);
    }

    fn allocationSize(payload_len: usize, nullable: bool, len: u32) usize {
        const payload_end = @sizeOf(Vector) + payload_len;
        if (!nullable) return payload_end;
        return std.mem.alignForward(usize, payload_end, 8) + validityByteLen(len);
    }

    pub fn validityOffset(self: *const Vector) usize {
        return std.mem.alignForward(usize, @sizeOf(Vector) + self.payloadByteLen(), 8);
    }

    fn payloadByteLen(self: *const Vector) usize {
        return switch (self.encoding) {
            .flat => blk: {
                if (self.data_type == .boolean) break :blk validityByteLen(self.len);
                const element_size: usize = switch (self.data_type) {
                    .int64, .decimal, .variant => @sizeOf(u64),
                    .float64 => @sizeOf(f64),
                    .string => @sizeOf(StringView),
                    .record => @sizeOf(*Record),
                    .boolean => unreachable,
                };
                var size = @as(usize, self.len) * element_size;
                if (self.data_type == .string) size += self.extra.flat.string_buffer_len;
                break :blk size;
            },
            .constant => 0,
            .borrowed => @as(usize, self.len) * @sizeOf(StringView),
        };
    }

    pub fn validityPtr(self: *Vector) [*]u64 {
        std.debug.assert(self.nullable != 0);
        const self_ptr = @as([*]u8, @ptrCast(self));
        const offset = self.validityOffset();
        return @as([*]u64, @ptrCast(@alignCast(self_ptr + offset)));
    }

    pub fn isNull(self: *Vector, i: usize) bool {
        if (self.nullable == 0) return false;
        const word = self.validityPtr()[i / 64];
        return ((word >> @as(u6, @intCast(i % 64))) & 1) == 0;
    }

    pub fn setNull(self: *Vector, i: usize) void {
        std.debug.assert(self.nullable != 0);
        const words = self.validityPtr();
        const word_idx = i / 64;
        const mask = @as(u64, 1) << @as(u6, @intCast(i % 64));
        if ((words[word_idx] & mask) != 0) {
            words[word_idx] &= ~mask;
            self.null_count += 1;
        }
    }

    pub fn setValid(self: *Vector, i: usize) void {
        if (self.nullable == 0) return;
        const words = self.validityPtr();
        const word_idx = i / 64;
        const mask = @as(u64, 1) << @as(u6, @intCast(i % 64));
        if ((words[word_idx] & mask) == 0) {
            words[word_idx] |= mask;
            self.null_count -= 1;
        }
    }

    fn initValidityAllValid(self: *Vector) void {
        if (self.nullable == 0) return;
        const words = self.validityPtr()[0..validityWordCount(self.len)];
        @memset(words, ~@as(u64, 0));
        const rem = self.len % 64;
        if (rem != 0 and words.len != 0) {
            words[words.len - 1] = (@as(u64, 1) << @as(u6, @intCast(rem))) - 1;
        }
        self.null_count = 0;
    }

    /// The base buffer a flat string vector's StringViews resolve their out-of-line bytes against:
    /// this vector's own trailing buffer when .flat, the shared owner's bytes when .borrowed. The
    /// single place the borrowed indirection is decoded, so every reader routes through it.
    pub fn stringBase(self: *Vector) [*]const u8 {
        return switch (self.encoding) {
            .flat => self.stringBufferPtr(),
            .borrowed => backingBytes(self.extra.borrowed),
            .constant => unreachable, // resolved at its own call sites
        };
    }

    pub fn totalAllocationSize(self: *const Vector) usize {
        if (self.nullable == 0) return @sizeOf(Vector) + self.payloadByteLen();
        return self.validityOffset() + validityByteLen(self.len);
    }

    pub fn initFlat(allocator: std.mem.Allocator, data_type: DataType, len: u32) !*Vector {
        return initFlatMaybeNullable(allocator, data_type, len, false);
    }

    pub fn initFlatNullable(allocator: std.mem.Allocator, data_type: DataType, len: u32) !*Vector {
        return initFlatMaybeNullable(allocator, data_type, len, true);
    }

    /// A nullable flat vector of `len` nulls.
    pub fn initAllNull(allocator: std.mem.Allocator, data_type: DataType, len: u32) !*Vector {
        const self = try initFlatMaybeNullable(allocator, data_type, len, true);
        @memset(self.validityPtr()[0..validityWordCount(len)], 0);
        self.null_count = len;
        return self;
    }

    fn initFlatMaybeNullable(allocator: std.mem.Allocator, data_type: DataType, len: u32, nullable: bool) !*Vector {
        const payload_len: usize = switch (data_type) {
            .boolean => validityByteLen(len),
            .string => @as(usize, len) * @sizeOf(StringView),
            .int64, .decimal, .variant => @as(usize, len) * @sizeOf(u64),
            .float64 => @as(usize, len) * @sizeOf(f64),
            .record => @as(usize, len) * @sizeOf(*Record),
        };
        const total_size = allocationSize(payload_len, nullable, len);
        const bytes = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(8), total_size);
        const self = @as(*Vector, @ptrCast(@alignCast(bytes.ptr)));
        self.* = .{
            .header = .{ .type_tag = .vector, .owner = ownerFor(allocator) },
            .encoding = .flat,
            .data_type = data_type,
            .nullable = @intFromBool(nullable),
            .len = len,
            .null_count = 0,
            .extra = .{ .flat = .{ .string_buffer_len = 0 } },
        };
        @memset(bytes[@sizeOf(Vector) .. @sizeOf(Vector) + payload_len], 0);
        self.initValidityAllValid();
        return self;
    }

    /// Relocates a flat string vector into an allocation whose string buffer fits at least
    /// `needed` more bytes. The vector must be exclusively owned (freshly built, refcount 1):
    /// the old allocation is freed, and every out-of-line view survives because views hold
    /// offsets into the buffer, not pointers.
    pub fn growStringBuffer(self: *Vector, allocator: std.mem.Allocator, needed: usize) !*Vector {
        std.debug.assert(self.encoding == .flat and self.data_type == .string);
        const old_cap: usize = self.extra.flat.string_buffer_len;
        // Checked arithmetic: a release build wraps silently, and a wrapped capacity would
        // double from zero forever instead of failing.
        const wanted = std.math.add(usize, old_cap, needed) catch return error.OutOfMemory;
        var new_cap: usize = @max(64, std.math.mul(usize, old_cap, 2) catch return error.OutOfMemory);
        while (new_cap < wanted) new_cap = std.math.mul(usize, new_cap, 2) catch return error.OutOfMemory;
        if (new_cap > std.math.maxInt(u32)) return error.OutOfMemory;
        const nullable = self.nullable != 0;
        const payload = @as(usize, self.len) * @sizeOf(StringView) + new_cap;
        const total = allocationSize(payload, nullable, self.len);
        const bytes = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(8), total);
        const out = @as(*Vector, @ptrCast(@alignCast(bytes.ptr)));
        const head_len = @sizeOf(Vector) + @as(usize, self.len) * @sizeOf(StringView);
        @memcpy(bytes[0..head_len], @as([*]const u8, @ptrCast(self))[0..head_len]);
        out.extra.flat.string_buffer_len = @intCast(new_cap);
        @memcpy(out.stringBufferPtr()[0..old_cap], self.stringBufferPtr()[0..old_cap]);
        if (nullable) {
            const words = validityWordCount(self.len);
            @memcpy(out.validityPtr()[0..words], self.validityPtr()[0..words]);
        }
        release(self, allocator);
        return out;
    }

    pub fn initFlatString(allocator: std.mem.Allocator, strings: []const []const u8) !*Vector {
        const len = std.math.cast(u32, strings.len) orelse return error.OutOfMemory;
        var total_chars_len: u32 = 0;
        for (strings) |s| {
            if (s.len > 12) {
                const add = std.math.cast(u32, s.len) orelse return error.OutOfMemory;
                total_chars_len = std.math.add(u32, total_chars_len, add) catch return error.OutOfMemory;
            }
        }

        const total_size = @sizeOf(Vector) + @as(usize, len) * @sizeOf(StringView) + total_chars_len;
        const bytes = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(8), total_size);
        errdefer allocator.free(bytes);

        const self = @as(*Vector, @ptrCast(@alignCast(bytes.ptr)));
        self.* = .{
            .header = .{ .type_tag = .vector, .owner = ownerFor(allocator) },
            .encoding = .flat,
            .data_type = .string,
            .nullable = 0,
            .len = len,
            .null_count = 0,
            .extra = .{
                .flat = .{
                    .string_buffer_len = total_chars_len,
                    .string_buffer_used = total_chars_len,
                },
            },
        };

        const views = self.dataPtr(StringView);
        const backing_buf = self.stringBufferPtr();
        var current_offset: u32 = 0;

        for (strings, 0..) |s, i| {
            if (s.len <= 12) {
                views[i] = StringView.initInline(s);
            } else {
                @memcpy(backing_buf[current_offset .. current_offset + s.len], s);
                views[i] = StringView.initOutOfLine(s, current_offset);
                current_offset += @as(u32, @intCast(s.len));
            }
        }

        return self;
    }

    pub fn initFlatStringNullable(allocator: std.mem.Allocator, strings: []const ?[]const u8) !*Vector {
        const len = std.math.cast(u32, strings.len) orelse return error.OutOfMemory;
        var total_chars_len: u32 = 0;
        for (strings) |maybe_s| {
            if (maybe_s) |s| {
                if (s.len > 12) {
                    const add = std.math.cast(u32, s.len) orelse return error.OutOfMemory;
                    total_chars_len = std.math.add(u32, total_chars_len, add) catch return error.OutOfMemory;
                }
            }
        }

        const total_size = allocationSize(@as(usize, len) * @sizeOf(StringView) + total_chars_len, true, len);
        const bytes = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(8), total_size);
        errdefer allocator.free(bytes);

        const self = @as(*Vector, @ptrCast(@alignCast(bytes.ptr)));
        self.* = .{
            .header = .{ .type_tag = .vector, .owner = ownerFor(allocator) },
            .encoding = .flat,
            .data_type = .string,
            .nullable = 1,
            .len = len,
            .null_count = 0,
            .extra = .{
                .flat = .{
                    .string_buffer_len = total_chars_len,
                    .string_buffer_used = total_chars_len,
                },
            },
        };
        self.initValidityAllValid();

        const views = self.dataPtr(StringView);
        const backing_buf = self.stringBufferPtr();
        var current_offset: u32 = 0;

        for (strings, 0..) |maybe_s, i| {
            const s = maybe_s orelse {
                views[i] = std.mem.zeroes(StringView);
                self.setNull(i);
                continue;
            };
            if (s.len <= 12) {
                views[i] = StringView.initInline(s);
            } else {
                @memcpy(backing_buf[current_offset .. current_offset + s.len], s);
                views[i] = StringView.initOutOfLine(s, current_offset);
                current_offset += @as(u32, @intCast(s.len));
            }
        }

        return self;
    }

    pub fn initConstant(allocator: std.mem.Allocator, data_type: DataType, len: u32, value: Value) !*Vector {
        const total_size = @sizeOf(Vector);
        const bytes = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(8), total_size);
        const self = @as(*Vector, @ptrCast(@alignCast(bytes.ptr)));
        self.* = .{
            .header = .{ .type_tag = .vector, .owner = ownerFor(allocator) },
            .encoding = .constant,
            .data_type = data_type,
            .nullable = 0,
            .len = len,
            .null_count = 0,
            .extra = .{
                .constant = value,
            },
        };
        if (data_type == .string or data_type == .record or data_type == .variant) retainFor(allocator, value.asObject());
        return self;
    }

    /// A flat string vector whose out-of-line bytes live in owner (refcounted, kept alive here).
    /// The views must already carry offsets into backingBytes(owner); inline views (<=12 B) need
    /// no owner bytes. The zero-copy substring result of split and similar.
    pub fn initBorrowedString(allocator: std.mem.Allocator, views: []const StringView, owner: *ObjectHeader) !*Vector {
        const len = std.math.cast(u32, views.len) orelse return error.OutOfMemory;
        const total_size = @sizeOf(Vector) + @as(usize, len) * @sizeOf(StringView);
        const bytes = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(8), total_size);
        errdefer allocator.free(bytes);

        const self = @as(*Vector, @ptrCast(@alignCast(bytes.ptr)));
        self.* = .{
            .header = .{ .type_tag = .vector, .owner = ownerFor(allocator) },
            .encoding = .borrowed,
            .data_type = .string,
            .nullable = 0,
            .len = len,
            .null_count = 0,
            .extra = .{ .borrowed = owner },
        };
        retainFor(allocator, owner);
        @memcpy(self.dataPtr(StringView)[0..len], views[0..len]);
        return self;
    }

    pub fn deinit(self: *Vector, allocator: std.mem.Allocator) void {
        if (self.encoding == .borrowed) {
            release(self.extra.borrowed, allocator);
        } else if (self.encoding == .flat and self.data_type == .record) {
            const dest = self.dataPtr(*Record);
            for (dest[0..self.len]) |rec| {
                if (@intFromPtr(rec) != 0) {
                    release(rec, allocator);
                }
            }
        } else if (self.encoding == .flat and self.data_type == .variant) {
            for (self.dataPtr(u64)[0..self.len]) |bits| {
                if (bits != 0) release(ptrFromInt(*anyopaque, bits), allocator);
            }
        } else if (self.encoding == .constant and
            (self.data_type == .string or self.data_type == .record or self.data_type == .variant))
        {
            release(self.extra.constant.asObject(), allocator);
        }
        const size = self.totalAllocationSize();
        const ptr = @as([*]align(8) u8, @ptrCast(@alignCast(self)));
        allocator.free(ptr[0..size]);
    }
};

/// The out-of-line byte buffer of an object that can back StringViews: a StringObject's payload
/// or a flat string Vector's trailing buffer. The owner of a .borrowed string vector.
pub fn backingBytes(owner: *ObjectHeader) [*]const u8 {
    return switch (owner.type_tag) {
        .string => @as(*StringObject, @ptrCast(@alignCast(owner))).bytesPtr(),
        .vector => @as(*Vector, @ptrCast(@alignCast(owner))).stringBufferPtr(),
        else => unreachable,
    };
}

/// Resolves a string vector element through every encoding. Callers still handle nullability
/// before reaching here; this function only decodes the storage shape.
pub fn vectorStringSlice(vec: *Vector, index: usize) []const u8 {
    std.debug.assert(vec.data_type == .string);
    return switch (vec.encoding) {
        .flat, .borrowed => vec.dataPtr(StringView)[index].asSlice(vec.stringBase()),
        .constant => blk: {
            const str: *StringObject = @ptrCast(@alignCast(vec.extra.constant.asObject()));
            break :blk str.asSlice();
        },
    };
}

/// A StringView over a substring of a backing buffer at absolute offset: inline (a small copy)
/// when <=12 B, else a zero-copy view into the owner's bytes.
fn substringView(piece: []const u8, offset: usize) StringView {
    if (piece.len <= 12) return StringView.initInline(piece);
    return StringView.initOutOfLine(piece, @intCast(offset));
}

/// A substring range of a backing buffer, by absolute byte offset and length. The text bridges
/// (split/lines/words/chars) each scan the source into pieces, then hand them to
/// borrowedFromPieces for the shared zero-copy build.
pub const Piece = struct { offset: u32, len: u32 };

/// Builds a .borrowed string vector over pieces of src, sharing src's bytes: zero-copy for
/// the pieces longer than 12 B, no buffer copy at all. The result keeps src alive via the borrow.
pub fn borrowedFromPieces(allocator: std.mem.Allocator, src: *StringObject, pieces: []const Piece) !*Vector {
    const bytes = src.asSlice();
    var views: std.ArrayList(StringView) = .empty;
    defer views.deinit(allocator);
    for (pieces) |piece| {
        try views.append(allocator, substringView(bytes[piece.offset..][0..piece.len], piece.offset));
    }
    return Vector.initBorrowedString(allocator, views.items, &src.header);
}

/// Splits src on every occurrence of sep. Empty sep yields the whole string as one element;
/// consecutive/trailing separators yield empty pieces (Go/Python explicit-separator semantics).
pub fn splitString(allocator: std.mem.Allocator, src: *StringObject, sep: []const u8) !*Vector {
    const bytes = src.asSlice();
    var pieces: std.ArrayList(Piece) = .empty;
    defer pieces.deinit(allocator);
    if (sep.len == 0) {
        try pieces.append(allocator, .{ .offset = 0, .len = @intCast(bytes.len) });
    } else {
        var start: usize = 0;
        while (std.mem.findPos(u8, bytes, start, sep)) |pos| {
            try pieces.append(allocator, .{ .offset = @intCast(start), .len = @intCast(pos - start) });
            start = pos + sep.len;
        }
        try pieces.append(allocator, .{ .offset = @intCast(start), .len = @intCast(bytes.len - start) });
    }
    return borrowedFromPieces(allocator, src, pieces.items);
}

/// Splits src into lines on \n, stripping a trailing \r from each (so CRLF text splits
/// cleanly) and dropping the empty final piece a trailing newline would produce. Interior blank
/// lines are kept.
pub fn lineString(allocator: std.mem.Allocator, src: *StringObject) !*Vector {
    const bytes = src.asSlice();
    var pieces: std.ArrayList(Piece) = .empty;
    defer pieces.deinit(allocator);
    var start: usize = 0;
    while (start <= bytes.len) {
        const nl = std.mem.findScalarPos(u8, bytes, start, '\n') orelse {
            if (start < bytes.len) try pieces.append(allocator, .{ .offset = @intCast(start), .len = @intCast(bytes.len - start) });
            break;
        };
        var end = nl;
        if (end > start and bytes[end - 1] == '\r') end -= 1;
        try pieces.append(allocator, .{ .offset = @intCast(start), .len = @intCast(end - start) });
        start = nl + 1;
    }
    return borrowedFromPieces(allocator, src, pieces.items);
}

/// Splits src into words: maximal runs of non-whitespace, with no empty pieces. Whitespace is
/// space, tab, carriage return, and newline.
pub fn wordString(allocator: std.mem.Allocator, src: *StringObject) !*Vector {
    const bytes = src.asSlice();
    var pieces: std.ArrayList(Piece) = .empty;
    defer pieces.deinit(allocator);
    var i: usize = 0;
    while (i < bytes.len) {
        while (i < bytes.len and isSpace(bytes[i])) i += 1;
        const start = i;
        while (i < bytes.len and !isSpace(bytes[i])) i += 1;
        if (i > start) try pieces.append(allocator, .{ .offset = @intCast(start), .len = @intCast(i - start) });
    }
    return borrowedFromPieces(allocator, src, pieces.items);
}

/// Splits src into its UTF-8 codepoints, one piece per character. A malformed lead byte falls
/// back to a single-byte piece so the scan always advances.
pub fn charString(allocator: std.mem.Allocator, src: *StringObject) !*Vector {
    const bytes = src.asSlice();
    var pieces: std.ArrayList(Piece) = .empty;
    defer pieces.deinit(allocator);
    var i: usize = 0;
    while (i < bytes.len) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
        const len = if (i + n <= bytes.len) n else 1;
        try pieces.append(allocator, .{ .offset = @intCast(i), .len = len });
        i += len;
    }
    return borrowedFromPieces(allocator, src, pieces.items);
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

/// Concatenates the strings of col (a [string] value) with sep between them: the inverse of
/// split. Reads each element through the same encoding-aware path the string kernels use, so any
/// column layout (flat, borrowed, constant, dictionary, multi-slice) joins correctly.
pub fn joinStrings(allocator: std.mem.Allocator, col: *Column, sep: []const u8) !*StringObject {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var cursor = SeqCursor.init(col);
    var first = true;
    while (cursor.next()) |ref| {
        if (!first) try buf.appendSlice(allocator, sep);
        first = false;
        try buf.appendSlice(allocator, ref.string());
    }
    return StringObject.init(allocator, buf.items);
}

/// Maximum chunk length for geometric chunk compaction during `concatColumns`. Keeping
/// adjacent small chunks merged in a binary-carry schedule bounds `chunks_len` to
/// O(log(compact_chunk_limit) + n / compact_chunk_limit) and total element copies to O(n),
/// so repeated prepends (`concat [x] acc`) and appends (`concat acc [x]`) stay linear.
const compact_chunk_limit: u32 = 4096;

/// Writes a string slice into a flat string vector cell, growing the trailing buffer if needed.
pub fn writeVectorString(
    allocator: std.mem.Allocator,
    vec_ref: **Vector,
    index: usize,
    slice: []const u8,
) std.mem.Allocator.Error!void {
    var vec = vec_ref.*;
    if (slice.len <= 12) {
        vec.dataPtr(StringView)[index] = StringView.initInline(slice);
        return;
    }
    const add_len = std.math.cast(u32, slice.len) orelse return error.OutOfMemory;
    const offset = vec.extra.flat.string_buffer_used;
    const end = std.math.add(u32, offset, add_len) catch return error.OutOfMemory;
    if (end > vec.extra.flat.string_buffer_len) {
        vec = try vec.growStringBuffer(allocator, slice.len);
        vec_ref.* = vec;
    }
    const backing = vec.stringBufferPtr();
    @memcpy(backing[offset..end], slice);
    vec.dataPtr(StringView)[index] = StringView.initOutOfLine(slice, offset);
    vec.extra.flat.string_buffer_used = end;
}

/// Copies one element from `src[src_idx]` into a freshly allocated flat `dst_ref` at `dst_idx`,
/// streaming strings directly into `dst_ref`'s buffer without allocating an intermediate
/// `StringObject`.
pub fn copyVectorElement(
    allocator: std.mem.Allocator,
    dst_ref: **Vector,
    dst_idx: usize,
    src: *Vector,
    src_idx: usize,
) std.mem.Allocator.Error!void {
    if (src.nullable != 0 and src.isNull(src_idx)) {
        dst_ref.*.setNull(dst_idx);
        return;
    }
    dst_ref.*.setValid(dst_idx);
    const dst = dst_ref.*;
    switch (src.data_type) {
        .int64, .decimal => dst.dataPtr(i64)[dst_idx] = (VectorAccessor(i64){ .vector = src }).get(src_idx),
        .float64 => dst.dataPtr(f64)[dst_idx] = (VectorAccessor(f64){ .vector = src }).get(src_idx),
        .boolean => {
            const word_idx = dst_idx / 64;
            const bit_idx = @as(u6, @intCast(dst_idx % 64));
            const words = dst.dataPtr(u64);
            if ((VectorAccessor(bool){ .vector = src }).get(src_idx)) {
                words[word_idx] |= (@as(u64, 1) << bit_idx);
            } else {
                words[word_idx] &= ~(@as(u64, 1) << bit_idx);
            }
        },
        .string => try writeVectorString(allocator, dst_ref, dst_idx, vectorStringSlice(src, src_idx)),
        .record => {
            const rec = (VectorAccessor(*Record){ .vector = src }).get(src_idx);
            if (@intFromPtr(rec) != 0) retainFor(allocator, rec);
            dst.dataPtr(*Record)[dst_idx] = rec;
        },
        .variant => {
            const bits = (VectorAccessor(u64){ .vector = src }).get(src_idx);
            if (isHeapBits(bits)) retainFor(allocator, ptrFromInt(*anyopaque, bits));
            dst.dataPtr(u64)[dst_idx] = bits;
        },
    }
}

/// Copies a non-empty slice of `Chunk` segments into one fresh flat `Vector`.
/// Caller owns the returned `Vector` ref.
pub fn densifyChunks(
    allocator: std.mem.Allocator,
    data_type: DataType,
    force_nullable: bool,
    segments: []const Chunk,
) !*Vector {
    var total: u32 = 0;
    var nullable = force_nullable;
    for (segments) |seg| {
        total = std.math.add(u32, total, seg.len) catch return error.OutOfMemory;
        if (seg.vec.nullable != 0) nullable = true;
    }
    var out = if (nullable)
        try Vector.initFlatNullable(allocator, data_type, total)
    else
        try Vector.initFlat(allocator, data_type, total);
    errdefer release(out, allocator);
    var pos: usize = 0;
    for (segments) |seg| {
        var i: usize = 0;
        while (i < seg.len) : (i += 1) {
            try copyVectorElement(allocator, &out, pos, seg.vec, seg.offset + i);
            pos += 1;
        }
    }
    return out;
}

/// Concatenates two list columns into one. Large chunks are reused zero-copy; small leading or
/// trailing runs compact via binary-carry merging up to `compact_chunk_limit` so repeated
/// single-element prepends/appends run in amortized linear time with bounded chunk counts.
/// Element types match by construction (the seq typing unifies them); an empty operand does not
/// dictate the result's data_type.
pub fn concatColumns(allocator: std.mem.Allocator, a: *Column, b: *Column) !*Column {
    const force_nullable = a.isNullable() or b.isNullable();
    if (a.len == 0) {
        if (b.isNullable() == force_nullable) {
            retainFor(allocator, b);
            return b;
        }
        return Column.initWithNullability(allocator, b.data_type, force_nullable, b.chunks());
    }
    if (b.len == 0) {
        if (a.isNullable() == force_nullable) {
            retainFor(allocator, a);
            return a;
        }
        return Column.initWithNullability(allocator, a.data_type, force_nullable, a.chunks());
    }

    var chunks_list: std.ArrayList(Chunk) = .empty;
    defer chunks_list.deinit(allocator);
    try chunks_list.ensureTotalCapacity(allocator, @as(usize, a.chunks_len) + @as(usize, b.chunks_len));
    for (a.chunks()) |c| {
        if (c.len > 0) chunks_list.appendAssumeCapacity(c);
    }
    for (b.chunks()) |c| {
        if (c.len > 0) chunks_list.appendAssumeCapacity(c);
    }
    const data_type = a.data_type;

    var fresh_vecs: std.ArrayList(*Vector) = .empty;
    defer {
        for (fresh_vecs.items) |v| release(v, allocator);
        fresh_vecs.deinit(allocator);
    }

    // Front binary-carry compaction (accelerates repeated prepends `concat [x] acc`).
    if (chunks_list.items.len >= 2 and chunks_list.items[0].len < compact_chunk_limit and chunks_list.items[0].len >= chunks_list.items[1].len) {
        var run_len: u32 = chunks_list.items[0].len;
        var run_end: usize = 1;
        while (run_end < chunks_list.items.len and run_len < compact_chunk_limit and run_len >= chunks_list.items[run_end].len) {
            const next_len = std.math.add(u32, run_len, chunks_list.items[run_end].len) catch break;
            run_len = next_len;
            run_end += 1;
        }
        if (run_end >= 2) {
            const merged = try densifyChunks(allocator, data_type, false, chunks_list.items[0..run_end]);
            try fresh_vecs.append(allocator, merged);
            chunks_list.items[0] = .{ .vec = merged, .offset = 0, .len = merged.len };
            const tail_len = chunks_list.items.len - run_end;
            if (tail_len > 0) {
                std.mem.copyForwards(Chunk, chunks_list.items[1 .. 1 + tail_len], chunks_list.items[run_end..]);
            }
            chunks_list.items.len = 1 + tail_len;
        }
    }

    // Back binary-carry compaction (accelerates repeated appends `concat acc [x]`).
    if (chunks_list.items.len >= 2) {
        const last = chunks_list.items.len - 1;
        if (chunks_list.items[last].len < compact_chunk_limit and chunks_list.items[last].len >= chunks_list.items[last - 1].len) {
            var run_len: u32 = chunks_list.items[last].len;
            var run_start: usize = last;
            while (run_start > 0 and run_len < compact_chunk_limit and run_len >= chunks_list.items[run_start - 1].len) {
                const next_len = std.math.add(u32, run_len, chunks_list.items[run_start - 1].len) catch break;
                run_len = next_len;
                run_start -= 1;
            }
            if (chunks_list.items.len - run_start >= 2) {
                const merged = try densifyChunks(allocator, data_type, false, chunks_list.items[run_start..]);
                try fresh_vecs.append(allocator, merged);
                chunks_list.items[run_start] = .{ .vec = merged, .offset = 0, .len = merged.len };
                chunks_list.items.len = run_start + 1;
            }
        }
    }

    return Column.initWithNullability(allocator, data_type, force_nullable, chunks_list.items);
}

/// One contiguous slice of a backing `Vector`, stored inline by value inside a `Column`.
pub const Chunk = extern struct {
    vec: *Vector,
    offset: u32,
    len: u32,
};

// An unnamed chunked sequence: the runtime representation of a semantic list and of one table
// column (the table's schema owns field names). Vector chunks are an implementation detail.
// Layout: [header (8B)] [data_type (1B)] [nullable (1B)] [pad (2B)] [chunks_len (4B)] [len (4B)] [pad (4B)]
//         [chunks: [chunks_len]Chunk (trailing)]
pub const Column = extern struct {
    header: ObjectHeader,
    data_type: DataType,
    nullable: u8 = 0,
    _pad0: [2]u8 = @splat(0),
    chunks_len: u32,
    len: u32,
    padding: u32 = 0, // Align sizeof(Column) to a multiple of 8 (24 bytes)

    pub inline fn isNullable(self: *const Column) bool {
        return self.nullable != 0;
    }

    pub fn chunks(self: *const Column) []const Chunk {
        const self_ptr = @as([*]const u8, @ptrCast(self));
        const ptr = @as([*]const Chunk, @ptrCast(@alignCast(self_ptr + @sizeOf(Column))));
        return ptr[0..self.chunks_len];
    }

    pub fn chunksMut(self: *Column) []Chunk {
        const self_ptr = @as([*]u8, @ptrCast(self));
        const ptr = @as([*]Chunk, @ptrCast(@alignCast(self_ptr + @sizeOf(Column))));
        return ptr[0..self.chunks_len];
    }

    pub fn init(allocator: std.mem.Allocator, data_type: DataType, chunk_slice: []const Chunk) !*Column {
        return initWithNullability(allocator, data_type, false, chunk_slice);
    }

    pub fn initWithNullability(
        allocator: std.mem.Allocator,
        data_type: DataType,
        force_nullable: bool,
        chunk_slice: []const Chunk,
    ) !*Column {
        const chunks_len = std.math.cast(u32, chunk_slice.len) orelse return error.OutOfMemory;
        var len: u32 = 0;
        var nullable = force_nullable;
        for (chunk_slice) |chunk| {
            len = std.math.add(u32, len, chunk.len) catch return error.OutOfMemory;
            if (chunk.vec.nullable != 0) nullable = true;
        }

        const total_size = @sizeOf(Column) + @as(usize, chunks_len) * @sizeOf(Chunk);
        const bytes = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(8), total_size);
        errdefer allocator.free(bytes);

        const self = @as(*Column, @ptrCast(@alignCast(bytes.ptr)));
        self.* = .{
            .header = .{ .type_tag = .column, .owner = ownerFor(allocator) },
            .data_type = data_type,
            .nullable = @intFromBool(nullable),
            .chunks_len = chunks_len,
            .len = len,
            .padding = 0,
        };

        for (chunk_slice) |chunk| {
            retainFor(allocator, chunk.vec);
        }
        @memcpy(self.chunksMut(), chunk_slice[0..chunks_len]);

        return self;
    }

    /// Wraps a whole vector as a single-chunk sequence, consuming the caller's reference.
    pub fn fromVector(allocator: std.mem.Allocator, vec: *Vector) !*Column {
        defer release(vec, allocator);
        return init(allocator, vec.data_type, &.{.{ .vec = vec, .offset = 0, .len = vec.len }});
    }

    pub fn deinit(self: *Column, allocator: std.mem.Allocator) void {
        for (self.chunks()) |chunk| {
            release(chunk.vec, allocator);
        }

        const total_size = @sizeOf(Column) + @as(usize, self.chunks_len) * @sizeOf(Chunk);
        const ptr = @as([*]align(8) u8, @ptrCast(@alignCast(self)));
        allocator.free(ptr[0..total_size]);
    }
};

pub const SeqRef = struct {
    vec: *Vector,
    idx: usize,

    pub inline fn isNull(self: SeqRef) bool {
        return self.vec.isNull(self.idx);
    }

    pub inline fn get(self: SeqRef, comptime T: type) T {
        return (VectorAccessor(T){ .vector = self.vec }).get(self.idx);
    }

    pub inline fn string(self: SeqRef) []const u8 {
        return vectorStringSlice(self.vec, self.idx);
    }
};

/// Unified read cursor over any columnar sequence (`Vector` or `Column`).
/// Walks chunk boundaries once in O(1) amortized time per element, replacing repeated
/// `seqResolve(seq, i)` scans and per-type switches.
pub const SeqCursor = struct {
    data_type: DataType,
    nullable: bool,
    total_len: usize,
    storage: union(enum) {
        vector: *Vector,
        column: []const Chunk,
    },
    chunk_idx: usize = 0,
    in_chunk: usize = 0,
    index: usize = 0,

    pub fn init(obj_ptr: *anyopaque) SeqCursor {
        const header = @as(*ObjectHeader, @ptrCast(@alignCast(obj_ptr)));
        return switch (header.type_tag) {
            .vector => blk: {
                const v = @as(*Vector, @ptrCast(@alignCast(header)));
                break :blk .{
                    .data_type = v.data_type,
                    .nullable = v.nullable != 0,
                    .total_len = v.len,
                    .storage = .{ .vector = v },
                };
            },
            .column => blk: {
                const c = @as(*Column, @ptrCast(@alignCast(header)));
                break :blk .{
                    .data_type = c.data_type,
                    .nullable = c.isNullable(),
                    .total_len = c.len,
                    .storage = .{ .column = c.chunks() },
                };
            },
            else => unreachable,
        };
    }

    pub inline fn len(self: *const SeqCursor) usize {
        return self.total_len;
    }

    pub inline fn next(self: *SeqCursor) ?SeqRef {
        if (self.index >= self.total_len) return null;
        switch (self.storage) {
            .vector => |v| {
                const ref: SeqRef = .{ .vec = v, .idx = self.index };
                self.index += 1;
                return ref;
            },
            .column => |col_chunks| {
                while (self.chunk_idx < col_chunks.len and self.in_chunk >= col_chunks[self.chunk_idx].len) {
                    self.chunk_idx += 1;
                    self.in_chunk = 0;
                }
                const chunk = col_chunks[self.chunk_idx];
                const ref: SeqRef = .{ .vec = chunk.vec, .idx = chunk.offset + self.in_chunk };
                self.in_chunk += 1;
                self.index += 1;
                return ref;
            },
        }
    }
};

pub fn seqInfo(obj_ptr: *anyopaque) struct { data_type: DataType, len: usize, nullable: bool } {
    const header = @as(*ObjectHeader, @ptrCast(@alignCast(obj_ptr)));
    switch (header.type_tag) {
        .vector => {
            const v = @as(*Vector, @ptrCast(@alignCast(header)));
            return .{ .data_type = v.data_type, .len = v.len, .nullable = v.nullable != 0 };
        },
        .column => {
            const c = @as(*Column, @ptrCast(@alignCast(header)));
            return .{ .data_type = c.data_type, .len = c.len, .nullable = c.isNullable() };
        },
        else => unreachable,
    }
}

pub fn seqIsNullable(obj_ptr: *anyopaque) bool {
    const header = @as(*ObjectHeader, @ptrCast(@alignCast(obj_ptr)));
    return switch (header.type_tag) {
        .vector => @as(*Vector, @ptrCast(@alignCast(header))).nullable != 0,
        .column => @as(*Column, @ptrCast(@alignCast(header))).isNullable(),
        else => false,
    };
}

pub fn seqResolve(obj_ptr: *anyopaque, i: usize) SeqRef {
    const header = @as(*ObjectHeader, @ptrCast(@alignCast(obj_ptr)));
    switch (header.type_tag) {
        .vector => return .{ .vec = @as(*Vector, @ptrCast(@alignCast(header))), .idx = i },
        .column => {
            const c = @as(*Column, @ptrCast(@alignCast(header)));
            var remaining = i;
            for (c.chunks()) |chunk| {
                if (remaining < chunk.len) {
                    return .{ .vec = chunk.vec, .idx = chunk.offset + remaining };
                }
                remaining -= chunk.len;
            }
            unreachable;
        },
        else => unreachable,
    }
}

pub fn seqElement(comptime T: type, ref: SeqRef) T {
    return ref.get(T);
}

pub fn seqString(ref: SeqRef) []const u8 {
    return ref.string();
}

// Data Accessors
pub fn VectorAccessor(comptime T: type) type {
    return struct {
        vector: *Vector,

        pub inline fn get(self: @This(), i: usize) T {
            switch (self.vector.encoding) {
                // .borrowed lays its StringViews out exactly like .flat; only the out-of-line
                // bytes live elsewhere (resolved by the caller via stringBase).
                .flat, .borrowed => {
                    switch (T) {
                        i64 => return self.vector.dataPtr(i64)[i],
                        f64 => return self.vector.dataPtr(f64)[i],
                        bool => {
                            const word_idx = i / 64;
                            const bit_idx = i % 64;
                            const word = self.vector.dataPtr(u64)[word_idx];
                            return ((word >> @as(u6, @intCast(bit_idx))) & 1) != 0;
                        },
                        StringView => return self.vector.dataPtr(StringView)[i],
                        *Record => return self.vector.dataPtr(*Record)[i],
                        u64 => return self.vector.dataPtr(u64)[i],
                        else => @compileError("Unsupported accessor type"),
                    }
                },
                .constant => {
                    switch (T) {
                        i64 => return self.vector.extra.constant.asInt(),
                        f64 => return self.vector.extra.constant.asFloat(),
                        bool => return self.vector.extra.constant.asBool(),
                        *Record => return @as(*Record, @ptrCast(@alignCast(self.vector.extra.constant.asObject()))),
                        u64 => return self.vector.extra.constant.bits,
                        StringView => @compileError("Constant strings not supported in generic accessor"),
                        else => @compileError("Unsupported accessor type"),
                    }
                },
            }
        }
    };
}

pub fn InputAccessor(comptime T: type) type {
    return union(enum) {
        vector: VectorAccessor(T),
        scalar: T,

        pub inline fn get(self: @This(), i: usize) T {
            switch (self) {
                .vector => |v| return v.get(i),
                .scalar => |s| return s,
            }
        }
    };
}

/// Whole-column aggregate reducers. `count` counts rows; the others fold over elements.
pub const Reducer = enum(u8) {
    count,
    count_distinct,
    sum,
    min,
    max,
    avg,
    product,
    all, // bool-and (every value true)
    any, // bool-or (some value true)
    stddev, // population standard deviation
    variance, // population variance
    median, // exact median (average of middle pair for even count)
    lag, // running window offset backward within segment
    lead, // running window offset forward within segment
};

/// What `count` counts. Bare `count` counts rows; `count Col` counts the non-null values;
/// `count (A > 1)`, whose operand is a boolean, counts the rows where it is true: a boolean
/// is never null, so counting its non-null values would always be the row count.
pub const CountMode = enum(u2) {
    rows,
    non_null,
    true_only,

    pub fn forOperand(reducer: Reducer, has_operand: bool, dt: DataType) CountMode {
        if (reducer != .count or !has_operand) return .rows;
        return if (dt == .boolean) .true_only else .non_null;
    }
};
