enum Operation { Add = 1, Divide = 2 }

struct Work {
  1: required i32 left
  2: required i32 right
  3: required Operation operation
  4: optional string note
}

exception InvalidOperation {
  1: required string message
}

service Calculator {
  void ping()
  i32 calculate(1: required Work work) throws (1: InvalidOperation invalid)
}
