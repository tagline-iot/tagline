namespace py tagline.common
include "detail.thrift"
typedef detail.State StateKey
exception Fault { 1: string detail }
