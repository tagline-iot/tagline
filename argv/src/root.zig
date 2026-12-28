//! The command-line parser of the tagline executables: the subset of
//! Cmdliner (as pinned by tagline-lns) that their commands use, with the
//! same resolution rules, error wording, exit codes and plain help pages
//! (PORTING §5: one argv parser; exit 0 / 1 / 124 usage / 125 internal).
//!
//! - Commands resolve from the leading arguments that are not options.
//!   There are no prefixes (`CMDLINER_LEGACY_PREFIXES` is not supported).
//! - Options are `--name`, `--name=v`, `--name v` (when `v` does not start
//!   with `-`), `-x`, `-xv`. A short flag shares its dash (`-vv`). `--`
//!   ends the options. `--help[=FMT]` works on every command and wins over
//!   other errors.
//! - Unknown options and commands get Cmdliner's hints (edit distance
//!   below 3); all unknown options are reported together.
//! - A leaf converts its options in its own order (the term's order),
//!   reporting the first failure: `Matches.single`, `Matches.all`,
//!   `Matches.flagCount`.
//! - Errors print "Usage: …" and "PROG: message", the message wrapped like
//!   Format (lines of at most 77 columns, continuation under the message).
//!   Help is always the plain page (`--help=groff`/`pager` print it too).
//! - An option with `env` falls back to that environment variable when it
//!   is absent from the command line (`parseEnv`); a flag reads it as a
//!   boolean. Values are trimmed, and an empty value counts as unset.
//!   `Command.envs` documents variables that have no option.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const exit_ok: u8 = 0;
pub const exit_usage: u8 = 124;
pub const exit_internal: u8 = 125;

pub const Kind = enum { opt, opt_all, flag_all };

pub const Opt = struct {
    long: []const u8,
    short: ?u8 = null,
    kind: Kind,
    docv: []const u8 = "",
    /// Markup: `$(b,text)`, `$(i,text)`, `$(docv)`, `$(mname)`.
    doc: []const u8,
    /// The `(absent=…)` shown in help.
    absent: ?[]const u8 = null,
    /// The environment variable read when the option is absent.
    env: ?[]const u8 = null,
};

/// An environment variable without an option, for the ENVIRONMENT section.
pub const EnvInfo = struct { name: []const u8, doc: []const u8 };

/// Looks up environment variables. The parser reads nothing else from the
/// process; `none` has no variables.
pub const Env = struct {
    context: ?*const anyopaque = null,
    lookup: *const fn (?*const anyopaque, []const u8) ?[]const u8 = noVariables,

    pub const none: Env = .{};

    fn noVariables(_: ?*const anyopaque, _: []const u8) ?[]const u8 {
        return null;
    }

    /// The variables of `map`, which must outlive the parse results.
    pub fn fromMap(map: *const std.process.Environ.Map) Env {
        return .{ .context = map, .lookup = struct {
            fn get(context: ?*const anyopaque, name: []const u8) ?[]const u8 {
                const m: *const std.process.Environ.Map = @ptrCast(@alignCast(context.?));
                return m.get(name);
            }
        }.get };
    }

    /// The trimmed value of `name`; null when unset or empty.
    pub fn get(self: Env, name: []const u8) ?[]const u8 {
        const raw = self.lookup(self.context, name) orelse return null;
        const value = std.mem.trim(u8, raw, " \t\r\n");
        return if (value.len == 0) null else value;
    }
};

pub const Exit = struct { code: u8, doc: []const u8 };

pub const default_exits = [_]Exit{
    .{ .code = 0, .doc = "on success." },
    .{ .code = 123, .doc = "on indiscriminate errors reported on standard error." },
    .{ .code = 124, .doc = "on command line parsing errors." },
    .{ .code = 125, .doc = "on unexpected internal errors (bugs)." },
};

