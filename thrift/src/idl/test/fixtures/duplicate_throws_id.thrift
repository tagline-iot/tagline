exception E {}
service S { i32 send() throws (1: E x, 1: E y) }
