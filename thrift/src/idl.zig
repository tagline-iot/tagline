//! `thrift_idl` library root: lexer, parser, semantic validation and
//! compatibility checks for the Tagline IDL subset. The lexer stays private,
//! as in the OCaml `(private_modules lexer)`.

pub const Ast = @import("idl/ast.zig");
pub const Diagnostic = @import("idl/diagnostic.zig");
pub const Parser = @import("idl/parser.zig");
pub const Validate = @import("idl/validate.zig");
pub const Compat = @import("idl/compat.zig");