pub const Command = struct {
    name: []const u8,
    doc: []const u8,
    /// DESCRIPTION paragraphs (markup as `Opt.doc`).
    man: []const []const u8 = &.{},
    /// Shown in order under EXIT STATUS.
    exits: []const Exit = &default_exits,
    /// A group when non-empty; keep it sorted by name.
    children: []const *const Command = &.{},
    /// Shown as a group even without children (an application whose
    /// commands are not in this build); resolving to it runs it.
    group: bool = false,
    options: []const Opt = &.{},
    /// Environment variables that have no option (secrets, for example).
    envs: []const EnvInfo = &.{},

    pub fn isGroup(self: *const Command) bool {
        return self.group or self.children.len > 0;
    }
};

pub const max_depth = 4;

pub const Path = struct {
    items: [max_depth]*const Command = undefined,
    len: usize = 0,

    pub fn leaf(self: *const Path) *const Command {
        return self.items[self.len - 1];
    }

    fn push(self: *Path, c: *const Command) void {
        self.items[self.len] = c;
        self.len += 1;
    }

    /// "prog sub sub".
    pub fn format(self: Path, w: *Writer) Writer.Error!void {
        for (self.items[0..self.len], 0..) |c, i| {
            if (i > 0) try w.writeByte(' ');
            try w.writeAll(c.name);
        }
    }
};

pub const Occurrence = struct { name: []const u8, value: ?[]const u8 };

pub const Outcome = union(enum) {
    help: Path,
    usage: struct { path: Path, message: []const u8 },
    run: struct { path: Path, matches: Matches },
};

/// Parses `args` (without the executable) with no environment. Allocations
/// live in `arena`.
pub fn parse(arena: Allocator, root: *const Command, args: []const []const u8) Allocator.Error!Outcome {
    return parseEnv(arena, root, args, .none);
}

/// Parses `args`; options with `env` fall back to `env`'s variables.
pub fn parseEnv(arena: Allocator, root: *const Command, args: []const []const u8, env: Env) Allocator.Error!Outcome {
    var path: Path = .{};
    path.push(root);
    var i: usize = 0;
    while (i < args.len) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--") or isOpt(a)) break;
        const current = path.leaf();
        if (current.children.len == 0) break;
        const child = for (current.children) |c| {
            if (std.mem.eql(u8, c.name, a)) break c;
        } else {
            return .{ .usage = .{ .path = path, .message = try unknownCommand(arena, current, a) } };
        };
        if (path.len == max_depth) break;
        path.push(child);
        i += 1;
    }
    const command = path.leaf();
    var matches = try scan(arena, command, args[i..]);
    if (matches.help) return .{ .help = path };
    // A group has no term of its own: its options are never looked at.
    if (command.children.len > 0) {
        var out: Writer.Allocating = .init(arena);
        out.writer.writeAll("required COMMAND name is missing, must be ") catch return error.OutOfMemory;
        writeAlts(&out.writer, command.children, null) catch return error.OutOfMemory;
        return .{ .usage = .{ .path = path, .message = out.written() } };
    }
    if (matches.unknown.items.len > 0) {
        return .{ .usage = .{ .path = path, .message = try std.mem.join(arena, "\n", matches.unknown.items) } };
    }
    if (matches.positional.items.len > 0) {
        var out: Writer.Allocating = .init(arena);
        out.writer.writeAll("too many arguments, don't know what to do with ") catch return error.OutOfMemory;
        for (matches.positional.items, 0..) |p, k| {
            if (k > 0) out.writer.writeAll(", ") catch return error.OutOfMemory;
            out.writer.print("'{s}'", .{p}) catch return error.OutOfMemory;
        }
        return .{ .usage = .{ .path = path, .message = out.written() } };
    }
    matches.arena = arena;
    matches.env = env;
    return .{ .run = .{ .path = path, .matches = matches } };
}

fn isOpt(s: []const u8) bool {
    return s.len > 1 and s[0] == '-';
}

const OptArg = struct { name: []const u8, value: ?[]const u8 };

