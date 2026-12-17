struct T {}
service S { i32 send() throws (1: T x) }
