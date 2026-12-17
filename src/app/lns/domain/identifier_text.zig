//! ASCII character validation for identifier parsers.
//!
//! Port of lib/lns_domain/identifier_text.ml (private to the library).

pub fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isHexDigit(c: u8) bool {
    return switch (c) {
        'a'...'f', 'A'...'F' => true,
        else => isDigit(c),
    };
}

pub fn hasHexWidth(width: usize, text: []const u8) bool {
    if (text.len != width) return false;
    for (text) |c| if (!isHexDigit(c)) return false;
    return true;
}

// PORT STATUS
// source: lib/lns_domain/identifier_text.ml (+ .mli)
// status: complete
