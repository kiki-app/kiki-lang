//! Order-preserving i64 temporal scalars:
//! - `date`: days since 1970-01-01 UTC
//! - `time`: microseconds since midnight in `[0, us_per_day)`
//! - `timestamp`: microseconds since 1970-01-01T00:00 UTC (instant; civil fields take a `Zone`)
//! - `duration`: microseconds

const std = @import("std");

pub const us_per_ms: i64 = 1_000;
pub const us_per_s: i64 = 1_000_000;
pub const us_per_min: i64 = 60 * us_per_s;
pub const us_per_hour: i64 = 60 * us_per_min;
pub const us_per_day: i64 = 24 * us_per_hour;

pub const Kind = enum { date, time, timestamp, duration };

pub const ParseError = error{Invalid};

// Civil calendar (Howard Hinnant's branch-free algorithms)

pub const Civil = struct { year: i64, month: u32, day: u32 };

pub fn daysFromCivil(c: Civil) i64 {
    const y = c.year - @as(i64, if (c.month <= 2) 1 else 0);
    const era = @divFloor(if (y >= 0) y else y - 399, 400);
    const yoe: i64 = y - era * 400;
    const m: i64 = c.month;
    const doy = @divTrunc(153 * (m + (if (m > 2) @as(i64, -3) else 9)) + 2, 5) + @as(i64, c.day) - 1;
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub const min_year: i64 = -294_000;
pub const max_year: i64 = 294_000;
const min_days: i64 = daysFromCivil(.{ .year = min_year, .month = 1, .day = 1 });
const max_days: i64 = daysFromCivil(.{ .year = max_year, .month = 12, .day = 31 });

fn clampDays(days: i128) i64 {
    return @intCast(std.math.clamp(days, @as(i128, min_days), @as(i128, max_days)));
}

fn clampI64(value: i128) i64 {
    return @intCast(std.math.clamp(value, @as(i128, std.math.minInt(i64)), @as(i128, std.math.maxInt(i64))));
}

fn civilFromDays(z_in: i64) Civil {
    const z: i128 = @as(i128, z_in) + 719468;
    const era = @divFloor(if (z >= 0) z else z - 146096, 146097);
    const doe: i128 = z - era * 146097;
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp = @divTrunc(5 * doy + 2, 153);
    const day = doy - @divTrunc(153 * mp + 2, 5) + 1;
    const month = if (mp < 10) mp + 3 else mp - 9;
    return .{ .year = clampI64(y + @as(i128, if (month <= 2) 1 else 0)), .month = @intCast(month), .day = @intCast(day) };
}

// Field accessors (a date is days since 1970-01-01)

pub fn yearOf(days: i64) i64 {
    return civilFromDays(days).year;
}

pub fn monthOf(days: i64) i64 {
    return civilFromDays(days).month;
}

pub fn dayOf(days: i64) i64 {
    return civilFromDays(days).day;
}

/// Day of week as 0 = Monday ... 6 = Sunday (1970-01-01 was a Thursday).
pub fn weekdayOf(days: i64) i64 {
    return @mod(days + 3, 7);
}

/// The Monday of a date's week.
pub fn weekStart(days: i64) i64 {
    return days - weekdayOf(days);
}

/// Whole days in a duration, truncating toward zero: 36h is 1 day, -36h is -1.
pub fn durationDays(us: i64) i64 {
    return @divTrunc(us, us_per_day);
}

pub fn durationHours(us: i64) i64 {
    return @divTrunc(us, us_per_hour);
}

pub fn durationMinutes(us: i64) i64 {
    return @divTrunc(us, us_per_min);
}

pub fn durationSeconds(us: i64) i64 {
    return @divTrunc(us, us_per_s);
}

/// The calendar quarter of a date, 1-4.
pub fn quarterOf(days: i64) i64 {
    return @divTrunc(@as(i64, civilFromDays(days).month) - 1, 3) + 1;
}

fn isLeapYear(year: i64) bool {
    return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
}

fn daysInMonthOf(year: i64, month: u32) u32 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeapYear(year)) 29 else 28,
        else => unreachable,
    };
}

/// The number of days in a date's calendar month.
pub fn daysInMonth(days: i64) i64 {
    const c = civilFromDays(days);
    return daysInMonthOf(c.year, c.month);
}

