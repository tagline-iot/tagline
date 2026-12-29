# Interim reviewer for the Tagline IDL conventions (ADR-0006 §9.2, §10.2,
# tasks/lns-idl.md) until lib/thrift_idl provides a real parser.
#
# It assumes the layout used in idl/: one declaration element per line,
# blocks opened with "kind Name {" and closed with "}" on their own line.
# Checks per file:
#   - only // comments; no forbidden constructs (const, union, extends,
#     oneway, senum, slist, cpp_include, annotations, defaults);
#   - `namespace py tagline.rpc.v1` (internal: tagline.rpc.internal);
#   - every typedef, struct, exception, enum, service, field and method has
#     a // comment on the same line or the line before;
#   - fields: "N: required|optional TYPE name", N >= 1, unique per block;
#   - enums: explicit values, first value UNKNOWN = 0, unique names/values;
#   - methods: numbered arguments, first argument `1: RequestContext ctx`,
#     a `throws` clause with numbered entries including Unauthenticated for v1;
#   - methods named update<X> take `3: Revision expected_revision`; methods
#     named delete<X> declare ResourceInUse (RESTRICT deletes, ADR-0006
#     §10.2);
#   - field, argument and method names are not Thrift keywords (e.g. `list`)
#     or reserved words of the Apache compiler (e.g. `delete`).
# Prints FILE:LINE: message for each violation and exits 1 if any.

BEGIN {
  # Thrift IDL keywords and the reserved words the Apache compiler rejects
  # as identifiers (a conservative subset of its list).
  n_reserved = split("namespace include cpp_include typedef struct union " \
    "exception service enum senum const required optional oneway void " \
    "bool byte i8 i16 i32 i64 double string binary slist list set map " \
    "throws extends true false " \
    "abstract and args as assert break case class continue declare def " \
    "default del delete do elif else elseif except exec finally float for " \
    "foreach from function global goto if implements import in inline " \
    "instanceof interface is lambda module native new next nil not or " \
    "package pass print private protected public raise redo rescue retry " \
    "register return self sizeof static super switch synchronized then " \
    "this throw transient try undef unless unsigned until use var virtual " \
    "volatile when while with xor yield", reserved_list, " ")
  for (i = 1; i <= n_reserved; i++)
    reserved[reserved_list[i]] = 1
}

# Report NAME if it is a keyword or reserved word.
function check_name(line, name, what) {
  if (name in reserved)
    err(line, what " name is a reserved word: " name)
}

# Last space-separated word of S.
function last_word(s,    n, w) {
  n = split(s, w, " ")
  return w[n]
}

function err(line, msg) {
  printf "%s:%d: %s\n", FILENAME, line, msg
  errors++
}

function trim(s) {
  sub(/^[ \t\r]+/, "", s)
  sub(/[ \t\r]+$/, "", s)
  return s
}

function commented(line_has_comment) {
  return line_has_comment || last_comment == FNR - 1
}

# Remove <...> type parameters so commas inside map<K, V> do not split lists.
function strip_type_params(s) {
  while (s ~ /<[^<>]*>/)
    gsub(/<[^<>]*>/, "", s)
  return s
}

# Check a comma-separated list of "N: TYPE name" entries; returns count.
function check_numbered(list, line, what,    n, i, parts, item, ids, id) {
  list = trim(strip_type_params(list))
  if (list == "")
    return 0
  n = split(list, parts, ",")
  for (i = 1; i <= n; i++) {
    item = trim(parts[i])
    if (item !~ /^[0-9]+: [A-Za-z_][A-Za-z0-9_.]* [A-Za-z_][A-Za-z0-9_]*$/) {
      err(line, what " entry is not \"N: TYPE name\": " item)
      continue
    }
    check_name(line, last_word(item), what)
    id = item
    sub(/:.*/, "", id)
    if (id + 0 < 1)
      err(line, what " ID must start at 1: " item)
    if (id in ids)
      err(line, what " ID " id " reused")
    ids[id] = 1
  }
  return n
}

# Text between the first "(" after position 0 and its matching ")".
function paren_body(s,    i, c, depth, start) {
  depth = 0
  start = 0
  for (i = 1; i <= length(s); i++) {
    c = substr(s, i, 1)
    if (c == "(") {
      depth++
      if (depth == 1)
        start = i + 1
    } else if (c == ")") {
      depth--
      if (depth == 0)
        return substr(s, start, i - start)
    }
  }
  return ""
}

function finish_method(    args, rest, throws_at, throws_list, mname) {
  if (method == "")
    return
  if (method ~ /^oneway /)
    err(method_line, "oneway methods are not allowed")
  mname = last_word(substr(method, 1, index(method, "(") - 1))
  args = paren_body(method)
  if (args !~ /^1: (common\.)?RequestContext ctx(,|$)/)
    err(method_line, "first argument must be 1: RequestContext ctx")
  check_numbered(args, method_line, "argument")
  if (mname ~ /^update[A-Z]/ &&
      args !~ /(^|, )3: (common\.)?Revision expected_revision(,|$)/)
    err(method_line, "update method lacks 3: Revision expected_revision")
  throws_at = index(method, " throws (")
  if (throws_at == 0) {
    err(method_line, "method declares no throws clause")
  } else {
    rest = substr(method, throws_at + 8)
    throws_list = paren_body(rest)
    check_numbered(throws_list, method_line, "throws")
    if (expected_ns == "tagline.rpc.v1" &&
        throws_list !~ /(common\.)?Unauthenticated /)
      err(method_line, "throws clause lacks Unauthenticated")
    if (mname ~ /^delete[A-Z]/ && throws_list !~ /(common\.)?ResourceInUse /)
      err(method_line, "delete method lacks ResourceInUse in throws")
  }
  method = ""
}

