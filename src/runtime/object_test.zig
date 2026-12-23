//! Unit tests for runtime heap objects, vectors, tables, hashing, and durable promotion.

const std = @import("std");
const obj = @import("object.zig");

const ObjectType = obj.ObjectType;
const DataType = obj.DataType;
const Owner = obj.Owner;
const Value = obj.Value;
const StringView = obj.StringView;
const StringObject = obj.StringObject;
const ClosureObject = obj.ClosureObject;
const Variant = obj.Variant;
const Vector = obj.Vector;
const Chunk = obj.Chunk;
const Column = obj.Column;
const Table = obj.Table;
const Schema = obj.Schema;
const Record = obj.Record;
const VectorAccessor = obj.VectorAccessor;
const PromoteMemo = obj.PromoteMemo;
const FiberHeap = obj.FiberHeap;
const release = obj.release;
const promote = obj.promote;
const hashValue = obj.hashValue;
const valuesEqual = obj.valuesEqual;
const compareValues = obj.compareValues;
const vectorStringSlice = obj.vectorStringSlice;
const splitString = obj.splitString;
const lineString = obj.lineString;
const wordString = obj.wordString;
const charString = obj.charString;
const intFromPtr = obj.intFromPtr;

test "text bridges: split, lines, words, chars over a borrowed source" {
    const allocator = std.testing.allocator;

    const expectPieces = struct {
        fn run(vec: *Vector, expected: []const []const u8) !void {
            defer release(vec, allocator);
            try std.testing.expectEqual(DataType.string, vec.data_type);
            try std.testing.expectEqual(@as(u32, @intCast(expected.len)), vec.len);
            const views = vec.dataPtr(StringView);
            const base = vec.stringBase();
            for (expected, 0..) |want, i| try std.testing.expectEqualStrings(want, views[i].asSlice(base));
        }
    }.run;

    const src = try StringObject.init(allocator, "");
    defer release(src, allocator);

    // lines: CRLF-aware, drops the empty piece a trailing newline leaves, keeps interior blanks.
    const crlf = try StringObject.init(allocator, "a\r\nb\n\nc\n");
    defer release(crlf, allocator);
    try expectPieces(try lineString(allocator, crlf), &.{ "a", "b", "", "c" });
    try expectPieces(try lineString(allocator, src), &.{});

    // words: maximal non-whitespace runs, no empties, leading/trailing whitespace ignored.
    const spaced = try StringObject.init(allocator, "  the\tquick \n brown  ");
    defer release(spaced, allocator);
    try expectPieces(try wordString(allocator, spaced), &.{ "the", "quick", "brown" });

    // chars: one piece per UTF-8 codepoint (é is two bytes).
    const utf8 = try StringObject.init(allocator, "café");
    defer release(utf8, allocator);
    try expectPieces(try charString(allocator, utf8), &.{ "c", "a", "f", "é" });

    // split shares the same builder; an empty separator yields the whole string.
    const csv = try StringObject.init(allocator, "x,,y");
    defer release(csv, allocator);
    try expectPieces(try splitString(allocator, csv, ","), &.{ "x", "", "y" });
    try expectPieces(try splitString(allocator, csv, ""), &.{"x,,y"});
}