/// `parse_opt_arg`.
fn parseOptArg(s: []const u8) OptArg {
    if (s.len <= 1) return .{ .name = "-", .value = null };
    if (s[1] != '-') {
        if (s.len == 2) return .{ .name = s, .value = null };
        return .{ .name = s[0..2], .value = s[2..] };
    }
    if (std.mem.indexOfScalar(u8, s, '=')) |eq| return .{ .name = s[0..eq], .value = s[eq + 1 ..] };
    return .{ .name = s, .value = null };
}

/// Option occurrences of a leaf, by index in `Command.options`.
pub const Matches = struct {
    arena: Allocator = undefined,
    command: *const Command,
    per_opt: []std.ArrayList(Occurrence),
    help: bool = false,
    unknown: std.ArrayList([]const u8) = .empty,
    positional: std.ArrayList([]const u8) = .empty,
    /// The usage message of the last failed conversion.
    message: []const u8 = "",
    env: Env = .none,

    pub const Error = error{ Usage, OutOfMemory };

    /// A conversion: the value, or the reason (Cmdliner's `conv` error).
    pub fn Converted(comptime T: type) type {
        return union(enum) { ok: T, err: []const u8 };
    }

    fn fail(self: *Matches, comptime fmt: []const u8, args: anytype) Error {
        self.message = try std.fmt.allocPrint(self.arena, fmt, args);
        return error.Usage;
    }

    /// `Arg.opt`: null when absent. `conv` is
    /// `fn (@TypeOf(context), Allocator, []const u8) Allocator.Error!Converted(T)`.
    pub fn single(self: *Matches, index: usize, context: anytype, comptime conv: anytype) Error!?ConvType(conv) {
        const occurrences = self.per_opt[index].items;
        if (occurrences.len == 0) {
            const name = self.command.options[index].env orelse return null;
            const value = self.env.get(name) orelse return null;
            return try self.convertEnv(name, value, context, conv);
        }
        if (occurrences.len > 1) {
            const f = occurrences[0].name;
            const g = occurrences[1].name;
            if (std.mem.eql(u8, f, g)) return self.fail("option '{s}' cannot be repeated", .{f});
            return self.fail("options '{s}' and '{s}' cannot be present at the same time", .{ f, g });
        }
        return try self.convert(occurrences[0], context, conv);
    }

    /// `Arg.opt_all`: every occurrence, in command-line order.
    pub fn all(self: *Matches, index: usize, context: anytype, comptime conv: anytype) Error![]ConvType(conv) {
        const occurrences = self.per_opt[index].items;
        if (occurrences.len == 0) if (self.command.options[index].env) |name| if (self.env.get(name)) |value| {
            const out = try self.arena.alloc(ConvType(conv), 1);
            out[0] = try self.convertEnv(name, value, context, conv);
            return out;
        };
        const out = try self.arena.alloc(ConvType(conv), occurrences.len);
        for (occurrences, out) |o, *v| v.* = try self.convert(o, context, conv);
        return out;
    }

    /// `Arg.flag_all`: how many times the flag was given. When it is absent
    /// its environment variable counts once if it reads as true.
    pub fn flagCount(self: *Matches, index: usize) Error!usize {
        for (self.per_opt[index].items) |o| if (o.value) |v|
            return self.fail("option '{s}' is a flag, it cannot take the argument '{s}'", .{ o.name, v });
        const count = self.per_opt[index].items.len;
        if (count > 0) return count;
        const name = self.command.options[index].env orelse return 0;
        const value = self.env.get(name) orelse return 0;
        return if (try self.envBool(name, value)) 1 else 0;
    }

    /// The trimmed value of an environment variable; null when unset or
    /// empty. For the variables listed in `Command.envs`.
    pub fn envValue(self: *const Matches, name: []const u8) ?[]const u8 {
        return self.env.get(name);
    }

    fn envBool(self: *Matches, name: []const u8, value: []const u8) Error!bool {
        for ([_][]const u8{ "true", "yes", "y", "1" }) |t| if (std.ascii.eqlIgnoreCase(value, t)) return true;
        for ([_][]const u8{ "false", "no", "n", "0" }) |f| if (std.ascii.eqlIgnoreCase(value, f)) return false;
        return self.fail("environment variable '{s}': invalid value '{s}', must be a boolean (true, false, yes, no, 1 or 0)", .{ name, value });
    }

    fn convertEnv(self: *Matches, name: []const u8, value: []const u8, context: anytype, comptime conv: anytype) Error!ConvType(conv) {
        return switch (try conv(context, self.arena, value)) {
            .ok => |v| v,
            .err => |e| self.fail("environment variable '{s}': {s}", .{ name, e }),
        };
    }

    fn convert(self: *Matches, o: Occurrence, context: anytype, comptime conv: anytype) Error!ConvType(conv) {
        const value = o.value orelse return self.fail("option '{s}' needs an argument", .{o.name});
        return switch (try conv(context, self.arena, value)) {
            .ok => |v| v,
            .err => |e| self.fail("option '{s}': {s}", .{ o.name, e }),
        };
    }
};

