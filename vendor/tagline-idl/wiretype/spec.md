# wiretype/1

This specification defines the descriptor, its identity, and the binary codec
and leaf interface. The language version is independent of the application
schema version. Changes to the behavior specified here require a new language
version. See [ADR-0007](https://github.com/tagline-iot/tagline-lns/blob/main/docs/adr/0007-wiretype-payload-schemas.md).

## Descriptor JSON

The input is one UTF-8 JSON object. Duplicate object keys are invalid.
All decoded keys and string values consist of printable ASCII (0x20–0x7e).
Integer parameters use JSON integer tokens (no fractions or exponents).
Boolean and integer values are distinct. Objects are closed: only the keys
specified for that object are accepted. Null is never an attribute value.

| Root key | Requirement |
| --- | --- |
| `format` | Required, exactly `"wiretype/1"` |
| `id` | Required, `[a-z0-9][a-z0-9._-]{0,127}` |
| `version` | Required integer, 1 through 2147483647 |
| `byte_order` | Required, `"big"` or `"little"` |
| `max_length` | Required integer, 0 through 1024, including any trailing bytes |
| `trailing` | `"reject"` by default, or `"allow"` |
| `fields` | Required ordered array of field objects, the implicit root record |
| `types` | Object mapping type names to objects containing only a required `fields` array. Default `{}` |

Field and named type names match `[a-z][a-z0-9_]{0,63}`. Field names must
be unique within each record or bit group. Validate every type, including
unused definitions, and forbid cycles in the named type graph.

Each field has required `name` and `type` keys and may have the attributes
below. For attributes restricted to scalar kinds, a switch is not itself a
scalar kind. Attach attributes to fields within a selected record when
branch-specific metadata is needed.

| Attribute | Domain and default |
| --- | --- |
| `when` | Outside bit groups. An object with `field` and exactly one of `equals` or `in` (an array). Compare raw integer or boolean values of the referenced kind. All literals must fit that kind. Empty `in` is always false. Default always present |
| `constant` | Integer or boolean, fitting the raw kind and bounds. Default absent |
| `min`, `max` | Integer only. Inclusive, within raw width and ordered. Defaults are the width's endpoints |
| `scale`, `offset` | Integer only. Decimal strings, defaults `"1"` and `"0"` |
| `unit` | Integer only, at most 32 characters, default absent. UCUM spellings are recommended |
| `symbols` | Integer only, array of objects with exactly `value` (raw integer fitting the width) and `name` (nonempty printable ASCII). Values unique. Default `[]` |
| `description` | Printable ASCII at most 256 characters. Default absent |

Absent optional attributes have no JSON spelling unless the table gives
a default value. Empty unit and description strings are explicit values.

## Type objects and wire order

Each type object has a required `kind`. Parameters below are required
unless marked optional. Objects, arrays and switch branches introduce no
alignment or padding.

- `uint`, `int`: `bits` is 8, 16, 24, 32, 40 or 48. Optional
  `endian` is `"big"` or `"little"` and defaults to the document order.
  Big endian places the most significant octet first. Interpret signed
  integers using two's complement.
- `bool`: no parameters. One byte, 00 for false and 01 for true.
- `bytes`: exactly one of nonnegative integer `length`, reference
  `length_field`, or `rest: true`. Dynamic modes require `max_length`;
  fixed mode defaults it to `length`. Both are bounded by 1024 and a fixed
  length cannot exceed its maximum. The value is a sequence of raw octets.
- `bits`: `bits` is 8, 16, 24 or 32. Optional `endian` defaults to
  document order. Required `order` is `"msb_first"` or `"lsb_first"`.
  Required `fields` contains only unsigned (1–32 bits), signed (2–32
  bits), or boolean (one bit) fields. No member has `endian` or `when`.
  Read the container as a byte-aligned unsigned integer. Allocate contiguous
  ranges in declaration order starting from the indicated significance end.
  Widths must sum to the container width. Decode signed ranges using two's
  complement and boolean ranges as zero or one. Declare padding explicitly
  with a constant member.
- `record`: `ref` is the name of a record in `types`. Decode its fields
  in declaration order.
- `array`: `of` is the element type. Exactly one of nonnegative integer
  `count`, reference `count_field`, or `until_end: true`. Required
  `max_count` is 0–256 and fixed count cannot exceed it. Every element
  must have a statically guaranteed minimum consumption of one byte.
  Use zero for conditional fields and the minimum over selectable branches
  when computing minimum consumption. Dynamic bytes and arrays have
  minimum zero. A switch with no successful branches has minimum zero.
- `switch`: `on` is an integer or boolean reference. `cases` is an
  ordered array of objects with exactly `value` and `type`; values fit
  the selector kind and are unique. Optional `default` is a type.
  Select by exact raw equality, using the default only if unmatched.

`rest` and `until_end` may occur only as the direct type of the final
root field. `rest` takes all remaining bytes. `until_end` reads elements
until the payload ends, including under `trailing: "allow"`. A partial
final element reports its own error. Fixed and referenced counts read
exactly that many elements, including zero. Fixed and referenced byte
lengths read exactly that many bytes.

## References and conditional presence

Reference strings have one or more field names separated by dots. Array
indices are forbidden. Resolve the first name against complete lexical
record scopes, innermost first. The first declaration shadows outer ones
even if it occurs later. Follow dotted components through records and bit
groups only. The first component in its scope must be a completed preceding
sibling of the field containing the reference, or of the active ancestor
field in an enclosing scope. Referring into the active ancestor through
its own name is a forward reference. Selectors and conditions must end
at an integer or boolean; lengths and counts must end at an unsigned
integer. All components must be unconditional. Check references at each
record use site with its enclosing scopes; for a definition never used
from the root check references in its own definition context. A bit group
has no internal references.

Evaluate `when` before processing its field. A false condition produces
no bytes and omits the field from the value. Length, count and switch
parameters are evaluated only for a present field.

A referenced length or count target is derived on encode. An active
consumer proposes its byte length or element count. All active consumers
of one target must agree, and an explicitly supplied target must equal
the proposal. If no consumer is active, the target needs a supplied value,
unless it is a constant. A constant target supplies its constant and must
also agree with any proposals. A derived target may not serve as a
`when` or switch selector. This restriction allows the encoder to
determine consumer presence and branch selection before deriving values.
Resolve derivation per concrete record instance, including array elements.

## Limits and canonical identity

Limits are inclusive.

| Quantity | Maximum |
| --- | ---: |
| Canonical descriptor size in bytes | 65536 |
| Named types | 32 |
| Field declarations in root and all named definitions, including bit members | 512 |
| Nested record, array and switch type nodes on any expanded path | 8 |
| Expanded type nodes | 8192 |
| Array maximum count | 256 |
| Document and bytes maximum lengths | 1024 |
| Decoded scalar leaves | 1024 |
| Name, ID, description, unit characters | 64, 128, 256, 32 respectively |
| Significant decimal digits | 18 |

Do not count the implicit root as a nesting node. Check unused definitions
as if entered by a record type. Count a reused field declaration once
toward the declaration limit and once per occurrence toward the expanded
node limit. For the expanded limit, count one node per type, plus one per bit
member. Add the nodes of the fields of each referenced record. Count all
switch arms and the default, regardless of which branch can execute.
Multiply the array element's nodes by the fixed count or by `max_count`
for other modes, using at least one repetition. A condition does not
discount a field. Exclude the implicit root. Check each named definition
independently with one node for its record wrapper.
Validate bounds before allocation from lengths or counts. Decode in a
single forward traversal with work proportional to payload length plus
visited fields and leaves for a validated descriptor. Empty records and
arrays contribute zero leaves. A bytes value, even empty, is one leaf.

Canonicalize validated descriptors as UTF-8 JSON. Omit explicit defaults
from the tables and type definitions, including an explicit endian equal
to the document order, fixed bytes maximum equal to its length, and
explicit raw endpoints. Sort all object keys by ASCII order, preserve all
array orders, use shortest decimal integers (including `0` for JSON
`-0`), and emit no insignificant whitespace or final newline. Escape only
double quote and backslash in strings. The hash is `sha256:` followed by
64 lowercase hexadecimal digits of SHA-256 over the canonical bytes,
including ID and version.

## Values, leaves and normalization

A value is an integer, boolean, bytes, ordered record, or ordered array.
A bit group produces a record; a switch produces its selected value
directly. Records omit absent fields. Flatten scalar values in depth-first
declaration and index order. Paths use dot-separated names and adjacent
zero-based decimal indices in brackets, with no leading zeros except the
index zero. Examples are `flags.status` and `readings[2].temp`. The empty
path identifies the root for diagnostics. Bytes, bools and integers carry
their raw values; only integers carry normalization. Unit is present
exactly when specified, and symbol exactly when a mapping for the raw
integer exists.

Decimal descriptor strings match
`-?(0|[1-9][0-9]*)(\.[0-9]*[1-9])?` with no negative zero.
Count digits from the first nonzero digit through the last written digit
(ignoring the decimal point), or one digit for zero. Scale is nonzero.
Compute raw times scale plus offset exactly in decimal. Render without an
exponent, leading integer zeros, trailing fractional zeros, or negative zero.
The result is exempt from the 18-digit descriptor limit. Convert the exact
result to binary64 with rounding to nearest, ties to even, including
subnormal and signed underflow results. Exact zero produces positive zero.
Do not convert any operand separately to floating point.

## Errors

### Descriptor

Errors carry a code and JSON Pointer, with the empty pointer for the
document root. Escape tilde as `~0` and slash as `~1` in pointer tokens.
Use the offending key or array index, including the second occurrence of
a duplicate; point to the absent key for a missing attribute.
Check syntax first, then object shape and local constraints, then graphs
and references, then canonical size. Traverse fields and case arrays in
index order and named definitions and unknown keys in ASCII key order.
For an object, check unknown keys before required keys, then present keys,
both in ASCII order. Check a bit group's width sum after its members.
Report a type cycle at the reference edge that closes the depth-first
walk. Report expanded depth at the type node exceeding the limit. After checking
array element widths and before resolving references, check expanded nodes.
Count root fields in order, expanding named definitions at first use, then
check remaining definitions in ASCII key order. Report `limit_exceeded`
at the array type, switch branch type, or field type whose addition first
exceeds the budget within its container. A named definition has its own
budget when computed, and the enclosing record occurrence adds its full cost.

| Code | Condition |
| --- | --- |
| `invalid_json` | Invalid UTF-8 or JSON syntax (root pointer) |
| `unsupported_format` | Unknown format string |
| `unknown_attribute` | Unrecognized key in an object |
| `missing_attribute` | Missing required key or required choice (point to choice object) |
| `invalid_value` | Wrong JSON kind, non-ASCII string, invalid choice, bound, enum, literal or attribute for this kind |
| `invalid_name` | Field name, type name, ID or reference spelling violates its grammar |
| `duplicate_name` | Duplicate object key or field name (point to second field's name) |
| `duplicate_value` | Duplicate case, symbol value or condition list item |
| `unknown_type` | Unknown kind or record name |
| `recursive_type` | Cycle through named records |
| `unresolved_reference` | No matching declaration or missing dotted component |
| `forward_reference` | Target begins at a sibling that has not completed |
| `reference_type_mismatch` | Wrong reference kind, non-record dotted traversal, conditional target or derived selector |
| `invalid_width` | Unsupported integer or container width |
| `bit_group_mismatch` | Width sum differs from the container (point to member array) |
| `invalid_decimal` | Invalid decimal spelling or zero scale |
| `misplaced_rest` | Misplaced `rest` or `until_end` (point to mode key) |
| `zero_width_element` | Array element lacks a positive minimum (point to `of`) |
| `limit_exceeded` | Descriptor bound exceeded (point to the offending attribute or declaration; root for canonical size) |

For named type and field count overflow point to the first excess definition
or field object. Walk root fields first, then named definitions. A width
outside the supported set is `invalid_width`. A negative size is
`invalid_value`, and excess over a format maximum is `limit_exceeded`.

### Decode

Return the first error in traversal order. Each error gives the canonical
path, a zero-based byte offset and a bit offset (null for byte-aligned
operations). Use the start of an attempted operation, even on truncation.
For a bit member, use the container start and the index of the member's
most significant bit in the endian-adjusted container, where zero is
the container's most significant bit. A truncated container reports its
own path and null bit offset. Check the payload size before reading.
Check length/count maximums before reading data. Check primitive validity,
then constants, then raw bounds, then leaf capacity. Report a leaf capacity
error at the first excess leaf. Check trailing bytes last.

| Code | Condition |
| --- | --- |
| `too_long` | Payload exceeds root maximum (root path, offset 0) |
| `truncated` | Insufficient bytes for the attempted read |
| `invalid_bool` | Boolean byte other than 00 or 01 |
| `invalid_constant` | Raw value differs from constant |
| `out_of_range` | Raw value outside inclusive bounds |
| `unknown_case` | No matching branch or default (switch path and current cursor) |
| `length_exceeds_max` | Referenced length or remainder exceeds the bytes maximum |
| `count_exceeds_max` | Referenced count exceeds maximum, or an until-end array still has bytes at its maximum (array path, current cursor) |
| `limit_exceeded` | More than 1024 leaves |
| `trailing_bytes` | Extra bytes with reject (root path, first unused byte) |

On success `consumed_bytes` is the cursor after the last present field.
With allow, the remaining suffix is ignored.

### Encode

Accept an ordered list of paths and raw scalar values. Validate path
syntax, schema membership and duplicates in input order. During this pass,
report `out_of_range` at the first distinct input beyond the 1024-leaf
limit, after checking that entry's syntax, membership and duplication.
A path addressed to a scalar in an inactive branch or field is unexpected if it exists in the schema.
An index beyond the actual length of an active fixed array is unexpected.
A path that denotes no possible scalar is unknown. Write constants
automatically and reject caller-supplied constants, even when equal.
Empty records and fixed empty arrays are implicit. For variable arrays
infer length from the highest supplied active index plus one, or zero if
none, and require each index to be represented. A variable array element
with no caller-suppliable leaf cannot be expressed through the leaf input
interface. The tree interface can express such elements directly.

After input path checks, resolve selectors and derivations, check required
values and write in traversal order. Use the relevant leaf or aggregate
path, with the root path for a total size violation. Emit only the
encoded prefix under either trailing policy. Check sizes before
allocating or writing and return no partial payload. Enforce the leaf
limit on encode including constants and derived values.

| Code | Condition |
| --- | --- |
| `unknown_path` | Invalid path syntax or no possible scalar at path |
| `duplicate_path` | Repeated input path |
| `unexpected_value` | Supplied constant, inactive field/branch or surplus fixed index |
| `missing_value` | Missing required scalar or array element (including a sparse index); switch has no applicable branch (switch path) |
| `type_mismatch` | Wrong scalar kind or wrong tree kind |
| `out_of_range` | Width, bound, bytes maximum, array maximum, input entry limit or leaf limit violated |
| `inconsistent_length` | Supplied/constant derived target disagrees, proposals disagree (target path), or fixed bytes/array length differs (consumer path) |
| `too_long` | Encoded size exceeds document maximum |

## Golden vector file format

Every file in [vectors](vectors/) is a JSON object with exactly
`format: "wiretype-vectors/1"` and nonempty `cases`. Each case has a
nonempty `name` (unique across files), `kind`, and `expect`.

| Kind | Additional input keys | Success `expect` | Failure `expect` |
| --- | --- | --- | --- |
| `descriptor` | `input`, descriptor source JSON as a string | `canonical` string, `hash` string | `error` with `code`, `pointer` |
| `decode` | `schema`, valid descriptor object; `hex`, input bytes | `leaves`, `consumed_bytes` | `error` with `code`, `path`, `byte_offset`, `bit_offset` |
| `encode` | `schema`, valid descriptor object; `leaves` | `hex` | `error` with `code`, `path` |

Objects have exactly the indicated keys, except optional leaf metadata.
All hex is lowercase; byte strings have even length. Each leaf has
`path`, `raw` (JSON integer, bool, or hex string). Decoded integer
leaves also require `decimal` (normalized string) and `double_bits`
(16 hex digits, most significant first), and optionally `unit` and
`symbol` strings. Encode leaf paths in error cases may intentionally
violate path syntax and raw values may intentionally have the wrong kind.
Error codes and offsets follow the tables above. The Slice 1 acceptance
test validates this fixture format; interpreter slices verify outcomes.

## Informative benchmark for ADR-0007 §9

From the repository root, run:

```sh
dune exec --root . ./test/wiretype/benchmark.exe -- docs/wiretype/vectors/*.json
```

The benchmark selects the largest successful descriptor vector by canonical
byte length. The measured vector, `canonical-size-at-bound`, is 65,536 bytes
and declares 230 unsigned 8-bit fields. Parsing includes JSON parsing,
validation, reference preparation and canonical serialization. Decode uses a
preparsed schema and an all-zero payload. The 242-byte run decodes all 230
fields and reports `trailing_bytes` at byte 230. The successful comparison
uses the 230-byte prefix and returns the value tree and leaves.

Mean process CPU time on Linux aarch64 with OCaml 5.5.0, Dune 3.25.0, Yojson
3.0.0 and Digestif 1.4.2. Each measurement follows 100 warm-up iterations.

| Operation | Iterations | CPU time per operation |
| --- | ---: | ---: |
| Parse and validate the 65,536-byte descriptor | 2,000 | 1,065.56 µs |
| Decode the 242-byte payload | 10,000 | 27.91 µs |
| Decode the 230-byte prefix successfully | 10,000 | 28.61 µs |

These timings describe one fixture and one host. The executable runs
explicitly outside `runtest`.