test "columnar object model: strings, vectors, and slices" {
    const allocator = std.testing.allocator;

    // 1. Test StringView packing & inline representation
    const short_str = "hello";
    const sv_short = StringView.initInline(short_str);
    try std.testing.expectEqual(@as(u32, 5), sv_short.len);
    try std.testing.expectEqualStrings("hello", sv_short.asSlice(undefined));

    // 2. Test out of line string view using a backing buffer
    const long_str = "this is a very long string that will not fit inline";
    const strings = [_][]const u8{ short_str, long_str };
    var string_vec = try Vector.initFlatString(allocator, &strings);
    defer release(string_vec, allocator);

    try std.testing.expectEqual(ObjectType.vector, string_vec.header.type_tag);
    try std.testing.expectEqual(@as(u32, 2), string_vec.len);
    try std.testing.expectEqual(DataType.string, string_vec.data_type);

    const views = string_vec.dataPtr(StringView);
    const backing_buf = string_vec.stringBufferPtr();

    // The first string ("hello") should be inline
    try std.testing.expect(views[0].len <= 12);
    try std.testing.expectEqualStrings("hello", views[0].asSlice(backing_buf));

    // The second string should be out of line
    try std.testing.expect(views[1].len > 12);
    try std.testing.expectEqualStrings(long_str, views[1].asSlice(backing_buf));

    // 3. Test Vector Flat allocation and access for int64
    var vec = try Vector.initFlat(allocator, .int64, 4);
    try std.testing.expectEqual(ObjectType.vector, vec.header.type_tag);
    try std.testing.expectEqual(@as(u32, 1), vec.header.refcount);

    const data = vec.dataPtr(i64);
    data[0] = 10;
    data[1] = 20;
    data[2] = 30;
    data[3] = 40;

    // 4. Test VectorAccessor helper
    const accessor = VectorAccessor(i64){ .vector = vec };
    try std.testing.expectEqual(@as(i64, 10), accessor.get(0));
    try std.testing.expectEqual(@as(i64, 30), accessor.get(2));

    // 5. Test zero-copy column chunk over vector
    const col = try Column.init(allocator, .int64, &.{.{ .vec = vec, .offset = 1, .len = 2 }});
    try std.testing.expectEqual(@as(u32, 2), vec.header.refcount);

    // Free the column, which should decrement parent vector refcount
    release(col, allocator);
    try std.testing.expectEqual(@as(u32, 1), vec.header.refcount);

    // Free the parent vector
    release(vec, allocator);
}

test "contiguous column and table tests" {
    const allocator = std.testing.allocator;

    // Create a vector for the column
    const vec = try Vector.initFlat(allocator, .int64, 4);
    const data = vec.dataPtr(i64);
    data[0] = 100;
    data[1] = 200;
    data[2] = 300;
    data[3] = 400;

    const chunks = [_]Chunk{.{ .vec = vec, .offset = 0, .len = 4 }};
    const col = try Column.init(allocator, .int64, &chunks);
    release(vec, allocator);

    try std.testing.expectEqual(DataType.int64, col.data_type);
    try std.testing.expectEqual(@as(u32, 1), col.chunks_len);
    try std.testing.expectEqual(@as(u32, 4), col.len);

    const cols = [_]*Column{col};

    const schema_types = [_]DataType{.int64};
    const schema = try Schema.init(allocator, &.{"id"}, &schema_types, null);
    defer release(schema, allocator);

    const table = try Table.init(allocator, schema, 4, &cols);
    release(col, allocator);

    try std.testing.expectEqual(@as(usize, 4), table.row_count);
    try std.testing.expectEqual(@as(u32, 1), table.schema.fields_len);
    try std.testing.expectEqual(@as(u32, 4), table.col(0).data.len);

    release(table, allocator);
}

test "promote copies fiber graphs into cache and shares cache children" {
    const allocator = std.testing.allocator;
    var heap = FiberHeap.init(allocator);
    defer heap.deinit();
    const fiber_alloc = heap.allocator();

    const vec = try Vector.initFlat(fiber_alloc, .int64, 3);
    try std.testing.expectEqual(Owner.fiber, vec.header.owner);
    const data = vec.dataPtr(i64);
    data[0] = 1;
    data[1] = 2;
    data[2] = 3;

    var memo = PromoteMemo.init(allocator);
    defer memo.deinit();
    const promoted = try promote(allocator, vec, &memo);
    const cache_vec = @as(*Vector, @ptrCast(@alignCast(promoted)));

    try std.testing.expectEqual(Owner.durable, cache_vec.header.owner);
    try std.testing.expectEqual(@as(u32, 1), cache_vec.header.refcount);
    try std.testing.expectEqual(@as(i64, 2), cache_vec.dataPtr(i64)[1]);
    try std.testing.expectEqual(hashValue(vec), hashValue(promoted));

    // A fiber-owned column over a durable parent vector does not touch the durable parent's refcount.
    const col = try Column.init(fiber_alloc, .int64, &.{.{ .vec = cache_vec, .offset = 1, .len = 2 }});
    try std.testing.expectEqual(Owner.fiber, col.header.owner);
    try std.testing.expectEqual(@as(u32, 1), cache_vec.header.refcount);

    var memo2 = PromoteMemo.init(allocator);
    defer memo2.deinit();
    const promoted_col = try promote(allocator, col, &memo2);
    const cache_col = @as(*Column, @ptrCast(@alignCast(promoted_col)));
    try std.testing.expectEqual(cache_vec, cache_col.chunks()[0].vec);
    try std.testing.expectEqual(@as(u32, 2), cache_vec.header.refcount);

    release(promoted_col, allocator);
    try std.testing.expectEqual(@as(u32, 1), cache_vec.header.refcount);
    release(promoted, allocator);
}

