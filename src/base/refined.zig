//! Validation predicates for the refined-string types (`email`, `url`).
//! Shared by bare literals (desugar), `:email` / `:url` constructors (check), and runtime parsers.

const std = @import("std");

fn hasWhitespaceOrControl(bytes: []const u8) bool {
    for (bytes) |c| {
        if (c <= 0x20 or c == 0x7f) return true;
    }
    return false;
}

/// `local@domain` with non-empty local part, at least two non-empty dot-separated domain labels,
/// and no whitespace or control characters.
pub fn isValidEmail(bytes: []const u8) bool {
    if (bytes.len == 0 or hasWhitespaceOrControl(bytes)) return false;
    const at = std.mem.findScalar(u8, bytes, '@') orelse return false;
    const local = bytes[0..at];
    const domain = bytes[at + 1 ..];
    if (local.len == 0 or domain.len == 0) return false;
    if (std.mem.findScalar(u8, domain, '@') != null) return false;

    var label_count: usize = 0;
    var it = std.mem.splitScalar(u8, domain, '.');
    while (it.next()) |label| {
        if (label.len == 0) return false;
        label_count += 1;
    }
    return label_count >= 2;
}

/// `scheme:rest` with an alphabetic scheme and non-empty remainder (for `scheme://`, non-empty
/// after `://`), a relative workspace path containing `/` and a path segment, or an image
/// filename with a non-empty stem. No whitespace or control characters.
pub fn isValidUrl(bytes: []const u8) bool {
    if (bytes.len == 0 or hasWhitespaceOrControl(bytes)) return false;
    if (std.mem.findScalar(u8, bytes, ':')) |colon| {
        const scheme = bytes[0..colon];
        const rest = bytes[colon + 1 ..];
        if (scheme.len == 0 or rest.len == 0) return false;
        for (scheme) |c| {
            if (!std.ascii.isAlphabetic(c)) return false;
        }
        if (std.mem.startsWith(u8, rest, "//")) return rest.len > 2;
        return true;
    }
    if (std.mem.findScalar(u8, bytes, '/') != null) {
        for (bytes) |c| {
            if (c != '/') return true;
        }
        return false;
    }
    const image_exts = [_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".webp" };
    for (image_exts) |ext| {
        if (bytes.len > ext.len and std.ascii.endsWithIgnoreCase(bytes, ext)) return true;
    }
    return false;
}

test "email validation" {
    try std.testing.expect(isValidEmail("alice@example.com"));
    try std.testing.expect(isValidEmail("first.last+tag@sub.co.uk"));

    try std.testing.expect(!isValidEmail(""));
    try std.testing.expect(!isValidEmail("a@b"));
    try std.testing.expect(!isValidEmail("@b.com"));
    try std.testing.expect(!isValidEmail("a@.com"));
    try std.testing.expect(!isValidEmail("a@b.com."));
    try std.testing.expect(!isValidEmail("a@b..com"));
    try std.testing.expect(!isValidEmail("a@b@c.com"));
    try std.testing.expect(!isValidEmail("a b@c.com"));
    try std.testing.expect(!isValidEmail("a@b.com\n"));
    try std.testing.expect(!isValidEmail("a@b.com\t"));
}

test "url validation" {
    try std.testing.expect(isValidUrl("https://example.com/path"));
    try std.testing.expect(isValidUrl("mailto:alice@example.com"));
    try std.testing.expect(isValidUrl("foo/aa.jpg"));
    try std.testing.expect(isValidUrl("photo.PNG"));

    try std.testing.expect(!isValidUrl(""));
    try std.testing.expect(!isValidUrl("no-scheme"));
    try std.testing.expect(!isValidUrl("http://"));
    try std.testing.expect(!isValidUrl("http:"));
    try std.testing.expect(!isValidUrl("://example.com"));
    try std.testing.expect(!isValidUrl("123://example.com"));
    try std.testing.expect(!isValidUrl("/"));
    try std.testing.expect(!isValidUrl("///"));
    try std.testing.expect(!isValidUrl(".png"));
    try std.testing.expect(!isValidUrl("https://a.com/x y"));
    try std.testing.expect(!isValidUrl("https://a.com\n"));
}