fn ConvType(comptime conv: anytype) type {
    const R = @typeInfo(@typeInfo(@TypeOf(conv)).@"fn".return_type.?).error_union.payload;
    return @FieldType(R, "ok");
}

fn scan(arena: Allocator, command: *const Command, input: []const []const u8) Allocator.Error!Matches {
    const per_opt = try arena.alloc(std.ArrayList(Occurrence), command.options.len);
    for (per_opt) |*p| p.* = .empty;
    var m: Matches = .{ .command = command, .per_opt = per_opt };
    var queue: std.ArrayList([]const u8) = .empty;
    try queue.appendSlice(arena, input);
    var k: usize = 0;
    while (k < queue.items.len) : (k += 1) {
        const s = queue.items[k];
        if (std.mem.eql(u8, s, "--")) {
            try m.positional.appendSlice(arena, queue.items[k + 1 ..]);
            break;
        }
        if (!isOpt(s)) {
            try m.positional.append(arena, s);
            continue;
        }
        const arg = parseOptArg(s);
        if (std.mem.eql(u8, arg.name, "--help")) {
            // `--help[=FMT]`: an optional value, possibly the next argument.
            m.help = true;
            if (arg.value == null and k + 1 < queue.items.len and !isOpt(queue.items[k + 1])) k += 1;
            continue;
        }
        const index = findOpt(command, arg.name) orelse {
            try m.unknown.append(arena, try unknownOption(arena, command, s, arg.name));
            continue;
        };
        const spec = command.options[index];
        var value = arg.value;
        if (spec.kind == .flag_all) {
            if (value) |v| if (arg.name.len == 2) {
                // Short flag dash sharing: `-vv` is `-v -v`.
                try queue.insert(arena, k + 1, try std.mem.concat(arena, u8, &.{ "-", v }));
                value = null;
            };
        } else if (value == null and k + 1 < queue.items.len and !isOpt(queue.items[k + 1])) {
            k += 1;
            value = queue.items[k];
        }
        try per_opt[index].append(arena, .{ .name = arg.name, .value = value });
    }
    return m;
}

fn findOpt(command: *const Command, name: []const u8) ?usize {
    for (command.options, 0..) |o, i| {
        if (name.len > 2 and std.mem.startsWith(u8, name, "--") and std.mem.eql(u8, name[2..], o.long)) return i;
        if (o.short) |c| if (name.len == 2 and name[0] == '-' and name[1] == c) return i;
    }
    return null;
}

// ------------------------------------------------------------------- hints