test "promote shares one cache copy per fiber object via memo" {
    const allocator = std.testing.allocator;
    var heap = FiberHeap.init(allocator);
    defer heap.deinit();
    const fiber_alloc = heap.allocator();

    const schema_types = [_]DataType{.int64};
    const schema = try Schema.init(fiber_alloc, &.{"id"}, &schema_types, null);

    const rec1 = try Record.init(fiber_alloc, schema, &[_]Value{Value.fromInt(1)});
    const rec2 = try Record.init(fiber_alloc, schema, &[_]Value{Value.fromInt(2)});

    const vec = try Vector.initFlat(fiber_alloc, .record, 2);
    const data = vec.dataPtr(*Record);
    data[0] = rec1;
    data[1] = rec2;

    var memo = PromoteMemo.init(allocator);
    defer memo.deinit();
    const promoted = try promote(allocator, vec, &memo);
    const cache_vec = @as(*Vector, @ptrCast(@alignCast(promoted)));

    const cache_recs = cache_vec.dataPtr(*Record);
    try std.testing.expectEqual(cache_recs[0].schema, cache_recs[1].schema);
    try std.testing.expectEqual(Owner.durable, cache_recs[0].schema.header.owner);
    try std.testing.expectEqual(@as(u32, 2), cache_recs[0].schema.header.refcount);
    try std.testing.expectEqual(@as(i64, 2), cache_recs[1].valuesPtr()[0].asInt());

    release(promoted, allocator);
}

test "hashValue equates logically equal sequences" {
    const allocator = std.testing.allocator;

    const vec = try Vector.initFlat(allocator, .int64, 3);
    defer release(vec, allocator);
    const data = vec.dataPtr(i64);
    data[0] = 10;
    data[1] = 20;
    data[2] = 30;

    const wide = try Vector.initFlat(allocator, .int64, 5);
    const wide_data = wide.dataPtr(i64);
    wide_data[0] = 0;
    wide_data[1] = 10;
    wide_data[2] = 20;
    wide_data[3] = 30;
    wide_data[4] = 0;

    const single = try Column.init(allocator, .int64, &.{.{ .vec = wide, .offset = 1, .len = 3 }});
    defer release(single, allocator);

    try std.testing.expectEqual(hashValue(vec), hashValue(single));

    const halves = [_]Chunk{
        .{ .vec = wide, .offset = 1, .len = 2 },
        .{ .vec = wide, .offset = 3, .len = 1 },
    };
    const column = try Column.init(allocator, .int64, &halves);
    release(wide, allocator);
    defer release(column, allocator);
    try std.testing.expectEqual(@as(u32, 3), column.len);
    try std.testing.expectEqual(hashValue(vec), hashValue(column));

    data[2] = 31;
    try std.testing.expect(hashValue(vec) != hashValue(single));
    try std.testing.expect(hashValue(vec) != hashValue(column));
}

