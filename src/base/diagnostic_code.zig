//! Diagnostic codes and user-facing messages.

const std = @import("std");

/// Grammar-level repair hint for a diagnostic:
/// - `fill_gap`: missing token/construct at the reported location.
/// - `extend_token`: incomplete prefix of a valid token (e.g. `2024-`).
/// - `close_construct`: unclosed delimiter; `Diagnostic.opener` gives the opener when known.
/// - `revise`: existing text must be edited; no continuation makes it valid.
pub const Repair = enum(u8) {
    fill_gap,
    extend_token,
    close_construct,
    revise,
};

/// The default repair classification for a code; emission sites may override per instance
/// (see `Diagnostic.repair`). Null means unclassified: no repair fact is known.
pub fn repair(code: Code) ?Repair {
    return switch (code) {
        .expected_expression,
        .expected_token,
        .expected_identifier,
        .expected_string,
        .select_needs_column,
        .extend_needs_field,
        .sort_needs_column,
        => .fill_gap,

        .unterminated_string,
        .unterminated_identifier_quote,
        => .close_construct,

        .unknown_name,
        .unknown_type,
        .unknown_field,
        => .extend_token,

        .invalid_token,
        .unexpected_token,
        .invalid_int_literal,
        .invalid_float_literal,
        .invalid_temporal_literal,
        .misplaced_underscore,
        .invalid_column_attribute,
        .assert_failed,
        => .revise,

        else => null,
    };
}

pub const Code = enum(u16) {
    none = 0,

    // parse
    invalid_token,
    unexpected_token,
    unterminated_string,
    unterminated_identifier_quote,
    expected_token,
    expected_expression,
    expected_identifier,
    expected_string,
    misplaced_underscore,
    invalid_column_attribute,

    // desugar
    unknown_context_field,
    invalid_context_value,

    // check
    invalid_int_literal,
    invalid_float_literal,
    invalid_temporal_literal,
    invalid_refined_literal,
    refined_cast_needs_parse,
    unsupported_binary_operator,
    unsupported_unary_operator,
    unsupported_field_access,
    expected_bool_operand,
    expected_numeric_operands,
    unknown_field,
    duplicate_field,
    index_out_of_range,
    nested_table_cells_uneven,
    table_row_arity_mismatch,
    table_row_type_mismatch,
    table_rows_outside_body,
    table_duplicate_key,
    table_two_owner_columns,
    table_cell_outside_choice,
    imports_partial_table,
    imports_duplicate_keys,
    table_comment_in_body,
    type_mismatch,
    recursive_call_mismatch,
    mixed_exactness,
    int_exceeds_decimal,
    unknown_name,
    unknown_type,
    not_a_type,
    invalid_row_tail,
    invalid_cast,
    arity_mismatch,
    extra_arguments_to_returned_function,
    invalid_resume,
    unused_effect_handler,
    if_not_exhaustive,
    else_not_last,
    return_outside_function,
    state_table_column,
    state_rich_text,
    field_needs_control,
    input_needs_control,
    reset_needs_state,
    presentation_parameter_invalid,
    presentation_conflict,
    match_not_exhaustive,
    match_redundant_clause,
    not_a_pattern,
    unsupported_query,
    map_element_unsupported,
    row_effect_beside_action,
    select_needs_column,
    sort_needs_column,
    select_drop_mixed,
    lookup_column_clash,
    drop_outside_select,
    extend_needs_field,
    extend_bare_column,
    projection_open_row,
    sort_key_not_orderable,
    board_group_not_column,
    calendar_date_not_column,
    chart_ambiguous_default,
    chart_unknown_channel,
    chart_missing_channel,
    chart_channel_type_mismatch,
    chart_incompatible_layers,
    chart_unsupported_mark,
    chart_option_type_mismatch,
    chart_too_many_rows,
    cyclic_binding,
    duplicate_definition,
    unresolved_import,
    import_denied,
    /// The imported page exists and the host is still delivering it: an info, not an error,
    /// and the page compiles again when it arrives.
    import_loading,
    import_cycle,

    // lower
    external_definition_unavailable,
    external_definition_not_linked,
    read_table_needs_schema,
    cell_lowering_unsupported,
    references_failed_definition,
    polymorphic_value_unsupported,
    record_width_exceeds_limit,
    cross_function_capture,
    open_row_unsupported,
    field_storage_unsupported,
    reshape_shape_unsupported,
    embed_key_unsupported,

    // emit
    cell_too_large,
    cell_dependency_cycle,

    // eval
    assert_failed,
    eval_cancelled,
    eval_instruction_budget_exceeded,
    eval_trap,
    unhandled_effect,
    internal_effect,
    read_not_found,
    read_invalid_url,
    read_forbidden,
    read_network_error,
    read_failed,
    csv_error,
    read_lines_set_aside,
    /// A read with no written type: its message is the type its file's columns would be
    /// written as, which the page writes before the read to use a column.
    read_columns_found,
    /// A column of an untyped read used before the read's type is written.
    untyped_columns,
    /// `resume` in a handler for `!div-by-zero`, `!null`, or `!parse-error`, which have no value to resume with.
    abort_only_effect,
};

