//! Host-neutral value formatters for numbers, money, percents, byte sizes, checks, progress,
//! and temporal patterns.

const std = @import("std");
const spec_mod = @import("spec.zig");

const Money = spec_mod.Money;
const TemporalPatternError = spec_mod.TemporalPatternError;

pub const NumberOptions = spec_mod.NumberOptions;
pub const MoneyOptions = spec_mod.MoneyOptions;

pub const Decimal = struct {
    coefficient: i128,
    scale: u8,
};

pub const Number = union(enum) {
    integer: i128,
    decimal: Decimal,
    float: f64,
};

pub const Civil = struct {
    year: i64,
    month: u8,
    day: u8,
    hour: u8 = 0,
    minute: u8 = 0,
    second: u8 = 0,
};

/// The symbol a currency is written with where one is in common use and names the currency
/// on its own: a bare `¥` reads as yen, so the yuan gets the CN¥ ICU uses; the dollar family
/// keeps its country letters. A currency not listed is written as its ISO code and a space
/// (`CHF 1,250.00`), which is always unambiguous.
const currency_symbols = [_]struct { code: []const u8, symbol: []const u8 }{
    .{ .code = "USD", .symbol = "$" },
    .{ .code = "EUR", .symbol = "€" },
    .{ .code = "GBP", .symbol = "£" },
    .{ .code = "JPY", .symbol = "¥" },
    .{ .code = "CNY", .symbol = "CN¥" },
    .{ .code = "INR", .symbol = "₹" },
    .{ .code = "KRW", .symbol = "₩" },
    .{ .code = "BRL", .symbol = "R$" },
    .{ .code = "CAD", .symbol = "CA$" },
    .{ .code = "AUD", .symbol = "A$" },
    .{ .code = "HKD", .symbol = "HK$" },
    .{ .code = "NZD", .symbol = "NZ$" },
    .{ .code = "MXN", .symbol = "MX$" },
    .{ .code = "TWD", .symbol = "NT$" },
    .{ .code = "ILS", .symbol = "₪" },
    .{ .code = "VND", .symbol = "₫" },
    .{ .code = "PHP", .symbol = "₱" },
    .{ .code = "NGN", .symbol = "₦" },
};

/// The text written before a money amount: the currency's symbol, or its code and a space.
pub fn writeCurrencyPrefix(currency: [3]u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    for (currency_symbols) |entry| {
        if (std.mem.eql(u8, entry.code, &currency)) return writer.writeAll(entry.symbol);
    }
    try writer.writeAll(&currency);
    try writer.writeByte(' ');
}

/// The minor unit of a currency: cents for most, none for the yen family, three for the
/// dinar family (ISO 4217).
pub fn currencyFractionDigits(code: []const u8) u8 {
    const zero = [_][]const u8{
        "BIF", "CLP", "DJF", "GNF", "JPY", "KMF", "KRW",
        "PYG", "RWF", "UGX", "VND", "VUV", "XAF", "XOF",
        "XPF",
    };
    for (zero) |currency| if (std.mem.eql(u8, code, currency)) return 0;
    const three = [_][]const u8{ "BHD", "IQD", "JOD", "KWD", "LYD", "OMR", "TND" };
    for (three) |currency| if (std.mem.eql(u8, code, currency)) return 3;
    return 2;
}

/// A money amount as text: grouped at the currency's fraction digits (or abbreviated with
/// K/M/B/T when `money.compact` is set), behind its prefix, with the sign ahead of the prefix
/// (`-$5.00`, `-$450K`). The one writer every renderer uses.
pub fn writeMoney(money: Money, value: Number, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var buffer: [96]u8 = undefined;
    var fixed = std.Io.Writer.fixed(&buffer);
    const frac: u3 = @intCast(@min(money.fraction_digits, 7));
    const options: NumberOptions = if (money.compact) .{
        .min_fraction = 0,
        .max_fraction = frac,
        .grouping = false,
        .compact = true,
    } else .{
        .min_fraction = frac,
        .max_fraction = frac,
        .grouping = true,
    };
    writeNumber(options, value, &fixed) catch return writeCanonicalNumber(value, writer);
    const text = fixed.buffered();
    if (text.len > 0 and text[0] == '-') {
        try writer.writeByte('-');
        try writeCurrencyPrefix(money.currency, writer);
        try writer.writeAll(text[1..]);
    } else {
        try writeCurrencyPrefix(money.currency, writer);
        try writer.writeAll(text);
    }
}