test "record and schema model: creation, access, and destruction" {
    const allocator = std.testing.allocator;

    // 1. Create a schema for { name: string, age: int64, is_member: bool }
    const schema_types = [_]DataType{
        .string,
        .int64,
        .boolean,
    };

    const str_obj = try StringObject.init(allocator, "Alice");

    // We set bit 0 to 1 because field 0 ("name") is a heap object
    const schema = try Schema.init(allocator, &.{ "name", "age", "is_member" }, &schema_types, null);
    defer release(schema, allocator);

    // 2. Instantiate a record using this schema
    const values = [_]Value{
        Value.fromObject(str_obj),
        Value.fromInt(30),
        Value.fromBool(true),
    };

    const record = try Record.init(allocator, schema, &values);

    // Clean up our local ownership of str_obj, since the record took ownership / incremented its refcount
    release(str_obj, allocator);

    // 3. Verify fields
    try std.testing.expectEqual(@as(u32, 3), record.schema.fields_len);

    const rec_values = record.valuesPtr();
    const name_obj = @as(*StringObject, @ptrCast(@alignCast(rec_values[0].asObject())));
    try std.testing.expectEqualStrings("Alice", name_obj.asSlice());
    try std.testing.expectEqual(@as(i64, 30), rec_values[1].asInt());
    try std.testing.expectEqual(true, rec_values[2].asBool());

    // 4. Clean up the record (which recursively cleans up str_obj and schema)
    release(record, allocator);
}

test "durable ClosureObject retains prototype and owns durable captures" {
    const allocator = std.testing.allocator;
    const bytecode = @import("bytecode.zig");
    const kinds = try allocator.dupe(bytecode.SlotKind, &.{.object});
    const proto = try allocator.create(bytecode.Prototype);
    proto.* = .{
        .name = "",
        .refs = 1,
        .max_registers = 1,
        .num_params = 1,
        .capture_kinds = kinds,
        .code = &.{},
        .constants = &.{},
        .source_map = &.{},
    };
    defer proto.release(allocator);

    const captured = try StringObject.init(allocator, "durable-capture");
    const cls = try ClosureObject.init(allocator, proto, &.{intFromPtr(captured)});

    try std.testing.expectEqual(Owner.durable, cls.header.owner);
    try std.testing.expectEqual(Owner.durable, captured.header.owner);
    try std.testing.expectEqual(@as(u32, 2), proto.refs);
    release(cls, allocator);
    try std.testing.expectEqual(@as(u32, 1), proto.refs);
}

test "ClosureObject equality and hashing normalize float and decimal captures" {
    const allocator = std.testing.allocator;
    const bytecode = @import("bytecode.zig");
    const decimal = @import("decimal.zig");

    const kinds = try allocator.dupe(bytecode.SlotKind, &.{ .float, .decimal, .bits });
    const proto = try allocator.create(bytecode.Prototype);
    proto.* = .{
        .name = "",
        .refs = 1,
        .max_registers = 3,
        .num_params = 3,
        .capture_kinds = kinds,
        .code = &.{},
        .constants = &.{},
        .source_map = &.{},
    };
    defer proto.release(allocator);

    const pos_zero: u64 = @bitCast(@as(f64, 0.0));
    const neg_zero: u64 = @bitCast(@as(f64, -0.0));
    const dec_a = decimal.pack(.{ .coeff = 10, .scale = 1 }); // 1.0
    const dec_b = decimal.pack(.{ .coeff = 100, .scale = 2 }); // 1.00
    try std.testing.expect(pos_zero != neg_zero);
    try std.testing.expect(dec_a != dec_b);

    const a = try ClosureObject.init(allocator, proto, &.{ pos_zero, dec_a, 42 });
    defer release(a, allocator);
    const b = try ClosureObject.init(allocator, proto, &.{ neg_zero, dec_b, 42 });
    defer release(b, allocator);

    try std.testing.expect(obj.equalObject(a, b, .logical));
    try std.testing.expect(obj.equalObject(a, b, .reactive));
    try std.testing.expectEqual(hashValue(a), hashValue(b));
}

