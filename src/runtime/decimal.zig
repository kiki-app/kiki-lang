//! Fixed-scale decimal packed into the 64-bit Value slot: the high byte is the scale (number of
//! fractional digits) and the low 56 bits are the coefficient in two's complement. The value is
//! coeff * 10^-scale. Scale is preserved through formatting so 1.50 round-trips as 1.50,
//! matching NUMERIC(p,s) semantics. The 56-bit coefficient holds ~16 significant digits: enough
//! for money; values needing more are a future boxed representation.

const std = @import("std");

pub const max_scale: u8 = 18;

/// Overlays the 64-bit Value slot exactly: the low 56 bits are the coefficient (two's complement,
/// sign-extended for free by i56), the high byte is the scale. So pack/unpack are just @bitCast.
pub const Decimal = packed struct(u64) {
    coeff: i56,
    scale: u8,
};

// The coefficient range is kept symmetric (i56's minimum is excluded) so negate and abs are
// total: every representable value's negation is representable.
const coeff_max: i64 = std.math.maxInt(i56);
const coeff_min: i64 = -coeff_max;

pub const ParseError = error{ Invalid, Overflow };
pub const DivError = error{ DivisionByZero, Overflow };

pub fn pack(value: Decimal) u64 {
    return @bitCast(value);
}

pub fn unpack(bits: u64) Decimal {
    return @bitCast(bits);
}

/// An integer value carries scale 0; used when an int literal absorbs into a decimal context.
pub fn fromInt(value: i64) ?u64 {
    if (value > coeff_max or value < coeff_min) return null;
    return pack(.{ .coeff = @intCast(value), .scale = 0 });
}

pub fn negate(bits: u64) u64 {
    const dec = unpack(bits);
    std.debug.assert(dec.coeff >= coeff_min);
    return pack(.{ .coeff = -dec.coeff, .scale = dec.scale });
}

/// The absolute value: a decimal is negative iff its coefficient is.
pub fn abs(bits: u64) u64 {
    return if (unpack(bits).coeff < 0) negate(bits) else bits;
}

/// Strips trailing zeros to the canonical scale, so equal values share one representation.
/// Used where equality must agree with hashing (column dedup, content-hash cutoff): 1.50
/// and 1.5 normalize to the same bits even though format would keep their distinct scales.
pub fn normalize(bits: u64) u64 {
    const dec = unpack(bits);
    var coeff: i64 = dec.coeff;
    var scale = dec.scale;
    while (scale > 0 and @rem(coeff, 10) == 0) : (scale -= 1) coeff = @divTrunc(coeff, 10);
    return pack(.{ .coeff = @intCast(coeff), .scale = scale });
}

const pow10_i64: [max_scale + 1]i64 = blk: {
    var table: [max_scale + 1]i64 = undefined;
    var value: i64 = 1;
    for (&table) |*slot| {
        slot.* = value;
        value *%= 10;
    }
    break :blk table;
};

const max_pow10_i128: u32 = 38;

const pow10_i128: [max_pow10_i128 + 1]i128 = blk: {
    var table: [max_pow10_i128 + 1]i128 = undefined;
    var value: i128 = 1;
    for (&table) |*slot| {
        slot.* = value;
        value *%= 10;
    }
    break :blk table;
};

fn scaleDivisor(scale: u8) i64 {
    std.debug.assert(scale <= max_scale);
    return pow10_i64[scale];
}

/// The greatest integer not greater than the value (rounds toward negative infinity).
pub fn floor(bits: u64) i64 {
    const dec = unpack(bits);
    return @divFloor(@as(i64, dec.coeff), scaleDivisor(dec.scale));
}

/// The least integer not less than the value (rounds toward positive infinity).
pub fn ceil(bits: u64) i64 {
    const dec = unpack(bits);
    return -@divFloor(-@as(i64, dec.coeff), scaleDivisor(dec.scale));
}

/// The nearest integer, ties rounded away from zero.
pub fn round(bits: u64) i64 {
    const dec = unpack(bits);
    const divisor = scaleDivisor(dec.scale);
    const coeff: i64 = dec.coeff;
    const magnitude: i64 = @intCast(@abs(coeff));
    const rounded = @divFloor(magnitude + @divTrunc(divisor, 2), divisor);
    return if (coeff < 0) -rounded else rounded;
}