fn decimalToFloat(decimal: Decimal) f64 {
    return @as(f64, @floatFromInt(decimal.coefficient)) /
        std.math.pow(f64, 10.0, @floatFromInt(decimal.scale));
}

/// The deterministic numeric writer shared by language output and editor-backed tables.
/// Parsing and canonical source formatting remain separate.
pub fn writeNumber(
    options: NumberOptions,
    value: Number,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    if (options.compact) {
        const numeric: f64 = switch (value) {
            .integer => |integer| @floatFromInt(integer),
            .float => |float| float,
            .decimal => |decimal| decimalToFloat(decimal),
        };
        if (!std.math.isFinite(numeric)) return writeCanonicalNumber(value, writer);
        return writeCompactNumber(numeric, options, writer);
    }
    return switch (value) {
        .integer => |integer| writeRoundedNumber(integer, 0, options, writer),
        .decimal => |decimal| writeRoundedNumber(
            decimal.coefficient,
            decimal.scale,
            options,
            writer,
        ),
        .float => |float| writeFloatNumber(float, options, writer),
    };
}

pub fn writePercent(
    value: Number,
    fraction_digits: u8,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    const frac: u3 = @intCast(@min(fraction_digits, 7));
    const fixed_opts: NumberOptions = .{ .min_fraction = frac, .max_fraction = frac };
    switch (value) {
        .integer => |integer| {
            if (std.math.mul(i128, integer, 100)) |scaled| {
                try writeRoundedNumber(scaled, 0, fixed_opts, writer);
            } else |_| {
                try writeFloatNumber(@as(f64, @floatFromInt(integer)) * 100.0, fixed_opts, writer);
            }
        },
        .decimal => |decimal| {
            if (decimal.scale >= 2) {
                try writeRoundedNumber(decimal.coefficient, decimal.scale - 2, fixed_opts, writer);
            } else {
                const factor = pow10(2 - decimal.scale).?;
                if (std.math.mul(i128, decimal.coefficient, factor)) |scaled| {
                    try writeRoundedNumber(scaled, 0, fixed_opts, writer);
                } else |_| {
                    try writeFloatNumber(decimalToFloat(decimal) * 100.0, fixed_opts, writer);
                }
            }
        },
        .float => |float| try writeFloatNumber(float * 100.0, fixed_opts, writer),
    }
    try writer.writeByte('%');
}

/// The deterministic byte-count writer for format.size: decimal units (1 KB = 1000 B) with at
/// most one fraction digit and trailing zeros trimmed: "998 B", "1.2 KB", "12 MB". The value
/// itself stays a canonical int: copy and export write the exact count.
pub fn writeByteSize(value: i64, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (@abs(value) < 1_000) return writer.print("{d} B", .{value});
    const units = [_]ScaledUnit{
        .{ .scale = 1_000, .suffix = " KB" },
        .{ .scale = 1_000_000, .suffix = " MB" },
        .{ .scale = 1_000_000_000, .suffix = " GB" },
        .{ .scale = 1_000_000_000_000, .suffix = " TB" },
        .{ .scale = 1_000_000_000_000_000, .suffix = " PB" },
    };
    return writeScaledUnits(@floatFromInt(value), &units, .{ .max_fraction = 1 }, writer);
}

/// Boolean display glyphs for format.check, indexed by the logical value. The value itself
/// stays a canonical bool: copy and export write true/false.
pub const check_glyphs: [2][]const u8 = .{ "—", "✓" };

pub fn writeCheck(value: bool, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll(check_glyphs[@intFromBool(value)]);
}