/// `Cmdliner_base.edit_distance`.
fn editDistance(a: []const u8, b: []const u8) usize {
    const s0 = if (a.len <= b.len) a else b;
    const s1 = if (a.len <= b.len) b else a;
    var row0: [128]usize = undefined;
    var row: [128]usize = undefined;
    if (s0.len + 1 > row0.len) return std.math.maxInt(usize);
    for (0..s0.len + 1) |x| row0[x] = x;
    for (1..s1.len + 1) |i| {
        row[0] = i;
        for (1..s0.len + 1) |j| {
            row[j] = if (s0[j - 1] == s1[i - 1]) row0[j - 1] else @min(row0[j - 1] + 1, row0[j] + 1, row[j - 1] + 1);
        }
        @memcpy(row0[0 .. s0.len + 1], row[0 .. s0.len + 1]);
    }
    return row0[s0.len];
}

/// The order of `Cmdliner_trie.ambiguities`: a longer key before a key
/// that is its prefix, otherwise byte order.
fn trieBefore(_: void, a: []const u8, b: []const u8) bool {
    if (a.len > b.len and std.mem.startsWith(u8, a, b)) return true;
    if (b.len > a.len and std.mem.startsWith(u8, b, a)) return false;
    return std.mem.order(u8, a, b) == .lt;
}

/// `Cmdliner_base.suggest`: the closest names (distance below 3), the last
/// of equally close ones first.
fn suggest(arena: Allocator, s: []const u8, candidates: []const []const u8) Allocator.Error![]const []const u8 {
    var best: usize = std.math.maxInt(usize);
    var out: std.ArrayList([]const u8) = .empty;
    for (candidates) |name| {
        const d = editDistance(s, name);
        if (d == best) {
            try out.insert(arena, 0, name);
        } else if (d < best) {
            best = d;
            out.clearRetainingCapacity();
            try out.append(arena, name);
        }
    }
    return if (best < 3) out.items else &.{};
}

fn optionNames(arena: Allocator, command: *const Command) Allocator.Error![][]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    try names.append(arena, "--help");
    for (command.options) |o| {
        try names.append(arena, try std.mem.concat(arena, u8, &.{ "--", o.long }));
        if (o.short) |c| try names.append(arena, try std.fmt.allocPrint(arena, "-{c}", .{c}));
    }
    std.mem.sort([]const u8, names.items, {}, trieBefore);
    return names.items;
}

/// `hint_matching_opt`.
fn optionHints(arena: Allocator, command: *const Command, s: []const u8) Allocator.Error![]const []const u8 {
    if (s.len <= 2) return &.{};
    const short_text = if (s[1] != '-') s else s[1..];
    const long_text = if (s[1] != '-') try std.mem.concat(arena, u8, &.{ "-", s }) else s;
    const short_opt = parseOptArg(short_text).name;
    const long_opt = parseOptArg(long_text).name;
    const names = try optionNames(arena, command);
    const is_short = for (names) |n| {
        if (std.mem.eql(u8, n, short_opt)) break true;
    } else false;
    const l = try suggest(arena, long_opt, names);
    if (!is_short) return l;
    if (l.len == 0) return try arena.dupe([]const u8, &.{short_opt});
    for (l) |n| if (std.mem.eql(u8, n, short_opt)) return l;
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(arena, short_opt);
    try out.appendSlice(arena, l);
    return out.items;
}

fn unknownOption(arena: Allocator, command: *const Command, s: []const u8, name: []const u8) Allocator.Error![]const u8 {
    const hints = try optionHints(arena, command, s);
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.print("unknown option '{s}'", .{name}) catch return error.OutOfMemory;
    if (hints.len > 0) {
        w.writeAll(". Did you mean ") catch return error.OutOfMemory;
        writeAltNames(w, hints) catch return error.OutOfMemory;
        w.writeByte('?') catch return error.OutOfMemory;
    }
    return out.written();
}