test "Schema FieldMeta and Record support more than 64 fields with object ownership" {
    const allocator = std.testing.allocator;
    var specs: [80]Schema.FieldSpec = undefined;
    var values: [80]Value = undefined;
    var names_buf: [80][8]u8 = undefined;
    for (0..80) |i| {
        const name = std.fmt.bufPrint(&names_buf[i], "f{d}", .{i}) catch unreachable;
        if (i == 75) {
            specs[i] = .{ .name = name, .data_type = .string };
            const s = try StringObject.init(allocator, "tail-str");
            values[i] = Value.fromObject(s);
        } else {
            specs[i] = .{ .name = name, .data_type = .int64 };
            values[i] = Value.fromInt(@intCast(i * 3));
        }
    }
    const tail_str = values[75].asObject();
    defer release(tail_str, allocator);

    const schema = try Schema.initCanonical(allocator, &specs);
    defer release(schema, allocator);
    const slot75 = schema.fieldIndex("f75").?;
    // Move the string value to its canonical slot and place an int in slot 75 if different.
    var canonical_values: [80]Value = undefined;
    for (0..80) |wi| {
        canonical_values[schema.displaySlot(wi)] = values[wi];
    }

    const rec = try Record.init(allocator, schema, &canonical_values);
    defer release(rec, allocator);
    try std.testing.expectEqual(@as(u32, 80), rec.schema.fields_len);
    try std.testing.expect(rec.schema.fieldIsObject(slot75));
    try std.testing.expectEqualStrings("tail-str", rec.fieldString("f75").?);
    try std.testing.expectEqual(@as(i64, 70 * 3), rec.fieldValue("f70").?.asInt());
}

test "Column tracks nullability and SeqCursor walks multi-chunk columns in order" {
    const allocator = std.testing.allocator;

    const v1 = try Vector.initFlat(allocator, .int64, 2);
    defer release(v1, allocator);
    v1.dataPtr(i64)[0] = 10;
    v1.dataPtr(i64)[1] = 20;
    const c1: Chunk = .{ .vec = v1, .offset = 0, .len = 2 };

    const v2 = try Vector.initFlatNullable(allocator, .int64, 3);
    defer release(v2, allocator);
    v2.dataPtr(i64)[0] = 30;
    v2.setNull(1);
    v2.dataPtr(i64)[2] = 50;
    const c2: Chunk = .{ .vec = v2, .offset = 0, .len = 3 };

    const plain = try Column.init(allocator, .int64, &.{c1});
    defer release(plain, allocator);
    try std.testing.expect(!plain.isNullable());

    const mixed = try Column.init(allocator, .int64, &.{ c1, c2 });
    defer release(mixed, allocator);
    try std.testing.expect(mixed.isNullable());
    try std.testing.expect(obj.seqIsNullable(mixed));

    // Slicing a nullable column down to empty preserves its nullable flag.
    const empty_slice = try obj.sliceRange(allocator, &mixed.header, 0, 0);
    defer release(empty_slice, allocator);
    try std.testing.expect(obj.seqIsNullable(empty_slice));

    var cur = obj.SeqCursor.init(mixed);
    try std.testing.expectEqual(@as(usize, 5), cur.len());
    const expected = [_]?i64{ 10, 20, 30, null, 50 };
    var idx: usize = 0;
    while (cur.next()) |ref| : (idx += 1) {
        if (expected[idx]) |want| {
            try std.testing.expect(!ref.isNull());
            try std.testing.expectEqual(want, ref.get(i64));
        } else {
            try std.testing.expect(ref.isNull());
        }
    }
    try std.testing.expectEqual(@as(usize, 5), idx);
}

test "record float equality and hashing follow IEEE-754" {
    const allocator = std.testing.allocator;
    const schema = try Schema.init(allocator, &.{"x"}, &.{.float64}, null);
    defer release(schema, allocator);

    const pos_zero = try Record.init(allocator, schema, &.{Value.fromFloat(0.0)});
    defer release(pos_zero, allocator);
    const neg_zero = try Record.init(allocator, schema, &.{Value.fromFloat(-0.0)});
    defer release(neg_zero, allocator);
    const nan_a = try Record.init(allocator, schema, &.{Value.fromFloat(std.math.nan(f64))});
    defer release(nan_a, allocator);
    const nan_b = try Record.init(allocator, schema, &.{Value.fromFloat(std.math.nan(f64))});
    defer release(nan_b, allocator);

    try std.testing.expect(valuesEqual(intFromPtr(pos_zero), intFromPtr(neg_zero)));
    try std.testing.expectEqual(hashValue(pos_zero), hashValue(neg_zero));
    try std.testing.expect(!valuesEqual(intFromPtr(nan_a), intFromPtr(nan_b)));
}

