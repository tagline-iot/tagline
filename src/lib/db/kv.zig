/// Application-facing boundary for the durable typed-record store.
///
/// The concrete engine is selected here, in lib, so application repositories
/// depend on the storage contract exposed by `db.zig` rather than importing a
/// storage package directly. Keep engine-specific changes behind this module.
const engine = @import("kvstore");

pub const Store = engine.Store;
pub const Transaction = engine.Transaction;
pub const Error = engine.Error;
pub const FaultPoint = engine.FaultPoint;
pub const FaultHook = engine.FaultHook;
pub const RecordInput = engine.RecordInput;
/// Documents and the change feed (ADR-0005), stored in the same database.
pub const documents = engine.documents;