/// How a `read_columns_found` message starts; the rest is the written type of the read's
/// columns, which `readColumnsType` hands back to whatever writes it into the page.
pub const read_columns_prefix = "the file's columns: ";

/// The column type a `read_columns_found` message names, or null for any other message.
pub fn readColumnsType(text: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, read_columns_prefix)) return null;
    return text[read_columns_prefix.len..];
}

pub fn message(code: Code) []const u8 {
    return switch (code) {
        .none => "",

        // parse
        .invalid_token => "invalid token",
        .unexpected_token => "unexpected token",
        .unterminated_string => "unterminated string",
        .unterminated_identifier_quote => "unterminated identifier quote",
        .expected_token => "expected token",
        .expected_expression => "expected expression",
        .expected_identifier => "expected identifier",
        .expected_string => "expected string",
        .misplaced_underscore => "'_' is only valid as a pattern wildcard or literal-table null",
        .invalid_column_attribute => "unknown column attribute: use @key or @owner",

        // desugar
        .unknown_context_field => "unknown context field",
        .invalid_context_value => "invalid context value",

        // check
        .invalid_int_literal => "invalid int literal",
        .invalid_float_literal => "invalid float literal",
        .invalid_temporal_literal => "invalid temporal literal",
        .invalid_refined_literal => "invalid email or url literal",
        .refined_cast_needs_parse => "only a string literal can be cast directly; use parse.email or parse.url for dynamic strings",
        .unsupported_binary_operator => "unsupported binary operator",
        .unsupported_unary_operator => "unsupported unary operator",
        .unsupported_field_access => "unsupported field access",
        .expected_bool_operand => "expected bool operand",
        .expected_numeric_operands => "expected numeric operands",
        .unknown_field => "unknown field",
        .duplicate_field => "duplicate field",
        .index_out_of_range => "index out of range",
        .nested_table_cells_uneven => "a nested table's cells do not fill its columns",
        .table_row_arity_mismatch => "table row set aside: wrong number of cells",
        .table_row_type_mismatch => "table row set aside: a cell does not match its column",
        .table_duplicate_key => "duplicate key: another row has the same value in the key column",
        .table_two_owner_columns => "a second owner column: a table has one owner column, so this one is ignored",
        .table_cell_outside_choice => "a cell is not one of the column's choices",
        .imports_partial_table => "imports a table with rows set aside, so what it shows is partial",
        .imports_duplicate_keys => "imports a table with duplicate keys",
        .table_rows_outside_body => "these lines look like rows of the table above but sit outside it: indent them under its header to make them rows",
        .table_comment_in_body => "a comment ends the table, so the rows after it are not in it: move the comment above the header or below the last row",
        .type_mismatch => "mismatched operand types",
        .recursive_call_mismatch => "the body uses its own recursive call at another type than the definition returns: cast the operand beside the call (e.g. :decimal)",
        .mixed_exactness => "exact decimal and approximate float do not mix implicitly: cast one side with :float or :decimal",
        .int_exceeds_decimal => "int does not fit in decimal's 16 significant digits",
        .unknown_name => "unknown name",
        .unknown_type => "unknown type",
        .not_a_type => "not a type",
        .invalid_row_tail => "row tail must be a type variable",
        .invalid_cast => "invalid cast",
        .arity_mismatch => "wrong number of arguments",
        .extra_arguments_to_returned_function => "too many arguments: wrap the call in parentheses, e.g. x |> (format.percent 0) or (f a) b",
        .invalid_resume => "resume must be called directly inside its handler",
        .unused_effect_handler => "unused effect handler",
        .if_not_exhaustive => "if expression needs a fallback arm: add 'else -> ...'",
        .else_not_last => "else arm must be last",
        .return_outside_function => "return is only valid inside a function",
        .state_table_column => "a state declaration cannot be a table column; store durable values in a literal column or use table.selection for transient row selection",
        .state_rich_text => "rich-text cannot be a state: prose is part of the document, so what is written in it is always saved",
        .field_needs_control => "field places a state or source control defined on this page: give it the control's name",
        .input_needs_control => "input places a state or source control defined on this page: give it the control's name",
        .reset_needs_state => "reset clears a state defined on this page: give it the state's name",
        .presentation_parameter_invalid => "presentation parameters must be compile-time constants in their supported range",
        .presentation_conflict => "a column cannot have two conflicting formats or controls",
        .match_not_exhaustive => "clauses are not exhaustive: add a catch-all clause",
        .match_redundant_clause => "unreachable match clause: earlier clauses already cover this pattern",
        .not_a_pattern => "not a pattern",
        .unsupported_query => "unsupported query verb",
        .row_effect_beside_action => "a query with a button column cannot perform an effect, such as io.today, for each row, in a field or the button's label; bind the effect's result to a name outside the query, as in today = io.today, and use the name",
        .map_element_unsupported => "map produces a value the runtime cannot store, such as a function; write the expression over each element, as in map (f $)",
        .select_needs_column => "select needs at least one column",
        .sort_needs_column => "sort needs at least one column",
        .select_drop_mixed => "a select that drops columns with -Name lists only drops",
        .lookup_column_clash => "lookup would bring a column the left table already has: drop or rename it on one side first",
        .drop_outside_select => "-Name drops a column only in select",
        .extend_needs_field => "extend needs at least one Name = value field",
        .extend_bare_column => "extend keeps every column already, so a bare name adds nothing; write Name = value to replace it",
        .projection_open_row => "this verb needs a table whose columns are known here; annotate the parameter with its table type",
        .sort_key_not_orderable => "sort key is not an orderable type",
        .board_group_not_column => "view.board takes one choice-compatible column of the piped table",
        .calendar_date_not_column => "view.calendar takes one date column of the piped table",
        .chart_ambiguous_default => "ambiguous chart default",
        .chart_unknown_channel => "unknown chart channel",
        .chart_missing_channel => "chart needs an explicit channel",
        .chart_channel_type_mismatch => "chart channel has the wrong type",
        .chart_incompatible_layers => "chart layers use incompatible scales",
        .chart_unsupported_mark => "unsupported chart mark",
        .chart_option_type_mismatch => "chart option has the wrong type",
        .chart_too_many_rows => "chart has too many rows",
        .cyclic_binding => "cyclic binding",
        .duplicate_definition => "duplicate definition",
        .unresolved_import => "unresolved import",
        .import_denied => "imports a page you cannot see",
        .import_loading => "loading the imported page",
        .import_cycle => "import cycle",

        // lower
        .external_definition_unavailable => "external definition unavailable",
        .external_definition_not_linked => "external definition not linked",
        .read_table_needs_schema => "read-table needs a table type annotation, e.g. :|Name = string|",
        .cell_lowering_unsupported => "unsupported construct in cell",
        .references_failed_definition => "references a definition that did not compile",
        .polymorphic_value_unsupported => "a value with an unresolved generic type cannot compile; anchor it to a concrete type",
        .record_width_exceeds_limit => "too many fields for the runtime record layout",
        .cross_function_capture => "a value from an enclosing function is not reachable here yet",
        .open_row_unsupported => "a row with unresolved columns cannot compile here yet",
        .field_storage_unsupported => "a field's type has no runtime storage form yet",
        .reshape_shape_unsupported => "unsupported reshape spec: keys, axis, and value must be plain columns",
        .embed_key_unsupported => "unsupported embed keys: join keys must be plain columns of both tables",

        // emit
        .cell_too_large => "cell is too large to compile",
        .cell_dependency_cycle => "cell depends on functions that could not compile together",

        // eval
        .assert_failed => "test failed",
        .eval_cancelled => "evaluation cancelled",
        .eval_instruction_budget_exceeded => "evaluation instruction budget exceeded",
        .eval_trap => "evaluation trap",
        .unhandled_effect => "unhandled effect",
        .internal_effect => "this effect is performed by its verb, not directly",
        .read_not_found => "read target not found",
        .read_invalid_url => "invalid read url",
        .read_forbidden => "read blocked by host policy",
        .read_network_error => "network read failed",
        .read_failed => "read failed",
        .csv_error => "the file does not read as a table",
        .read_lines_set_aside => "lines set aside",
        .read_columns_found => "the file's columns",
        .abort_only_effect => "this effect cannot be resumed; the handler's value replaces the whole expression it handles",
        .untyped_columns => "this read's columns come from its file; write them before read-table to use one, e.g. :|Name = string| read-table …",
    };
}