fn unknownCommand(arena: Allocator, group: *const Command, name: []const u8) Allocator.Error![]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (group.children) |c| try names.append(arena, c.name);
    // `ambiguities ""` is empty unless the group has several commands.
    var hints: []const []const u8 = &.{};
    if (names.items.len > 1) {
        const sorted = try arena.dupe([]const u8, names.items);
        std.mem.sort([]const u8, sorted, {}, trieBefore);
        hints = try suggest(arena, name, sorted);
    }
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.print("unknown command '{s}'", .{name}) catch return error.OutOfMemory;
    if (hints.len > 0) {
        w.writeAll(". Did you mean ") catch return error.OutOfMemory;
        writeAltNames(w, hints) catch return error.OutOfMemory;
        w.writeByte('?') catch return error.OutOfMemory;
    } else {
        w.writeAll(". Must be ") catch return error.OutOfMemory;
        writeAltNames(w, names.items) catch return error.OutOfMemory;
    }
    return out.written();
}

/// `pp_alts`: 'a' / either 'a' or 'b' / one of 'a', 'b' or 'c'.
fn writeAltNames(w: *Writer, names: []const []const u8) Writer.Error!void {
    switch (names.len) {
        0 => {},
        1 => try w.print("'{s}'", .{names[0]}),
        2 => try w.print("either '{s}' or '{s}'", .{ names[0], names[1] }),
        else => {
            try w.writeAll("one of ");
            for (names[0 .. names.len - 1], 0..) |n, i| {
                if (i > 0) try w.writeAll(", ");
                try w.print("'{s}'", .{n});
            }
            try w.print(" or '{s}'", .{names[names.len - 1]});
        },
    }
}

fn writeAlts(w: *Writer, children: []const *const Command, _: ?void) Writer.Error!void {
    var buf: [16][]const u8 = undefined;
    const n = @min(children.len, buf.len);
    for (children[0..n], 0..) |c, i| buf[i] = c.name;
    try writeAltNames(w, buf[0..n]);
}

// ---------------------------------------------------------------- output

const error_limit = 77;
const help_limit = 77;

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\r' or c == '\t';
}

/// Writes `text`'s words separated by single spaces, breaking before a word
/// that would end past `limit`; continuation lines start at `indent`.
/// Returns the column after the text.
fn wrap(w: *Writer, text: []const u8, start_col: usize, indent: usize, limit: usize) Writer.Error!usize {
    var col = start_col;
    var first = true;
    var it = std.mem.tokenizeAny(u8, text, " \n\r\t");
    while (it.next()) |word| {
        if (first) {
            try w.writeAll(word);
            col += word.len;
            first = false;
            continue;
        }
        if (col + 1 + word.len > limit) {
            try w.writeByte('\n');
            try w.splatByteAll(' ', indent);
            col = indent;
        } else {
            try w.writeByte(' ');
            col += 1;
        }
        try w.writeAll(word);
        col += word.len;
    }
    return col;
}

fn writeSynopsisTail(w: *Writer, command: *const Command) Writer.Error!void {
    if (command.isGroup()) {
        try w.writeAll(" COMMAND …");
    } else if (command.options.len > 0) {
        try w.writeAll(" [OPTION]…");
    }
}

/// A usage error, as Cmdliner prints it on stderr.
pub fn writeUsageError(w: *Writer, prog: []const u8, path: Path, message: []const u8) Writer.Error!void {
    try w.print("Usage: {s}", .{prog});
    for (path.items[1..path.len]) |c| try w.print(" {s}", .{c.name});
    try w.writeAll(" [--help]");
    try writeSynopsisTail(w, path.leaf());
    try w.print("\n{s}: ", .{prog});
    _ = try wrap(w, message, prog.len + 2, prog.len + 2, error_limit);
    try w.writeByte('\n');
}

/// Expands markup into plain text.
fn markup(arena: Allocator, text: []const u8, docv: []const u8, prog: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '$' and i + 1 < text.len and text[i + 1] == '(') {
            const close = std.mem.indexOfScalarPos(u8, text, i, ')') orelse text.len;
            const inner = text[i + 2 .. @min(close, text.len)];
            if (std.mem.eql(u8, inner, "docv")) {
                try out.appendSlice(arena, docv);
            } else if (std.mem.eql(u8, inner, "mname")) {
                try out.appendSlice(arena, prog);
            } else if (std.mem.indexOfScalar(u8, inner, ',')) |comma| {
                try out.appendSlice(arena, inner[comma + 1 ..]);
            } else {
                try out.appendSlice(arena, inner);
            }
            i = close + 1;
            continue;
        }
        try out.append(arena, text[i]);
        i += 1;
    }
    return out.items;
}

