// Every supported value shape
namespace ocaml fixture
include "common.thrift"

typedef map<common.State, list<binary>> Payloads

enum Mode { Off = 0, On = 17 }
enum Level { Low = 1 }
// Enums sharing member names, as in the product IDL (UNKNOWN in several).
enum Shade { UNKNOWN = 0, Dark = 1 }
enum Tone { UNKNOWN = 0, Bright = 1 }

struct Sample {
  1: required common.Identifier id,
  2: required bool enabled,
  3: required byte tiny,
  4: required i16 short,
  5: required i32 count,
  6: required double ratio,
  7: required string label,
  8: optional binary bytes,
  9: required Payloads payloads,
  10: required set<i16> seen,
  11: required Mode mode,
  12: required common.Empty empty,
  13: optional Child child,
  14: Level level
}

struct Child {
  1: optional Sample parent
}

exception Problem {
  1: required string message,
  2: optional i32 code
}

service Example {
  Sample echo(1: required Sample value)
  Sample get(1: required common.Identifier id) throws (1: Problem problem)
  // void with and without declared exceptions (thrift-rpc.md: no field 0)
  void forget(1: required common.Identifier id) throws (1: Problem problem)
  void ping()
}
