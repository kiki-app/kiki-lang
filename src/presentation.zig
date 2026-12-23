//! Host-neutral column metadata: wire specification/codec, value formatters, and display width.
//!
//! Logical values never contain this code; runtime tables carry one encoded program per canonical
//! column, while row-varying style lives in a separate lane.

const std = @import("std");

pub const display_width = @import("presentation/display_width.zig");
pub const spec_mod = @import("presentation/spec.zig");
pub const format_mod = @import("presentation/format.zig");

// Wire specification, program codec, controls, and temporal pattern compiler.
pub const Format = spec_mod.Format;
pub const Control = spec_mod.Control;
pub const Spec = spec_mod.Spec;
pub const ValueFormat = spec_mod.ValueFormat;
pub const Static = spec_mod.Static;
pub const program_header_len = spec_mod.program_header_len;
pub const label_max_len = spec_mod.label_max_len;
pub const max_payloads = spec_mod.max_payloads;
pub const payloadLen = spec_mod.payloadLen;
pub const Slider = spec_mod.Slider;
pub const slider_detail_len = spec_mod.slider_detail_len;
pub const encodeSlider = spec_mod.encodeSlider;
pub const decodeSlider = spec_mod.decodeSlider;
pub const choice_max_options = spec_mod.choice_max_options;
pub const choice_max_encoded_len = spec_mod.choice_max_encoded_len;
pub const choice_label_sep = spec_mod.choice_label_sep;
pub const ChoiceOption = spec_mod.ChoiceOption;
pub const splitChoiceOption = spec_mod.splitChoiceOption;
pub const choiceDisplayLabel = spec_mod.choiceDisplayLabel;
pub const encodeChoice = spec_mod.encodeChoice;
pub const decodeChoice = spec_mod.decodeChoice;
pub const ChoiceIterator = spec_mod.ChoiceIterator;
pub const ChoiceProgram = spec_mod.ChoiceProgram;
pub const MoneyOptions = spec_mod.MoneyOptions;
pub const Money = spec_mod.Money;
pub const money_detail_len = spec_mod.money_detail_len;
pub const encodeMoney = spec_mod.encodeMoney;
pub const decodeMoney = spec_mod.decodeMoney;
pub const TemporalField = spec_mod.TemporalField;
pub const TemporalKind = spec_mod.TemporalKind;
pub const temporal_pattern_max_source_len = spec_mod.temporal_pattern_max_source_len;
pub const temporal_pattern_max_tokens = spec_mod.temporal_pattern_max_tokens;
pub const temporal_pattern_max_encoded_len = spec_mod.temporal_pattern_max_encoded_len;
pub const TemporalProgram = spec_mod.TemporalProgram;
pub const TemporalPatternError = spec_mod.TemporalPatternError;
pub const compileTemporalPattern = spec_mod.compileTemporalPattern;
pub const TemporalToken = spec_mod.TemporalToken;
pub const TemporalPatternIterator = spec_mod.TemporalPatternIterator;
pub const temporalPatternIterator = spec_mod.temporalPatternIterator;
pub const encode = spec_mod.encode;
pub const Payload = spec_mod.Payload;
pub const BuildError = spec_mod.BuildError;
pub const program_max_len = spec_mod.program_max_len;
pub const build = spec_mod.build;
pub const valueFormat = spec_mod.valueFormat;
pub const spec = spec_mod.spec;
pub const formatPayload = spec_mod.formatPayload;
pub const controlPayload = spec_mod.controlPayload;
pub const labelPayload = spec_mod.labelPayload;
pub const withoutSeat = spec_mod.withoutSeat;
pub const MergeError = spec_mod.MergeError;
pub const mergeSpec = spec_mod.mergeSpec;
pub const compose = spec_mod.compose;
pub const join = spec_mod.join;
pub const merge = spec_mod.merge;

// Value formatters.
pub const NumberOptions = format_mod.NumberOptions;
pub const Decimal = format_mod.Decimal;
pub const Number = format_mod.Number;
pub const Civil = format_mod.Civil;
pub const writeCurrencyPrefix = format_mod.writeCurrencyPrefix;
pub const currencyFractionDigits = format_mod.currencyFractionDigits;
pub const writeMoney = format_mod.writeMoney;
pub const writeNumber = format_mod.writeNumber;
pub const writePercent = format_mod.writePercent;
pub const writeByteSize = format_mod.writeByteSize;
pub const check_glyphs = format_mod.check_glyphs;
pub const writeCheck = format_mod.writeCheck;
pub const writeWeekday = format_mod.writeWeekday;
pub const progress_track_width = format_mod.progress_track_width;
pub const writeProgress = format_mod.writeProgress;
pub const writeTemporal = format_mod.writeTemporal;

// Display width.
pub const DisplayWidthCounter = display_width.DisplayWidthCounter;
pub const displayWidth = display_width.displayWidth;
pub const codepointWidth = display_width.codepointWidth;

test {
    std.testing.refAllDecls(display_width);
    std.testing.refAllDecls(spec_mod);
    std.testing.refAllDecls(format_mod);
}