const Help = struct {
    w: *Writer,
    arena: Allocator,
    prog: []const u8,

    fn section(self: Help, title: []const u8) Writer.Error!void {
        try self.w.print("{s}\n", .{title});
    }

    fn paragraph(self: Help, text: []const u8) Writer.Error!void {
        try self.w.splatByteAll(' ', 7);
        _ = try wrap(self.w, text, 7, 7, help_limit);
        try self.w.writeAll("\n\n");
    }

    fn item(self: Help, label: []const u8, text: []const u8) Writer.Error!void {
        try self.w.splatByteAll(' ', 7);
        const col = try wrap(self.w, label, 7, 7, help_limit);
        if (label.len < 4) {
            try self.w.splatByteAll(' ', 4 - label.len);
            _ = try wrap(self.w, text, col + 4 - label.len, 11, help_limit);
        } else {
            try self.w.writeByte('\n');
            try self.w.splatByteAll(' ', 11);
            _ = try wrap(self.w, text, 11, 11, help_limit);
        }
        try self.w.writeAll("\n\n");
    }
};

fn optionKey(_: void, a: Opt, b: Opt) bool {
    return std.mem.order(u8, a.long, b.long) == .lt;
}

/// The plain man page of `path`'s command (`--help=plain`).
pub fn writeHelp(arena: Allocator, w: *Writer, prog: []const u8, path: Path) (Writer.Error || Allocator.Error)!void {
    const command = path.leaf();
    const h: Help = .{ .w = w, .arena = arena, .prog = prog };
    var full: Writer.Allocating = .init(arena);
    full.writer.writeAll(prog) catch return error.OutOfMemory;
    for (path.items[1..path.len]) |c| full.writer.print(" {s}", .{c.name}) catch return error.OutOfMemory;
    const invocation = full.written();
    const dashed = try std.mem.replaceOwned(u8, arena, invocation, " ", "-");

    try h.section("NAME");
    try h.paragraph(try std.fmt.allocPrint(arena, "{s} - {s}", .{ dashed, try markup(arena, command.doc, "", prog) }));
    try h.section("SYNOPSIS");
    {
        var s: Writer.Allocating = .init(arena);
        s.writer.writeAll(invocation) catch return error.OutOfMemory;
        writeSynopsisTail(&s.writer, command) catch return error.OutOfMemory;
        try h.paragraph(s.written());
    }
    if (command.man.len > 0) {
        try h.section("DESCRIPTION");
        for (command.man) |p| try h.paragraph(try markup(arena, p, "", prog));
    }
    if (command.isGroup()) {
        try h.section("COMMANDS");
        for (command.children) |c| {
            const label = try std.fmt.allocPrint(arena, "{s}{s}", .{ c.name, if (c.isGroup()) " COMMAND …" else if (c.options.len > 0) " [OPTION]…" else "" });
            try h.item(label, try markup(arena, c.doc, "", prog));
        }
    }
    if (command.options.len > 0) {
        try h.section("OPTIONS");
        const sorted = try arena.dupe(Opt, command.options);
        std.mem.sort(Opt, sorted, {}, optionKey);
        for (sorted) |o| {
            const name = switch (o.kind) {
                .flag_all => if (o.short) |c|
                    try std.fmt.allocPrint(arena, "-{c}, --{s}", .{ c, o.long })
                else
                    try std.fmt.allocPrint(arena, "--{s}", .{o.long}),
                .opt, .opt_all => try std.fmt.allocPrint(arena, "--{s}={s}", .{ o.long, o.docv }),
            };
            const absent = if (o.kind == .flag_all) null else o.absent;
            const label = if (absent) |a| if (o.env) |e|
                try std.fmt.allocPrint(arena, "{s} (absent={s} or {s} env)", .{ name, a, e })
            else
                try std.fmt.allocPrint(arena, "{s} (absent={s})", .{ name, a }) else if (o.env) |e|
                try std.fmt.allocPrint(arena, "{s} (absent {s} env)", .{ name, e })
            else
                name;
            try h.item(label, try markup(arena, o.doc, o.docv, prog));
        }
    }
    try h.section("COMMON OPTIONS");
    try h.item("--help[=FMT] (default=auto)", "Show this help in format FMT. The value FMT must be one of auto, pager, groff or plain. With auto, the format is pager or plain whenever the TERM env var is dumb or undefined.");
    try h.section("EXIT STATUS");
    try h.paragraph(try std.fmt.allocPrint(arena, "{s} exits with:", .{invocation}));
    for (command.exits) |e| try h.item(try std.fmt.allocPrint(arena, "{d}", .{e.code}), e.doc);
    try writeEnvironment(h, command, invocation);
    if (path.len > 1) {
        try h.section("SEE ALSO");
        try h.paragraph(try std.fmt.allocPrint(arena, "{s}(1)", .{prog}));
    }
}

