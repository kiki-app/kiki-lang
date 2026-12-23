//! Wire specification and binary codec for presentation programs, controls, and temporal patterns.

const std = @import("std");

pub const Format = enum(u8) {
    canonical,
    percent,
    number,
    money,
    date,
    time,
    timestamp,
    duration,
    check,
    size,
    /// A 0–1 ratio resting as a percent face with an in-cell meter fill.
    progress,
    /// A 0–6 weekday index (`date.weekday`) displayed as Mon–Sun (`format_arg = 0`) or Monday–Sunday (`1`).
    weekday,
};

pub const Control = enum(u8) {
    inferred,
    none,
    text,
    toggle,
    date_picker,
    slider,
    choice,
    /// A string edited in a box of several lines.
    long_text,
    /// A prose literal edited in place as rendered text: `message = rich-text ~`.
    rich_text,
};

pub const Spec = packed struct(u64) {
    format: Format = .canonical,
    control: Control = .inferred,
    format_arg: u16 = 0,
    control_arg: u31 = 0,
    /// Display label override (payload in the program) for column headers; code and lookups
    /// still use the column identifier. Propagates through picks and stops at references/reducers.
    labeled: bool = false,

    pub fn bits(self: Spec) u64 {
        return @bitCast(self);
    }

    pub fn fromBits(value: u64) Spec {
        return @bitCast(value);
    }

    pub fn isDefault(self: Spec) bool {
        return self.bits() == (Spec{}).bits();
    }
};

/// What a value needs to render as its presented text: the spec and its compiled payload.
pub const ValueFormat = struct {
    spec: Spec = .{},
    temporal: ?TemporalProgram = null,
    money: ?Money = null,
};

pub const Static = struct {
    spec: Spec = .{},
    format_payload: []const u8 = "",
    control_payload: []const u8 = "",
    label: []const u8 = "",
};

/// The spec, then the byte lengths of the format payload, the control payload and the label.
pub const program_header_len = @sizeOf(u64) + 3 * @sizeOf(u32);
pub const label_max_len = 64;
/// The most constructor payloads one program takes: a pattern or currency, three slider
/// bounds or one options string, and a label.
pub const max_payloads = 5;

/// Number of compile-time scalar arguments encoded into a program's detail section. The packed
/// spec identifies the constructor variant; values themselves remain exact typed constants until
/// VM emission. This keeps table storage independent of constructor arity.
pub fn payloadLen(value: Spec) u32 {
    const format_payload: u32 = switch (value.format) {
        .date, .time, .timestamp => if (value.format_arg == 1) 1 else 0,
        .money => 1,
        else => 0,
    };
    const control_payload: u32 = switch (value.control) {
        .slider => 3,
        // One string register carrying the "\n"-joined options.
        .choice => 1,
        else => 0,
    };
    return format_payload + control_payload + @intFromBool(value.labeled);
}

pub const Slider = struct {
    minimum: u64,
    maximum: u64,
    step: u64,
};

pub const slider_detail_len = 3 * @sizeOf(u64);

pub fn encodeSlider(buffer: *[slider_detail_len]u8, value: Slider) []const u8 {
    std.mem.writeInt(u64, buffer[0..8], value.minimum, .little);
    std.mem.writeInt(u64, buffer[8..16], value.maximum, .little);
    std.mem.writeInt(u64, buffer[16..24], value.step, .little);
    return buffer;
}

pub fn decodeSlider(bytes: []const u8) ?Slider {
    if (bytes.len != slider_detail_len) return null;
    return .{
        .minimum = std.mem.readInt(u64, bytes[0..8], .little),
        .maximum = std.mem.readInt(u64, bytes[8..16], .little),
        .step = std.mem.readInt(u64, bytes[16..24], .little),
    };
}

pub const choice_max_options = 64;
pub const choice_max_encoded_len = 1024;
/// Separator between a rendered choice option's canonical value and its formatted display label
/// inside a `\n`-delimited control detail string (`canonical\tdisplay`). Unformatted options omit
/// the separator and carry only `canonical`.
pub const choice_label_sep: u8 = '\t';

pub const ChoiceOption = struct {
    value: []const u8,
    label: []const u8,
};

pub fn splitChoiceOption(line: []const u8) ChoiceOption {
    if (std.mem.findScalar(u8, line, choice_label_sep)) |sep| {
        return .{ .value = line[0..sep], .label = line[sep + 1 ..] };
    }
    return .{ .value = line, .label = line };
}

pub fn choiceDisplayLabel(detail: []const u8, canonical: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, detail, '\n');
    while (it.next()) |line| {
        const opt = splitChoiceOption(line);
        if (std.mem.eql(u8, opt.value, canonical)) return opt.label;
    }
    return canonical;
}