function finish_file() {
  if (FILENAME_prev == "")
    return
  if (block != "")
    err(FNR_prev, "unclosed " block " block")
  if (!namespace_ok)
    printf "%s:1: missing namespace py %s\n", FILENAME_prev, expected_ns
  if (!namespace_ok)
    errors++
}

FNR == 1 {
  finish_file()
  block = ""
  method = ""
  last_comment = -10
  namespace_ok = 0
  expected_ns = (FILENAME ~ /\/internal\//) ? "tagline.rpc.internal" \
                                            : "tagline.rpc.v1"
}

{
  FILENAME_prev = FILENAME
  FNR_prev = FNR
  raw = $0
  has_comment = 0
  cpos = index(raw, "//")
  if (cpos > 0) {
    has_comment = 1
    code = substr(raw, 1, cpos - 1)
  } else {
    code = raw
  }
  code = trim(code)
  if (code ~ /\/\*|\*\/|#/)
    err(FNR, "only // comments are allowed")
  if (code == "") {
    if (has_comment)
      last_comment = FNR
    next
  }
  gsub(/[ \t]+/, " ", code)
  if (code ~ /(^|[^A-Za-z0-9_])(const|union|extends|oneway|senum|slist|cpp_include)([^A-Za-z0-9_]|$)/)
    err(FNR, "construct outside the ADR-0006 §9.2 subset: " code)
}

# ---- top level ------------------------------------------------------------

block == "" && code ~ /^namespace / {
  if (code == "namespace py " expected_ns)
    namespace_ok = 1
  else if (code ~ /^namespace py /)
    err(FNR, "py namespace must be " expected_ns)
  next
}

block == "" && code ~ /^include "[A-Za-z0-9_\/.]+\.thrift"$/ { next }

block == "" && code ~ /^typedef / {
  if (code !~ /^typedef [A-Za-z_][A-Za-z0-9_.<>, ]* [A-Za-z_][A-Za-z0-9_]*$/)
    err(FNR, "malformed typedef: " code)
  if (!commented(has_comment))
    err(FNR, "typedef lacks a // comment")
  next
}

block == "" && code ~ /^(struct|exception|enum|service) [A-Za-z_][A-Za-z0-9_]* \{$/ {
  split(code, w, " ")
  block = w[1]
  block_name = w[2]
  if (!commented(has_comment))
    err(FNR, block " " block_name " lacks a // comment")
  split("", field_ids)
  split("", enum_names)
  split("", enum_values)
  enum_count = 0
  next
}

block == "" {
  err(FNR, "unexpected top-level line: " code)
  next
}

# ---- block end ------------------------------------------------------------

code == "}" {
  if (block == "service")
    finish_method()
  if (block == "enum" && enum_count == 0)
    err(FNR, "enum " block_name " is empty")
  block = ""
  next
}

# ---- struct / exception fields --------------------------------------------

block == "struct" || block == "exception" {
  line = code
  sub(/[,;]$/, "", line)
  if (line ~ /=/)
    err(FNR, "default values are not allowed: " code)
  if (line ~ /\(/)
    err(FNR, "annotations are not allowed: " code)
  if (line !~ /^[0-9]+: (required|optional) [A-Za-z_][A-Za-z0-9_.<>, ]* [A-Za-z_][A-Za-z0-9_]*$/) {
    err(FNR, "field is not \"N: required|optional TYPE name\": " code)
    next
  }
  check_name(FNR, last_word(line), "field")
  id = line
  sub(/:.*/, "", id)
  if (id + 0 < 1)
    err(FNR, "field ID must start at 1: " code)
  if (id in field_ids)
    err(FNR, "field ID " id " reused in " block_name)
  field_ids[id] = 1
  if (!commented(has_comment))
    err(FNR, "field lacks a // comment: " code)
  next
}

# ---- enum values ----------------------------------------------------------

block == "enum" {
  line = code
  sub(/[,;]$/, "", line)
  if (line !~ /^[A-Z][A-Z0-9_]* = [0-9]+$/) {
    err(FNR, "enum value is not \"NAME = N\": " code)
    next
  }
  split(line, w, " = ")
  enum_count++
  if (enum_count == 1 && line != "UNKNOWN = 0")
    err(FNR, "first value of enum " block_name " must be UNKNOWN = 0")
  if (w[1] in enum_names)
    err(FNR, "enum name " w[1] " repeated")
  if (w[2] in enum_values)
    err(FNR, "enum value " w[2] " repeated")
  enum_names[w[1]] = 1
  enum_values[w[2]] = 1
  if (line != "UNKNOWN = 0" && !commented(has_comment))
    err(FNR, "enum value lacks a // comment: " code)
  next
}

# ---- service methods ------------------------------------------------------

block == "service" && code !~ /^throws / && code ~ /^[A-Za-z_][A-Za-z0-9_.<>, ]* [A-Za-z_][A-Za-z0-9_]*\(/ {
  finish_method()
  method = code
  method_line = FNR
  name = substr(code, 1, index(code, "(") - 1)
  check_name(FNR, last_word(name), "method")
  if (!commented(has_comment))
    err(FNR, "method lacks a // comment")
  next
}

block == "service" {
  if (method == "")
    err(FNR, "unexpected line in service: " code)
  else
    method = method " " code
  next
}

END {
  finish_file()
  exit (errors > 0 ? 1 : 0)
}