/// A validated civil date; impossible dates like 2025-02-31 are rejected, as are years
/// outside the i64-microsecond timestamp span (~±294000) so downstream day/microsecond
/// arithmetic cannot overflow.
pub fn dateOf(year: i64, month: i64, day: i64) ParseError!i64 {
    if (year < min_year or year > max_year) return error.Invalid;
    if (month < 1 or month > 12) return error.Invalid;
    if (day < 1 or day > daysInMonthOf(year, @intCast(month))) return error.Invalid;
    return daysFromCivil(.{ .year = year, .month = @intCast(month), .day = @intCast(day) });
}

/// Shifts a date by `n` calendar days, clamped to the representable `[min_days, max_days]` span.
pub fn addDays(days: i64, n: i64) i64 {
    return clampDays(@as(i128, days) + @as(i128, n));
}

/// Shifts by calendar months, clamping the day to the target month's length
/// (Jan 31 + 1 month = Feb 28/29), the SQL/Java convention.
pub fn addMonths(days: i64, n: i64) i64 {
    const c = civilFromDays(days);
    const total: i128 = @as(i128, c.year) * 12 + @as(i128, c.month) - 1 + @as(i128, n);
    const raw_year = @divFloor(total, 12);
    if (raw_year < min_year) return min_days;
    if (raw_year > max_year) return max_days;
    const year: i64 = @intCast(raw_year);
    const month: u32 = @intCast(@mod(total, 12) + 1);
    const day = @min(c.day, daysInMonthOf(year, month));
    return daysFromCivil(.{ .year = year, .month = month, .day = day });
}

/// Shifts a date by Monday-Friday workdays, skipping Saturdays and Sundays. Zero leaves the date
/// as it is; positive `n` lands on the nth workday after `days`, negative `n` on the nth before.
pub fn addWorkdays(days: i64, n: i64) i64 {
    if (n == 0) return days;
    const w = weekdayOf(days);
    if (n > 0) {
        var base: i128 = days;
        var w0 = w;
        var rem: i128 = n;
        if (w >= 5) {
            base += 7 - w;
            w0 = 0;
            rem -= 1;
        }
        const weeks = @divTrunc(rem, 5);
        const extra = @rem(rem, 5);
        return clampDays(base + weeks * 7 + extra + (if (w0 + extra >= 5) @as(i128, 2) else 0));
    }
    var base: i128 = days;
    var w0 = w;
    var rem: i128 = -@as(i128, n);
    if (w >= 5) {
        base -= w - 4;
        w0 = 4;
        rem -= 1;
    }
    const weeks = @divTrunc(rem, 5);
    const extra = @rem(rem, 5);
    return clampDays(base - weeks * 7 - extra - (if (w0 - extra < 0) @as(i128, 2) else 0));
}

/// Whole calendar months from `start_days` to `end_days` (negative when `end_days` is earlier).
/// A month ticks over once `end`'s day of month reaches `start`'s.
pub fn monthsBetween(start_days: i64, end_days: i64) i64 {
    if (end_days < start_days) return -monthsBetween(end_days, start_days);
    const a = civilFromDays(start_days);
    const b = civilFromDays(end_days);
    const months = (b.year - a.year) * 12 + (@as(i64, b.month) - @as(i64, a.month));
    return months - (if (b.day < a.day) @as(i64, 1) else 0);
}

/// The first day of a date's month.
pub fn monthStart(days: i64) i64 {
    const c = civilFromDays(days);
    return daysFromCivil(.{ .year = c.year, .month = c.month, .day = 1 });
}

/// The last day of a date's month.
pub fn monthEnd(days: i64) i64 {
    const c = civilFromDays(days);
    return daysFromCivil(.{ .year = c.year, .month = c.month, .day = daysInMonthOf(c.year, c.month) });
}

// Time zones.