test "compareValues handles nullary and mismatched payload variants" {
    const allocator = std.testing.allocator;
    const nullary_a: u64 = (1 << 1) | 1;
    const nullary_b: u64 = (2 << 1) | 1;
    const str = try StringObject.init(allocator, "hi");
    const heap_v = try Variant.init(allocator, 1, .object, intFromPtr(str));
    defer release(heap_v, allocator);
    const int_v = try Variant.init(allocator, 1, .bits, @bitCast(@as(i64, 42)));
    defer release(int_v, allocator);

    try std.testing.expectEqual(std.math.Order.lt, compareValues(nullary_a, nullary_b));
    try std.testing.expectEqual(std.math.Order.gt, compareValues(nullary_b, nullary_a));
    try std.testing.expectEqual(std.math.Order.eq, compareValues(nullary_a, nullary_a));

    const ord_nullary_heap = compareValues(nullary_a, intFromPtr(heap_v));
    try std.testing.expect(ord_nullary_heap != .eq);
    try std.testing.expectEqual(ord_nullary_heap.invert(), compareValues(intFromPtr(heap_v), nullary_a));

    const ord_heap_int = compareValues(intFromPtr(heap_v), intFromPtr(int_v));
    try std.testing.expect(ord_heap_int != .eq);
    try std.testing.expectEqual(ord_heap_int.invert(), compareValues(intFromPtr(int_v), intFromPtr(heap_v)));
}

test "int64 vector hashing distinguishes minInt from zero" {
    const allocator = std.testing.allocator;
    const min_vec = try Vector.initFlat(allocator, .int64, 1);
    defer release(min_vec, allocator);
    min_vec.dataPtr(i64)[0] = std.math.minInt(i64);

    const zero_vec = try Vector.initFlat(allocator, .int64, 1);
    defer release(zero_vec, allocator);
    zero_vec.dataPtr(i64)[0] = 0;

    try std.testing.expect(hashValue(min_vec) != hashValue(zero_vec));
}

test "concatColumns compacts repeated prepends and appends in bounded chunks" {
    const allocator = std.testing.allocator;
    const count: usize = 5000;

    // Repeated single-element prepends (matching scan/iterate/zip-with).
    var prepended = try Column.init(allocator, .int64, &.{});
    defer release(prepended, allocator);
    for (0..count) |i| {
        const v = try Vector.initFlat(allocator, .int64, 1);
        v.dataPtr(i64)[0] = @intCast(i);
        const one = try Column.fromVector(allocator, v);
        defer release(one, allocator);
        const next = try obj.concatColumns(allocator, one, prepended);
        release(prepended, allocator);
        prepended = next;
    }
    try std.testing.expectEqual(@as(u32, count), prepended.len);
    try std.testing.expect(prepended.chunks_len <= 16);
    try std.testing.expectEqual(@as(i64, count - 1), obj.seqElement(i64, obj.seqResolve(prepended, 0)));
    try std.testing.expectEqual(@as(i64, 0), obj.seqElement(i64, obj.seqResolve(prepended, count - 1)));

    // Repeated single-element appends.
    var appended = try Column.init(allocator, .int64, &.{});
    defer release(appended, allocator);
    for (0..count) |i| {
        const v = try Vector.initFlat(allocator, .int64, 1);
        v.dataPtr(i64)[0] = @intCast(i);
        const one = try Column.fromVector(allocator, v);
        defer release(one, allocator);
        const next = try obj.concatColumns(allocator, appended, one);
        release(appended, allocator);
        appended = next;
    }
    try std.testing.expectEqual(@as(u32, count), appended.len);
    try std.testing.expect(appended.chunks_len <= 16);
    try std.testing.expectEqual(@as(i64, 0), obj.seqElement(i64, obj.seqResolve(appended, 0)));
    try std.testing.expectEqual(@as(i64, count - 1), obj.seqElement(i64, obj.seqResolve(appended, count - 1)));
}

test "reactive equality treats NaN as equal for cutoff while logical equality stays IEEE" {
    const allocator = std.testing.allocator;
    const nan = std.math.nan(f64);

    const a = try Vector.initFlat(allocator, .float64, 1);
    defer release(a, allocator);
    a.dataPtr(f64)[0] = nan;

    const b = try Vector.initFlat(allocator, .float64, 1);
    defer release(b, allocator);
    b.dataPtr(f64)[0] = nan;

    try std.testing.expect(!obj.valuesEqual(obj.intFromPtr(a), obj.intFromPtr(b)));
    try std.testing.expect(obj.reactiveValuesEqual(obj.intFromPtr(a), obj.intFromPtr(b)));
    try std.testing.expectEqual(hashValue(a), hashValue(b));
}

