# Public schema
namespace * tagline.public
namespace py tagline.rpc.v1
include 'common.thrift' // local include
/* Type references can point forward. */
typedef map<common.StateKey, list<set<Blob>>> Index
typedef binary Blob
typedef common.Fault FaultAlias
struct Sample {
  1: required bool enabled;
  2: optional byte legacy,
  3: i8 modern
  4: i16 small
  5: i32 count
  6: i64 total
  7: double rate
  8: string label
  9: Blob payload
  10: Index index
  11: optional Sample next
  12: map<Blob, i32> lengths
}
service API {
  Sample read(1: required i32 id, 2: optional Sample input)
    throws (1: FaultAlias failure);
  common.StateKey status()
}