/// A time zone as a host-supplied rule table: the offset in effect before the first
/// transition, then sorted (instant, offset-from-then-on) pairs. The engine never reads a tz
/// database: hosts compile one (from the OS or Intl) so the math here stays deterministic.
/// UTC and fixed offsets are the degenerate no-transition case.
pub const Zone = struct {
    /// Microseconds east of UTC before the first transition (or always, with no transitions).
    base_offset_us: i64 = 0,
    /// Sorted by `at_us`; from each instant on, its offset applies.
    transitions: []const Transition = &.{},

    pub const Transition = struct { at_us: i64, offset_us: i64 };

    pub const utc: Zone = .{};

    pub fn fixed(offset_us: i64) Zone {
        return .{ .base_offset_us = offset_us };
    }

    /// The UTC offset in effect at an instant.
    pub fn offsetAt(self: Zone, ts_us: i64) i64 {
        var lo: usize = 0;
        var hi = self.transitions.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.transitions[mid].at_us <= ts_us) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) self.base_offset_us else self.transitions[lo - 1].offset_us;
    }
};

// Clock accessors (a time is microseconds since midnight)

pub fn hourOf(time_us: i64) i64 {
    return @divTrunc(time_us, us_per_hour);
}

pub fn minuteOf(time_us: i64) i64 {
    return @mod(@divTrunc(time_us, us_per_min), 60);
}

pub fn secondOf(time_us: i64) i64 {
    return @mod(@divTrunc(time_us, us_per_s), 60);
}

/// The civil date a timestamp reads as in a zone.
pub fn timestampDate(ts_us: i64, zone: Zone) i64 {
    const shifted: i128 = @as(i128, ts_us) + @as(i128, zone.offsetAt(ts_us));
    return @intCast(@divFloor(shifted, us_per_day));
}

/// The clock time a timestamp reads as in a zone.
pub fn timestampTime(ts_us: i64, zone: Zone) i64 {
    const shifted: i128 = @as(i128, ts_us) + @as(i128, zone.offsetAt(ts_us));
    return @intCast(@mod(shifted, us_per_day));
}

/// The instant whose wall clock in `zone` reads `days` + `time_us`: the inverse of the two
/// splits above, so display-zone edits round-trip. At a DST gap or overlap the offset in
/// effect at the guessed instant wins, keeping the result deterministic.
pub fn instantFrom(days: i64, time_us: i64, zone: Zone) i64 {
    const naive = combine(days, time_us);
    const guess = clampI64(@as(i128, naive) - @as(i128, zone.offsetAt(naive)));
    return clampI64(@as(i128, naive) - @as(i128, zone.offsetAt(guess)));
}

// Affine arithmetic helpers.

pub fn dateDiff(a_days: i64, b_days: i64) i64 {
    return clampI64((@as(i128, a_days) - @as(i128, b_days)) * us_per_day);
}

/// date ± duration stays a date by dropping the sub-day remainder (truncating toward zero).
pub fn dateAdd(days: i64, dur_us: i64) i64 {
    return clampDays(@as(i128, days) + @as(i128, @divTrunc(dur_us, us_per_day)));
}

/// time ± duration wraps within the day, so 23:00 + 2h = 01:00.
pub fn timeAdd(time_us: i64, dur_us: i64) i64 {
    return @mod(@mod(time_us, us_per_day) + @rem(dur_us, us_per_day), us_per_day);
}

pub fn combine(days: i64, time_us: i64) i64 {
    return clampI64(@as(i128, days) * us_per_day + @as(i128, time_us));
}

// Classification.

/// Recognizes which temporal shape a numeric-literal lexeme is, or null if it is not temporal
/// (an int/float/decimal). Structural only; parse validates field ranges.
/// A timestamp is date T time (2025-12-31T23:59:59); a single token, since the lexer slurps
/// digits, -, T, and :. A bare - means date, a bare : means time, both (a date carrying a
/// T-joined clock) means timestamp.
pub fn classify(text: []const u8) ?Kind {
    const has_colon = std.mem.findScalar(u8, text, ':') != null;
    const has_dash = std.mem.findScalar(u8, text, '-') != null;
    if (has_dash and has_colon) return .timestamp;
    if (has_colon) return .time;
    if (has_dash) return if (looksLikeDate(text)) .date else null;
    if (looksLikeDuration(text)) return .duration;
    return null;
}

fn looksLikeDate(text: []const u8) bool {
    var parts: usize = 1;
    for (text) |c| {
        if (c == '-') parts += 1 else if (c < '0' or c > '9') return false;
    }
    return parts == 3;
}

fn looksLikeDuration(text: []const u8) bool {
    _ = parseDuration(text) catch return false;
    return true;
}

// Parsing.

