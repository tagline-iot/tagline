//! OCaml `Stdlib.Filename` (Unix flavour), ported from stdlib/filename.ml.
//! Results are slices of the argument, except `basename ""` = ".".

const std = @import("std");

fn isDirSep(name: []const u8, i: usize) bool {
    return name[i] == '/';
}

/// `Filename.basename`: trailing separators are ignored; "" gives ".".
pub fn basename(name: []const u8) []const u8 {
    if (name.len == 0) return ".";
    var n: usize = name.len;
    // find_end
    while (n > 0 and isDirSep(name, n - 1)) n -= 1;
    if (n == 0) return name[0..1];
    const p = n;
    // find_beg
    while (n > 0 and !isDirSep(name, n - 1)) n -= 1;
    return name[n..p];
}

/// `Filename.dirname`: "" gives "."; "a" gives "."; "/a" gives "/"; "a//b/" gives "a".
pub fn dirname(name: []const u8) []const u8 {
    if (name.len == 0) return ".";
    var n: usize = name.len;
    // trailing_sep
    while (n > 0 and isDirSep(name, n - 1)) n -= 1;
    if (n == 0) return name[0..1];
    // base
    while (n > 0 and !isDirSep(name, n - 1)) n -= 1;
    if (n == 0) return ".";
    // intermediate_sep
    while (n > 0 and isDirSep(name, n - 1)) n -= 1;
    if (n == 0) return name[0..1];
    return name[0..n];
}

/// `Filename.concat`.
pub fn concat(buf: []u8, dir: []const u8, file: []const u8) error{NoSpaceLeft}![]u8 {
    const needs_sep = dir.len == 0 or !isDirSep(dir, dir.len - 1);
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ dir, if (needs_sep) "/" else "", file });
}

fn extensionLen(name: []const u8) usize {
    var i = name.len;
    while (i > 0) {
        i -= 1;
        if (isDirSep(name, i)) return 0;
        if (name[i] == '.') {
            const dot = i;
            var j = dot;
            while (j > 0) {
                j -= 1;
                if (isDirSep(name, j)) return 0;
                if (name[j] != '.') return name.len - dot;
            }
            return 0;
        }
    }
    return 0;
}

/// `Filename.extension`: includes the leading dot; "" when there is none.
pub fn extension(name: []const u8) []const u8 {
    return name[name.len - extensionLen(name) ..];
}

/// `Filename.remove_extension`.
pub fn removeExtension(name: []const u8) []const u8 {
    return name[0 .. name.len - extensionLen(name)];
}

test "basename and remove_extension match OCaml" {
    const t = std.testing;
    try t.expectEqualStrings(".", basename(""));
    try t.expectEqualStrings("/", basename("///"));
    try t.expectEqualStrings("b", basename("a/b/"));
    try t.expectEqualStrings("common.thrift", basename("x/common.thrift"));
    try t.expectEqualStrings("common", removeExtension("common.thrift"));
    try t.expectEqualStrings("a.b", removeExtension("a.b.c"));
    try t.expectEqualStrings(".bashrc", removeExtension(".bashrc"));
    try t.expectEqualStrings("..x", removeExtension("..x"));
    try t.expectEqualStrings("a/.x", removeExtension("a/.x"));
    try t.expectEqualStrings(".c", extension("b.c"));
    try t.expectEqualStrings(".", dirname(""));
    try t.expectEqualStrings(".", dirname("a"));
    try t.expectEqualStrings("/", dirname("/a"));
    try t.expectEqualStrings("/", dirname("/"));
    try t.expectEqualStrings("a", dirname("a//b/"));
    try t.expectEqualStrings("/tmp/x", dirname("/tmp/x/db.sqlite"));
    try t.expectEqualStrings("", extension("b"));
}
