const db_mod = @import("../../lib/db.zig");
const kv_repository = @import("impl/kv_repository.zig");
const outbox_repository = @import("impl/outbox_repository.zig");

const Db = db_mod.Db;

pub const Transaction = struct {
    transaction: db_mod.Transaction,
    active: bool = true,

    pub fn begin(db: *Db) !Transaction {
        return .{ .transaction = try db.beginTransaction() };
    }

    pub fn put(self: *Transaction, key: []const u8, value: []const u8) !void {
        try self.ensureActive();
        try kv_repository.Repository.putInTransaction(self.transaction.db(), key, value);
    }

    pub fn enqueue(self: *Transaction, event: outbox_repository.EnqueueInput) !void {
        try self.ensureActive();
        try outbox_repository.enqueueInTransaction(self.transaction.db(), event);
    }

    pub fn commit(self: *Transaction) !void {
        try self.ensureActive();
        try self.transaction.commit();
        self.active = false;
    }

    pub fn commitWithFault(self: *Transaction, hook: ?db_mod.FaultHook, context: ?*anyopaque) !void {
        try self.ensureActive();
        self.transaction.commitWithFault(hook, context) catch |err| {
            self.active = false;
            return err;
        };
        self.active = false;
    }

    pub fn rollback(self: *Transaction) void {
        if (!self.active) return;
        self.transaction.rollback();
        self.active = false;
    }

    fn ensureActive(self: *Transaction) !void {
        if (!self.active) return error.TransactionNotActive;
    }
};