/// Rounds to `places` fractional digits, ties away from zero. The result carries exactly
/// `places` digits when the coefficient fits (1.5 at two places renders 1.50); a coefficient
/// too wide to pad keeps the smaller exact scale, the value unchanged either way.
pub fn roundTo(bits: u64, places: i64) u64 {
    const target: u8 = @intCast(std.math.clamp(places, 0, @as(i64, max_scale)));
    var dec = unpack(bits);
    if (dec.scale > target) {
        const divisor = scaleDivisor(dec.scale - target);
        const coeff: i64 = dec.coeff;
        const magnitude: i64 = @intCast(@abs(coeff));
        const rounded = @divFloor(magnitude + @divTrunc(divisor, 2), divisor);
        dec = .{ .coeff = @intCast(if (coeff < 0) -rounded else rounded), .scale = target };
    }
    var coeff: i64 = dec.coeff;
    var scale = dec.scale;
    while (scale < target) : (scale += 1) {
        const widened = coeff * 10;
        if (widened > coeff_max or widened < coeff_min) break;
        coeff = widened;
    }
    return pack(.{ .coeff = @intCast(coeff), .scale = scale });
}

pub fn format(bits: u64, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const dec = unpack(bits);
    if (dec.coeff < 0) try writer.writeByte('-');
    const magnitude: u64 = @abs(@as(i64, dec.coeff));
    if (dec.scale == 0) return writer.print("{d}", .{magnitude});

    var divisor: u64 = @intCast(scaleDivisor(dec.scale));
    try writer.print("{d}.", .{magnitude / divisor});
    var frac = magnitude % divisor;
    var places = dec.scale;
    while (places > 0) : (places -= 1) {
        divisor /= 10;
        try writer.print("{d}", .{frac / divisor});
        frac %= divisor;
    }
}

fn pow10(exp: u32) i128 {
    std.debug.assert(exp <= max_pow10_i128);
    return pow10_i128[exp];
}

/// Decimal digits in |v| (0 counts as one digit).
fn digits10(v: i128) u32 {
    var n: u32 = 1;
    var m: u128 = @abs(v);
    while (m >= 10) : (n += 1) m /= 10;
    return n;
}

/// Fits a wide coefficient into the 56-bit field at the largest scale (<= max_scale) that holds
/// it: fractional digits drop through one half-away-from-zero rounding, preserving 16
/// significant digits. Null when even scale 0 cannot hold the integer part: the value
/// genuinely exceeds decimal's range.
fn packRounded(coeff_in: i128, scale_in: u32) ?u64 {
    var coeff = coeff_in;
    var scale = scale_in;
    while (true) {
        var drop: u32 = if (scale > max_scale) scale - max_scale else 0;
        if (drop > max_pow10_i128) return pack(.{ .coeff = 0, .scale = 0 });
        var probe: u128 = @abs(coeff) / @as(u128, @intCast(pow10(drop)));
        while (probe > coeff_max) : (drop += 1) probe /= 10;
        if (drop == 0) return pack(.{ .coeff = @intCast(coeff), .scale = @intCast(scale) });
        if (drop > scale) return null;
        if (drop > max_pow10_i128) return pack(.{ .coeff = 0, .scale = 0 });
        const divisor = pow10(drop);
        const rem = @rem(coeff, divisor);
        coeff = @divTrunc(coeff, divisor);
        if (2 * @abs(rem) >= @as(u128, @intCast(divisor))) coeff += if (coeff_in < 0) -1 else 1;
        scale -= drop;
        if (coeff == 0) return pack(.{ .coeff = 0, .scale = 0 }); // underflowed to zero: drop the leftover scale
        // Rounding can carry past the field (...999... rounds up); the loop re-drops the extra digit.
        if (coeff <= coeff_max and coeff >= coeff_min) return pack(.{ .coeff = @intCast(coeff), .scale = @intCast(scale) });
    }
}

/// Add and subtract align to the larger scale and keep it; the result scale is max(sa, sb).
/// A coefficient past 16 significant digits rounds fractional digits away to fit; null when
/// the integer part alone exceeds the field.
fn addSub(a_bits: u64, b_bits: u64, comptime negate_b: bool) ?u64 {
    const a = unpack(a_bits);
    const b = unpack(b_bits);
    const scale = @max(a.scale, b.scale);
    const ca = @as(i128, a.coeff) * pow10(scale - a.scale);
    const cb_raw = @as(i128, b.coeff) * pow10(scale - b.scale);
    const cb = if (negate_b) -cb_raw else cb_raw;
    return packRounded(ca + cb, scale);
}