/// The choice control payload is the raw "\n"-joined UTF-8 option list; detailLengths frames
/// it, so encoding is a bounded join and decoding a bounded split. Options written out in
/// source are checked at compile time (non-empty, delimiter-free, distinct) and their count
/// stored in the spec's control_arg; options computed from data are joined at run time and
/// leave control_arg zero.
pub fn encodeChoice(buffer: []u8, options: []const []const u8) ?[]const u8 {
    if (options.len == 0 or options.len > choice_max_options) return null;
    var cursor: usize = 0;
    for (options, 0..) |option, index| {
        if (option.len == 0 or std.mem.findAny(u8, option, "\n\t") != null) return null;
        const end = cursor + option.len + @intFromBool(index > 0);
        if (end > buffer.len or end > choice_max_encoded_len) return null;
        if (index > 0) {
            buffer[cursor] = '\n';
            cursor += 1;
        }
        @memcpy(buffer[cursor..][0..option.len], option);
        cursor += option.len;
    }
    return buffer[0..cursor];
}

/// Opens a choice control payload. A nonzero `count` is the spec's control_arg, the number of
/// options written out in source, and must match; zero is a list computed from data.
pub fn decodeChoice(bytes: []const u8, count: u32) ?ChoiceIterator {
    if (bytes.len == 0 or bytes.len > choice_max_encoded_len) return null;
    if (count != 0 and std.mem.count(u8, bytes, "\n") + 1 != count) return null;
    return .{ .remaining = bytes };
}

pub const ChoiceIterator = struct {
    remaining: ?[]const u8,

    pub fn next(self: *ChoiceIterator) ?[]const u8 {
        const bytes = self.remaining orelse return null;
        if (std.mem.findScalar(u8, bytes, '\n')) |newline| {
            self.remaining = bytes[newline + 1 ..];
            return bytes[0..newline];
        }
        self.remaining = null;
        return bytes;
    }
};

/// A validated choice option set carried by value, like TemporalProgram for date patterns.
pub const ChoiceProgram = struct {
    bytes: [choice_max_encoded_len]u8 = @splat(0),
    len: u32 = 0,
    count: u32 = 0,

    pub fn init(encoded: []const u8, count: u32) ?ChoiceProgram {
        if (decodeChoice(encoded, count) == null) return null;
        var result: ChoiceProgram = .{ .len = @intCast(encoded.len), .count = count };
        @memcpy(result.bytes[0..encoded.len], encoded);
        return result;
    }

    pub fn slice(self: *const ChoiceProgram) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn options(self: *const ChoiceProgram) ChoiceIterator {
        return .{ .remaining = self.slice() };
    }
};

pub const NumberOptions = packed struct(u16) {
    min_fraction: u3 = 0,
    max_fraction: u3 = 0,
    grouping: bool = false,
    compact: bool = false,
    always_sign: bool = false,
    _reserved: u7 = 0,

    pub fn bits(self: NumberOptions) u16 {
        return @bitCast(self);
    }

    pub fn fromBits(value: u16) NumberOptions {
        return @bitCast(value);
    }
};

pub const MoneyOptions = packed struct(u16) {
    fraction_digits: u3 = 0,
    compact: bool = false,
    _reserved: u12 = 0,

    pub fn bits(self: MoneyOptions) u16 {
        return @bitCast(self);
    }

    pub fn fromBits(value: u16) MoneyOptions {
        return @bitCast(value);
    }
};

pub const Money = struct {
    currency: [3]u8,
    fraction_digits: u8,
    compact: bool = false,
};

pub const money_detail_len = 5;

pub fn encodeMoney(buffer: *[money_detail_len]u8, value: Money) []const u8 {
    @memcpy(buffer[0..3], &value.currency);
    buffer[3] = value.fraction_digits;
    buffer[4] = @intFromBool(value.compact);
    return buffer;
}

pub fn decodeMoney(bytes: []const u8) ?Money {
    if (bytes.len != money_detail_len or bytes[3] > 7 or bytes[4] > 1) return null;
    return .{
        .currency = bytes[0..3].*,
        .fraction_digits = bytes[3],
        .compact = bytes[4] != 0,
    };
}

pub const TemporalField = enum(u8) {
    literal,
    year,
    year_two_digit,
    year_four_digit,
    month,
    month_two_digit,
    month_short,
    month_long,
    day,
    day_two_digit,
    hour,
    hour_two_digit,
    hour12,
    hour12_two_digit,
    minute,
    minute_two_digit,
    second,
    second_two_digit,
    half_day,
    weekday_short,
    weekday_long,

    /// The weekday fields decorate a date (`Mon 3 Nov`): they render from the value but
    /// own no span of its canonical text, so a caret snaps past them like a literal.
    pub fn isDecoration(self: TemporalField) bool {
        return self == .literal or self == .weekday_short or self == .weekday_long;
    }
};

/// Which fields a pattern may use: a date pattern rejects clock fields (catching the classic
/// `mm` minutes-for-month typo), a time pattern rejects date fields, a timestamp combines both.
pub const TemporalKind = enum { date, time, timestamp };

fn fieldAllowed(kind: TemporalKind, field: TemporalField) bool {
    return switch (field) {
        .literal => true,
        .year, .year_two_digit, .year_four_digit, .month, .month_two_digit, .month_short, .month_long, .day, .day_two_digit, .weekday_short, .weekday_long => kind != .time,
        .hour, .hour_two_digit, .hour12, .hour12_two_digit, .minute, .minute_two_digit, .second, .second_two_digit, .half_day => kind != .date,
    };
}

