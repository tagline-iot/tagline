const std = @import("std");
const db_mod = @import("../../lib/db.zig");
const kv_repository = @import("impl/kv_repository.zig");
const outbox_repository = @import("impl/outbox_repository.zig");

const Db = db_mod.Db;

pub const Transaction = struct {
    transaction: db_mod.KvTransaction,
    active: bool = true,

    pub fn begin(db: *db_mod.KvStore) !Transaction {
        return .{ .transaction = try db.beginTransaction() };
    }

    pub fn insert(self: *Transaction, write: kv_repository.Write) !void {
        try self.ensureActive();
        try kv_repository.Repository.insertInTransaction(&self.transaction, write);
    }

    pub fn update(self: *Transaction, write: kv_repository.Write, expected_revision: i64) !void {
        try self.ensureActive();
        try kv_repository.Repository.updateInTransaction(&self.transaction, write, expected_revision);
    }

    pub fn getTyped(self: *Transaction, allocator: std.mem.Allocator, comptime Codec: type, tenant: ?[]const u8, identity: []const u8) !?kv_repository.TypedRecord(Codec) {
        try self.ensureActive();
        return kv_repository.Repository.getTypedInTransaction(&self.transaction, allocator, Codec, tenant, identity);
    }

    pub fn delete(self: *Transaction, key: []const u8, tenant_id: ?[]const u8, expected_revision: i64) !void {
        try self.ensureActive();
        try kv_repository.Repository.deleteInTransaction(&self.transaction, key, tenant_id, expected_revision);
    }

    pub fn putIndex(self: *Transaction, tenant_id: []const u8, kind: []const u8, index_name: []const u8, index_value: []const u8, key: []const u8) !void {
        try self.ensureActive();
        try kv_repository.Repository.putIndexInTransaction(&self.transaction, tenant_id, kind, index_name, index_value, key);
    }

    pub fn replaceIndex(self: *Transaction, tenant_id: []const u8, kind: []const u8, index_name: []const u8, old_value: []const u8, new_value: []const u8, key: []const u8) !void {
        try self.ensureActive();
        try kv_repository.Repository.replaceIndexInTransaction(&self.transaction, tenant_id, kind, index_name, old_value, new_value, key);
    }

    pub fn enqueue(self: *Transaction, event: outbox_repository.EnqueueInput) !void {
        try self.ensureActive();
        try self.transaction.enqueue(.{
            .tenant_id = event.tenant_id,
            .event_id = event.event_id,
            .destination = event.destination,
            .event_type = event.event_type,
            .aggregate_id = event.aggregate_id,
            .payload = event.payload,
            .available_at_ms = event.available_at_ms,
            .created_at_ms = event.created_at_ms,
        });
    }

    pub fn commit(self: *Transaction) !void {
        try self.ensureActive();
        self.transaction.commit() catch |err| {
            self.active = false;
            return err;
        };
        self.active = false;
    }

    pub fn commitWithFault(self: *Transaction, hook: ?db_mod.FaultHook, context: ?*anyopaque) !void {
        try self.ensureActive();
        if (hook) |fault| fault(context, .commit) catch |err| {
            self.rollback();
            return err;
        };
        self.transaction.commit() catch |err| {
            self.active = false;
            return err;
        };
        self.active = false;
    }

    pub fn rollback(self: *Transaction) void {
        if (!self.active) return;
        self.transaction.rollback() catch {};
        self.active = false;
    }

    fn ensureActive(self: *Transaction) !void {
        if (!self.active) return error.TransactionNotActive;
    }
};