pub fn add(a_bits: u64, b_bits: u64) ?u64 {
    return addSub(a_bits, b_bits, false);
}

pub fn sub(a_bits: u64, b_bits: u64) ?u64 {
    return addSub(a_bits, b_bits, true);
}

/// Multiplication adds scales: (ca·10^-sa)·(cb·10^-sb) = ca·cb·10^-(sa+sb), then rounds to fit
/// the field and max_scale (so tiny products underflow toward zero instead of shifting
/// magnitude). Null when the integer part exceeds the field.
pub fn mul(a_bits: u64, b_bits: u64) ?u64 {
    const a = unpack(a_bits);
    const b = unpack(b_bits);
    return packRounded(@as(i128, a.coeff) * @as(i128, b.coeff), @as(u32, a.scale) + @as(u32, b.scale));
}

/// Division has no exact closure, so it computes with guard digits that fill the quotient to
/// ~18 significant digits (capped so the scaled numerator stays inside i128), rounds half away
/// from zero, then strips trailing zeros: exact quotients like 5.0/2.0 render as 2.5.
pub fn div(a_bits: u64, b_bits: u64) DivError!u64 {
    const a = unpack(a_bits);
    const b = unpack(b_bits);
    if (b.coeff == 0) return error.DivisionByZero;
    if (a.coeff == 0) return pack(.{ .coeff = 0, .scale = 0 });
    const ca = @as(i128, a.coeff);
    const cb = @as(i128, b.coeff);
    const sa = @as(u32, a.scale);
    const sb = @as(u32, b.scale);
    var extra: u32 = if (18 + sb > sa) 18 + sb - sa else 0;
    const budget = 37 - digits10(ca);
    if (extra > budget) extra = budget;
    const numerator = ca * pow10(extra);
    var quotient = @divTrunc(numerator, cb);
    const remainder = @rem(numerator, cb);
    if (2 * @abs(remainder) >= @abs(cb)) {
        quotient += if ((numerator < 0) != (cb < 0)) -1 else 1;
    }
    var scale = extra + sa - sb;
    while (scale > 0 and @rem(quotient, 10) == 0) : (scale -= 1) quotient = @divTrunc(quotient, 10);
    return packRounded(quotient, scale) orelse error.Overflow;
}

/// Compares by aligning to a common scale; exact since alignment happens in 128 bits.
pub fn compare(a_bits: u64, b_bits: u64) std.math.Order {
    const a = unpack(a_bits);
    const b = unpack(b_bits);
    const scale = @max(a.scale, b.scale);
    const ca = @as(i128, a.coeff) * pow10(scale - a.scale);
    const cb = @as(i128, b.coeff) * pow10(scale - b.scale);
    return std.math.order(ca, cb);
}

pub fn toFloat(bits: u64) f64 {
    const dec = unpack(bits);
    return @as(f64, @floatFromInt(dec.coeff)) / @as(f64, @floatFromInt(pow10(dec.scale)));
}

/// Raises a decimal `base_bits` to `exp_bits`. Uses exact binary exponentiation when `exp` is a
/// small non-negative integer and exact multiplication fits in `i56`; otherwise evaluates in f64
/// and rounds back to a decimal through `fromFloat`.
pub fn pow(base_bits: u64, exp_bits: u64) ?u64 {
    const exp = unpack(exp_bits);
    const scale_div = pow10(exp.scale);
    if (exp.coeff >= 0 and @rem(@as(i128, exp.coeff), scale_div) == 0) {
        const exp_int = @divExact(@as(i128, exp.coeff), scale_div);
        if (exp_int == 0) return fromInt(1);
        if (exp_int <= 64) {
            var e: u64 = @intCast(exp_int);
            var acc: u64 = fromInt(1).?;
            var base: u64 = base_bits;
            var exact_ok = true;
            while (e > 0) : (e >>= 1) {
                if ((e & 1) == 1) {
                    acc = mul(acc, base) orelse {
                        exact_ok = false;
                        break;
                    };
                }
                if (e > 1) {
                    base = mul(base, base) orelse {
                        exact_ok = false;
                        break;
                    };
                }
            }
            if (exact_ok) return acc;
        }
    }
    return fromFloat(std.math.pow(f64, toFloat(base_bits), toFloat(exp_bits)));
}