fn envKey(_: void, a: EnvInfo, b: EnvInfo) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// The ENVIRONMENT section: the options' variables and `Command.envs`, by
/// name.
fn writeEnvironment(h: Help, command: *const Command, invocation: []const u8) (Writer.Error || Allocator.Error)!void {
    var envs: std.ArrayList(EnvInfo) = .empty;
    for (command.options) |o| if (o.env) |name|
        try envs.append(h.arena, .{ .name = name, .doc = try std.fmt.allocPrint(h.arena, "See option --{s}.", .{o.long}) });
    for (command.envs) |e| try envs.append(h.arena, .{ .name = e.name, .doc = try markup(h.arena, e.doc, "", h.prog) });
    if (envs.items.len == 0) return;
    std.mem.sort(EnvInfo, envs.items, {}, envKey);
    try h.section("ENVIRONMENT");
    try h.paragraph(try std.fmt.allocPrint(h.arena, "These environment variables affect the execution of {s}:", .{invocation}));
    for (envs.items) |e| try h.item(e.name, e.doc);
}

/// Exit codes `exits` plus Cmdliner's defaults, in code order.
pub fn withDefaults(comptime extra: []const Exit) [extra.len + default_exits.len]Exit {
    var out: [extra.len + default_exits.len]Exit = undefined;
    var n: usize = 0;
    for (default_exits) |d| {
        for (extra) |e| if (e.code < d.code and !contains(out[0..n], e.code)) {
            out[n] = e;
            n += 1;
        };
        out[n] = d;
        n += 1;
    }
    for (extra) |e| if (!contains(out[0..n], e.code)) {
        out[n] = e;
        n += 1;
    };
    return out;
}

fn contains(list: []const Exit, code: u8) bool {
    for (list) |e| if (e.code == code) return true;
    return false;
}

// PORT STATUS
// source: cmdliner (opam, as pinned by tagline-lns): Cmdliner_eval command
//   lookup, Cmdliner_cline option scanning and hints, Cmdliner_msg errors,
//   Cmdliner_manpage plain pages, Cmdliner_base.suggest/edit_distance
// status: complete for the features the tagline command lines use (no
//   positional arguments, man sections beyond the generated ones, or
//   completion)
// divergences: help is always the plain page; `CMDLINER_LEGACY_PREFIXES`
//   is ignored; wrapping is greedy at 77 columns,
//   checked against Cmdliner's output for these pages; environment values
//   are trimmed and an empty value counts as unset; the environment is an
//   explicit `Env` passed to `parseEnv`, not read from the process

test {
    _ = @import("test/parser_test.zig");
}