fn parseField(text: []const u8) ParseError!i64 {
    if (text.len == 0) return error.Invalid;
    var value: i64 = 0;
    for (text) |c| {
        if (c < '0' or c > '9') return error.Invalid;
        const shifted = std.math.mul(i64, value, 10) catch return error.Invalid;
        value = std.math.add(i64, shifted, c - '0') catch return error.Invalid;
    }
    return value;
}

pub fn parseDate(text: []const u8) ParseError!i64 {
    var it = std.mem.splitScalar(u8, text, '-');
    const y = try parseField(it.next() orelse return error.Invalid);
    const mo = try parseField(it.next() orelse return error.Invalid);
    const d = try parseField(it.next() orelse return error.Invalid);
    if (it.next() != null) return error.Invalid;
    return dateOf(y, mo, d);
}

const month_names_short = [_][]const u8{ "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec" };
const month_names_full = [_][]const u8{ "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december" };

fn parseDigitsExact(text: []const u8, pos: *usize, count: usize) ParseError!i64 {
    if (pos.* + count > text.len) return error.Invalid;
    const val = try parseField(text[pos.* .. pos.* + count]);
    pos.* += count;
    return val;
}

fn parseDigits1or2(text: []const u8, pos: *usize) ParseError!i64 {
    if (pos.* >= text.len or text[pos.*] < '0' or text[pos.*] > '9') return error.Invalid;
    const start = pos.*;
    pos.* += 1;
    if (pos.* < text.len and text[pos.*] >= '0' and text[pos.*] <= '9') pos.* += 1;
    return parseField(text[start..pos.*]);
}

fn matchMonthName(text: []const u8, pos: *usize, names: []const []const u8) ParseError!i64 {
    for (names, 1..) |name, idx| {
        if (pos.* + name.len <= text.len and std.ascii.eqlIgnoreCase(text[pos.* .. pos.* + name.len], name)) {
            pos.* += name.len;
            return @intCast(idx);
        }
    }
    return error.Invalid;
}

/// Parses a date using format tokens matching `std/format.date`: `yyyy`, `yy`, `MMMM`, `MMM`,
/// `MM`, `M`, `dd`, `d`, and literal characters.
pub fn parseDateWith(pattern: []const u8, text: []const u8) ParseError!i64 {
    var pi: usize = 0;
    var ti: usize = 0;
    var year_val: ?i64 = null;
    var month_val: ?i64 = null;
    var day_val: ?i64 = null;

    while (pi < pattern.len) {
        if (std.mem.startsWith(u8, pattern[pi..], "yyyy")) {
            year_val = try parseDigitsExact(text, &ti, 4);
            pi += 4;
        } else if (std.mem.startsWith(u8, pattern[pi..], "yy")) {
            year_val = 2000 + try parseDigitsExact(text, &ti, 2);
            pi += 2;
        } else if (std.mem.startsWith(u8, pattern[pi..], "MMMM")) {
            month_val = try matchMonthName(text, &ti, &month_names_full);
            pi += 4;
        } else if (std.mem.startsWith(u8, pattern[pi..], "MMM")) {
            month_val = try matchMonthName(text, &ti, &month_names_short);
            pi += 3;
        } else if (std.mem.startsWith(u8, pattern[pi..], "MM")) {
            month_val = try parseDigitsExact(text, &ti, 2);
            pi += 2;
        } else if (pattern[pi] == 'M') {
            month_val = try parseDigits1or2(text, &ti);
            pi += 1;
        } else if (std.mem.startsWith(u8, pattern[pi..], "dd")) {
            day_val = try parseDigitsExact(text, &ti, 2);
            pi += 2;
        } else if (pattern[pi] == 'd') {
            day_val = try parseDigits1or2(text, &ti);
            pi += 1;
        } else {
            if (ti >= text.len or text[ti] != pattern[pi]) return error.Invalid;
            pi += 1;
            ti += 1;
        }
    }
    if (ti != text.len) return error.Invalid;
    const y = year_val orelse return error.Invalid;
    const mo = month_val orelse return error.Invalid;
    const d = day_val orelse return error.Invalid;
    return dateOf(y, mo, d);
}

