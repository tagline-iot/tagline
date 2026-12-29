/// A value or an error that carries data. Zig's error sets hold only a name;
/// this is used where the caller needs more, such as which field was wrong.
pub fn Result(comptime T: type, comptime E: type) type {
    return union(enum) {
        ok: T,
        err: E,

        pub fn isOk(self: @This()) bool {
            return self == .ok;
        }
    };
}
