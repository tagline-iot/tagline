exception Rejected {
  1: required string reason
}

exception Busy {
  1: required i32 retries
}

service Echo {
  i32 ping(1: required i32 value, 2: optional list<i32> add)
    throws (3: Rejected rejected, 7: Busy busy)
}

service Other {
  string ping()
}