test "promoteVector shrinks unused flat string buffer capacity while preserving validity" {
    const allocator = std.testing.allocator;
    var heap = obj.FiberHeap.init(allocator);
    defer heap.deinit();
    const fiber_alloc = heap.allocator();

    // Build a nullable string vector with large string buffer headroom via growth.
    var vec = try Vector.initFlatNullable(fiber_alloc, .string, 3);
    vec.setNull(1);
    const value_mod = @import("value.zig");
    const long_a = "this string is longer than twelve bytes for out-of-line storage";
    const long_b = "another out-of-line string stored in the trailing buffer";
    const str_a = try obj.StringObject.init(fiber_alloc, long_a);
    const str_b = try obj.StringObject.init(fiber_alloc, long_b);
    try value_mod.writeVectorValue(fiber_alloc, &vec, 0, obj.Value.fromObject(str_a));
    try value_mod.writeVectorValue(fiber_alloc, &vec, 2, obj.Value.fromObject(str_b));
    try std.testing.expect(vec.extra.flat.string_buffer_len > vec.extra.flat.string_buffer_used);

    var memo = obj.PromoteMemo.init(allocator);
    defer memo.deinit();
    const promoted_ptr = try obj.promote(allocator, vec, &memo);
    defer obj.release(promoted_ptr, allocator);
    const promoted: *Vector = @ptrCast(@alignCast(promoted_ptr));

    try std.testing.expectEqual(vec.extra.flat.string_buffer_used, promoted.extra.flat.string_buffer_len);
    try std.testing.expect(!promoted.isNull(0));
    try std.testing.expect(promoted.isNull(1));
    try std.testing.expect(!promoted.isNull(2));
    try std.testing.expectEqualStrings(long_a, obj.vectorStringSlice(promoted, 0));
    try std.testing.expectEqualStrings(long_b, obj.vectorStringSlice(promoted, 2));
}

test "deep object graphs release iteratively and guard promote/hash/equal/compare depth" {
    const allocator = std.testing.allocator;

    // 1. Deep durable Variant chain (5000 levels): iterative release frees with zero leaks,
    // and tail-looped hash/equal/compare handle it cleanly.
    var chain_a: *Variant = try Variant.init(allocator, 1, .bits, 42);
    var chain_b: *Variant = try Variant.init(allocator, 1, .bits, 42);
    for (0..5000) |_| {
        chain_a = try Variant.init(allocator, 2, .object, intFromPtr(chain_a));
        chain_b = try Variant.init(allocator, 2, .object, intFromPtr(chain_b));
    }
    defer release(chain_a, allocator);
    defer release(chain_b, allocator);

    try std.testing.expectEqual(hashValue(chain_a), hashValue(chain_b));
    try std.testing.expect(valuesEqual(intFromPtr(chain_a), intFromPtr(chain_b)));
    try std.testing.expectEqual(std.math.Order.eq, compareValues(intFromPtr(chain_a), intFromPtr(chain_b)));

    // 2. Deep fiber Record chain beyond max_recursion_depth: promote fails cleanly with
    // StackOverflow (and releases all partially promoted durable nodes), while hash/equal
    // terminate safely without overflowing the stack.
    var heap = FiberHeap.init(allocator);
    defer heap.deinit();
    const fiber_alloc = heap.allocator();

    const schema = try Schema.init(fiber_alloc, &.{"next"}, &.{.record}, null);
    var rec: *Record = try Record.init(fiber_alloc, schema, &.{.{ .bits = 0 }});
    for (0..600) |_| {
        rec = try Record.init(fiber_alloc, schema, &.{Value.fromObject(rec)});
    }
    _ = hashValue(rec);
    try std.testing.expect(valuesEqual(intFromPtr(rec), intFromPtr(rec)));

    var memo = PromoteMemo.init(allocator);
    defer memo.deinit();
    try std.testing.expectError(error.StackOverflow, promote(allocator, rec, &memo));
}