/// Packs an f64 into a decimal through its shortest round-tripping digits, rounded to fit 16
/// significant digits: so precision is relative to the value's magnitude, not a fixed
/// fractional cutoff. Null when the value is not finite or its integer part exceeds the
/// coefficient; magnitudes below the finest representable scale underflow to zero.
pub fn fromFloat(value: f64) ?u64 {
    if (!std.math.isFinite(value)) return null;
    const magnitude = @abs(value);
    if (magnitude >= @as(f64, @floatFromInt(coeff_max)) + 1) return null;
    if (magnitude < 0.5e-18) return pack(.{ .coeff = 0, .scale = 0 });
    var buffer: [64]u8 = undefined;
    const text = std.mem.print(&buffer, "{d}", .{value}) catch return null;
    var coeff: i128 = 0;
    var scale: u32 = 0;
    var negative = false;
    var seen_dot = false;
    for (text) |c| switch (c) {
        '-' => negative = true,
        '.' => seen_dot = true,
        '0'...'9' => {
            const shifted = std.math.mul(i128, coeff, 10) catch return null;
            coeff = std.math.add(i128, shifted, c - '0') catch return null;
            if (seen_dot) scale += 1;
        },
        else => return null,
    };
    return packRounded(if (negative) -coeff else coeff, scale);
}

/// Parses [-]digits[.digits]. The fractional digit count becomes the scale; trailing zeros are
/// significant (1.50 is scale 2). Rejects empty input, stray characters, and coefficient
/// overflow past 56 bits.
pub fn parse(text: []const u8) ParseError!u64 {
    var index: usize = 0;
    var negative = false;
    if (index < text.len and (text[index] == '-' or text[index] == '+')) {
        negative = text[index] == '-';
        index += 1;
    }
    var coeff: i64 = 0;
    var scale: u8 = 0;
    var seen_digit = false;
    var seen_dot = false;
    while (index < text.len) : (index += 1) {
        const c = text[index];
        if (c == '.') {
            if (seen_dot) return error.Invalid;
            seen_dot = true;
            continue;
        }
        if (c < '0' or c > '9') return error.Invalid;
        seen_digit = true;
        const scaled = @mulWithOverflow(coeff, 10);
        if (scaled[1] != 0) return error.Overflow;
        const summed = @addWithOverflow(scaled[0], @as(i64, c - '0'));
        if (summed[1] != 0) return error.Overflow;
        coeff = summed[0];
        if (coeff > coeff_max) return error.Overflow;
        if (seen_dot) {
            if (scale == max_scale) return error.Overflow;
            scale += 1;
        }
    }
    if (!seen_digit) return error.Invalid;
    return pack(.{ .coeff = @intCast(if (negative) -coeff else coeff), .scale = scale });
}

test "pack/unpack round-trips signed coefficients and scale" {
    for ([_]Decimal{
        .{ .coeff = 0, .scale = 0 },
        .{ .coeff = 150, .scale = 2 },
        .{ .coeff = -150, .scale = 2 },
        .{ .coeff = std.math.maxInt(i56), .scale = 7 },
        .{ .coeff = -std.math.maxInt(i56), .scale = 18 },
    }) |dec| {
        const back = unpack(pack(dec));
        try std.testing.expectEqual(dec.coeff, back.coeff);
        try std.testing.expectEqual(dec.scale, back.scale);
    }
}

test "format preserves scale" {
    var buffer: [64]u8 = undefined;
    const cases = [_]struct { dec: Decimal, text: []const u8 }{
        .{ .dec = .{ .coeff = 12, .scale = 0 }, .text = "12" },
        .{ .dec = .{ .coeff = 150, .scale = 2 }, .text = "1.50" },
        .{ .dec = .{ .coeff = 375, .scale = 2 }, .text = "3.75" },
        .{ .dec = .{ .coeff = -150, .scale = 2 }, .text = "-1.50" },
        .{ .dec = .{ .coeff = 5, .scale = 3 }, .text = "0.005" },
    };
    for (cases) |case| {
        var writer = std.Io.Writer.fixed(&buffer);
        try format(pack(case.dec), &writer);
        try std.testing.expectEqualStrings(case.text, writer.buffered());
    }
}