/// HH:MM[:SS[.ffffff]], microsecond resolution; extra fractional digits truncate.
pub fn parseTime(text: []const u8) ParseError!i64 {
    var it = std.mem.splitScalar(u8, text, ':');
    const h = try parseField(it.next() orelse return error.Invalid);
    const mi = try parseField(it.next() orelse return error.Invalid);
    var s: i64 = 0;
    var frac_us: i64 = 0;
    if (it.next()) |sec_field| {
        if (std.mem.findScalar(u8, sec_field, '.')) |dot| {
            s = try parseField(sec_field[0..dot]);
            const frac = sec_field[dot + 1 ..];
            if (frac.len == 0) return error.Invalid;
            var scale: i64 = us_per_s;
            for (frac) |c| {
                if (c < '0' or c > '9') return error.Invalid;
                scale = @divTrunc(scale, 10);
                frac_us += @as(i64, c - '0') * scale;
            }
        } else {
            s = try parseField(sec_field);
        }
    }
    if (it.next() != null) return error.Invalid;
    if (h > 23 or mi > 59 or s > 59) return error.Invalid;
    return h * us_per_hour + mi * us_per_min + s * us_per_s + frac_us;
}

/// The date ends at the first separator: T is canonical, space and a bare : are also accepted
/// so an ISO/CSV 2025-12-31 23:59:59 or 2025-12-31:23:59:59 string ingests too.
pub fn parseTimestamp(text: []const u8) ParseError!i64 {
    const sep = std.mem.findAny(u8, text, "T: ") orelse return error.Invalid;
    const days = try parseDate(text[0..sep]);
    const time_us = try parseTime(text[sep + 1 ..]);
    const day_us = std.math.mul(i64, days, us_per_day) catch return error.Invalid;
    return std.math.add(i64, day_us, time_us) catch return error.Invalid;
}

pub fn parseDuration(text: []const u8) ParseError!i64 {
    if (text.len == 0) return error.Invalid;
    var total: i64 = 0;
    var i: usize = 0;
    var saw_unit = false;
    while (i < text.len) {
        const digit_start = i;
        while (i < text.len and text[i] >= '0' and text[i] <= '9') i += 1;
        if (i == digit_start) return error.Invalid;
        const magnitude = try parseField(text[digit_start..i]);
        const unit_start = i;
        while (i < text.len and ((text[i] >= 'a' and text[i] <= 'z') or (text[i] >= 'A' and text[i] <= 'Z'))) i += 1;
        const unit = text[unit_start..i];
        const scale: i64 = if (std.mem.eql(u8, unit, "w"))
            7 * us_per_day
        else if (std.mem.eql(u8, unit, "d"))
            us_per_day
        else if (std.mem.eql(u8, unit, "h"))
            us_per_hour
        else if (std.mem.eql(u8, unit, "m"))
            us_per_min
        else if (std.mem.eql(u8, unit, "s"))
            us_per_s
        else if (std.mem.eql(u8, unit, "ms"))
            us_per_ms
        else if (std.mem.eql(u8, unit, "us"))
            1
        else
            return error.Invalid;
        const scaled = std.math.mul(i64, magnitude, scale) catch return error.Invalid;
        total = std.math.add(i64, total, scaled) catch return error.Invalid;
        saw_unit = true;
    }
    if (!saw_unit) return error.Invalid;
    return total;
}

// Canonical formatting.

fn formatCivil(days: i64, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const c = civilFromDays(days);
    if (c.year < 0) try writer.writeByte('-');
    try writer.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ @abs(c.year), c.month, c.day });
}

fn formatClock(time_us: i64, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const h: u64 = @intCast(@divTrunc(time_us, us_per_hour));
    const mi: u64 = @intCast(@divTrunc(@mod(time_us, us_per_hour), us_per_min));
    const s: u64 = @intCast(@divTrunc(@mod(time_us, us_per_min), us_per_s));
    try writer.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ h, mi, s });
    const frac = @mod(time_us, us_per_s);
    if (frac != 0) {
        var digits: [6]u8 = undefined;
        var v: i64 = frac;
        var k: usize = 6;
        while (k > 0) {
            k -= 1;
            digits[k] = @intCast('0' + @mod(v, 10));
            v = @divTrunc(v, 10);
        }
        var end: usize = 6;
        while (end > 1 and digits[end - 1] == '0') end -= 1;
        try writer.print(".{s}", .{digits[0..end]});
    }
}

