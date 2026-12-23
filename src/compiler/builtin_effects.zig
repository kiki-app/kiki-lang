//! Operation signatures for built-in effects serviced by the scheduler and native runtime.
//! Effects not listed here are inferred as user effects; `div-by-zero` and `null` are typed
//! at the operations that raise them. `div-by-zero`, `null`, and `parse-error` are abort-only
//! (cannot resume).

const sym = @import("../base/symbol.zig");

/// The finite set of types the built-in signatures use.
pub const Shape = enum {
    void,
    string,
    bytes,
    date,
    timestamp,
    optional_string,
    string_list,
    /// `{op = string payload = string}`: a host capability request.
    host_request,
    /// `{path = string data = bytes}`: a file write.
    write_request,
};

pub const Signature = struct {
    payload: Shape,
    reply: Shape,
};

pub const Kind = union(enum) {
    /// Serviced by the scheduler or a task runner; performable from source with this signature.
    fixed: Signature,
    /// Built by the checker from a schema (a table mutation, a directory listing). Source cannot
    /// perform it: its payload is a compiler envelope, not a Kiki value.
    internal,
};

pub const Entry = struct {
    tag: sym.Symbol,
    kind: Kind,
};

pub const entries = [_]Entry{
    .{ .tag = .host, .kind = .{ .fixed = .{ .payload = .host_request, .reply = .string } } },
    .{ .tag = .read, .kind = .{ .fixed = .{ .payload = .string, .reply = .bytes } } },
    .{ .tag = .env, .kind = .{ .fixed = .{ .payload = .string, .reply = .optional_string } } },
    .{ .tag = .args, .kind = .{ .fixed = .{ .payload = .void, .reply = .string_list } } },
    .{ .tag = .stdin, .kind = .{ .fixed = .{ .payload = .void, .reply = .optional_string } } },
    .{ .tag = .today, .kind = .{ .fixed = .{ .payload = .void, .reply = .date } } },
    .{ .tag = .now, .kind = .{ .fixed = .{ .payload = .void, .reply = .timestamp } } },
    .{ .tag = .resolve, .kind = .{ .fixed = .{ .payload = .string, .reply = .string } } },
    .{ .tag = .@"new-key", .kind = .{ .fixed = .{ .payload = .void, .reply = .string } } },
    .{ .tag = .write, .kind = .{ .fixed = .{ .payload = .write_request, .reply = .void } } },
    .{ .tag = .stdout, .kind = .{ .fixed = .{ .payload = .string, .reply = .void } } },
    .{ .tag = .@"list-files", .kind = .internal },
    .{ .tag = .@"search-files", .kind = .internal },
    .{ .tag = .@"host-table", .kind = .internal },
    .{ .tag = .@"table-insert", .kind = .internal },
    .{ .tag = .@"table-update", .kind = .internal },
    .{ .tag = .@"table-delete", .kind = .internal },
    .{ .tag = .@"table-selection", .kind = .internal },
    .{ .tag = .@"reset-state", .kind = .internal },
    .{ .tag = .@"assert-failed", .kind = .internal },
};

pub fn find(tag: u32) ?Kind {
    for (entries) |entry| {
        if (entry.tag.value() == tag) return entry.kind;
    }
    return null;
}

/// Built-in trap effects that have no single stand-in reply type across all raising sites in one
/// scope, so handlers can only abort and replace the handled expression's value.
pub fn isAbortOnly(tag: u32) bool {
    return sym.isAbortOnlyEffect(tag);
}