fn expectFormat(bits: u64, text: []const u8) !void {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try format(bits, &writer);
    try std.testing.expectEqualStrings(text, writer.buffered());
}

test "add and subtract align to the larger scale" {
    try expectFormat(add(try parse("1.5"), try parse("2.25")).?, "3.75");
    try expectFormat(add(try parse("1"), try parse("2.0")).?, "3.0");
    try expectFormat(sub(try parse("5.00"), try parse("1.5")).?, "3.50");
    try expectFormat(add(try parse("2.5"), try parse("2.5")).?, "5.0");
}

test "multiply adds scales" {
    try expectFormat(mul(try parse("1.5"), try parse("2")).?, "3.0");
    try expectFormat(mul(try parse("0.2"), try parse("0.3")).?, "0.06");
}

test "arithmetic rounds fractional digits to fit 16 significant digits" {
    // A wide product keeps 16-digit precision by dropping fractional digits, not by wrapping.
    try expectFormat(mul(try parse("99999999.9"), try parse("99999999.9")).?, "9999999980000000");
    try expectFormat(add(fromInt(30000000000000000).?, try parse("0.5")).?, "30000000000000001");
    // The integer part alone past the field is a true overflow.
    try std.testing.expect(add(try parse("30000000000000000"), try parse("30000000000000000")) == null);
    try std.testing.expect(mul(try parse("100000000"), try parse("1000000000")) == null);
    // A product below the finest scale underflows to zero instead of shifting magnitude.
    try expectFormat(mul(try parse("0.0000000001"), try parse("0.0000000001")).?, "0");
}

test "divide fills the significand then strips trailing zeros" {
    try expectFormat(try div(try parse("5.0"), try parse("2.0")), "2.5");
    try expectFormat(try div(try parse("1.0"), try parse("3.0")), "0.33333333333333333");
    try expectFormat(try div(try parse("1"), try parse("3")), "0.33333333333333333");
    try expectFormat(try div(try parse("2"), try parse("3")), "0.6666666666666667");
    try expectFormat(try div(try parse("6"), try parse("2")), "3");
    try std.testing.expectError(error.DivisionByZero, div(try parse("1"), try parse("0")));
    try std.testing.expectError(error.Overflow, div(try parse("30000000000000000"), try parse("0.000000000000000001")));
    // Extreme scales stay inside i128 without overflowing the numerator.
    _ = try div(try parse("0.000000000000000001"), try parse("30000000000000000"));
}

test "fromFloat keeps relative precision and honest bounds" {
    try expectFormat(fromFloat(0.1).?, "0.1");
    try expectFormat(fromFloat(1e-12).?, "0.000000000001");
    try expectFormat(fromFloat(2.5e15).?, "2500000000000000");
    try expectFormat(fromFloat(-101.5).?, "-101.5");
    try expectFormat(fromFloat(0.30000000000000004).?, "0.30000000000000004");
    try std.testing.expect(fromFloat(1e17) == null);
    try std.testing.expect(fromFloat(std.math.inf(f64)) == null);
    try expectFormat(fromFloat(1e-20).?, "0");
}

test "compare aligns scales" {
    try std.testing.expectEqual(std.math.Order.eq, compare(try parse("1.50"), try parse("1.5")));
    try std.testing.expectEqual(std.math.Order.lt, compare(try parse("1.5"), try parse("1.50001")));
    try std.testing.expectEqual(std.math.Order.gt, compare(try parse("2"), try parse("1.999")));
}

test "parse reads scale from fractional digits and round-trips format" {
    var buffer: [64]u8 = undefined;
    for ([_][]const u8{ "12", "1.50", "3.75", "-1.50", "0.005" }) |text| {
        const bits = try parse(text);
        var writer = std.Io.Writer.fixed(&buffer);
        try format(bits, &writer);
        try std.testing.expectEqualStrings(text, writer.buffered());
    }
    try std.testing.expectError(error.Invalid, parse(""));
    try std.testing.expectError(error.Invalid, parse("1.2.3"));
    try std.testing.expectError(error.Invalid, parse("1x"));
}