pub fn formatDate(days: i64, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try formatCivil(days, writer);
}

pub fn formatTime(time_us: i64, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try formatClock(time_us, writer);
}

pub fn formatTimestamp(ts_us: i64, zone: Zone, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const shifted: i128 = @as(i128, ts_us) + @as(i128, zone.offsetAt(ts_us));
    const days: i64 = @intCast(@divFloor(shifted, us_per_day));
    const clock: i64 = @intCast(@mod(shifted, us_per_day));
    try formatCivil(days, writer);
    try writer.writeByte('T');
    try formatClock(clock, writer);
}

pub fn formatDuration(dur_us: i64, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (dur_us == 0) return writer.writeAll("0s");
    if (dur_us < 0) try writer.writeByte('-');
    var rem = @abs(dur_us);
    const units = [_]struct { scale: i64, suffix: []const u8 }{
        .{ .scale = us_per_day, .suffix = "d" },
        .{ .scale = us_per_hour, .suffix = "h" },
        .{ .scale = us_per_min, .suffix = "m" },
        .{ .scale = us_per_s, .suffix = "s" },
        .{ .scale = us_per_ms, .suffix = "ms" },
        .{ .scale = 1, .suffix = "us" },
    };
    for (units) |u| {
        const scale: u64 = @intCast(u.scale);
        const n = rem / scale;
        if (n != 0) {
            try writer.print("{d}{s}", .{ n, u.suffix });
            rem -= n * scale;
        }
    }
}

fn expectFmt(comptime f: anytype, value: i64, text: []const u8) !void {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try f(value, &writer);
    try std.testing.expectEqualStrings(text, writer.buffered());
}

fn formatTimestampUtc(value: i64, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    return formatTimestamp(value, .utc, writer);
}

test "date round-trips through civil calendar" {
    try std.testing.expectEqual(@as(i64, 0), try parseDate("1970-01-01"));
    try expectFmt(formatDate, 0, "1970-01-01");
    for ([_][]const u8{ "2025-12-31", "2000-02-29", "1999-01-01", "2024-06-15" }) |t| {
        try expectFmt(formatDate, try parseDate(t), t);
    }
    try std.testing.expectError(error.Invalid, parseDate("2025-13-01"));
    try std.testing.expectError(error.Invalid, parseDate("2025-01"));
}

test "time parses and formats to microsecond resolution" {
    try expectFmt(formatTime, try parseTime("23:59:59"), "23:59:59");
    try expectFmt(formatTime, try parseTime("09:05:00"), "09:05:00");
    try expectFmt(formatTime, try parseTime("12:00"), "12:00:00");
    try expectFmt(formatTime, try parseTime("00:00:00.500"), "00:00:00.5");
    try expectFmt(formatTime, try parseTime("01:02:03.000123"), "01:02:03.000123");
    try std.testing.expectError(error.Invalid, parseTime("24:00"));
}

test "timestamp combines date and clock, canonical T form" {
    try expectFmt(formatTimestampUtc, try parseTimestamp("2025-12-31T23:59:59"), "2025-12-31T23:59:59");
    // space and bare-colon separators also ingest (CSV/ISO), but print canonically with a T.
    try expectFmt(formatTimestampUtc, try parseTimestamp("2025-12-31:23:59:59"), "2025-12-31T23:59:59");
    try expectFmt(formatTimestampUtc, try parseTimestamp("1970-01-01 00:00:00"), "1970-01-01T00:00:00");
}

test "duration parses unit pairs and formats descending" {
    try std.testing.expectEqual(us_per_hour * 3 + us_per_min * 30, try parseDuration("3h30m"));
    try expectFmt(formatDuration, try parseDuration("3h30m"), "3h30m");
    try expectFmt(formatDuration, try parseDuration("90m"), "1h30m");
    try expectFmt(formatDuration, try parseDuration("1d12h"), "1d12h");
    try expectFmt(formatDuration, try parseDuration("500ms"), "500ms");
    try expectFmt(formatDuration, 0, "0s");
    try expectFmt(formatDuration, -us_per_hour * 3, "-3h");
    try std.testing.expectError(error.Invalid, parseDuration("3x"));
}