pub const temporal_pattern_max_source_len = 64;
pub const temporal_pattern_max_tokens = 24;
pub const temporal_pattern_max_encoded_len =
    1 + temporal_pattern_max_tokens * 2 + temporal_pattern_max_source_len;

pub const TemporalProgram = struct {
    bytes: [temporal_pattern_max_encoded_len]u8 = @splat(0),
    len: u8 = 0,

    pub fn init(encoded: []const u8) TemporalPatternError!TemporalProgram {
        if (encoded.len > temporal_pattern_max_encoded_len) return error.InvalidProgram;
        var iterator = try temporalPatternIterator(encoded);
        while (iterator.next() != null) {}
        if (!iterator.isValid()) return error.InvalidProgram;
        var result: TemporalProgram = .{ .len = @intCast(encoded.len) };
        @memcpy(result.bytes[0..encoded.len], encoded);
        return result;
    }

    pub fn slice(self: *const TemporalProgram) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const TemporalPatternError = error{
    PatternTooLong,
    TooManyTokens,
    InvalidField,
    UnterminatedQuote,
    OutputTooSmall,
    InvalidProgram,
};

/// Compiles a bounded deterministic temporal pattern into a tiny host-neutral token program.
/// Alphabetic literal text must be quoted. `''` writes one apostrophe, inside or outside a
/// quoted literal. `kind` scopes the allowed fields to the value's logical type.
pub fn compileTemporalPattern(output: []u8, source: []const u8, kind: TemporalKind) TemporalPatternError![]const u8 {
    if (source.len == 0 or source.len > temporal_pattern_max_source_len)
        return error.PatternTooLong;
    if (output.len == 0) return error.OutputTooSmall;
    var cursor: usize = 1;
    var token_count: u8 = 0;
    var index: usize = 0;
    while (index < source.len) {
        const byte = source[index];
        if (byte == '\'') {
            if (index + 1 < source.len and source[index + 1] == '\'') {
                try appendTemporalToken(output, &cursor, &token_count, .literal, "'");
                index += 2;
                continue;
            }
            index += 1;
            var literal_buffer: [temporal_pattern_max_source_len]u8 = undefined;
            var literal_len: usize = 0;
            var closed = false;
            while (index < source.len) {
                if (source[index] != '\'') {
                    literal_buffer[literal_len] = source[index];
                    literal_len += 1;
                    index += 1;
                    continue;
                }
                if (index + 1 < source.len and source[index + 1] == '\'') {
                    literal_buffer[literal_len] = '\'';
                    literal_len += 1;
                    index += 2;
                    continue;
                }
                closed = true;
                index += 1;
                break;
            }
            if (!closed) return error.UnterminatedQuote;
            if (literal_len == 0) return error.InvalidField;
            try appendTemporalToken(
                output,
                &cursor,
                &token_count,
                .literal,
                literal_buffer[0..literal_len],
            );
            continue;
        }
        if (std.ascii.isAlphabetic(byte)) {
            var end = index + 1;
            while (end < source.len and source[end] == byte) : (end += 1) {}
            const count = end - index;
            const field: TemporalField = switch (byte) {
                'y' => switch (count) {
                    1 => .year,
                    2 => .year_two_digit,
                    4 => .year_four_digit,
                    else => return error.InvalidField,
                },
                'M' => switch (count) {
                    1 => .month,
                    2 => .month_two_digit,
                    3 => .month_short,
                    4 => .month_long,
                    else => return error.InvalidField,
                },
                'd' => switch (count) {
                    1 => .day,
                    2 => .day_two_digit,
                    else => return error.InvalidField,
                },
                'H' => switch (count) {
                    1 => .hour,
                    2 => .hour_two_digit,
                    else => return error.InvalidField,
                },
                'h' => switch (count) {
                    1 => .hour12,
                    2 => .hour12_two_digit,
                    else => return error.InvalidField,
                },
                'm' => switch (count) {
                    1 => .minute,
                    2 => .minute_two_digit,
                    else => return error.InvalidField,
                },
                's' => switch (count) {
                    1 => .second,
                    2 => .second_two_digit,
                    else => return error.InvalidField,
                },
                'a' => switch (count) {
                    1 => .half_day,
                    else => return error.InvalidField,
                },
                // E, EE and EEE are the short name, EEEE the full name, as in Java and ICU.
                'E' => switch (count) {
                    1, 2, 3 => .weekday_short,
                    4 => .weekday_long,
                    else => return error.InvalidField,
                },
                else => return error.InvalidField,
            };
            if (!fieldAllowed(kind, field)) return error.InvalidField;
            try appendTemporalToken(output, &cursor, &token_count, field, "");
            index = end;
            continue;
        }
        const start = index;
        while (index < source.len and source[index] != '\'' and
            !std.ascii.isAlphabetic(source[index])) : (index += 1)
        {}
        try appendTemporalToken(
            output,
            &cursor,
            &token_count,
            .literal,
            source[start..index],
        );
    }
    output[0] = token_count;
    return output[0..cursor];
}

fn appendTemporalToken(
    output: []u8,
    cursor: *usize,
    token_count: *u8,
    field: TemporalField,
    literal: []const u8,
) TemporalPatternError!void {
    if (token_count.* == temporal_pattern_max_tokens) return error.TooManyTokens;
    if (literal.len > std.math.maxInt(u8) or cursor.* + 2 + literal.len > output.len)
        return error.OutputTooSmall;
    output[cursor.*] = @backingInt(field);
    output[cursor.* + 1] = @intCast(literal.len);
    @memcpy(output[cursor.* + 2 ..][0..literal.len], literal);
    cursor.* += 2 + literal.len;
    token_count.* += 1;
}

pub const TemporalToken = struct {
    field: TemporalField,
    literal: []const u8,
};

pub const TemporalPatternIterator = struct {
    bytes: []const u8,
    remaining: u8,
    cursor: usize = 1,
    valid: bool = true,

    pub fn next(self: *TemporalPatternIterator) ?TemporalToken {
        if (!self.valid or self.remaining == 0) return null;
        if (self.cursor + 2 > self.bytes.len) {
            self.valid = false;
            return null;
        }
        const field_raw = self.bytes[self.cursor];
        if (field_raw > @backingInt(TemporalField.weekday_long)) {
            self.valid = false;
            return null;
        }
        const field: TemporalField = @fromBackingInt(field_raw);
        const len = self.bytes[self.cursor + 1];
        self.cursor += 2;
        if (self.cursor + len > self.bytes.len) {
            self.valid = false;
            return null;
        }
        const literal = self.bytes[self.cursor..][0..len];
        self.cursor += len;
        self.remaining -= 1;
        return .{ .field = field, .literal = literal };
    }

    pub fn isValid(self: TemporalPatternIterator) bool {
        return self.valid and self.remaining == 0 and self.cursor == self.bytes.len;
    }
};

pub fn temporalPatternIterator(bytes: []const u8) TemporalPatternError!TemporalPatternIterator {
    if (bytes.len == 0) return error.InvalidProgram;
    return .{ .bytes = bytes, .remaining = bytes[0] };
}

/// A presentation program is a deterministic byte string: the fixed semantic spec followed by
/// constructor-specific UTF-8 detail. Keeping the payload opaque here lets future money/date
/// patterns grow without changing table object layout.
pub fn encode(buffer: []u8, value: Static) []const u8 {
    return encodeChecked(buffer, value) orelse unreachable;
}

fn encodeChecked(buffer: []u8, value: Static) ?[]const u8 {
    const total: u64 = @as(u64, program_header_len) + value.format_payload.len + value.control_payload.len + value.label.len;
    if (total > buffer.len) return null;
    const total_len: usize = @intCast(total);
    // Stage through a stack buffer when payloads may alias `buffer` (e.g. in-place merge).
    var scratch: [program_max_len]u8 = undefined;
    const dst = if (total_len <= scratch.len) scratch[0..total_len] else buffer[0..total_len];
    std.mem.writeInt(u64, dst[0..8], value.spec.bits(), .little);
    std.mem.writeInt(u32, dst[8..12], @intCast(value.format_payload.len), .little);
    std.mem.writeInt(u32, dst[12..16], @intCast(value.control_payload.len), .little);
    std.mem.writeInt(u32, dst[16..20], @intCast(value.label.len), .little);
    @memcpy(dst[program_header_len..][0..value.format_payload.len], value.format_payload);
    @memcpy(dst[program_header_len + value.format_payload.len ..][0..value.control_payload.len], value.control_payload);
    @memcpy(dst[program_header_len + value.format_payload.len + value.control_payload.len ..][0..value.label.len], value.label);
    if (total_len <= scratch.len) @memcpy(buffer[0..total_len], dst);
    return buffer[0..total_len];
}

/// One constructor payload value as a program is built: text for a temporal pattern, a currency
/// code or a choice's joined options; bits for a slider bound. The order follows `payloadLen`:
/// pattern, currency, options, then slider minimum, maximum and step.
pub const Payload = union(enum) {
    text: []const u8,
    bits: u64,
};

pub const BuildError = error{InvalidPresentation};

/// The bytes a program's buffer needs for any spec.
pub const program_max_len = program_header_len + temporal_pattern_max_encoded_len + money_detail_len +
    slider_detail_len + choice_max_encoded_len + label_max_len;

/// Builds a program from a spec and its constructor payloads, the one place the payload layout
/// is interpreted: the VM runs it over registers and the compiler over constants.
pub fn build(buffer: *[program_max_len]u8, value: Spec, payloads: []const Payload) BuildError![]const u8 {
    if (payloads.len != payloadLen(value)) return error.InvalidPresentation;
    var date_buffer: [temporal_pattern_max_encoded_len]u8 = undefined;
    var money_buffer: [money_detail_len]u8 = undefined;
    var slider_buffer: [slider_detail_len]u8 = undefined;
    var format_payload: []const u8 = "";
    var control_payload: []const u8 = "";
    var next: usize = 0;
    const temporal_kind: ?TemporalKind = switch (value.format) {
        .date => .date,
        .time => .time,
        .timestamp => .timestamp,
        else => null,
    };
    if (temporal_kind != null and value.format_arg == 1) {
        const pattern = try payloadText(payloads, &next);
        format_payload = compileTemporalPattern(&date_buffer, pattern, temporal_kind.?) catch
            return error.InvalidPresentation;
    }
    if (value.format == .money) {
        const currency = try payloadText(payloads, &next);
        const opts = MoneyOptions.fromBits(value.format_arg);
        if (currency.len != 3 or opts.fraction_digits > 6 or (opts.compact and opts.fraction_digits > 3) or opts._reserved != 0)
            return error.InvalidPresentation;
        format_payload = encodeMoney(&money_buffer, .{
            .currency = currency[0..3].*,
            .fraction_digits = opts.fraction_digits,
            .compact = opts.compact,
        });
    }
    if (value.control == .choice) {
        const options = try payloadText(payloads, &next);
        if (decodeChoice(options, value.control_arg) == null) return error.InvalidPresentation;
        control_payload = options;
    }
    if (value.control == .slider) {
        control_payload = encodeSlider(&slider_buffer, .{
            .minimum = try payloadBits(payloads, &next),
            .maximum = try payloadBits(payloads, &next),
            .step = try payloadBits(payloads, &next),
        });
    }
    var label: []const u8 = "";
    if (value.labeled) {
        label = try payloadText(payloads, &next);
        if (label.len == 0 or label.len > label_max_len) return error.InvalidPresentation;
    }
    return encode(buffer, .{ .spec = value, .format_payload = format_payload, .control_payload = control_payload, .label = label });
}

fn payloadText(payloads: []const Payload, next: *usize) BuildError![]const u8 {
    if (next.* >= payloads.len) return error.InvalidPresentation;
    defer next.* += 1;
    return switch (payloads[next.*]) {
        .text => |text| text,
        .bits => error.InvalidPresentation,
    };
}

fn payloadBits(payloads: []const Payload, next: *usize) BuildError!u64 {
    if (next.* >= payloads.len) return error.InvalidPresentation;
    defer next.* += 1;
    return switch (payloads[next.*]) {
        .bits => |bits| bits,
        .text => error.InvalidPresentation,
    };
}

/// What a program's format needs at render: its spec with the pattern or currency decoded.
pub fn valueFormat(bytes: []const u8) ValueFormat {
    const value = spec(bytes);
    var result: ValueFormat = .{ .spec = value };
    const payload = formatPayload(bytes);
    switch (value.format) {
        .date, .time, .timestamp => if (payload.len != 0) {
            result.temporal = TemporalProgram.init(payload) catch null;
        },
        .money => result.money = decodeMoney(payload),
        else => {},
    }
    return result;
}

pub fn spec(bytes: []const u8) Spec {
    if (bytes.len < program_header_len) return .{};
    return Spec.fromBits(std.mem.readInt(u64, bytes[0..8], .little));
}

pub fn formatPayload(bytes: []const u8) []const u8 {
    const lengths = detailLengths(bytes) orelse return "";
    return bytes[program_header_len..][0..lengths.format];
}

pub fn controlPayload(bytes: []const u8) []const u8 {
    const lengths = detailLengths(bytes) orelse return "";
    return bytes[program_header_len + lengths.format ..][0..lengths.control];
}

/// The column label a program carries, or empty.
pub fn labelPayload(bytes: []const u8) []const u8 {
    const lengths = detailLengths(bytes) orelse return "";
    return bytes[program_header_len + lengths.format + lengths.control ..][0..lengths.label];
}

fn detailLengths(bytes: []const u8) ?struct { format: usize, control: usize, label: usize } {
    if (bytes.len < program_header_len) return null;
    const format_len = std.mem.readInt(u32, bytes[8..12], .little);
    const control_len = std.mem.readInt(u32, bytes[12..16], .little);
    const label_len = std.mem.readInt(u32, bytes[16..20], .little);
    const total = @as(u64, program_header_len) + format_len + control_len + label_len;
    if (total != bytes.len) return null;
    return .{ .format = format_len, .control = control_len, .label = label_len };
}

fn unpack(bytes: []const u8) ?Static {
    const lengths = detailLengths(bytes) orelse return null;
    return .{
        .spec = Spec.fromBits(std.mem.readInt(u64, bytes[0..8], .little)),
        .format_payload = bytes[program_header_len..][0..lengths.format],
        .control_payload = bytes[program_header_len + lengths.format ..][0..lengths.control],
        .label = bytes[program_header_len + lengths.format + lengths.control ..][0..lengths.label],
    };
}

/// Returns `bytes` with seat-only attributes (`control`, `label`) stripped, leaving only format
/// metadata. Returns an empty slice when nothing else was set.
pub fn withoutSeat(buffer: []u8, bytes: []const u8) []const u8 {
    var value = spec(bytes);
    value.control = .inferred;
    value.control_arg = 0;
    value.labeled = false;
    const format_payload = formatPayload(bytes);
    if (value.isDefault() and format_payload.len == 0) return "";
    return encodeChecked(buffer, .{ .spec = value, .format_payload = format_payload }) orelse "";
}

pub const MergeError = error{
    InvalidProgram,
    FormatConflict,
    ControlConflict,
};

fn pureCompactDigits(format: Format, format_arg: u16) ?u3 {
    if (format != .number) return null;
    const opts = NumberOptions.fromBits(format_arg);
    if (opts.compact and opts.min_fraction == 0 and !opts.grouping and !opts.always_sign and opts._reserved == 0) {
        return opts.max_fraction;
    }
    return null;
}

const ComposedFormat = struct {
    format: Format,
    format_arg: u16,
    money_from: enum { none, base, overlay } = .none,
};

/// Composes `format.compact` with `format.money` or `format.signed-number` regardless of order.
fn composeFormatSpec(base: Spec, overlay: Spec, allow_replace_compact: bool) ?ComposedFormat {
    if (pureCompactDigits(overlay.format, overlay.format_arg)) |digits| {
        if (base.format == .money) {
            const opts = MoneyOptions.fromBits(base.format_arg);
            if (!opts.compact or allow_replace_compact or opts.fraction_digits == digits) {
                return .{
                    .format = .money,
                    .format_arg = (MoneyOptions{ .fraction_digits = digits, .compact = true }).bits(),
                    .money_from = .base,
                };
            }
        } else if (base.format == .number) {
            const opts = NumberOptions.fromBits(base.format_arg);
            if (opts.always_sign and (!opts.compact or allow_replace_compact or opts.max_fraction == digits)) {
                return .{
                    .format = .number,
                    .format_arg = (NumberOptions{ .max_fraction = digits, .compact = true, .always_sign = true }).bits(),
                };
            }
        }
    }
    if (pureCompactDigits(base.format, base.format_arg)) |digits| {
        if (overlay.format == .money) {
            const opts = MoneyOptions.fromBits(overlay.format_arg);
            if (!opts.compact or opts.fraction_digits == digits) {
                return .{
                    .format = .money,
                    .format_arg = (MoneyOptions{ .fraction_digits = digits, .compact = true }).bits(),
                    .money_from = .overlay,
                };
            }
        } else if (overlay.format == .number) {
            const opts = NumberOptions.fromBits(overlay.format_arg);
            if (opts.always_sign and (!opts.compact or opts.max_fraction == digits)) {
                return .{
                    .format = .number,
                    .format_arg = (NumberOptions{ .max_fraction = digits, .compact = true, .always_sign = true }).bits(),
                };
            }
        }
    }
    return null;
}

pub fn mergeSpec(base: Spec, overlay: Spec) MergeError!Spec {
    var result = base;
    if (overlay.format != .canonical) {
        if (base.format != .canonical) {
            if (composeFormatSpec(base, overlay, false)) |composed| {
                result.format = composed.format;
                result.format_arg = composed.format_arg;
            } else if (base.format != overlay.format or base.format_arg != overlay.format_arg) {
                return error.FormatConflict;
            }
        } else {
            result.format = overlay.format;
            result.format_arg = overlay.format_arg;
        }
    }
    if (overlay.control != .inferred) {
        if (base.control != .inferred and
            (base.control != overlay.control or base.control_arg != overlay.control_arg))
            return error.ControlConflict;
        result.control = overlay.control;
        result.control_arg = overlay.control_arg;
    }
    result.labeled = base.labeled or overlay.labeled;
    return result;
}

/// Composes two presentation programs in a single decorator chain (`usd |> format.compact 1`):
/// allows compatible modifiers like `compact` on `money` or `signed-number`, and rejects other
/// conflicting formats or controls.
pub fn compose(buffer: []u8, base_bytes: []const u8, overlay_bytes: []const u8) MergeError![]const u8 {
    return combinePrograms(.compose, buffer, base_bytes, overlay_bytes);
}

/// Joins the presentation programs of two branches (e.g. arms of an `if`): keeps attributes
/// set on either side and errors when both set conflicting formats or controls. When the
/// second branch sets a label, it wins.
pub fn join(buffer: []u8, first_bytes: []const u8, second_bytes: []const u8) MergeError![]const u8 {
    return combinePrograms(.reject, buffer, first_bytes, second_bytes);
}

/// The program `overlay` makes over `base`. A base is what a value arrived with, from its
/// column or an earlier statement; an overlay is a format, control or label written on it here,
/// composing modifiers like `compact` with `money`/`signed-number` and replacing other formats.
/// Two conflicting formats written in one chain are rejected by the checker (`mergeSpec`/`compose`).
pub fn merge(buffer: []u8, base_bytes: []const u8, overlay_bytes: []const u8) error{InvalidProgram}![]const u8 {
    return combinePrograms(.replace, buffer, base_bytes, overlay_bytes) catch |err| switch (err) {
        error.InvalidProgram => error.InvalidProgram,
        error.FormatConflict, error.ControlConflict => unreachable,
    };
}

fn combinePrograms(
    comptime mode: enum { reject, compose, replace },
    buffer: []u8,
    base_bytes: []const u8,
    overlay_bytes: []const u8,
) MergeError![]const u8 {
    const base = unpack(base_bytes) orelse return error.InvalidProgram;
    const overlay = unpack(overlay_bytes) orelse return error.InvalidProgram;

    var result_spec = base.spec;
    var result_format_payload = base.format_payload;
    var composed_money_buf: [money_detail_len]u8 = undefined;
    var result_control_payload = base.control_payload;
    const result_label = if (overlay.spec.labeled) overlay.label else base.label;

    if (overlay.spec.format != .canonical) {
        if (mode != .reject and base.spec.format != .canonical and
            composeFormatSpec(base.spec, overlay.spec, mode == .replace) != null)
        {
            const composed = composeFormatSpec(base.spec, overlay.spec, mode == .replace).?;
            result_spec.format = composed.format;
            result_spec.format_arg = composed.format_arg;
            result_format_payload = switch (composed.money_from) {
                .none => "",
                .base => blk: {
                    const m = decodeMoney(base.format_payload) orelse return error.InvalidProgram;
                    const opts = MoneyOptions.fromBits(composed.format_arg);
                    break :blk encodeMoney(&composed_money_buf, .{
                        .currency = m.currency,
                        .fraction_digits = opts.fraction_digits,
                        .compact = opts.compact,
                    });
                },
                .overlay => blk: {
                    const m = decodeMoney(overlay.format_payload) orelse return error.InvalidProgram;
                    const opts = MoneyOptions.fromBits(composed.format_arg);
                    break :blk encodeMoney(&composed_money_buf, .{
                        .currency = m.currency,
                        .fraction_digits = opts.fraction_digits,
                        .compact = opts.compact,
                    });
                },
            };
        } else {
            if (mode != .replace and base.spec.format != .canonical and
                (base.spec.format != overlay.spec.format or
                    base.spec.format_arg != overlay.spec.format_arg or
                    !std.mem.eql(u8, base.format_payload, overlay.format_payload)))
            {
                return error.FormatConflict;
            }
            result_spec.format = overlay.spec.format;
            result_spec.format_arg = overlay.spec.format_arg;
            result_format_payload = overlay.format_payload;
        }
    }
    if (overlay.spec.control != .inferred) {
        if (mode != .replace and base.spec.control != .inferred and
            (base.spec.control != overlay.spec.control or
                base.spec.control_arg != overlay.spec.control_arg or
                !std.mem.eql(u8, base.control_payload, overlay.control_payload)))
        {
            return error.ControlConflict;
        }
        result_spec.control = overlay.spec.control;
        result_spec.control_arg = overlay.spec.control_arg;
        result_control_payload = overlay.control_payload;
    }
    result_spec.labeled = base.spec.labeled or overlay.spec.labeled;

    return encodeChecked(buffer, .{
        .spec = result_spec,
        .format_payload = result_format_payload,
        .control_payload = result_control_payload,
        .label = result_label,
    }) orelse error.InvalidProgram;
}

test "a label rides in the program, merges under the last one given, and stops at a seat" {
    var buffer: [program_max_len]u8 = undefined;
    const labelled = try build(&buffer, .{ .labeled = true }, &.{.{ .text = "Last contact" }});
    try std.testing.expectEqualStrings("Last contact", labelPayload(labelled));
    try std.testing.expect(spec(labelled).labeled);
    var money_buffer: [program_max_len]u8 = undefined;
    const money = try build(&money_buffer, .{ .format = .money, .format_arg = 2 }, &.{.{ .text = "USD" }});
    var merged_buffer: [2 * program_max_len]u8 = undefined;
    const merged = try merge(&merged_buffer, money, labelled);
    try std.testing.expectEqualStrings("Last contact", labelPayload(merged));
    try std.testing.expectEqual(Format.money, spec(merged).format);
    var seatless_buffer: [program_max_len]u8 = undefined;
    const seatless = withoutSeat(&seatless_buffer, merged);
    try std.testing.expectEqualStrings("", labelPayload(seatless));
    try std.testing.expectEqual(Format.money, spec(seatless).format);
    try std.testing.expectEqualStrings("", withoutSeat(&seatless_buffer, labelled));
}

test "presentation spec round trips compactly" {
    const value: Spec = .{ .format = .percent, .control = .choice, .format_arg = 2, .control_arg = 17 };
    try std.testing.expectEqual(value, Spec.fromBits(value.bits()));
    try std.testing.expect((Spec{}).isDefault());
}

test "presentation program keeps typed spec separate from extensible detail" {
    var buffer: [64]u8 = undefined;
    var slider_buffer: [slider_detail_len]u8 = undefined;
    const slider = Slider{ .minimum = 0, .maximum = 1, .step = 2 };
    const bytes = encode(&buffer, .{
        .spec = .{ .format = .percent, .control = .slider, .format_arg = 1 },
        .format_payload = "digits=1",
        .control_payload = encodeSlider(&slider_buffer, slider),
    });
    try std.testing.expectEqual(Format.percent, spec(bytes).format);
    try std.testing.expectEqual(Control.slider, spec(bytes).control);
    try std.testing.expectEqualStrings("digits=1", formatPayload(bytes));
    try std.testing.expectEqual(slider, decodeSlider(controlPayload(bytes)).?);
}

test "presentation programs merge orthogonal categories and reject conflicts" {
    var base_buffer: [64]u8 = undefined;
    const base = encode(&base_buffer, .{ .spec = .{ .format = .percent, .format_arg = 1 } });
    var overlay_buffer: [64]u8 = undefined;
    var slider_buffer: [slider_detail_len]u8 = undefined;
    const slider = Slider{ .minimum = 0, .maximum = 1, .step = 2 };
    const overlay = encode(&overlay_buffer, .{
        .spec = .{ .control = .slider },
        .control_payload = encodeSlider(&slider_buffer, slider),
    });
    var merged_buffer: [128]u8 = undefined;
    const combined = try merge(&merged_buffer, base, overlay);
    try std.testing.expectEqual(Format.percent, spec(combined).format);
    try std.testing.expectEqual(Control.slider, spec(combined).control);
    try std.testing.expectEqual(slider, decodeSlider(controlPayload(combined)).?);

    // A format given over one the value arrived with replaces it.
    var other_buffer: [64]u8 = undefined;
    const other = encode(&other_buffer, .{ .spec = .{ .format = .percent, .format_arg = 0 } });
    var replaced_buffer: [128]u8 = undefined;
    const replaced = try merge(&replaced_buffer, combined, other);
    try std.testing.expectEqual(@as(u8, 0), spec(replaced).format_arg);
    try std.testing.expectEqual(Control.slider, spec(replaced).control);
    // Two arms with different formats conflict.
    try std.testing.expectError(error.FormatConflict, join(&replaced_buffer, combined, other));
}

test "choice programs carry newline-joined static options" {
    var options_buffer: [choice_max_encoded_len]u8 = undefined;
    const options = encodeChoice(&options_buffer, &.{ "owner", "editor", "viewer" }).?;
    var buffer: [64]u8 = undefined;
    const bytes = encode(&buffer, .{
        .spec = .{ .control = .choice, .control_arg = 3 },
        .control_payload = options,
    });
    try std.testing.expectEqual(Control.choice, spec(bytes).control);
    var iter = decodeChoice(controlPayload(bytes), spec(bytes).control_arg).?;
    try std.testing.expectEqualStrings("owner", iter.next().?);
    try std.testing.expectEqualStrings("editor", iter.next().?);
    try std.testing.expectEqualStrings("viewer", iter.next().?);
    try std.testing.expect(iter.next() == null);

    try std.testing.expect(encodeChoice(&options_buffer, &.{}) == null);
    try std.testing.expect(encodeChoice(&options_buffer, &.{"line\nbreak"}) == null);
    try std.testing.expect(decodeChoice(options, 2) == null);

    // Options given over a column's own replace them.
    var other_buffer: [64]u8 = undefined;
    const other = encode(&other_buffer, .{
        .spec = .{ .control = .choice, .control_arg = 3 },
        .control_payload = encodeChoice(&options_buffer, &.{ "low", "mid", "high" }).?,
    });
    var merged_buffer: [128]u8 = undefined;
    const merged = try merge(&merged_buffer, bytes, other);
    var merged_iter = decodeChoice(controlPayload(merged), spec(merged).control_arg).?;
    try std.testing.expectEqualStrings("low", merged_iter.next().?);
    // Two arms with different option sets do not agree.
    try std.testing.expectError(error.ControlConflict, join(&merged_buffer, bytes, other));
}

test "date patterns compile to bounded semantic tokens" {
    var buffer: [temporal_pattern_max_encoded_len]u8 = undefined;
    const program = try compileTemporalPattern(&buffer, "MMM d, yyyy", .date);
    var iter = try temporalPatternIterator(program);
    try std.testing.expectEqual(TemporalField.month_short, iter.next().?.field);
    try std.testing.expectEqualStrings(" ", iter.next().?.literal);
    try std.testing.expectEqual(TemporalField.day, iter.next().?.field);
    try std.testing.expectEqualStrings(", ", iter.next().?.literal);
    try std.testing.expectEqual(TemporalField.year_four_digit, iter.next().?.field);
    try std.testing.expect(iter.next() == null);
    try std.testing.expect(iter.isValid());

    try std.testing.expectError(error.InvalidField, compileTemporalPattern(&buffer, "MM/dd/yyy", .date));
    try std.testing.expectError(error.InvalidField, compileTemporalPattern(&buffer, "MMM day", .date));
    try std.testing.expectError(error.UnterminatedQuote, compileTemporalPattern(&buffer, "MMM 'day", .date));
}

test "temporal kinds scope the allowed fields" {
    var buffer: [temporal_pattern_max_encoded_len]u8 = undefined;
    // The classic minutes-for-month typo stays an error in a date-only pattern.
    try std.testing.expectError(error.InvalidField, compileTemporalPattern(&buffer, "yyyy-mm", .date));
    try std.testing.expectError(error.InvalidField, compileTemporalPattern(&buffer, "HH:mm yyyy", .time));
    _ = try compileTemporalPattern(&buffer, "HH:mm:ss", .time);
    _ = try compileTemporalPattern(&buffer, "yyyy-MM-dd HH:mm", .timestamp);
}
