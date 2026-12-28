//! Application-facing storage boundary. The SQLite layer itself lives in the
//! shared `dbstore` package; this module re-exports the parts app code uses.
const storage_mod = @import("dbstore");
const kv_mod = @import("db/kv.zig");

pub const Db = storage_mod.Db;
pub const Statement = storage_mod.Statement;
pub const Transaction = storage_mod.Transaction;
pub const FaultPoint = storage_mod.FaultPoint;
pub const FaultHook = storage_mod.FaultHook;
pub const Connection = storage_mod.Connection;

pub const KvStore = kv_mod.Store;
pub const KvTransaction = kv_mod.Transaction;
pub const KvError = kv_mod.Error;
pub const KvFaultPoint = kv_mod.FaultPoint;
pub const KvFaultHook = kv_mod.FaultHook;
pub const KvRecordInput = kv_mod.RecordInput;