test "classify distinguishes shapes and rejects numbers" {
    try std.testing.expectEqual(Kind.date, classify("2025-12-31").?);
    try std.testing.expectEqual(Kind.time, classify("23:59:59").?);
    try std.testing.expectEqual(Kind.timestamp, classify("2025-12-31T23:59:59").?);
    try std.testing.expectEqual(Kind.duration, classify("3h30m").?);
    try std.testing.expect(classify("1.5") == null);
    try std.testing.expect(classify("1e9") == null);
    try std.testing.expect(classify("42") == null);
}

test "zone offsets select by transition and shift the civil split" {
    // A fake US-Pacific-like zone: -8h before the spring transition, -7h after.
    const spring = (try parseTimestamp("2026-03-08T10:00:00")); // transition instant, UTC
    const zone: Zone = .{
        .base_offset_us = -8 * us_per_hour,
        .transitions = &.{.{ .at_us = spring, .offset_us = -7 * us_per_hour }},
    };
    try std.testing.expectEqual(-8 * us_per_hour, zone.offsetAt(spring - 1));
    try std.testing.expectEqual(-7 * us_per_hour, zone.offsetAt(spring));

    // 2026-01-01T04:00 UTC reads as the previous evening in the winter offset.
    const winter = try parseTimestamp("2026-01-01T04:00:00");
    try std.testing.expectEqual(try parseDate("2025-12-31"), timestampDate(winter, zone));
    try std.testing.expectEqual(try parseTime("20:00"), timestampTime(winter, zone));
    // The same instant in UTC stays on January 1st.
    try std.testing.expectEqual(try parseDate("2026-01-01"), timestampDate(winter, .utc));

    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try formatTimestamp(winter, zone, &writer);
    try std.testing.expectEqualStrings("2025-12-31T20:00:00", writer.buffered());
}

test "instantFrom inverts the zone split" {
    const spring = (try parseTimestamp("2026-03-08T10:00:00"));
    const zone: Zone = .{
        .base_offset_us = -8 * us_per_hour,
        .transitions = &.{.{ .at_us = spring, .offset_us = -7 * us_per_hour }},
    };
    for ([_][]const u8{ "2026-01-01T04:00:00", "2026-03-08T09:59:59", "2026-03-08T10:00:00", "2026-07-01T12:34:56" }) |text| {
        const instant = try parseTimestamp(text);
        const days = timestampDate(instant, zone);
        const clock = timestampTime(instant, zone);
        try std.testing.expectEqual(instant, instantFrom(days, clock, zone));
    }
    // Fixed zones and UTC round-trip trivially.
    const fixed = Zone.fixed(5 * us_per_hour + 30 * us_per_min);
    const instant = try parseTimestamp("2026-08-02T18:30:00");
    try std.testing.expectEqual(instant, instantFrom(timestampDate(instant, fixed), timestampTime(instant, fixed), fixed));
    try std.testing.expectEqual(instant, instantFrom(timestampDate(instant, .utc), timestampTime(instant, .utc), .utc));
}

test "affine helpers" {
    const d1 = try parseDate("2025-01-10");
    const d2 = try parseDate("2025-01-01");
    try std.testing.expectEqual(9 * us_per_day, dateDiff(d1, d2));
    try expectFmt(formatDate, dateAdd(d2, us_per_day * 3 + us_per_hour), "2025-01-04"); // sub-day dropped
    try expectFmt(formatTime, timeAdd(try parseTime("23:00"), 2 * us_per_hour), "01:00:00"); // wraps
    try expectFmt(formatTimestampUtc, combine(d2, try parseTime("06:30")), "2025-01-01T06:30:00");
}

test "temporal arithmetic handles extreme offsets without overflow" {
    const d = try parseDate("2025-01-01");
    try std.testing.expectEqual(max_days, addMonths(d, std.math.maxInt(i64)));
    try std.testing.expectEqual(min_days, addMonths(d, std.math.minInt(i64)));
    try std.testing.expectEqual(max_days, addWorkdays(d, std.math.maxInt(i64)));
    try std.testing.expectEqual(min_days, addWorkdays(d, std.math.minInt(i64)));
    _ = timeAdd(us_per_day - 1, std.math.maxInt(i64));
    _ = timeAdd(0, std.math.minInt(i64));
    try std.testing.expectError(error.Invalid, parseTime("12:00:00."));
}