const weekday_short_names = [_][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };
const weekday_long_names = [_][]const u8{ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" };

/// Renders a 0–6 weekday index (`date.weekday`: 0 = Monday, 6 = Sunday) as a weekday name;
/// out-of-range integers fall back to canonical digits.
pub fn writeWeekday(value: i64, long: bool, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (value < 0 or value > 6) return writer.print("{d}", .{value});
    const idx: usize = @intCast(value);
    try writer.writeAll(if (long) weekday_long_names[idx] else weekday_short_names[idx]);
}

/// The display width a progress cell's face occupies: percent text left, meter track behind.
pub const progress_track_width: u32 = 10;

pub fn writeProgress(value: Number, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var buf: [64]u8 = undefined;
    var fixed: std.Io.Writer = .fixed(&buf);
    if (writePercent(value, 0, &fixed)) {
        const text = fixed.buffered();
        try writer.writeAll(text);
        var pad: u32 = progress_track_width -| @as(u32, @intCast(text.len));
        while (pad > 0) : (pad -= 1) try writer.writeByte(' ');
    } else |_| {
        try writePercent(value, 0, writer);
    }
}

pub fn writeTemporal(
    encoded_pattern: []const u8,
    date: Civil,
    writer: *std.Io.Writer,
) (TemporalPatternError || std.Io.Writer.Error)!void {
    const month_short = [_][]const u8{
        "Jan", "Feb", "Mar", "Apr", "May", "Jun",
        "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    };
    const month_long = [_][]const u8{
        "January", "February", "March",     "April",   "May",      "June",
        "July",    "August",   "September", "October", "November", "December",
    };
    const weekday_short = [_][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };
    const weekday_long = [_][]const u8{ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" };
    var tokens = try spec_mod.temporalPatternIterator(encoded_pattern);
    while (tokens.next()) |token| switch (token.field) {
        .literal => try writer.writeAll(token.literal),
        .year => try writer.print("{d}", .{date.year}),
        .year_two_digit => try writer.print("{d:0>2}", .{
            @as(u64, @intCast(@mod(date.year, 100))),
        }),
        .year_four_digit => {
            if (date.year < 0) try writer.writeByte('-');
            try writer.print("{d:0>4}", .{@abs(date.year)});
        },
        .month => try writer.print("{d}", .{date.month}),
        .month_two_digit => try writer.print("{d:0>2}", .{date.month}),
        .month_short => if (date.month >= 1 and date.month <= 12)
            try writer.writeAll(month_short[date.month - 1])
        else
            try writer.print("{d}", .{date.month}),
        .month_long => if (date.month >= 1 and date.month <= 12)
            try writer.writeAll(month_long[date.month - 1])
        else
            try writer.print("{d}", .{date.month}),
        .day => try writer.print("{d}", .{date.day}),
        .day_two_digit => try writer.print("{d:0>2}", .{date.day}),
        .hour => try writer.print("{d}", .{date.hour}),
        .hour_two_digit => try writer.print("{d:0>2}", .{date.hour}),
        .hour12 => try writer.print("{d}", .{(date.hour + 11) % 12 + 1}),
        .hour12_two_digit => try writer.print("{d:0>2}", .{(date.hour + 11) % 12 + 1}),
        .minute => try writer.print("{d}", .{date.minute}),
        .minute_two_digit => try writer.print("{d:0>2}", .{date.minute}),
        .second => try writer.print("{d}", .{date.second}),
        .second_two_digit => try writer.print("{d:0>2}", .{date.second}),
        // Deterministic English until an explicit document locale exists, like month names.
        .half_day => try writer.writeAll(if (date.hour < 12) "AM" else "PM"),
        .weekday_short => try writer.writeAll(weekday_short[weekdayIndex(date)]),
        .weekday_long => try writer.writeAll(weekday_long[weekdayIndex(date)]),
    };
    if (!tokens.isValid()) return error.InvalidProgram;
}

/// 0 = Monday ... 6 = Sunday for a civil date (Sakamoto's formula); an impossible month or day
/// reads as Monday. This module is a leaf shared with the editor, so it cannot reach the
/// calendar in `runtime/temporal.zig`; tests pin the two against each other's dates.
fn weekdayIndex(date: Civil) usize {
    if (date.month < 1 or date.month > 12 or date.day < 1 or date.day > 31) return 0;
    const offsets = [_]i64{ 0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4 };
    const y = date.year - @as(i64, if (date.month < 3) 1 else 0);
    const sunday_first = @mod(y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) + offsets[date.month - 1] + date.day, 7);
    return @intCast(@mod(sunday_first + 6, 7));
}

fn writeRoundedNumber(
    source_coefficient: i128,
    source_scale: u8,
    options: NumberOptions,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    var coefficient = source_coefficient;
    var scale = options.max_fraction;
    if (source_scale < scale) {
        const factor = pow10(scale - source_scale).?;
        coefficient = std.math.mul(i128, coefficient, factor) catch {
            return writeFloatNumber(decimalToFloat(.{ .coefficient = source_coefficient, .scale = source_scale }), options, writer);
        };
    } else if (source_scale > scale) {
        const shift = source_scale - scale;
        if (shift > max_pow10_exp) {
            coefficient = 0;
        } else {
            const divisor = pow10(shift).?;
            const quotient = @divTrunc(coefficient, divisor);
            const remainder = @abs(@rem(coefficient, divisor));
            coefficient = quotient;
            if (remainder * 2 >= @as(u128, @intCast(divisor)))
                coefficient += if (source_coefficient < 0) -1 else 1;
        }
    }
    while (scale > options.min_fraction and @rem(coefficient, 10) == 0) {
        coefficient = @divTrunc(coefficient, 10);
        scale -= 1;
    }
    return writeFixedNumber(
        coefficient,
        scale,
        options.grouping,
        options.always_sign,
        writer,
    );
}

fn writeFloatNumber(
    value: f64,
    options: NumberOptions,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    if (!std.math.isFinite(value)) return writeCanonicalNumber(.{ .float = value }, writer);
    const factor: f64 = @floatFromInt(pow10(options.max_fraction).?);
    const scaled = value * factor;
    if (@abs(scaled) > 1.0e30) return writeCanonicalNumber(.{ .float = value }, writer);
    const coefficient: i128 = @round(scaled);
    return writeRoundedNumber(coefficient, options.max_fraction, options, writer);
}

const ScaledUnit = struct { scale: f64, suffix: []const u8 };

fn writeScaledUnits(
    value: f64,
    units: []const ScaledUnit,
    options: NumberOptions,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    const magnitude = @abs(value);
    var idx: usize = 0;
    while (idx + 1 < units.len and magnitude >= units[idx + 1].scale) : (idx += 1) {}

    const factor: f64 = @floatFromInt(pow10(options.max_fraction).?);
    var scaled = value / units[idx].scale;
    if (idx + 1 < units.len and @round(@abs(scaled) * factor) >= 1_000.0 * factor) {
        idx += 1;
        scaled = value / units[idx].scale;
    }

    var scaled_options = options;
    scaled_options.grouping = false;
    scaled_options.compact = false;
    try writeFloatNumber(scaled, scaled_options, writer);
    try writer.writeAll(units[idx].suffix);
}

fn writeCompactNumber(
    value: f64,
    options: NumberOptions,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    const units = [_]ScaledUnit{
        .{ .scale = 1, .suffix = "" },
        .{ .scale = 1_000, .suffix = "K" },
        .{ .scale = 1_000_000, .suffix = "M" },
        .{ .scale = 1_000_000_000, .suffix = "B" },
        .{ .scale = 1_000_000_000_000, .suffix = "T" },
    };
    return writeScaledUnits(value, &units, options, writer);
}

fn writeFixedNumber(
    coefficient: i128,
    scale: u8,
    grouping: bool,
    always_sign: bool,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    if (coefficient < 0)
        try writer.writeByte('-')
    else if (always_sign)
        try writer.writeByte('+');
    const magnitude: u128 = @abs(coefficient);
    const divisor: u128 = @intCast(pow10(scale) orelse {
        return writer.print("{d}", .{decimalToFloat(.{ .coefficient = coefficient, .scale = scale })});
    });
    const whole = magnitude / divisor;
    var whole_buffer: [64]u8 = undefined;
    var whole_writer = std.Io.Writer.fixed(&whole_buffer);
    try whole_writer.print("{d}", .{whole});
    const whole_text = whole_writer.buffered();
    for (whole_text, 0..) |byte, index| {
        if (grouping and index != 0 and (whole_text.len - index) % 3 == 0)
            try writer.writeByte(',');
        try writer.writeByte(byte);
    }
    if (scale == 0) return;
    try writer.writeByte('.');
    const fraction = magnitude % divisor;
    var place = divisor / 10;
    while (place > 0) : (place /= 10)
        try writer.writeByte(@intCast('0' + (fraction / place) % 10));
}

fn writeCanonicalNumber(value: Number, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    return switch (value) {
        .integer => |integer| writer.print("{d}", .{integer}),
        .float => |float| writer.print("{d}", .{float}),
        .decimal => |decimal| writeFixedNumber(
            decimal.coefficient,
            decimal.scale,
            false,
            false,
            writer,
        ),
    };
}

const max_pow10_exp = 38;

const pow10_table: [max_pow10_exp + 1]i128 = blk: {
    var table: [max_pow10_exp + 1]i128 = undefined;
    var value: i128 = 1;
    for (&table) |*slot| {
        slot.* = value;
        value *%= 10;
    }
    break :blk table;
};

fn pow10(exponent: u8) ?i128 {
    if (exponent > max_pow10_exp) return null;
    return pow10_table[exponent];
}

test "weekday names follow the calendar" {
    // 1970-01-01 was a Thursday, 2025-06-18 a Wednesday, 2000-02-29 a Tuesday, 2026-11-01 a Sunday.
    try std.testing.expectEqual(@as(usize, 3), weekdayIndex(.{ .year = 1970, .month = 1, .day = 1 }));
    try std.testing.expectEqual(@as(usize, 2), weekdayIndex(.{ .year = 2025, .month = 6, .day = 18 }));
    try std.testing.expectEqual(@as(usize, 1), weekdayIndex(.{ .year = 2000, .month = 2, .day = 29 }));
    try std.testing.expectEqual(@as(usize, 6), weekdayIndex(.{ .year = 2026, .month = 11, .day = 1 }));
    var buffer: [spec_mod.temporal_pattern_max_encoded_len]u8 = undefined;
    const program = try spec_mod.compileTemporalPattern(&buffer, "EEE d MMM", .date);
    var out: [32]u8 = undefined;
    var writer = std.Io.Writer.fixed(&out);
    try writeTemporal(program, .{ .year = 2026, .month = 11, .day = 1 }, &writer);
    try std.testing.expectEqualStrings("Sun 1 Nov", writer.buffered());
    writer = std.Io.Writer.fixed(&out);
    try writeTemporal(try spec_mod.compileTemporalPattern(&buffer, "EEEE", .date), .{ .year = 2025, .month = 6, .day = 18 }, &writer);
    try std.testing.expectEqualStrings("Wednesday", writer.buffered());
    try std.testing.expectError(error.InvalidField, spec_mod.compileTemporalPattern(&buffer, "EEE", .time));
}

test "money writes the symbol and keeps the sign first" {
    var out: [32]u8 = undefined;
    var writer = std.Io.Writer.fixed(&out);
    try writeMoney(.{ .currency = "USD".*, .fraction_digits = 2 }, .{ .integer = 1250 }, &writer);
    try std.testing.expectEqualStrings("$1,250.00", writer.buffered());
    writer = std.Io.Writer.fixed(&out);
    try writeMoney(.{ .currency = "CHF".*, .fraction_digits = 2 }, .{ .integer = -5 }, &writer);
    try std.testing.expectEqualStrings("-CHF 5.00", writer.buffered());
    writer = std.Io.Writer.fixed(&out);
    try writeMoney(.{ .currency = "JPY".*, .fraction_digits = 0 }, .{ .integer = 1200 }, &writer);
    try std.testing.expectEqualStrings("¥1,200", writer.buffered());
    writer = std.Io.Writer.fixed(&out);
    try writeMoney(.{ .currency = "USD".*, .fraction_digits = 1, .compact = true }, .{ .integer = 1_250_000 }, &writer);
    try std.testing.expectEqualStrings("$1.3M", writer.buffered());
    writer = std.Io.Writer.fixed(&out);
    try writeMoney(.{ .currency = "USD".*, .fraction_digits = 1, .compact = true }, .{ .integer = -450_000 }, &writer);
    try std.testing.expectEqualStrings("-$450K", writer.buffered());
    writer = std.Io.Writer.fixed(&out);
    try writeMoney(.{ .currency = "CHF".*, .fraction_digits = 2, .compact = true }, .{ .integer = -1_250_000 }, &writer);
    try std.testing.expectEqualStrings("-CHF 1.25M", writer.buffered());
    writer = std.Io.Writer.fixed(&out);
    try writeMoney(.{ .currency = "USD".*, .fraction_digits = 1, .compact = true }, .{ .integer = 999_950 }, &writer);
    try std.testing.expectEqualStrings("$1M", writer.buffered());
    writer = std.Io.Writer.fixed(&out);
    try writeMoney(.{ .currency = "USD".*, .fraction_digits = 1, .compact = true }, .{ .integer = 950 }, &writer);
    try std.testing.expectEqualStrings("$950", writer.buffered());
}

test "temporal writer renders clock fields" {
    var buffer: [spec_mod.temporal_pattern_max_encoded_len]u8 = undefined;
    const civil: Civil = .{ .year = 2026, .month = 8, .day = 2, .hour = 14, .minute = 3, .second = 7 };
    var out: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&out);
    try writeTemporal(try spec_mod.compileTemporalPattern(&buffer, "MMM d, HH:mm", .timestamp), civil, &writer);
    try std.testing.expectEqualStrings("Aug 2, 14:03", writer.buffered());

    writer = std.Io.Writer.fixed(&out);
    try writeTemporal(try spec_mod.compileTemporalPattern(&buffer, "h:mm:ss a", .timestamp), civil, &writer);
    try std.testing.expectEqualStrings("2:03:07 PM", writer.buffered());

    writer = std.Io.Writer.fixed(&out);
    try writeTemporal(try spec_mod.compileTemporalPattern(&buffer, "hh a", .time), .{ .year = 0, .month = 1, .day = 1, .hour = 0 }, &writer);
    try std.testing.expectEqualStrings("12 AM", writer.buffered());
}

test "byte sizes render with decimal units and one trimmed fraction digit" {
    const cases = [_]struct { value: i64, expected: []const u8 }{
        .{ .value = 0, .expected = "0 B" },
        .{ .value = 998, .expected = "998 B" },
        .{ .value = 1_000, .expected = "1 KB" },
        .{ .value = 1_250, .expected = "1.3 KB" },
        .{ .value = 12_000, .expected = "12 KB" },
        .{ .value = 1_250_000, .expected = "1.3 MB" },
        .{ .value = 3_400_000_000, .expected = "3.4 GB" },
        .{ .value = 1_100_000_000_000, .expected = "1.1 TB" },
        .{ .value = 2_000_000_000_000_000, .expected = "2 PB" },
        .{ .value = -1_250, .expected = "-1.3 KB" },
    };
    for (cases) |case| {
        var out: [32]u8 = undefined;
        var writer = std.Io.Writer.fixed(&out);
        try writeByteSize(case.value, &writer);
        try std.testing.expectEqualStrings(case.expected, writer.buffered());
    }
}

test "byte size and compact numbers promote cleanly across rounding boundaries" {
    var out: [32]u8 = undefined;
    var writer = std.Io.Writer.fixed(&out);
    try writeByteSize(999_950, &writer);
    try std.testing.expectEqualStrings("1 MB", writer.buffered());

    writer = std.Io.Writer.fixed(&out);
    try writeNumber(.{ .compact = true, .max_fraction = 1 }, .{ .integer = 999_950 }, &writer);
    try std.testing.expectEqualStrings("1M", writer.buffered());

    writer = std.Io.Writer.fixed(&out);
    try writeNumber(.{ .compact = true, .max_fraction = 0 }, .{ .float = 999.9 }, &writer);
    try std.testing.expectEqualStrings("1K", writer.buffered());
}

test "weekday index formats Mon..Sun and falls back outside 0..6" {
    var out: [16]u8 = undefined;
    var writer = std.Io.Writer.fixed(&out);
    try writeWeekday(0, false, &writer);
    try std.testing.expectEqualStrings("Mon", writer.buffered());
    writer = std.Io.Writer.fixed(&out);
    try writeWeekday(6, false, &writer);
    try std.testing.expectEqualStrings("Sun", writer.buffered());
    writer = std.Io.Writer.fixed(&out);
    try writeWeekday(2, true, &writer);
    try std.testing.expectEqualStrings("Wednesday", writer.buffered());
    writer = std.Io.Writer.fixed(&out);
    try writeWeekday(9, false, &writer);
    try std.testing.expectEqualStrings("9", writer.buffered());
}
