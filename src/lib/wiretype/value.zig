//! Raw wire values. Records are in declaration order and omit absent
//! fields. Bit groups are records and switches contribute the selected value.
//!
//! Port of lib/wiretype/value.ml.

pub const Value = union(enum) {
    int: i64,
    bool: bool,
    bytes: []const u8,
    record: []const Member,
    array: []const Value,

    pub const Member = struct { name: []const u8, value: Value };
};

// PORT STATUS
// source: lib/wiretype/value.ml (+ .mli)
// status: complete
