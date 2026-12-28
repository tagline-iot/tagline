//! Document collections and the change feed (ADR-0005).
//!
//! Documents are JSON objects stored as JSONB in `documents`, keyed by
//! `(collection, id)`, with a version that starts at 1 and grows by one on
//! every write. Every write also inserts one `changes` row, in the same
//! transaction, carrying the post-image. `changes.seq` is the order of the
//! feed: SQLite has one writer per database, so commit order is a total
//! order and sequence numbers become visible without gaps.
//!
//! Writes run inside a `Transaction`, so documents, KV writes and outbox
//! events commit together. Reads use the `Store` and see the open
//! transaction when there is one.
//!
//! Queries are built from a spec, never from caller SQL: dotted field
//! paths checked against `[A-Za-z0-9_]+(\.[A-Za-z0-9_]+)*`, operators from a
//! fixed set, and values that are always bound as parameters. A declared
//! index is a partial expression index whose expression is produced by the
//! same function the query builder uses, so SQLite can match the two.

const std = @import("std");
const dbstore = @import("dbstore");
const root = @import("root.zig");

const Store = root.Store;
const Transaction = root.Transaction;

pub const Error = root.Error || error{
    OutOfMemory,
    InvalidCollection,
    InvalidDocumentId,
    /// The body is not valid JSON or its top level is not an object.
    InvalidDocument,
    DocumentTooLarge,
    InvalidQuery,
    InvalidField,
    /// The query used more SQLite VM steps than `Limits.max_query_steps`.
    QueryTooExpensive,
    /// `Limits.require_indexes` is set and a queried field has no index.
    IndexRequired,
    /// The requested position is older than the oldest retained change.
    ChangeFeedTruncated,
    /// More ids than `Limits.max_batch_ids` in one `getMany`.
    TooManyIds,
    /// A delete of a document that a declared link with `onDelete:
    /// restrict` still refers to; `referencedBy` says which.
    Referenced,
    /// An include without `from` on a field that has no declared link.
    UnknownLink,
    /// A link declaration that would let a cascade delete from a
    /// collection that a `restrict` link protects (ADR-0015).
    LinkConflict,
    /// A delete that needs a `nullify` or `cascade` event on a store
    /// without an outbox tenant (ADR-0015).
    LinkActionsUnavailable,
};

/// Table definitions, applied by the store as internal schema version 2.
pub const schema_sql =
    "CREATE TABLE IF NOT EXISTS documents (collection TEXT NOT NULL, id TEXT NOT NULL, data BLOB NOT NULL, version INTEGER NOT NULL CHECK (version >= 1), created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL, PRIMARY KEY (collection, id)) WITHOUT ROWID;" ++
    "CREATE TABLE IF NOT EXISTS changes (seq INTEGER PRIMARY KEY AUTOINCREMENT, collection TEXT NOT NULL, id TEXT NOT NULL, op TEXT NOT NULL CHECK (op IN ('create', 'update', 'delete')), version INTEGER NOT NULL, data BLOB, committed_at_ms INTEGER NOT NULL);" ++
    "CREATE TABLE IF NOT EXISTS change_cursors (consumer TEXT PRIMARY KEY, seq INTEGER NOT NULL) WITHOUT ROWID;" ++
    "CREATE TABLE IF NOT EXISTS change_feed_state (id INTEGER PRIMARY KEY CHECK (id = 1), pruned_through INTEGER NOT NULL);" ++
    "INSERT OR IGNORE INTO change_feed_state(id, pruned_through) VALUES (1, 0);" ++
    "CREATE TABLE IF NOT EXISTS document_indexes (collection TEXT NOT NULL, field TEXT NOT NULL, PRIMARY KEY (collection, field)) WITHOUT ROWID;";

/// Declared links (ADR-0014), applied by the store as internal schema
/// version 3.
pub const links_schema_sql =
    "CREATE TABLE IF NOT EXISTS document_links (collection TEXT NOT NULL, field TEXT NOT NULL, target TEXT NOT NULL, on_delete TEXT NOT NULL CHECK (on_delete IN ('ignore', 'restrict')), PRIMARY KEY (collection, field)) WITHOUT ROWID;" ++
    "CREATE INDEX IF NOT EXISTS document_links_by_target ON document_links(target, on_delete);";

/// ADR-0015: the rules `nullify` and `cascade`, internal schema version 4.
/// SQLite cannot change a CHECK constraint, so the table is rebuilt.
pub const links_rules_schema_sql =
    "CREATE TABLE document_links_v4 (collection TEXT NOT NULL, field TEXT NOT NULL, target TEXT NOT NULL, on_delete TEXT NOT NULL CHECK (on_delete IN ('ignore', 'restrict', 'nullify', 'cascade')), PRIMARY KEY (collection, field)) WITHOUT ROWID;" ++
    "INSERT INTO document_links_v4(collection, field, target, on_delete) SELECT collection, field, target, on_delete FROM document_links;" ++
    "DROP TABLE document_links;" ++
    "ALTER TABLE document_links_v4 RENAME TO document_links;" ++
    "CREATE INDEX document_links_by_target ON document_links(target, on_delete);";

/// The outbox destination and event type of link actions (ADR-0015).
pub const link_actions_destination = "links:on-delete";
pub const link_actions_event_type = "on-delete";

pub const Limits = struct {
    max_collection_bytes: usize = 64,
    max_id_bytes: usize = 256,
    /// Bound on a stored document's JSON text.
    max_document_bytes: usize = 1024 * 1024,
    max_query_limit: usize = 1000,
    max_filters: usize = 16,
    max_in_values: usize = 30,
    /// Ids one `getMany` reads.
    max_batch_ids: usize = 100,
    /// Includes in one `get` or `query` (ADR-0014 Include).
    max_includes: usize = 4,
    /// Distinct referenced ids one `get` or `query` resolves.
    max_included_ids: usize = 1000,
    max_field_bytes: usize = 256,
    max_field_depth: usize = 16,
    /// SQLite VM steps one query may take. It bounds queries on fields that
    /// have no index: they fail instead of running long.
    max_query_steps: u64 = 50_000_000,
    /// Reject queries on fields without a declared index.
    require_indexes: bool = false,
};

// --- names -----------------------------------------------------------------------

/// Collection names appear as literals in index definitions and queries, so
/// they are limited to `[A-Za-z0-9_-]`, starting with a letter or digit.
pub fn validCollection(name: []const u8, limits: Limits) bool {
    if (name.len == 0 or name.len > limits.max_collection_bytes) return false;
    if (!std.ascii.isAlphanumeric(name[0])) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    }
    return true;
}

/// Document ids are bounded UTF-8 without NUL or `/`.
pub fn validId(id: []const u8, limits: Limits) bool {
    if (id.len == 0 or id.len > limits.max_id_bytes) return false;
    if (std.mem.findScalar(u8, id, 0) != null or std.mem.findScalar(u8, id, '/') != null) return false;
    return std.unicode.utf8ValidateSlice(id);
}

/// `[A-Za-z0-9_]+(\.[A-Za-z0-9_]+)*`, bounded in length and depth.
pub fn validField(field: []const u8, limits: Limits) bool {
    if (field.len == 0 or field.len > limits.max_field_bytes) return false;
    var depth: usize = 1;
    var segment: usize = 0;
    for (field) |byte| {
        if (byte == '.') {
            if (segment == 0) return false;
            segment = 0;
            depth += 1;
            continue;
        }
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
        segment += 1;
    }
    return segment != 0 and depth <= limits.max_field_depth;
}

/// The SQL expression for a field. Index definitions and queries both use
/// this text; SQLite only uses an expression index when they match exactly.
pub fn writeFieldExpression(out: *std.ArrayList(u8), allocator: std.mem.Allocator, field: []const u8) error{OutOfMemory}!void {
    try out.print(allocator, "json_extract(data, '$.{s}')", .{field});
}

fn writeCollectionLiteral(out: *std.ArrayList(u8), allocator: std.mem.Allocator, collection: []const u8) error{OutOfMemory}!void {
    try out.print(allocator, "'{s}'", .{collection});
}

// --- documents ---------------------------------------------------------------------

pub const ChangeOp = enum {
    create,
    update,
    delete,

    fn parse(text: []const u8) ?ChangeOp {
        return std.meta.stringToEnum(ChangeOp, text);
    }
};

pub const Document = struct {
    allocator: std.mem.Allocator,
    id: []u8,
    /// The document as JSON text.
    data: []u8,
    version: i64,
    created_at_ms: i64,
    updated_at_ms: i64,

    pub fn deinit(self: *Document) void {
        self.allocator.free(self.id);
        self.allocator.free(self.data);
        self.* = undefined;
    }
};

/// A document write. `expected_version` is compare-and-swap: the write fails
/// with `error.Conflict` unless the stored version matches. For `set`, an
/// expected version of 0 means "must not exist".
pub const WriteOp = union(enum) {
    /// Fails with `error.DuplicateKey` when the document exists.
    create: struct { collection: []const u8, id: []const u8, data: []const u8 },
    /// Full replace, or insert when missing.
    set: struct { collection: []const u8, id: []const u8, data: []const u8, expected_version: ?i64 = null },
    /// RFC 7396 merge patch; fails with `error.NotFound` when missing.
    update: struct { collection: []const u8, id: []const u8, patch: []const u8, expected_version: ?i64 = null },
    /// Deleting a missing document is a no-op (`null` result) unless a
    /// version is expected, which fails with `error.NotFound`.
    delete: struct { collection: []const u8, id: []const u8, expected_version: ?i64 = null },

    fn collection(self: WriteOp) []const u8 {
        return switch (self) {
            inline else => |op| op.collection,
        };
    }

    fn id(self: WriteOp) []const u8 {
        return switch (self) {
            inline else => |op| op.id,
        };
    }
};

pub const Write = struct {
    op: ChangeOp,
    /// The document's version after the write; for a delete, the version
    /// recorded in the change row (the last version plus one).
    version: i64,
    /// The change row's sequence number.
    seq: i64,
};

/// Apply one write in its own transaction.
pub fn write(store: *Store, op: WriteOp, limits: Limits) Error!?Write {
    var tx = try store.beginTransaction();
    errdefer tx.rollback() catch {};
    const result = try writeIn(&tx, op, limits);
    try tx.commit();
    return result;
}

/// Apply one write inside `tx`. Validation failures, conflicts and missing
/// documents leave the transaction usable; storage failures roll it back.
pub fn writeIn(tx: *Transaction, op: WriteOp, limits: Limits) Error!?Write {
    if (!validCollection(op.collection(), limits)) return error.InvalidCollection;
    if (!validId(op.id(), limits)) return error.InvalidDocumentId;
    const conn = try tx.sqlConnection();
    return applyWrite(conn, op, limits, tx.store.link_outbox_tenant) catch |err| {
        switch (err) {
            error.DuplicateKey, error.Conflict, error.NotFound, error.InvalidDocument, error.DocumentTooLarge, error.Referenced, error.LinkActionsUnavailable => {},
            else => tx.abort(),
        }
        return err;
    };
}

/// `tenant` is the outbox tenant for link action events.
fn applyWrite(conn: dbstore.Connection, op: WriteOp, limits: Limits, tenant: ?[]const u8) Error!?Write {
    const now = nowMs();
    switch (op) {
        .create => |create| {
            try checkObject(conn, create.data, limits);
            try insertDocument(conn, create.collection, create.id, create.data, now);
            return try recordChange(conn, create.collection, create.id, .create, 1, now);
        },
        .set => |set| {
            try checkObject(conn, set.data, limits);
            const current = try currentVersion(conn, set.collection, set.id);
            if (set.expected_version) |expected| {
                if (current == null and expected != 0) return error.NotFound;
                if ((current orelse 0) != expected) return error.Conflict;
            }
            if (current) |version| {
                try replaceDocument(conn, set.collection, set.id, set.data, version + 1, now);
                return try recordChange(conn, set.collection, set.id, .update, version + 1, now);
            }
            try insertDocument(conn, set.collection, set.id, set.data, now);
            return try recordChange(conn, set.collection, set.id, .create, 1, now);
        },
        .update => |update| {
            try checkObject(conn, update.patch, limits);
            const current = (try currentVersion(conn, update.collection, update.id)) orelse return error.NotFound;
            if (update.expected_version) |expected| if (current != expected) return error.Conflict;
            // Compute and check the result before writing, so a failure
            // leaves nothing to undo.
            const statement = try conn.prepare("SELECT json_patch(json(data), ?3) FROM documents WHERE collection = ?1 AND id = ?2;");
            defer statement.deinit();
            try statement.bindText(1, update.collection);
            try statement.bindText(2, update.id);
            try statement.bindText(3, update.patch);
            if (!try statement.next()) return error.NotFound;
            const patched = statement.readText(0) orelse return error.InvalidDocument;
            if (patched.len > limits.max_document_bytes) return error.DocumentTooLarge;
            try replaceDocument(conn, update.collection, update.id, patched, current + 1, now);
            return try recordChange(conn, update.collection, update.id, .update, current + 1, now);
        },
        .delete => |delete| {
            const current = (try currentVersion(conn, delete.collection, delete.id)) orelse {
                if (delete.expected_version != null) return error.NotFound;
                return null;
            };
            if (delete.expected_version) |expected| if (current != expected) return error.Conflict;
            var reference_buffer: [1024]u8 = undefined;
            var reference_memory = std.heap.BufferFirstAllocator.init(&reference_buffer, std.heap.page_allocator);
            const reference_allocator = reference_memory.allocator();
            if (try findReference(conn, reference_allocator, delete.collection, delete.id, limits)) |found| {
                found.deinit(reference_allocator);
                return error.Referenced;
            }
            const actions = try hasLinkActions(conn, delete.collection);
            if (actions and tenant == null) return error.LinkActionsUnavailable;
            const statement = try conn.prepare("DELETE FROM documents WHERE collection = ?1 AND id = ?2;");
            defer statement.deinit();
            try statement.bindText(1, delete.collection);
            try statement.bindText(2, delete.id);
            try statement.run();
            const written = try recordChange(conn, delete.collection, delete.id, .delete, current + 1, now);
            if (actions) try enqueueLinkActions(conn, tenant.?, .{ .collection = delete.collection, .id = delete.id, .seq = written.seq }, now);
            return written;
        },
    }
}

fn checkObject(conn: dbstore.Connection, json: []const u8, limits: Limits) Error!void {
    if (json.len > limits.max_document_bytes) return error.DocumentTooLarge;
    // json_type raises on malformed input, so it only runs on valid JSON.
    const statement = try conn.prepare("SELECT CASE WHEN json_valid(?1) THEN json_type(?1) = 'object' ELSE 0 END;");
    defer statement.deinit();
    try statement.bindText(1, json);
    if (!try statement.next() or statement.readInt64(0) != 1) return error.InvalidDocument;
}

fn currentVersion(conn: dbstore.Connection, collection: []const u8, id: []const u8) Error!?i64 {
    const statement = try conn.prepare("SELECT version FROM documents WHERE collection = ?1 AND id = ?2;");
    defer statement.deinit();
    try statement.bindText(1, collection);
    try statement.bindText(2, id);
    if (!try statement.next()) return null;
    return statement.readInt64(0);
}

fn insertDocument(conn: dbstore.Connection, collection: []const u8, id: []const u8, data: []const u8, now: i64) Error!void {
    const statement = try conn.prepare("INSERT INTO documents(collection, id, data, version, created_at_ms, updated_at_ms) VALUES (?1, ?2, jsonb(?3), 1, ?4, ?4);");
    defer statement.deinit();
    try statement.bindText(1, collection);
    try statement.bindText(2, id);
    try statement.bindText(3, data);
    try statement.bindInt64(4, now);
    statement.run() catch |err| return if (err == error.Constraint) error.DuplicateKey else err;
}

fn replaceDocument(conn: dbstore.Connection, collection: []const u8, id: []const u8, data: []const u8, version: i64, now: i64) Error!void {
    const statement = try conn.prepare("UPDATE documents SET data = jsonb(?3), version = ?4, updated_at_ms = ?5 WHERE collection = ?1 AND id = ?2;");
    defer statement.deinit();
    try statement.bindText(1, collection);
    try statement.bindText(2, id);
    try statement.bindText(3, data);
    try statement.bindInt64(4, version);
    try statement.bindInt64(5, now);
    try statement.run();
}

/// Insert the change row; the post-image is copied from the document row.
fn recordChange(conn: dbstore.Connection, collection: []const u8, id: []const u8, op: ChangeOp, version: i64, now: i64) Error!Write {
    const statement = try conn.prepare(
        "INSERT INTO changes(collection, id, op, version, data, committed_at_ms) " ++
            "VALUES (?1, ?2, ?3, ?4, (SELECT data FROM documents WHERE collection = ?1 AND id = ?2), ?5);",
    );
    defer statement.deinit();
    try statement.bindText(1, collection);
    try statement.bindText(2, id);
    try statement.bindText(3, @tagName(op));
    try statement.bindInt64(4, version);
    try statement.bindInt64(5, now);
    try statement.run();
    return .{ .op = op, .version = version, .seq = conn.lastInsertRowId() };
}

/// Read one document, or null when it does not exist.
pub fn get(store: *Store, allocator: std.mem.Allocator, collection: []const u8, id: []const u8, limits: Limits) Error!?Document {
    if (!validCollection(collection, limits)) return error.InvalidCollection;
    if (!validId(id, limits)) return error.InvalidDocumentId;
    var locked = try store.lockConnection();
    defer locked.release();
    const statement = try locked.conn.prepare("SELECT id, json(data), version, created_at_ms, updated_at_ms FROM documents WHERE collection = ?1 AND id = ?2;");
    defer statement.deinit();
    try statement.bindText(1, collection);
    try statement.bindText(2, id);
    if (!try statement.next()) return null;
    return try readDocument(allocator, statement);
}

/// The documents with these ids, in the order of the ids, null for one that
/// does not exist: one statement for the whole batch. An id given twice is
/// read once and appears at both places. Free each document and the slice.
pub fn getMany(store: *Store, allocator: std.mem.Allocator, collection: []const u8, ids: []const []const u8, limits: Limits) Error![]?Document {
    if (!validCollection(collection, limits)) return error.InvalidCollection;
    if (ids.len > limits.max_batch_ids) return error.TooManyIds;
    for (ids) |id| if (!validId(id, limits)) return error.InvalidDocumentId;

    const documents = try allocator.alloc(?Document, ids.len);
    @memset(documents, null);
    errdefer freeMany(allocator, documents);
    if (ids.len == 0) return documents;
    var locked = try store.lockConnection();
    defer locked.release();
    try readBatch(locked.conn, allocator, collection, ids, documents);
    return documents;
}

/// Read `ids` (valid, at most the batch limit) into `documents`, one slot
/// per id, with one statement.
fn readBatch(conn: dbstore.Connection, allocator: std.mem.Allocator, collection: []const u8, ids: []const []const u8, documents: []?Document) Error!void {
    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(allocator);
    try sql.appendSlice(allocator, "SELECT id, json(data), version, created_at_ms, updated_at_ms FROM documents WHERE collection = ?1 AND id IN (");
    for (0..ids.len) |index| try sql.print(allocator, "{s}?{d}", .{ if (index == 0) "" else ", ", index + 2 });
    try sql.appendSlice(allocator, ");");

    const statement = try conn.prepare(sql.items);
    defer statement.deinit();
    try statement.bindText(1, collection);
    for (ids, 0..) |id, index| try statement.bindText(index + 2, id);
    while (try statement.next()) {
        var document = try readDocument(allocator, statement);
        var kept = false;
        defer if (!kept) document.deinit();
        for (ids, documents) |id, *slot| {
            if (slot.* != null or !std.mem.eql(u8, id, document.id)) continue;
            slot.* = if (kept) try cloneDocument(allocator, document) else document;
            kept = true;
        }
    }
}

// --- includes (ADR-0014) ------------------------------------------------------------

/// Resolve the ids in `field` of each document against collection `from`.
/// The field holds a string id or an array of them.
pub const Include = struct {
    field: []const u8,
    from: []const u8,
};

/// The referenced documents of one collection, each once.
pub const Included = struct {
    collection: []u8,
    documents: []Document,
};

pub fn freeIncluded(allocator: std.mem.Allocator, included: []Included) void {
    for (included) |*group| {
        for (group.documents) |*document| document.deinit();
        allocator.free(group.documents);
        allocator.free(group.collection);
    }
    allocator.free(included);
}

fn validateIncludes(include: []const Include, limits: Limits) Error!void {
    try validateIncludesShape(include, limits);
    for (include) |entry| if (!validCollection(entry.from, limits)) return error.InvalidCollection;
}

/// As `validateIncludes`, but `from` may still be empty, to be filled from
/// a declared link.
fn validateIncludesShape(include: []const Include, limits: Limits) Error!void {
    if (include.len > limits.max_includes) return error.InvalidQuery;
    for (include) |entry| {
        if (!validField(entry.field, limits)) return error.InvalidField;
        if (entry.from.len != 0 and !validCollection(entry.from, limits)) return error.InvalidCollection;
    }
}

/// A read transaction, so a document and its references are one snapshot;
/// nothing when a transaction is already open on the connection.
const Snapshot = struct {
    conn: dbstore.Connection,
    began: bool,

    fn begin(conn: dbstore.Connection) Error!Snapshot {
        if (conn.inTransaction()) return .{ .conn = conn, .began = false };
        try conn.exec("BEGIN;");
        return .{ .conn = conn, .began = true };
    }

    /// Ends the read; it changed nothing, so a failure to end it is not
    /// the caller's.
    fn end(self: Snapshot) void {
        if (self.began) self.conn.exec("COMMIT;") catch self.conn.exec("ROLLBACK;") catch {};
    }
};

/// The documents the `include` fields of `documents` name, grouped by
/// collection. Ids that are not strings or not valid are skipped, as are
/// documents that do not exist.
fn resolveIncludes(conn: dbstore.Connection, allocator: std.mem.Allocator, documents: []const Document, include: []const Include, limits: Limits) Error![]Included {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The ids wanted from each collection, in the order first seen.
    var groups: std.ArrayList(struct { from: []const u8, ids: std.StringArrayHashMapUnmanaged(void) }) = .empty;
    var total: usize = 0;
    for (include) |entry| {
        const group = for (groups.items) |*group| {
            if (std.mem.eql(u8, group.from, entry.from)) break group;
        } else blk: {
            try groups.append(arena, .{ .from = entry.from, .ids = .empty });
            break :blk &groups.items[groups.items.len - 1];
        };
        for (documents) |document| {
            const data = std.json.parseFromSliceLeaky(std.json.Value, arena, document.data, .{}) catch continue;
            const value = fieldValue(data, entry.field) orelse continue;
            const candidates: []const std.json.Value = switch (value) {
                .string => &.{value},
                .array => |array| array.items,
                else => continue,
            };
            for (candidates) |candidate| {
                const id = switch (candidate) {
                    .string => |text| text,
                    else => continue,
                };
                if (!validId(id, limits)) continue;
                const slot = try group.ids.getOrPut(arena, id);
                if (slot.found_existing) continue;
                total += 1;
                if (total > limits.max_included_ids) return error.TooManyIds;
            }
        }
    }

    var result: std.ArrayList(Included) = .empty;
    errdefer {
        for (result.items) |*group| {
            for (group.documents) |*document| document.deinit();
            allocator.free(group.documents);
            allocator.free(group.collection);
        }
        result.deinit(allocator);
    }
    for (groups.items) |group| {
        const ids = group.ids.keys();
        var found: std.ArrayList(Document) = .empty;
        errdefer {
            for (found.items) |*document| document.deinit();
            found.deinit(allocator);
        }
        var start: usize = 0;
        while (start < ids.len) : (start += limits.max_batch_ids) {
            const batch = ids[start..@min(ids.len, start + limits.max_batch_ids)];
            const slots = try arena.alloc(?Document, batch.len);
            @memset(slots, null);
            errdefer for (slots) |*slot| if (slot.*) |*document| document.deinit();
            try readBatch(conn, allocator, group.from, batch, slots);
            try found.ensureUnusedCapacity(allocator, batch.len);
            for (slots) |slot| if (slot) |document| found.appendAssumeCapacity(document);
        }
        const collection = try allocator.dupe(u8, group.from);
        errdefer allocator.free(collection);
        const owned = try found.toOwnedSlice(allocator);
        errdefer {
            for (owned) |*document| document.deinit();
            allocator.free(owned);
        }
        try result.append(allocator, .{ .collection = collection, .documents = owned });
    }
    return result.toOwnedSlice(allocator);
}

/// The value at a dotted field path of a document, or null.
fn fieldValue(data: std.json.Value, field: []const u8) ?std.json.Value {
    var value = data;
    var parts = std.mem.splitScalar(u8, field, '.');
    while (parts.next()) |part| {
        value = switch (value) {
            .object => |object| object.get(part) orelse return null,
            else => return null,
        };
    }
    return value;
}

/// A document with the documents its include fields name.
pub const Resolved = struct {
    allocator: std.mem.Allocator,
    document: Document,
    included: []Included,

    pub fn deinit(self: *Resolved) void {
        self.document.deinit();
        freeIncluded(self.allocator, self.included);
        self.* = undefined;
    }
};

/// `get` with includes: the document and its references, one snapshot.
pub fn getIncluding(store: *Store, allocator: std.mem.Allocator, collection: []const u8, id: []const u8, include: []const Include, limits: Limits) Error!?Resolved {
    if (!validCollection(collection, limits)) return error.InvalidCollection;
    if (!validId(id, limits)) return error.InvalidDocumentId;
    try validateIncludes(include, limits);
    var locked = try store.lockConnection();
    defer locked.release();
    const snapshot = try Snapshot.begin(locked.conn);
    defer snapshot.end();
    var slots = [_]?Document{null};
    try readBatch(locked.conn, allocator, collection, &.{id}, &slots);
    var document = slots[0] orelse return null;
    errdefer document.deinit();
    const included = try resolveIncludes(locked.conn, allocator, (&document)[0..1], include, limits);
    return .{ .allocator = allocator, .document = document, .included = included };
}

/// `getMany` with includes: the batch and the documents it names, one
/// snapshot.
pub fn getManyIncluding(store: *Store, allocator: std.mem.Allocator, collection: []const u8, ids: []const []const u8, include: []const Include, limits: Limits) Error!ResolvedMany {
    if (!validCollection(collection, limits)) return error.InvalidCollection;
    if (ids.len > limits.max_batch_ids) return error.TooManyIds;
    for (ids) |id| if (!validId(id, limits)) return error.InvalidDocumentId;
    try validateIncludes(include, limits);
    const slots = try allocator.alloc(?Document, ids.len);
    @memset(slots, null);
    errdefer freeMany(allocator, slots);
    var locked = try store.lockConnection();
    defer locked.release();
    const snapshot = try Snapshot.begin(locked.conn);
    defer snapshot.end();
    if (ids.len > 0) try readBatch(locked.conn, allocator, collection, ids, slots);
    var found: std.ArrayList(Document) = .empty;
    defer found.deinit(allocator);
    for (slots) |slot| if (slot) |document| try found.append(allocator, document);
    const included = try resolveIncludes(locked.conn, allocator, found.items, include, limits);
    return .{ .allocator = allocator, .documents = slots, .included = included };
}

pub const ResolvedMany = struct {
    allocator: std.mem.Allocator,
    documents: []?Document,
    included: []Included,

    pub fn deinit(self: *ResolvedMany) void {
        freeMany(self.allocator, self.documents);
        freeIncluded(self.allocator, self.included);
        self.* = undefined;
    }
};

/// Free what `getMany` returned.
pub fn freeMany(allocator: std.mem.Allocator, documents: []?Document) void {
    for (documents) |*slot| if (slot.*) |*document| document.deinit();
    allocator.free(documents);
}

fn cloneDocument(allocator: std.mem.Allocator, document: Document) error{OutOfMemory}!Document {
    const id = try allocator.dupe(u8, document.id);
    errdefer allocator.free(id);
    return .{
        .allocator = allocator,
        .id = id,
        .data = try allocator.dupe(u8, document.data),
        .version = document.version,
        .created_at_ms = document.created_at_ms,
        .updated_at_ms = document.updated_at_ms,
    };
}

fn readDocument(allocator: std.mem.Allocator, statement: dbstore.Statement) Error!Document {
    const id = try allocator.dupe(u8, statement.readText(0) orelse "");
    errdefer allocator.free(id);
    const data = try allocator.dupe(u8, statement.readText(1) orelse "{}");
    return .{
        .allocator = allocator,
        .id = id,
        .data = data,
        .version = statement.readInt64(2),
        .created_at_ms = statement.readInt64(3),
        .updated_at_ms = statement.readInt64(4),
    };
}

// --- queries -------------------------------------------------------------------------

pub const Scalar = union(enum) {
    null,
    boolean: bool,
    integer: i64,
    float: f64,
    string: []const u8,

    fn bind(self: Scalar, statement: dbstore.Statement, index: usize) Error!void {
        switch (self) {
            .null => try statement.bindNull(index),
            // json_extract yields 1 and 0 for true and false.
            .boolean => |value| try statement.bindInt64(index, @intFromBool(value)),
            .integer => |value| try statement.bindInt64(index, value),
            .float => |value| try statement.bindDouble(index, value),
            .string => |value| try statement.bindText(index, value),
        }
    }
};

pub const FilterOp = enum {
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    in,

    pub fn parse(text: []const u8) ?FilterOp {
        const table = [_]struct { []const u8, FilterOp }{
            .{ "==", .eq }, .{ "!=", .ne }, .{ "<", .lt },  .{ "<=", .le },
            .{ ">", .gt },  .{ ">=", .ge }, .{ "in", .in },
        };
        for (table) |entry| if (std.mem.eql(u8, text, entry[0])) return entry[1];
        return null;
    }

    fn sql(self: FilterOp) []const u8 {
        return switch (self) {
            .eq => "=",
            .ne => "<>",
            .lt => "<",
            .le => "<=",
            .gt => ">",
            .ge => ">=",
            .in => "IN",
        };
    }
};

pub const Filter = struct {
    field: []const u8,
    op: FilterOp,
    /// The operand of every operator but `in`.
    value: Scalar = .null,
    /// The operands of `in`.
    values: []const Scalar = &.{},
};

pub const Direction = enum { asc, desc };

pub const Order = struct {
    field: []const u8,
    direction: Direction = .asc,
};

pub const Query = struct {
    /// Joined with AND.
    filters: []const Filter = &.{},
    /// Results are ordered by this field and then by id; without it, by id.
    order: ?Order = null,
    limit: usize = 50,
    /// The opaque cursor of the previous page.
    cursor: ?[]const u8 = null,
    /// References to resolve beside the page (ADR-0014).
    include: []const Include = &.{},
};

pub const QueryPage = struct {
    allocator: std.mem.Allocator,
    documents: []Document,
    /// Pass to the next query to continue; null on the last page.
    cursor: ?[]u8,
    /// The documents the query's includes name; empty without includes.
    included: []Included = &.{},

    pub fn deinit(self: *QueryPage) void {
        for (self.documents) |*document| document.deinit();
        self.allocator.free(self.documents);
        if (self.cursor) |cursor| self.allocator.free(cursor);
        if (self.included.len > 0) freeIncluded(self.allocator, self.included);
        self.* = undefined;
    }
};

/// Keyset position: the order value and id of the last row returned.
const Position = struct {
    value: Scalar,
    id: []const u8,
};

/// Run a query. Documents come back in order, at most `query.limit`.
pub fn query(store: *Store, allocator: std.mem.Allocator, collection: []const u8, spec: Query, limits: Limits) Error!QueryPage {
    if (!validCollection(collection, limits)) return error.InvalidCollection;
    if (spec.limit == 0 or spec.limit > limits.max_query_limit) return error.InvalidLimit;
    if (spec.filters.len > limits.max_filters) return error.InvalidQuery;
    for (spec.filters) |filter| {
        if (!validField(filter.field, limits)) return error.InvalidField;
        switch (filter.op) {
            .in => if (filter.values.len == 0 or filter.values.len > limits.max_in_values) return error.InvalidQuery,
            .eq, .ne => {},
            else => if (filter.value == .null) return error.InvalidQuery,
        }
    }
    if (spec.order) |order| if (!validField(order.field, limits)) return error.InvalidField;
    try validateIncludes(spec.include, limits);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const position: ?Position = if (spec.cursor) |cursor| try decodeCursor(arena, cursor, spec.order) else null;

    var locked = try store.lockConnection();
    defer locked.release();
    const conn = locked.conn;
    // With includes, the page and its references are one snapshot.
    const snapshot: Snapshot = if (spec.include.len > 0) try Snapshot.begin(conn) else .{ .conn = conn, .began = false };
    defer snapshot.end();
    if (limits.require_indexes) {
        for (spec.filters) |filter| if (!try isIndexed(conn, collection, filter.field)) return error.IndexRequired;
        if (spec.order) |order| if (!try isIndexed(conn, collection, order.field)) return error.IndexRequired;
    }

    // Build the statement. Parameters are numbered in the order they are
    // appended; `binds` records them.
    var sql: std.ArrayList(u8) = .empty;
    var binds: std.ArrayList(Scalar) = .empty;
    try sql.appendSlice(arena, "SELECT id, json(data), version, created_at_ms, updated_at_ms");
    if (spec.order) |order| {
        try sql.appendSlice(arena, ", ");
        try writeFieldExpression(&sql, arena, order.field);
    }
    try sql.appendSlice(arena, " FROM documents WHERE collection = ");
    try writeCollectionLiteral(&sql, arena, collection);
    for (spec.filters) |filter| {
        try sql.appendSlice(arena, " AND ");
        try writeFieldExpression(&sql, arena, filter.field);
        switch (filter.op) {
            .in => {
                try sql.appendSlice(arena, " IN (");
                for (filter.values, 0..) |value, index| {
                    if (index != 0) try sql.appendSlice(arena, ", ");
                    try binds.append(arena, value);
                    try sql.print(arena, "?{d}", .{binds.items.len});
                }
                try sql.append(arena, ')');
            },
            .eq, .ne => if (filter.value == .null) {
                try sql.appendSlice(arena, if (filter.op == .eq) " IS NULL" else " IS NOT NULL");
            } else {
                try binds.append(arena, filter.value);
                try sql.print(arena, " {s} ?{d}", .{ filter.op.sql(), binds.items.len });
            },
            else => {
                try binds.append(arena, filter.value);
                try sql.print(arena, " {s} ?{d}", .{ filter.op.sql(), binds.items.len });
            },
        }
    }
    if (position) |after| try writeKeyset(&sql, arena, &binds, spec.order, after);
    if (spec.order) |order| {
        const direction = if (order.direction == .asc) "ASC" else "DESC";
        try sql.appendSlice(arena, " ORDER BY ");
        try writeFieldExpression(&sql, arena, order.field);
        try sql.print(arena, " {s}, id {s}", .{ direction, direction });
    } else {
        try sql.appendSlice(arena, " ORDER BY id ASC");
    }
    // One extra row tells whether there is a next page.
    try sql.print(arena, " LIMIT {d};", .{spec.limit + 1});

    const statement = try conn.prepare(sql.items);
    defer statement.deinit();
    for (binds.items, 1..) |value, index| try value.bind(statement, index);

    var budget = Budget{ .remaining = limits.max_query_steps };
    conn.setProgressHandler(Budget.granularity, Budget.check, &budget);
    defer conn.setProgressHandler(0, null, null);

    var documents: std.ArrayList(Document) = .empty;
    errdefer {
        for (documents.items) |*document| document.deinit();
        documents.deinit(allocator);
    }
    var cursor: ?[]u8 = null;
    errdefer if (cursor) |value| allocator.free(value);
    // The order value of the last row kept; the extra row does not replace it.
    var last_order_value: Scalar = .null;
    while (true) {
        const has_row = statement.next() catch |err| {
            if (budget.exceeded) return error.QueryTooExpensive;
            return err;
        };
        if (!has_row) break;
        if (documents.items.len == spec.limit) {
            const last = documents.items[documents.items.len - 1];
            cursor = try encodeCursor(allocator, spec.order, last_order_value, last.id);
            break;
        }
        var document = try readDocument(allocator, statement);
        errdefer document.deinit();
        last_order_value = if (spec.order != null) try orderValue(arena, statement, 5) else .null;
        try documents.append(allocator, document);
    }
    const included: []Included = if (spec.include.len > 0) try resolveIncludes(conn, allocator, documents.items, spec.include, limits) else &.{};
    errdefer if (included.len > 0) freeIncluded(allocator, included);
    return .{ .allocator = allocator, .documents = try documents.toOwnedSlice(allocator), .cursor = cursor, .included = included };
}

const Budget = struct {
    const granularity: c_int = 1000;
    remaining: u64,
    exceeded: bool = false,

    fn check(context: ?*anyopaque) callconv(.c) c_int {
        const self: *Budget = @ptrCast(@alignCast(context.?));
        if (self.remaining <= granularity) {
            self.exceeded = true;
            return 1;
        }
        self.remaining -= granularity;
        return 0;
    }
};

fn orderValue(arena: std.mem.Allocator, statement: dbstore.Statement, column: usize) Error!Scalar {
    return switch (statement.columnType(column)) {
        .integer => .{ .integer = statement.readInt64(column) },
        .float => .{ .float = statement.readDouble(column) },
        .text, .blob => .{ .string = try arena.dupe(u8, statement.readText(column) orelse "") },
        .null, .other => .null,
    };
}

/// Rows strictly after `after` in the query's order. SQLite orders NULL
/// before every other value, so ascending order puts NULLs first and
/// descending order puts them last.
fn writeKeyset(sql: *std.ArrayList(u8), arena: std.mem.Allocator, binds: *std.ArrayList(Scalar), order: ?Order, after: Position) Error!void {
    const order_spec = order orelse {
        try binds.append(arena, .{ .string = after.id });
        try sql.print(arena, " AND id > ?{d}", .{binds.items.len});
        return;
    };
    var expression: std.ArrayList(u8) = .empty;
    try writeFieldExpression(&expression, arena, order_spec.field);
    const expr = expression.items;
    try binds.append(arena, .{ .string = after.id });
    const id_param = binds.items.len;
    if (after.value == .null) {
        switch (order_spec.direction) {
            .asc => try sql.print(arena, " AND (({s} IS NULL AND id > ?{d}) OR {s} IS NOT NULL)", .{ expr, id_param, expr }),
            .desc => try sql.print(arena, " AND ({s} IS NULL AND id < ?{d})", .{ expr, id_param }),
        }
        return;
    }
    try binds.append(arena, after.value);
    const value_param = binds.items.len;
    switch (order_spec.direction) {
        .asc => try sql.print(arena, " AND ({s} > ?{d} OR ({s} = ?{d} AND id > ?{d}))", .{ expr, value_param, expr, value_param, id_param }),
        .desc => try sql.print(arena, " AND ({s} < ?{d} OR ({s} = ?{d} AND id < ?{d}) OR {s} IS NULL)", .{ expr, value_param, expr, value_param, id_param, expr }),
    }
}

const CursorJson = struct {
    f: ?[]const u8,
    d: []const u8,
    v: std.json.Value,
    i: []const u8,
};

fn encodeCursor(allocator: std.mem.Allocator, order: ?Order, value: Scalar, id: []const u8) Error![]u8 {
    const json_value: std.json.Value = switch (value) {
        .null => .null,
        .boolean => |b| .{ .bool = b },
        .integer => |i| .{ .integer = i },
        .float => |f| .{ .float = f },
        .string => |s| .{ .string = s },
    };
    const json = try std.json.Stringify.valueAlloc(allocator, CursorJson{
        .f = if (order) |o| o.field else null,
        .d = if (order) |o| @tagName(o.direction) else "asc",
        .v = json_value,
        .i = id,
    }, .{});
    defer allocator.free(json);
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const out = try allocator.alloc(u8, encoder.calcSize(json.len));
    _ = encoder.encode(out, json);
    return out;
}

fn decodeCursor(arena: std.mem.Allocator, cursor: []const u8, order: ?Order) Error!Position {
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const size = decoder.calcSizeForSlice(cursor) catch return error.InvalidCursor;
    if (size > 64 * 1024) return error.InvalidCursor;
    const json = try arena.alloc(u8, size);
    decoder.decode(json, cursor) catch return error.InvalidCursor;
    const parsed = std.json.parseFromSliceLeaky(CursorJson, arena, json, .{}) catch return error.InvalidCursor;
    // A cursor only continues the query that produced it.
    const same_order = if (order) |o|
        parsed.f != null and std.mem.eql(u8, parsed.f.?, o.field) and std.mem.eql(u8, parsed.d, @tagName(o.direction))
    else
        parsed.f == null;
    if (!same_order) return error.InvalidCursor;
    const value: Scalar = switch (parsed.v) {
        .null => .null,
        .bool => |b| .{ .integer = @intFromBool(b) },
        .integer => |i| .{ .integer = i },
        .float => |f| .{ .float = f },
        .string => |s| .{ .string = s },
        else => return error.InvalidCursor,
    };
    return .{ .value = value, .id = parsed.i };
}

/// Parse a JSON query spec:
///
/// ```json
/// {"where": [["status", "==", "open"], ["n", ">", 3], ["tag", "in", ["a", "b"]]],
///  "orderBy": ["n", "desc"], "limit": 20, "cursor": "..."}
/// ```
///
/// `orderBy` may also be a bare field name (ascending). Everything is
/// allocated in `arena`.
pub fn parseQuery(arena: std.mem.Allocator, json: []const u8, limits: Limits) Error!Query {
    const root_value = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch return error.InvalidQuery;
    const object = switch (root_value) {
        .object => |object| object,
        else => return error.InvalidQuery,
    };
    var spec = Query{};
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "where")) {
            const items = switch (value) {
                .array => |array| array.items,
                .null => &.{},
                else => return error.InvalidQuery,
            };
            if (items.len > limits.max_filters) return error.InvalidQuery;
            const filters = try arena.alloc(Filter, items.len);
            for (items, filters) |item, *filter| filter.* = try parseFilter(arena, item, limits);
            spec.filters = filters;
        } else if (std.mem.eql(u8, key, "orderBy")) {
            spec.order = switch (value) {
                .null => null,
                .string => |field| .{ .field = field },
                .array => |array| blk: {
                    if (array.items.len == 0 or array.items.len > 2) return error.InvalidQuery;
                    const field = switch (array.items[0]) {
                        .string => |s| s,
                        else => return error.InvalidQuery,
                    };
                    var direction: Direction = .asc;
                    if (array.items.len == 2) {
                        const text = switch (array.items[1]) {
                            .string => |s| s,
                            else => return error.InvalidQuery,
                        };
                        direction = std.meta.stringToEnum(Direction, text) orelse return error.InvalidQuery;
                    }
                    break :blk .{ .field = field, .direction = direction };
                },
                else => return error.InvalidQuery,
            };
        } else if (std.mem.eql(u8, key, "limit")) {
            spec.limit = switch (value) {
                .integer => |n| std.math.cast(usize, n) orelse return error.InvalidLimit,
                else => return error.InvalidLimit,
            };
        } else if (std.mem.eql(u8, key, "cursor")) {
            spec.cursor = switch (value) {
                .null => null,
                .string => |s| s,
                else => return error.InvalidCursor,
            };
        } else if (std.mem.eql(u8, key, "include")) {
            spec.include = try parseIncludeValue(arena, value, limits);
        } else return error.InvalidQuery;
    }
    return spec;
}

/// `[{"field": f, "from": collection}, ...]`, or null for none.
pub fn parseIncludeValue(arena: std.mem.Allocator, value: std.json.Value, limits: Limits) Error![]const Include {
    const items = switch (value) {
        .array => |array| array.items,
        .null => return &.{},
        else => return error.InvalidQuery,
    };
    if (items.len > limits.max_includes) return error.InvalidQuery;
    const include = try arena.alloc(Include, items.len);
    for (items, include) |item, *entry| {
        const object = switch (item) {
            .object => |object| object,
            else => return error.InvalidQuery,
        };
        const from = object.get("from");
        if (object.count() != @as(usize, if (from == null) 1 else 2)) return error.InvalidQuery;
        entry.* = .{
            .field = switch (object.get("field") orelse return error.InvalidQuery) {
                .string => |text| text,
                else => return error.InvalidQuery,
            },
            // Empty: the declared link's target (`linkedIncludes`).
            .from = if (from) |given| switch (given) {
                .string => |text| if (text.len == 0) return error.InvalidCollection else text,
                else => return error.InvalidQuery,
            } else "",
        };
    }
    try validateIncludesShape(include, limits);
    return include;
}

/// `field:collection,field:collection`, as the HTTP `include` parameter.
pub fn parseIncludeParam(arena: std.mem.Allocator, text: []const u8, limits: Limits) Error![]const Include {
    var list: std.ArrayList(Include) = .empty;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| {
        if (list.items.len == limits.max_includes) return error.InvalidQuery;
        if (std.mem.findScalar(u8, part, ':')) |colon| {
            if (colon + 1 == part.len) return error.InvalidCollection;
            try list.append(arena, .{ .field = part[0..colon], .from = part[colon + 1 ..] });
        } else {
            try list.append(arena, .{ .field = part, .from = "" });
        }
    }
    try validateIncludesShape(list.items, limits);
    return list.items;
}

fn parseFilter(arena: std.mem.Allocator, item: std.json.Value, limits: Limits) Error!Filter {
    const triple = switch (item) {
        .array => |array| array.items,
        else => return error.InvalidQuery,
    };
    if (triple.len != 3) return error.InvalidQuery;
    const field = switch (triple[0]) {
        .string => |s| s,
        else => return error.InvalidQuery,
    };
    const op_text = switch (triple[1]) {
        .string => |s| s,
        else => return error.InvalidQuery,
    };
    const op = FilterOp.parse(op_text) orelse return error.InvalidQuery;
    if (op == .in) {
        const items = switch (triple[2]) {
            .array => |array| array.items,
            else => return error.InvalidQuery,
        };
        if (items.len == 0 or items.len > limits.max_in_values) return error.InvalidQuery;
        const values = try arena.alloc(Scalar, items.len);
        for (items, values) |value, *scalar| scalar.* = try parseScalar(value);
        return .{ .field = field, .op = op, .values = values };
    }
    return .{ .field = field, .op = op, .value = try parseScalar(triple[2]) };
}

fn parseScalar(value: std.json.Value) Error!Scalar {
    return switch (value) {
        .null => .null,
        .bool => |b| .{ .boolean = b },
        .integer => |i| .{ .integer = i },
        .float => |f| .{ .float = f },
        .string => |s| .{ .string = s },
        else => error.InvalidQuery,
    };
}

// --- indexes ---------------------------------------------------------------------------

/// Declare an index on `field` for `collection`. Idempotent.
pub fn ensureIndex(tx: *Transaction, collection: []const u8, field: []const u8, limits: Limits) Error!void {
    if (!validCollection(collection, limits)) return error.InvalidCollection;
    if (!validField(field, limits)) return error.InvalidField;
    const conn = try tx.sqlConnection();
    ensureIndexIn(conn, collection, field) catch |err| {
        tx.abort();
        return err;
    };
}

fn ensureIndexIn(conn: dbstore.Connection, collection: []const u8, field: []const u8) Error!void {
    var buffer: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const allocator = fixed.allocator();
    var ddl: std.ArrayList(u8) = .empty;
    try ddl.print(allocator, "CREATE INDEX IF NOT EXISTS \"docidx:{s}:{s}\" ON documents(", .{ collection, field });
    try writeFieldExpression(&ddl, allocator, field);
    try ddl.appendSlice(allocator, ") WHERE collection = ");
    try writeCollectionLiteral(&ddl, allocator, collection);
    try ddl.append(allocator, ';');
    try conn.exec(ddl.items);
    // Without statistics SQLite prefers the primary key prefix over a range
    // on an expression index; ANALYZE gives it what it needs to choose.
    try conn.exec("ANALYZE documents;");
    const statement = try conn.prepare("INSERT OR IGNORE INTO document_indexes(collection, field) VALUES (?1, ?2);");
    defer statement.deinit();
    try statement.bindText(1, collection);
    try statement.bindText(2, field);
    try statement.run();
}

/// Drop a declared index. Returns false when there was none.
pub fn dropIndex(tx: *Transaction, collection: []const u8, field: []const u8, limits: Limits) Error!bool {
    if (!validCollection(collection, limits)) return error.InvalidCollection;
    if (!validField(field, limits)) return error.InvalidField;
    const conn = try tx.sqlConnection();
    return dropIndexIn(conn, collection, field) catch |err| {
        tx.abort();
        return err;
    };
}

fn dropIndexIn(conn: dbstore.Connection, collection: []const u8, field: []const u8) Error!bool {
    if (!try isIndexed(conn, collection, field)) return false;
    var buffer: [512]u8 = undefined;
    const ddl = std.fmt.bufPrint(&buffer, "DROP INDEX IF EXISTS \"docidx:{s}:{s}\";", .{ collection, field }) catch return error.InvalidField;
    try conn.exec(ddl);
    const statement = try conn.prepare("DELETE FROM document_indexes WHERE collection = ?1 AND field = ?2;");
    defer statement.deinit();
    try statement.bindText(1, collection);
    try statement.bindText(2, field);
    try statement.run();
    return true;
}

// --- links (ADR-0014) ---------------------------------------------------------------------

pub const OnDelete = enum {
    /// The link is recorded only.
    ignore,
    /// Deleting a target that is still referenced fails with
    /// `error.Referenced`.
    restrict,
    /// After the delete, in batches from the outbox (ADR-0015): a string
    /// field is set to null; the id is removed from an array field.
    nullify,
    /// After the delete, in batches from the outbox (ADR-0015): the
    /// referring documents are deleted, with their own link rules.
    cascade,
};

/// A field of `collection` that holds ids of documents in `target`.
pub const Link = struct {
    collection: []u8,
    field: []u8,
    target: []u8,
    on_delete: OnDelete,

    pub fn deinit(self: Link, allocator: std.mem.Allocator) void {
        allocator.free(self.collection);
        allocator.free(self.field);
        allocator.free(self.target);
    }
};

/// Declare that `field` of `collection` names documents of `target`, or
/// change its rule. Also declares the index on the field, which the delete
/// check and reverse lookups use.
pub fn ensureLink(tx: *Transaction, collection: []const u8, field: []const u8, target: []const u8, on_delete: OnDelete, limits: Limits) Error!void {
    if (!validCollection(collection, limits) or !validCollection(target, limits)) return error.InvalidCollection;
    if (!validField(field, limits)) return error.InvalidField;
    const conn = try tx.sqlConnection();
    ensureLinkIn(conn, collection, field, target, on_delete) catch |err| {
        tx.abort();
        return err;
    };
}

fn ensureLinkIn(conn: dbstore.Connection, collection: []const u8, field: []const u8, target: []const u8, on_delete: OnDelete) Error!void {
    try ensureIndexIn(conn, collection, field);
    const statement = try conn.prepare("INSERT INTO document_links(collection, field, target, on_delete) VALUES (?1, ?2, ?3, ?4) " ++
        "ON CONFLICT(collection, field) DO UPDATE SET target = excluded.target, on_delete = excluded.on_delete;");
    defer statement.deinit();
    try statement.bindText(1, collection);
    try statement.bindText(2, field);
    try statement.bindText(3, target);
    try statement.bindText(4, @tagName(on_delete));
    try statement.run();
    if (try cascadeMeetsRestrict(conn)) return error.LinkConflict;
}

/// ADR-0015: a cascade deletes from the source collections of `cascade`
/// links, whatever the chain that led there; none of them may be the
/// target of a `restrict` link, or a batch could meet a refusal.
fn cascadeMeetsRestrict(conn: dbstore.Connection) Error!bool {
    const statement = try conn.prepare("SELECT 1 FROM document_links AS r WHERE r.on_delete = 'restrict' AND r.target IN " ++
        "(SELECT c.collection FROM document_links AS c WHERE c.on_delete = 'cascade') LIMIT 1;");
    defer statement.deinit();
    return statement.next();
}

fn hasLinkActions(conn: dbstore.Connection, collection: []const u8) Error!bool {
    const statement = try conn.prepare("SELECT 1 FROM document_links WHERE target = ?1 AND on_delete IN ('nullify', 'cascade') LIMIT 1;");
    defer statement.deinit();
    try statement.bindText(1, collection);
    return statement.next();
}

/// Remove a declared link; its index stays. Returns false when there was
/// none.
pub fn dropLink(tx: *Transaction, collection: []const u8, field: []const u8, limits: Limits) Error!bool {
    if (!validCollection(collection, limits)) return error.InvalidCollection;
    if (!validField(field, limits)) return error.InvalidField;
    const conn = try tx.sqlConnection();
    const statement = conn.prepare("DELETE FROM document_links WHERE collection = ?1 AND field = ?2;") catch |err| {
        tx.abort();
        return err;
    };
    defer statement.deinit();
    statement.bindText(1, collection) catch |err| return abortWith(tx, err);
    statement.bindText(2, field) catch |err| return abortWith(tx, err);
    statement.run() catch |err| return abortWith(tx, err);
    return conn.changes() > 0;
}

fn abortWith(tx: *Transaction, err: Error) Error {
    tx.abort();
    return err;
}

/// The links declared on a collection's fields, by field. Free each and
/// the slice.
pub fn listLinks(store: *Store, allocator: std.mem.Allocator, collection: []const u8) Error![]Link {
    var locked = try store.lockConnection();
    defer locked.release();
    const statement = try locked.conn.prepare("SELECT collection, field, target, on_delete FROM document_links WHERE collection = ?1 ORDER BY field;");
    defer statement.deinit();
    try statement.bindText(1, collection);
    var links: std.ArrayList(Link) = .empty;
    errdefer {
        for (links.items) |link| link.deinit(allocator);
        links.deinit(allocator);
    }
    while (try statement.next()) {
        const link = try readLink(allocator, statement);
        errdefer link.deinit(allocator);
        try links.append(allocator, link);
    }
    return links.toOwnedSlice(allocator);
}

pub fn freeLinks(allocator: std.mem.Allocator, links: []Link) void {
    for (links) |link| link.deinit(allocator);
    allocator.free(links);
}

fn readLink(allocator: std.mem.Allocator, statement: dbstore.Statement) Error!Link {
    const collection = try allocator.dupe(u8, statement.readText(0) orelse "");
    errdefer allocator.free(collection);
    const field = try allocator.dupe(u8, statement.readText(1) orelse "");
    errdefer allocator.free(field);
    const target = try allocator.dupe(u8, statement.readText(2) orelse "");
    return .{
        .collection = collection,
        .field = field,
        .target = target,
        .on_delete = std.meta.stringToEnum(OnDelete, statement.readText(3) orelse "") orelse .ignore,
    };
}

/// A document that refers to another through a declared link.
pub const Reference = struct {
    collection: []u8,
    field: []u8,
    id: []u8,

    pub fn deinit(self: Reference, allocator: std.mem.Allocator) void {
        allocator.free(self.collection);
        allocator.free(self.field);
        allocator.free(self.id);
    }
};

/// A document that still refers to `collection`/`id` through a link with
/// `onDelete: restrict`, or null: what makes its delete fail with
/// `error.Referenced`.
pub fn referencedBy(store: *Store, allocator: std.mem.Allocator, collection: []const u8, id: []const u8, limits: Limits) Error!?Reference {
    if (!validCollection(collection, limits)) return error.InvalidCollection;
    if (!validId(id, limits)) return error.InvalidDocumentId;
    var locked = try store.lockConnection();
    defer locked.release();
    return findReference(locked.conn, allocator, collection, id, limits);
}

/// A field holding the id refers to it; so does an array holding it. A
/// document that refers to itself does not count. The string case is an
/// index lookup; the array case reads the referring collection's documents
/// whose field is an array, within the query step budget.
fn findReference(conn: dbstore.Connection, allocator: std.mem.Allocator, collection: []const u8, id: []const u8, limits: Limits) Error!?Reference {
    const links = try conn.prepare("SELECT collection, field FROM document_links WHERE target = ?1 AND on_delete = 'restrict' ORDER BY collection, field;");
    defer links.deinit();
    try links.bindText(1, collection);
    var buffer: [2048]u8 = undefined;
    while (try links.next()) {
        const from = links.readText(0) orelse continue;
        const field = links.readText(1) orelse continue;
        var fixed = std.heap.FixedBufferAllocator.init(&buffer);
        const statement = try prepareReferrers(conn, fixed.allocator(), from, field, collection, id, 1);
        defer statement.deinit();
        var budget = Budget{ .remaining = limits.max_query_steps };
        conn.setProgressHandler(Budget.granularity, Budget.check, &budget);
        defer conn.setProgressHandler(0, null, null);
        const found = statement.next() catch |err| {
            if (budget.exceeded) return error.QueryTooExpensive;
            return err;
        };
        if (!found) continue;
        const referring = try allocator.dupe(u8, statement.readText(0) orelse "");
        errdefer allocator.free(referring);
        const owned_from = try allocator.dupe(u8, from);
        errdefer allocator.free(owned_from);
        return .{ .collection = owned_from, .field = try allocator.dupe(u8, field), .id = referring };
    }
    return null;
}

/// The ids of documents of `from` whose `field` refers to `collection`/`id`,
/// at most `limit`: a string field holding the id (an index search) or an
/// array holding it. A document does not refer to itself.
fn prepareReferrers(conn: dbstore.Connection, scratch: std.mem.Allocator, from: []const u8, field: []const u8, collection: []const u8, id: []const u8, limit: usize) Error!dbstore.Statement {
    // The literal collection and the shared field expression, so the
    // partial index on the field matches.
    var sql: std.ArrayList(u8) = .empty;
    try sql.appendSlice(scratch, "SELECT id FROM documents WHERE collection = ");
    try writeCollectionLiteral(&sql, scratch, from);
    try sql.appendSlice(scratch, " AND ");
    try writeFieldExpression(&sql, scratch, field);
    try sql.appendSlice(scratch, " = ?1 AND NOT (collection = ?2 AND id = ?1) " ++
        "UNION ALL SELECT d.id FROM documents AS d, json_each(d.data, ?3) AS e WHERE d.collection = ");
    try writeCollectionLiteral(&sql, scratch, from);
    try sql.appendSlice(scratch, " AND json_type(d.data, ?3) = 'array' AND e.value = ?1 AND NOT (d.collection = ?2 AND d.id = ?1) LIMIT ?4;");
    const path = try std.fmt.allocPrint(scratch, "$.{s}", .{field});
    const statement = try conn.prepare(sql.items);
    errdefer statement.deinit();
    try statement.bindText(1, id);
    try statement.bindText(2, collection);
    try statement.bindText(3, path);
    try statement.bindInt64(4, @as(i64, @intCast(limit)));
    return statement;
}

// --- link actions (ADR-0015) -------------------------------------------------------------

/// The work a delete left for `nullify` and `cascade` links: the outbox
/// payload `{"collection","id","seq","part"}`.
pub const LinkEvent = struct {
    collection: []const u8,
    id: []const u8,
    /// The change row of the delete.
    seq: i64,
    /// 0 for the event the delete enqueued, then 1, 2, ... for the
    /// continuations.
    part: u32 = 0,

    /// `on-delete:<seq>`, then `on-delete:<seq>:<part>`.
    pub fn eventId(self: LinkEvent, buffer: []u8) Error![]const u8 {
        if (self.part == 0) return std.fmt.bufPrint(buffer, "on-delete:{d}", .{self.seq}) catch error.OutOfMemory;
        return std.fmt.bufPrint(buffer, "on-delete:{d}:{d}", .{ self.seq, self.part }) catch error.OutOfMemory;
    }

    /// Parse an outbox payload; the strings borrow from `arena`.
    pub fn parse(arena: std.mem.Allocator, payload: []const u8) Error!LinkEvent {
        const Shape = struct { collection: []const u8, id: []const u8, seq: i64, part: u32 = 0 };
        const shape = std.json.parseFromSliceLeaky(Shape, arena, payload, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidDocument,
        };
        return .{ .collection = shape.collection, .id = shape.id, .seq = shape.seq, .part = shape.part };
    }
};

fn enqueueLinkActions(conn: dbstore.Connection, tenant: []const u8, event: LinkEvent, now: i64) Error!void {
    var buffer: [1024]u8 = undefined;
    var memory = std.heap.BufferFirstAllocator.init(&buffer, std.heap.page_allocator);
    const allocator = memory.allocator();
    const payload = try std.json.Stringify.valueAlloc(allocator, .{ .collection = event.collection, .id = event.id, .seq = event.seq, .part = event.part }, .{});
    defer allocator.free(payload);
    const aggregate = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ event.collection, event.id });
    defer allocator.free(aggregate);
    var id_buffer: [64]u8 = undefined;
    const statement = try conn.prepare("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?7);");
    defer statement.deinit();
    try statement.bindText(1, tenant);
    try statement.bindText(2, try event.eventId(&id_buffer));
    try statement.bindText(3, link_actions_destination);
    try statement.bindText(4, link_actions_event_type);
    try statement.bindText(5, aggregate);
    try statement.bindBlob(6, payload);
    try statement.bindInt64(7, now);
    try statement.run();
}

/// What one batch did.
pub const LinkBatch = struct {
    nullified: usize = 0,
    deleted: usize = 0,
    /// Referring documents remain; the batch enqueued the next part.
    more: bool = false,
    /// A document with the deleted id exists again; nothing was done.
    recreated: bool = false,
};

/// One batch of the work a delete left (ADR-0015), inside `tx`: up to
/// `max_writes` referring documents over all `nullify` and `cascade` links
/// into the collection. When some remain, it enqueues the next part of
/// `event` in the same transaction. A batch run again writes nothing more:
/// the documents it changed no longer refer to the id.
pub fn applyLinkActions(tx: *Transaction, event: LinkEvent, max_writes: usize, limits: Limits) Error!LinkBatch {
    const conn = try tx.sqlConnection();
    return applyLinkActionsIn(conn, tx.store.link_outbox_tenant, event, max_writes, limits) catch |err| {
        tx.abort();
        return err;
    };
}

fn applyLinkActionsIn(conn: dbstore.Connection, tenant: ?[]const u8, event: LinkEvent, max_writes: usize, limits: Limits) Error!LinkBatch {
    var batch: LinkBatch = .{};
    if (try currentVersion(conn, event.collection, event.id) != null) {
        batch.recreated = true;
        return batch;
    }
    const outbox_tenant = tenant orelse return error.LinkActionsUnavailable;
    const now = nowMs();
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Rule = struct { from: []const u8, field: []const u8, on_delete: OnDelete };
    var rules: std.ArrayList(Rule) = .empty;
    {
        const links = try conn.prepare("SELECT collection, field, on_delete FROM document_links WHERE target = ?1 AND on_delete IN ('nullify', 'cascade') ORDER BY collection, field;");
        defer links.deinit();
        try links.bindText(1, event.collection);
        while (try links.next()) try rules.append(arena, .{
            .from = try arena.dupe(u8, links.readText(0) orelse ""),
            .field = try arena.dupe(u8, links.readText(1) orelse ""),
            .on_delete = std.meta.stringToEnum(OnDelete, links.readText(2) orelse "") orelse .nullify,
        });
    }

    var remaining = max_writes;
    for (rules.items) |rule| {
        if (remaining == 0) break;
        const ids = try referrerIds(conn, arena, rule.from, rule.field, event, remaining, limits);
        for (ids) |id| {
            switch (rule.on_delete) {
                .cascade => if (try applyWrite(conn, .{ .delete = .{ .collection = rule.from, .id = id } }, limits, outbox_tenant) != null) {
                    batch.deleted += 1;
                },
                else => {
                    try nullifyReference(conn, rule.from, id, rule.field, event.id, now);
                    batch.nullified += 1;
                },
            }
        }
        remaining -= ids.len;
    }
    for (rules.items) |rule| {
        if ((try referrerIds(conn, arena, rule.from, rule.field, event, 1, limits)).len != 0) {
            batch.more = true;
            break;
        }
    }
    if (batch.more) {
        var next = event;
        next.part += 1;
        try enqueueLinkActions(conn, outbox_tenant, next, now);
    }
    return batch;
}

fn referrerIds(conn: dbstore.Connection, arena: std.mem.Allocator, from: []const u8, field: []const u8, event: LinkEvent, limit: usize, limits: Limits) Error![]const []const u8 {
    const statement = try prepareReferrers(conn, arena, from, field, event.collection, event.id, limit);
    defer statement.deinit();
    var budget = Budget{ .remaining = limits.max_query_steps };
    conn.setProgressHandler(Budget.granularity, Budget.check, &budget);
    defer conn.setProgressHandler(0, null, null);
    var ids: std.ArrayList([]const u8) = .empty;
    while (statement.next() catch |err| {
        if (budget.exceeded) return error.QueryTooExpensive;
        return err;
    }) {
        const id = try arena.dupe(u8, statement.readText(0) orelse continue);
        // A document refers once, through a string or an array.
        for (ids.items) |seen| {
            if (std.mem.eql(u8, seen, id)) break;
        } else try ids.append(arena, id);
    }
    return ids.items;
}

/// Set `field` to null when it holds `target_id`, or remove `target_id`
/// from it when it is an array, as a versioned update with a change row.
fn nullifyReference(conn: dbstore.Connection, collection: []const u8, id: []const u8, field: []const u8, target_id: []const u8, now: i64) Error!void {
    const current = (try currentVersion(conn, collection, id)) orelse return;
    var path_buffer: [512]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "$.{s}", .{field}) catch return error.InvalidField;
    // Array elements keep their JSON types; only text equal to the id goes.
    const statement = try conn.prepare(
        "UPDATE documents SET data = CASE json_type(data, ?3) " ++
            "WHEN 'array' THEN jsonb_set(data, ?3, json((SELECT json_group_array(CASE " ++
            "WHEN e.type IN ('object', 'array') THEN json(e.value) WHEN e.type = 'true' THEN json('true') " ++
            "WHEN e.type = 'false' THEN json('false') WHEN e.type = 'null' THEN json('null') ELSE e.value END) " ++
            "FROM json_each(documents.data, ?3) AS e WHERE NOT (e.type = 'text' AND e.value = ?4)))) " ++
            "ELSE jsonb_set(data, ?3, json('null')) END, " ++
            "version = ?5, updated_at_ms = ?6 WHERE collection = ?1 AND id = ?2;",
    );
    defer statement.deinit();
    try statement.bindText(1, collection);
    try statement.bindText(2, id);
    try statement.bindText(3, path);
    try statement.bindText(4, target_id);
    try statement.bindInt64(5, current + 1);
    try statement.bindInt64(6, now);
    try statement.run();
    _ = try recordChange(conn, collection, id, .update, current + 1, now);
}

/// Fill in `from` of includes that leave it empty, from the declared link
/// on the field of `collection`. Fails with `error.UnknownLink` when there
/// is none.
pub fn linkedIncludes(store: *Store, arena: std.mem.Allocator, collection: []const u8, include: []const Include) Error![]const Include {
    var missing = false;
    for (include) |entry| missing = missing or entry.from.len == 0;
    if (!missing) return include;
    const filled = try arena.dupe(Include, include);
    var locked = try store.lockConnection();
    defer locked.release();
    const statement = try locked.conn.prepare("SELECT target FROM document_links WHERE collection = ?1 AND field = ?2;");
    defer statement.deinit();
    for (filled) |*entry| {
        if (entry.from.len != 0) continue;
        try statement.reset();
        try statement.bindText(1, collection);
        try statement.bindText(2, entry.field);
        if (!try statement.next()) return error.UnknownLink;
        entry.from = try arena.dupe(u8, statement.readText(0) orelse "");
    }
    return filled;
}

/// The indexed fields of a collection, sorted. Free with `freeStrings`.
pub fn listIndexes(store: *Store, allocator: std.mem.Allocator, collection: []const u8) Error![][]u8 {
    var locked = try store.lockConnection();
    defer locked.release();
    const statement = try locked.conn.prepare("SELECT field FROM document_indexes WHERE collection = ?1 ORDER BY field;");
    defer statement.deinit();
    try statement.bindText(1, collection);
    var fields: std.ArrayList([]u8) = .empty;
    errdefer freeStrings(allocator, fields.items);
    errdefer fields.deinit(allocator);
    while (try statement.next()) {
        const field = try allocator.dupe(u8, statement.readText(0) orelse "");
        fields.append(allocator, field) catch |err| {
            allocator.free(field);
            return err;
        };
    }
    return fields.toOwnedSlice(allocator);
}

pub fn freeStrings(allocator: std.mem.Allocator, strings: []const []u8) void {
    for (strings) |string| allocator.free(string);
    allocator.free(strings);
}

fn isIndexed(conn: dbstore.Connection, collection: []const u8, field: []const u8) Error!bool {
    const statement = try conn.prepare("SELECT 1 FROM document_indexes WHERE collection = ?1 AND field = ?2;");
    defer statement.deinit();
    try statement.bindText(1, collection);
    try statement.bindText(2, field);
    return statement.next();
}

// --- change feed -------------------------------------------------------------------------

pub const Change = struct {
    seq: i64,
    collection: []u8,
    id: []u8,
    op: ChangeOp,
    version: i64,
    /// The post-image as JSON text; null for a delete.
    data: ?[]u8,
    committed_at_ms: i64,
};

pub const ChangePage = struct {
    allocator: std.mem.Allocator,
    changes: []Change,
    /// The newest sequence number when the page was read.
    head: i64,

    /// The position to read from next: the last change returned, or the
    /// requested position when the page is empty.
    pub fn next(self: ChangePage, after: i64) i64 {
        return if (self.changes.len == 0) after else self.changes[self.changes.len - 1].seq;
    }

    pub fn deinit(self: *ChangePage) void {
        for (self.changes) |change| freeChange(self.allocator, change);
        self.allocator.free(self.changes);
        self.* = undefined;
    }
};

fn freeChange(allocator: std.mem.Allocator, change: Change) void {
    allocator.free(change.collection);
    allocator.free(change.id);
    if (change.data) |data| allocator.free(data);
}

/// Changes with `seq > after`, oldest first, at most `limit`. Fails with
/// `error.ChangeFeedTruncated` when changes after `after` were pruned; the
/// reader must reload a snapshot and resume from `headSeq`.
pub fn changesSince(store: *Store, allocator: std.mem.Allocator, after: i64, limit: usize) Error!ChangePage {
    if (limit == 0 or limit > root.max_scan_limit) return error.InvalidLimit;
    if (after < 0) return error.InvalidCursor;
    var locked = try store.lockConnection();
    defer locked.release();
    const conn = locked.conn;
    if (after < try prunedThrough(conn)) return error.ChangeFeedTruncated;
    const head = try headIn(conn);

    const statement = try conn.prepare("SELECT seq, collection, id, op, version, json(data), committed_at_ms FROM changes WHERE seq > ?1 ORDER BY seq LIMIT ?2;");
    defer statement.deinit();
    try statement.bindInt64(1, after);
    try statement.bindInt64(2, limit);
    var changes: std.ArrayList(Change) = .empty;
    errdefer {
        for (changes.items) |change| freeChange(allocator, change);
        changes.deinit(allocator);
    }
    while (try statement.next()) {
        const collection = try allocator.dupe(u8, statement.readText(1) orelse "");
        errdefer allocator.free(collection);
        const id = try allocator.dupe(u8, statement.readText(2) orelse "");
        errdefer allocator.free(id);
        const data = if (statement.isNull(5)) null else try allocator.dupe(u8, statement.readText(5).?);
        errdefer if (data) |value| allocator.free(value);
        try changes.append(allocator, .{
            .seq = statement.readInt64(0),
            .collection = collection,
            .id = id,
            .op = ChangeOp.parse(statement.readText(3) orelse "") orelse return error.Corrupt,
            .version = statement.readInt64(4),
            .data = data,
            .committed_at_ms = statement.readInt64(6),
        });
    }
    return .{ .allocator = allocator, .changes = try changes.toOwnedSlice(allocator), .head = head };
}

/// The newest sequence number ever assigned (0 before the first change).
/// Pruning never lowers it.
pub fn headSeq(store: *Store) Error!i64 {
    var locked = try store.lockConnection();
    defer locked.release();
    return headIn(locked.conn);
}

fn headIn(conn: dbstore.Connection) Error!i64 {
    const statement = try conn.prepare("SELECT seq FROM sqlite_sequence WHERE name = 'changes';");
    defer statement.deinit();
    if (!try statement.next()) return 0;
    return statement.readInt64(0);
}

fn prunedThrough(conn: dbstore.Connection) Error!i64 {
    const statement = try conn.prepare("SELECT pruned_through FROM change_feed_state WHERE id = 1;");
    defer statement.deinit();
    if (!try statement.next()) return 0;
    return statement.readInt64(0);
}

/// A durable consumer's position: the last sequence number it processed.
pub fn getCursor(store: *Store, consumer: []const u8) Error!?i64 {
    var locked = try store.lockConnection();
    defer locked.release();
    const statement = try locked.conn.prepare("SELECT seq FROM change_cursors WHERE consumer = ?1;");
    defer statement.deinit();
    try statement.bindText(1, consumer);
    if (!try statement.next()) return null;
    return statement.readInt64(0);
}

/// Set a consumer's position inside `tx`, so it commits together with the
/// work done for the changes it covers. Pruning keeps every change after
/// the lowest position.
pub fn setCursor(tx: *Transaction, consumer: []const u8, seq: i64) Error!void {
    if (consumer.len == 0 or consumer.len > 256) return error.InvalidCursor;
    const conn = try tx.sqlConnection();
    setCursorIn(conn, consumer, seq) catch |err| {
        tx.abort();
        return err;
    };
}

fn setCursorIn(conn: dbstore.Connection, consumer: []const u8, seq: i64) Error!void {
    const statement = try conn.prepare("INSERT INTO change_cursors(consumer, seq) VALUES (?1, ?2) ON CONFLICT(consumer) DO UPDATE SET seq = excluded.seq;");
    defer statement.deinit();
    try statement.bindText(1, consumer);
    try statement.bindInt64(2, seq);
    try statement.run();
}

/// Remove a consumer, so it no longer holds back pruning.
pub fn deleteCursor(tx: *Transaction, consumer: []const u8) Error!bool {
    const conn = try tx.sqlConnection();
    const statement = conn.prepare("DELETE FROM change_cursors WHERE consumer = ?1;") catch |err| {
        tx.abort();
        return err;
    };
    defer statement.deinit();
    statement.bindText(1, consumer) catch |err| {
        tx.abort();
        return err;
    };
    statement.run() catch |err| {
        tx.abort();
        return err;
    };
    return conn.changes() != 0;
}

pub const Retention = struct {
    /// Changes older than this may be pruned.
    max_age_ms: ?i64 = 7 * std.time.ms_per_day,
    /// At most this many changes are kept beyond what consumers need.
    max_rows: ?u64 = 100_000,
    /// Consumers further behind than this are not waited for: changes are
    /// pruned past them, and they get `error.ChangeFeedTruncated`.
    hard_max_rows: u64 = 1_000_000,
    /// Rows deleted per call, so one call holds the write lock briefly.
    batch: usize = 10_000,
};

pub const PruneResult = struct {
    deleted: usize,
    /// Every change up to this sequence number has been pruned.
    pruned_through: i64,
    /// Consumers that fell behind `hard_max_rows` and lost changes.
    lagging_consumers: usize,
};

/// Delete changes outside the retention policy, never one newer than the
/// lowest consumer cursor unless that consumer is past the hard limit.
pub fn prune(store: *Store, retention: Retention, now_ms: i64) Error!PruneResult {
    if (retention.batch == 0) return error.InvalidLimit;
    var tx = try store.beginTransaction();
    errdefer tx.rollback() catch {};
    const conn = try tx.sqlConnection();
    const result = pruneIn(conn, retention, now_ms) catch |err| {
        tx.abort();
        return err;
    };
    try tx.commit();
    return result;
}

fn pruneIn(conn: dbstore.Connection, retention: Retention, now_ms: i64) Error!PruneResult {
    const head = try headIn(conn);
    const previous = try prunedThrough(conn);
    var cutoff: i64 = 0;
    if (retention.max_rows) |max_rows| cutoff = @max(cutoff, head - @as(i64, @intCast(@min(max_rows, std.math.maxInt(i64)))));
    if (retention.max_age_ms) |max_age| {
        const statement = try conn.prepare("SELECT seq FROM changes WHERE committed_at_ms < ?1 ORDER BY seq DESC LIMIT 1;");
        defer statement.deinit();
        try statement.bindInt64(1, now_ms - max_age);
        if (try statement.next()) cutoff = @max(cutoff, statement.readInt64(0));
    }

    var lagging: usize = 0;
    const slowest = blk: {
        const statement = try conn.prepare("SELECT min(seq) FROM change_cursors;");
        defer statement.deinit();
        if (!try statement.next() or statement.isNull(0)) break :blk null;
        break :blk statement.readInt64(0);
    };
    if (slowest) |protected| if (cutoff > protected) {
        const hard_cutoff = head - @as(i64, @intCast(@min(retention.hard_max_rows, std.math.maxInt(i64))));
        if (hard_cutoff > protected) {
            const statement = try conn.prepare("SELECT count(*) FROM change_cursors WHERE seq < ?1;");
            defer statement.deinit();
            try statement.bindInt64(1, hard_cutoff);
            if (try statement.next()) lagging = @intCast(statement.readInt64(0));
            cutoff = @min(cutoff, hard_cutoff);
        } else cutoff = protected;
    };
    if (cutoff <= previous) return .{ .deleted = 0, .pruned_through = previous, .lagging_consumers = lagging };

    // Delete one bounded batch, oldest first.
    const through = blk: {
        const statement = try conn.prepare("SELECT max(seq) FROM (SELECT seq FROM changes WHERE seq <= ?1 ORDER BY seq LIMIT ?2);");
        defer statement.deinit();
        try statement.bindInt64(1, cutoff);
        try statement.bindInt64(2, retention.batch);
        if (!try statement.next() or statement.isNull(0)) break :blk cutoff;
        break :blk statement.readInt64(0);
    };
    const delete = try conn.prepare("DELETE FROM changes WHERE seq <= ?1;");
    defer delete.deinit();
    try delete.bindInt64(1, through);
    try delete.run();
    const deleted: usize = @intCast(conn.changes());
    const update = try conn.prepare("UPDATE change_feed_state SET pruned_through = max(pruned_through, ?1) WHERE id = 1;");
    defer update.deinit();
    try update.bindInt64(1, through);
    try update.run();
    return .{ .deleted = deleted, .pruned_through = @max(previous, through), .lagging_consumers = lagging };
}

/// Refresh planner statistics when SQLite thinks they are stale. Cheap when
/// nothing changed; call it periodically.
pub fn optimize(store: *Store) Error!void {
    var locked = try store.lockConnection();
    defer locked.release();
    try locked.conn.exec("PRAGMA optimize;");
}

fn nowMs() i64 {
    var timestamp: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &timestamp) != 0) return 0;
    return @as(i64, @intCast(timestamp.sec)) * std.time.ms_per_s + @divFloor(@as(i64, @intCast(timestamp.nsec)), std.time.ns_per_ms);
}

const docs = root.documents;
const testing = std.testing;
const default_limits = docs.Limits{};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    path: []u8,
    store: root.Store,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
        defer testing.allocator.free(directory);
        const path = try std.fs.path.join(testing.allocator, &.{ directory, "documents.db" });
        errdefer testing.allocator.free(path);
        const store = try root.Store.open(testing.allocator, path, &.{});
        return .{ .tmp = tmp, .path = path, .store = store };
    }

    fn deinit(self: *Fixture) void {
        self.store.close();
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn write(self: *Fixture, op: docs.WriteOp) !?docs.Write {
        return docs.write(&self.store, op, default_limits);
    }

    fn expectData(self: *Fixture, collection: []const u8, id: []const u8, expected_json: []const u8, expected_version: i64) !void {
        var document = (try docs.get(&self.store, testing.allocator, collection, id, default_limits)) orelse return error.TestExpectedDocument;
        defer document.deinit();
        try expectJsonEqual(expected_json, document.data);
        try testing.expectEqual(expected_version, document.version);
    }
};

fn expectJsonEqual(expected: []const u8, actual: []const u8) !void {
    const a = try std.json.parseFromSlice(std.json.Value, testing.allocator, expected, .{});
    defer a.deinit();
    const b = try std.json.parseFromSlice(std.json.Value, testing.allocator, actual, .{});
    defer b.deinit();
    const left = try std.json.Stringify.valueAlloc(testing.allocator, a.value, .{});
    defer testing.allocator.free(left);
    const right = try std.json.Stringify.valueAlloc(testing.allocator, b.value, .{});
    defer testing.allocator.free(right);
    try testing.expectEqualStrings(left, right);
}

test "documents: create, set, merge-patch update and delete keep versions and compare-and-swap" {
    var f = try Fixture.init();
    defer f.deinit();

    const created = (try f.write(.{ .create = .{ .collection = "devices", .id = "d1", .data = "{\"name\":\"a\",\"tags\":{\"x\":1}}" } })).?;
    try testing.expectEqual(docs.ChangeOp.create, created.op);
    try testing.expectEqual(@as(i64, 1), created.version);
    try testing.expectError(error.DuplicateKey, f.write(.{ .create = .{ .collection = "devices", .id = "d1", .data = "{}" } }));

    // Merge patch: null removes a member, nested objects merge.
    const updated = (try f.write(.{ .update = .{ .collection = "devices", .id = "d1", .patch = "{\"tags\":{\"x\":null,\"y\":2},\"on\":true}", .expected_version = 1 } })).?;
    try testing.expectEqual(@as(i64, 2), updated.version);
    try f.expectData("devices", "d1", "{\"name\":\"a\",\"tags\":{\"y\":2},\"on\":true}", 2);

    try testing.expectError(error.Conflict, f.write(.{ .update = .{ .collection = "devices", .id = "d1", .patch = "{}", .expected_version = 1 } }));
    try testing.expectError(error.Conflict, f.write(.{ .set = .{ .collection = "devices", .id = "d1", .data = "{}", .expected_version = 0 } }));
    try testing.expectError(error.NotFound, f.write(.{ .update = .{ .collection = "devices", .id = "missing", .patch = "{}" } }));
    try testing.expectError(error.NotFound, f.write(.{ .set = .{ .collection = "devices", .id = "missing", .data = "{}", .expected_version = 3 } }));

    const replaced = (try f.write(.{ .set = .{ .collection = "devices", .id = "d1", .data = "{\"name\":\"b\"}", .expected_version = 2 } })).?;
    try testing.expectEqual(docs.ChangeOp.update, replaced.op);
    try f.expectData("devices", "d1", "{\"name\":\"b\"}", 3);
    const inserted = (try f.write(.{ .set = .{ .collection = "devices", .id = "d2", .data = "{}", .expected_version = 0 } })).?;
    try testing.expectEqual(docs.ChangeOp.create, inserted.op);

    try testing.expectError(error.Conflict, f.write(.{ .delete = .{ .collection = "devices", .id = "d1", .expected_version = 1 } }));
    const deleted = (try f.write(.{ .delete = .{ .collection = "devices", .id = "d1", .expected_version = 3 } })).?;
    try testing.expectEqual(@as(i64, 4), deleted.version);
    try testing.expect((try docs.get(&f.store, testing.allocator, "devices", "d1", default_limits)) == null);
    try testing.expect((try f.write(.{ .delete = .{ .collection = "devices", .id = "d1" } })) == null);
    try testing.expectError(error.NotFound, f.write(.{ .delete = .{ .collection = "devices", .id = "d1", .expected_version = 4 } }));
}

test "documents: bodies must be JSON objects and names are validated" {
    var f = try Fixture.init();
    defer f.deinit();
    try testing.expectError(error.InvalidDocument, f.write(.{ .create = .{ .collection = "c", .id = "a", .data = "[1,2]" } }));
    try testing.expectError(error.InvalidDocument, f.write(.{ .create = .{ .collection = "c", .id = "a", .data = "{\"a\":" } }));
    try testing.expectError(error.InvalidDocument, f.write(.{ .update = .{ .collection = "c", .id = "a", .patch = "3" } }));
    try testing.expectError(error.InvalidCollection, f.write(.{ .create = .{ .collection = "bad'name", .id = "a", .data = "{}" } }));
    try testing.expectError(error.InvalidCollection, f.write(.{ .create = .{ .collection = "", .id = "a", .data = "{}" } }));
    try testing.expectError(error.InvalidDocumentId, f.write(.{ .create = .{ .collection = "c", .id = "a/b", .data = "{}" } }));
    try testing.expectError(error.InvalidDocumentId, f.write(.{ .create = .{ .collection = "c", .id = "", .data = "{}" } }));
    const small = docs.Limits{ .max_document_bytes = 16 };
    try testing.expectError(error.DocumentTooLarge, docs.write(&f.store, .{ .create = .{ .collection = "c", .id = "a", .data = "{\"a\":\"0123456789abcdef\"}" } }, small));
    _ = try docs.write(&f.store, .{ .create = .{ .collection = "c", .id = "a", .data = "{\"a\":1}" } }, small);
    try testing.expectError(error.DocumentTooLarge, docs.write(&f.store, .{ .update = .{ .collection = "c", .id = "a", .patch = "{\"b\":\"0123456789\"}" } }, small));
    try f.expectData("c", "a", "{\"a\":1}", 1);
}

test "change feed: every write has one ordered change row with its post-image" {
    var f = try Fixture.init();
    defer f.deinit();
    try testing.expectEqual(@as(i64, 0), try docs.headSeq(&f.store));
    _ = try f.write(.{ .create = .{ .collection = "c", .id = "a", .data = "{\"n\":1}" } });
    _ = try f.write(.{ .update = .{ .collection = "c", .id = "a", .patch = "{\"n\":2}" } });
    _ = try f.write(.{ .create = .{ .collection = "d", .id = "b", .data = "{}" } });
    _ = try f.write(.{ .delete = .{ .collection = "c", .id = "a" } });
    try testing.expectEqual(@as(i64, 4), try docs.headSeq(&f.store));

    var page = try docs.changesSince(&f.store, testing.allocator, 0, 3);
    defer page.deinit();
    try testing.expectEqual(@as(usize, 3), page.changes.len);
    try testing.expectEqual(@as(i64, 4), page.head);
    try testing.expectEqual(docs.ChangeOp.create, page.changes[0].op);
    try expectJsonEqual("{\"n\":1}", page.changes[0].data.?);
    try testing.expectEqual(docs.ChangeOp.update, page.changes[1].op);
    try testing.expectEqual(@as(i64, 2), page.changes[1].version);
    try expectJsonEqual("{\"n\":2}", page.changes[1].data.?);
    try testing.expectEqualStrings("d", page.changes[2].collection);

    var rest = try docs.changesSince(&f.store, testing.allocator, page.next(0), 10);
    defer rest.deinit();
    try testing.expectEqual(@as(usize, 1), rest.changes.len);
    try testing.expectEqual(docs.ChangeOp.delete, rest.changes[0].op);
    try testing.expectEqual(@as(i64, 3), rest.changes[0].version);
    try testing.expect(rest.changes[0].data == null);
    try testing.expectEqual(@as(i64, 4), rest.next(4));
}

test "transactions: documents, KV and outbox commit or roll back together" {
    var f = try Fixture.init();
    defer f.deinit();
    {
        var tx = try f.store.beginTransaction();
        _ = try docs.writeIn(&tx, .{ .create = .{ .collection = "c", .id = "a", .data = "{}" } }, default_limits);
        try tx.putRaw("k", "v");
        try tx.enqueue(.{ .tenant_id = "t", .event_id = "e1", .destination = "d", .event_type = "x", .aggregate_id = "a", .payload = "p" });
        // A conflict leaves the transaction usable.
        try testing.expectError(error.Conflict, docs.writeIn(&tx, .{ .update = .{ .collection = "c", .id = "a", .patch = "{}", .expected_version = 7 } }, default_limits));
        try testing.expect(tx.isActive());
        try tx.rollback();
    }
    try testing.expect((try docs.get(&f.store, testing.allocator, "c", "a", default_limits)) == null);
    try testing.expect((try f.store.getRaw(testing.allocator, "k")) == null);
    try testing.expectEqual(@as(i64, 0), try docs.headSeq(&f.store));
    {
        var tx = try f.store.beginTransaction();
        _ = try docs.writeIn(&tx, .{ .create = .{ .collection = "c", .id = "a", .data = "{}" } }, default_limits);
        try docs.setCursor(&tx, "consumer", 1);
        try tx.putRaw("k", "v");
        try tx.commit();
    }
    try f.expectData("c", "a", "{}", 1);
    try testing.expectEqual(@as(?i64, 1), try docs.getCursor(&f.store, "consumer"));
    const value = (try f.store.getRaw(testing.allocator, "k")).?;
    testing.allocator.free(value);
}

fn seedNumbers(f: *Fixture) !void {
    // n: 0..9, with nulls and a string mixed in, and a parity tag.
    var buffer: [96]u8 = undefined;
    for (0..10) |i| {
        var id_buffer: [8]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buffer, "id{d}", .{i});
        const data = try std.fmt.bufPrint(&buffer, "{{\"n\":{d},\"odd\":{s},\"meta\":{{\"rank\":{d}}}}}", .{ i, if (i % 2 == 1) "true" else "false", 10 - i });
        _ = try f.write(.{ .create = .{ .collection = "nums", .id = id, .data = data } });
    }
    _ = try f.write(.{ .create = .{ .collection = "nums", .id = "nn1", .data = "{\"odd\":false}" } });
    _ = try f.write(.{ .create = .{ .collection = "nums", .id = "nn2", .data = "{\"n\":null}" } });
    _ = try f.write(.{ .create = .{ .collection = "other", .id = "id1", .data = "{\"n\":1}" } });
}

fn queryIds(f: *Fixture, json: []const u8, query_limits: docs.Limits) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const spec = try docs.parseQuery(arena.allocator(), json, query_limits);
    var page = try docs.query(&f.store, testing.allocator, "nums", spec, query_limits);
    defer page.deinit();
    var out: std.ArrayList(u8) = .empty;
    for (page.documents, 0..) |document, i| {
        if (i != 0) try out.append(testing.allocator, ',');
        try out.appendSlice(testing.allocator, document.id);
    }
    return out.toOwnedSlice(testing.allocator);
}

fn expectIds(f: *Fixture, json: []const u8, expected: []const u8) !void {
    const ids = try queryIds(f, json, default_limits);
    defer testing.allocator.free(ids);
    try testing.expectEqualStrings(expected, ids);
}

test "queries: filters, nested fields, ordering and null handling" {
    var f = try Fixture.init();
    defer f.deinit();
    try seedNumbers(&f);
    try expectIds(&f, "{\"where\":[[\"n\",\">=\",7]]}", "id7,id8,id9");
    try expectIds(&f, "{\"where\":[[\"odd\",\"==\",true],[\"n\",\"<\",5]]}", "id1,id3");
    try expectIds(&f, "{\"where\":[[\"n\",\"in\",[2,4,\"x\"]]]}", "id2,id4");
    try expectIds(&f, "{\"where\":[[\"n\",\"==\",null]]}", "nn1,nn2");
    try expectIds(&f, "{\"where\":[[\"meta.rank\",\"<=\",2]],\"orderBy\":\"meta.rank\"}", "id9,id8");
    try expectIds(&f, "{\"where\":[[\"n\",\"!=\",null],[\"n\",\"!=\",3]],\"orderBy\":[\"n\",\"desc\"],\"limit\":3}", "id9,id8,id7");
    // Ascending order puts missing values first, descending puts them last.
    try expectIds(&f, "{\"orderBy\":\"n\",\"limit\":3}", "nn1,nn2,id0");
    try expectIds(&f, "{\"where\":[[\"n\",\"<\",1]],\"orderBy\":[\"n\",\"desc\"]}", "id0");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.InvalidQuery, docs.parseQuery(a, "{\"where\":[[\"n\",\"~\",1]]}", default_limits));
    try testing.expectError(error.InvalidQuery, docs.parseQuery(a, "{\"select\":1}", default_limits));
    try testing.expectError(error.InvalidField, docs.query(&f.store, testing.allocator, "nums", try docs.parseQuery(a, "{\"where\":[[\"a'b\",\"==\",1]]}", default_limits), default_limits));
    try testing.expectError(error.InvalidQuery, docs.query(&f.store, testing.allocator, "nums", try docs.parseQuery(a, "{\"where\":[[\"n\",\">\",null]]}", default_limits), default_limits));
    try testing.expectError(error.InvalidLimit, docs.query(&f.store, testing.allocator, "nums", .{ .limit = 0 }, default_limits));
}

fn collectAllPages(f: *Fixture, base_json: []const u8, page_size: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var cursor: ?[]u8 = null;
    defer if (cursor) |value| testing.allocator.free(value);
    var pages: usize = 0;
    while (true) : (pages += 1) {
        if (pages > 50) return error.TestTooManyPages;
        var spec = try docs.parseQuery(arena.allocator(), base_json, default_limits);
        spec.limit = page_size;
        spec.cursor = cursor;
        var page = try docs.query(&f.store, testing.allocator, "nums", spec, default_limits);
        defer page.deinit();
        for (page.documents) |document| {
            if (out.items.len != 0) try out.append(testing.allocator, ',');
            try out.appendSlice(testing.allocator, document.id);
        }
        if (cursor) |value| testing.allocator.free(value);
        cursor = null;
        if (page.cursor) |next| {
            cursor = try testing.allocator.dupe(u8, next);
        } else break;
    }
    return out.toOwnedSlice(testing.allocator);
}

test "getMany: one statement reads a batch by id, in the order asked" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.write(.{ .create = .{ .collection = "users", .id = "u1", .data = "{\"name\":\"ann\"}" } });
    _ = try f.write(.{ .create = .{ .collection = "users", .id = "u2", .data = "{\"name\":\"bob\"}" } });
    _ = try f.write(.{ .update = .{ .collection = "users", .id = "u2", .patch = "{\"age\":3}" } });
    _ = try f.write(.{ .create = .{ .collection = "other", .id = "u3", .data = "{}" } });

    const many = try docs.getMany(&f.store, testing.allocator, "users", &.{ "u2", "missing", "u1", "u2", "u3" }, default_limits);
    defer docs.freeMany(testing.allocator, many);
    try testing.expectEqual(@as(usize, 5), many.len);
    try testing.expectEqualStrings("u2", many[0].?.id);
    try expectJsonEqual("{\"name\":\"bob\",\"age\":3}", many[0].?.data);
    try testing.expectEqual(@as(i64, 2), many[0].?.version);
    try testing.expect(many[1] == null);
    try testing.expectEqualStrings("u1", many[2].?.id);
    // Given twice: at both places, each its own copy.
    try testing.expectEqualStrings("u2", many[3].?.id);
    try testing.expect(many[3].?.data.ptr != many[0].?.data.ptr);
    // Another collection's document is not read.
    try testing.expect(many[4] == null);

    const none = try docs.getMany(&f.store, testing.allocator, "users", &.{}, default_limits);
    defer docs.freeMany(testing.allocator, none);
    try testing.expectEqual(@as(usize, 0), none.len);

    try testing.expectError(error.InvalidCollection, docs.getMany(&f.store, testing.allocator, "bad name", &.{"u1"}, default_limits));
    try testing.expectError(error.InvalidDocumentId, docs.getMany(&f.store, testing.allocator, "users", &.{ "u1", "a/b" }, default_limits));
    const small = docs.Limits{ .max_batch_ids = 2 };
    try testing.expectError(error.TooManyIds, docs.getMany(&f.store, testing.allocator, "users", &.{ "u1", "u2", "u3" }, small));

    // The batch is a primary-key search.
    const plan = try queryPlan(&f, "SELECT id FROM documents WHERE collection = 'users' AND id IN ('u1', 'u2')");
    defer testing.allocator.free(plan);
    testing.expect(std.mem.find(u8, plan, "PRIMARY KEY") != null) catch |err| {
        std.debug.print("plan:\n{s}", .{plan});
        return err;
    };
}

fn includedIds(included: []const docs.Included, collection: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (included) |group| {
        if (!std.mem.eql(u8, group.collection, collection)) continue;
        for (group.documents, 0..) |document, index| {
            if (index != 0) try out.append(testing.allocator, ',');
            try out.appendSlice(testing.allocator, document.id);
        }
    }
    return out.toOwnedSlice(testing.allocator);
}

fn seedPosts(f: *Fixture) !void {
    const rows = [_][3][]const u8{
        .{ "users", "u1", "{\"name\":\"ann\"}" },
        .{ "users", "u2", "{\"name\":\"bob\"}" },
        .{ "tags", "t1", "{\"label\":\"zig\"}" },
        .{ "tags", "t2", "{\"label\":\"sql\"}" },
        .{ "posts", "p1", "{\"n\":1,\"authorId\":\"u1\",\"tagIds\":[\"t1\",\"t2\"],\"meta\":{\"editorId\":\"u2\"}}" },
        .{ "posts", "p2", "{\"n\":2,\"authorId\":\"u1\",\"tagIds\":[\"t2\",\"gone\",7,\"a/b\"]}" },
        .{ "posts", "p3", "{\"n\":3,\"authorId\":\"missing\",\"tagIds\":\"t1\"}" },
        .{ "posts", "p4", "{\"n\":4,\"authorId\":42}" },
    };
    for (rows) |row| _ = try f.write(.{ .create = .{ .collection = row[0], .id = row[1], .data = row[2] } });
}

test "include: referenced documents beside the page, each once, dangling ids absent" {
    var f = try Fixture.init();
    defer f.deinit();
    try seedPosts(&f);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const spec = try docs.parseQuery(arena.allocator(),
        \\{"orderBy":"n","include":[{"field":"authorId","from":"users"},{"field":"tagIds","from":"tags"},{"field":"meta.editorId","from":"users"}]}
    , default_limits);
    var page = try docs.query(&f.store, testing.allocator, "posts", spec, default_limits);
    defer page.deinit();
    try testing.expectEqual(@as(usize, 4), page.documents.len);
    // The page is as stored: nothing merged into it.
    try expectJsonEqual("{\"n\":1,\"authorId\":\"u1\",\"tagIds\":[\"t1\",\"t2\"],\"meta\":{\"editorId\":\"u2\"}}", page.documents[0].data);
    try testing.expectEqual(@as(usize, 2), page.included.len);
    const users = try includedIds(page.included, "users");
    defer testing.allocator.free(users);
    // u1 is named by three posts and appears once; "missing" does not exist.
    try testing.expectEqualStrings("u1,u2", users);
    const tags = try includedIds(page.included, "tags");
    defer testing.allocator.free(tags);
    try testing.expectEqualStrings("t1,t2", tags);

    // A page without includes has none.
    var plain = try docs.query(&f.store, testing.allocator, "posts", .{ .limit = 1 }, default_limits);
    defer plain.deinit();
    try testing.expectEqual(@as(usize, 0), plain.included.len);

    // get with includes.
    var resolved = (try docs.getIncluding(&f.store, testing.allocator, "posts", "p1", &.{.{ .field = "tagIds", .from = "tags" }}, default_limits)).?;
    defer resolved.deinit();
    try testing.expectEqualStrings("p1", resolved.document.id);
    const one = try includedIds(resolved.included, "tags");
    defer testing.allocator.free(one);
    try testing.expectEqualStrings("t1,t2", one);
    try testing.expect(try docs.getIncluding(&f.store, testing.allocator, "posts", "nope", &.{.{ .field = "tagIds", .from = "tags" }}, default_limits) == null);

    // A batch with includes.
    var many = try docs.getManyIncluding(&f.store, testing.allocator, "posts", &.{ "p3", "nope", "p2" }, &.{.{ .field = "tagIds", .from = "tags" }}, default_limits);
    defer many.deinit();
    try testing.expectEqualStrings("p3", many.documents[0].?.id);
    try testing.expect(many.documents[1] == null);
    const batch_tags = try includedIds(many.included, "tags");
    defer testing.allocator.free(batch_tags);
    try testing.expectEqualStrings("t1,t2", batch_tags);

    // The read transaction ended: a write goes through.
    _ = try f.write(.{ .create = .{ .collection = "users", .id = "u3", .data = "{}" } });

    // Inside a transaction, includes see its writes.
    {
        var tx = try f.store.beginTransaction();
        defer tx.rollback() catch {};
        _ = try docs.writeIn(&tx, .{ .create = .{ .collection = "users", .id = "missing", .data = "{}" } }, default_limits);
        var in_tx = try docs.query(&f.store, testing.allocator, "posts", .{ .filters = &.{.{ .field = "n", .op = .eq, .value = .{ .integer = 3 } }}, .include = &.{.{ .field = "authorId", .from = "users" }} }, default_limits);
        defer in_tx.deinit();
        const seen = try includedIds(in_tx.included, "users");
        defer testing.allocator.free(seen);
        try testing.expectEqualStrings("missing", seen);
    }
}

test "include: bounds and validation" {
    var f = try Fixture.init();
    defer f.deinit();
    try seedPosts(&f);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "{\"include\":{}}",
        "{\"include\":[{\"field\":\"authorId\",\"from\":\"users\",\"as\":\"x\"}]}",
        "{\"include\":[1,2,3,4,5]}",
    }) |json| try testing.expectError(error.InvalidQuery, docs.parseQuery(a, json, default_limits));
    try testing.expectError(error.InvalidField, docs.parseQuery(a, "{\"include\":[{\"field\":\"a b\",\"from\":\"users\"}]}", default_limits));
    try testing.expectError(error.InvalidCollection, docs.parseQuery(a, "{\"include\":[{\"field\":\"authorId\",\"from\":\"bad name\"}]}", default_limits));

    const param = try docs.parseIncludeParam(a, "authorId:users,tagIds:tags", default_limits);
    try testing.expectEqual(@as(usize, 2), param.len);
    try testing.expectEqualStrings("tags", param[1].from);
    // Without a collection: the declared link's target, filled in later.
    const bare = try docs.parseIncludeParam(a, "authorId", default_limits);
    try testing.expectEqualStrings("", bare[0].from);
    try testing.expectError(error.InvalidCollection, docs.parseIncludeParam(a, "authorId:", default_limits));
    const no_from = try docs.parseQuery(a, "{\"include\":[{\"field\":\"authorId\"}]}", default_limits);
    try testing.expectEqualStrings("", no_from.include[0].from);
    try testing.expectError(error.InvalidCollection, docs.parseQuery(a, "{\"include\":[{\"field\":\"authorId\",\"from\":\"\"}]}", default_limits));
    // An unresolved include is not read.
    try testing.expectError(error.InvalidCollection, docs.query(&f.store, testing.allocator, "posts", no_from, default_limits));

    // More distinct ids than allowed fail; ids read in several batches when
    // there are more than one batch holds.
    const tight = docs.Limits{ .max_included_ids = 2 };
    try testing.expectError(error.TooManyIds, docs.query(&f.store, testing.allocator, "posts", .{ .include = &.{.{ .field = "tagIds", .from = "tags" }} }, tight));
    const batched = docs.Limits{ .max_batch_ids = 1 };
    var page = try docs.query(&f.store, testing.allocator, "posts", .{ .include = &.{.{ .field = "tagIds", .from = "tags" }} }, batched);
    defer page.deinit();
    const tags = try includedIds(page.included, "tags");
    defer testing.allocator.free(tags);
    try testing.expectEqualStrings("t1,t2", tags);
}

test "links: restrict refuses to delete a referenced document, by string or array field" {
    var f = try Fixture.init();
    defer f.deinit();
    try seedPosts(&f);
    {
        var tx = try f.store.beginTransaction();
        try docs.ensureLink(&tx, "posts", "authorId", "users", .restrict, default_limits);
        try docs.ensureLink(&tx, "posts", "tagIds", "tags", .restrict, default_limits);
        try docs.ensureLink(&tx, "posts", "meta.editorId", "users", .ignore, default_limits);
        try tx.commit();
    }
    const links = try docs.listLinks(&f.store, testing.allocator, "posts");
    defer docs.freeLinks(testing.allocator, links);
    try testing.expectEqual(@as(usize, 3), links.len);
    try testing.expectEqualStrings("authorId", links[0].field);
    try testing.expectEqual(docs.OnDelete.restrict, links[0].on_delete);
    try testing.expectEqualStrings("meta.editorId", links[1].field);
    // Declaring a link declares the field's index.
    const indexes = try docs.listIndexes(&f.store, testing.allocator, "posts");
    defer docs.freeStrings(testing.allocator, indexes);
    try testing.expectEqual(@as(usize, 3), indexes.len);

    // u1 is the author of p1 and p2; t2 is in the tagIds arrays of p1 and
    // p2.
    try testing.expectError(error.Referenced, f.write(.{ .delete = .{ .collection = "users", .id = "u1" } }));
    var reference = (try docs.referencedBy(&f.store, testing.allocator, "users", "u1", default_limits)).?;
    defer reference.deinit(testing.allocator);
    try testing.expectEqualStrings("posts", reference.collection);
    try testing.expectEqualStrings("authorId", reference.field);
    try testing.expectEqualStrings("p1", reference.id);
    try testing.expectError(error.Referenced, f.write(.{ .delete = .{ .collection = "tags", .id = "t2" } }));
    // u2 is only an editor, through an `ignore` link.
    _ = (try f.write(.{ .delete = .{ .collection = "users", .id = "u2" } })).?;

    // In a transaction the refusal leaves the transaction usable; writes
    // that remove the reference let the delete through.
    {
        var tx = try f.store.beginTransaction();
        try testing.expectError(error.Referenced, docs.writeIn(&tx, .{ .delete = .{ .collection = "tags", .id = "t2" } }, default_limits));
        _ = try docs.writeIn(&tx, .{ .update = .{ .collection = "posts", .id = "p1", .patch = "{\"tagIds\":[\"t1\"]}" } }, default_limits);
        _ = try docs.writeIn(&tx, .{ .update = .{ .collection = "posts", .id = "p2", .patch = "{\"tagIds\":[]}" } }, default_limits);
        _ = (try docs.writeIn(&tx, .{ .delete = .{ .collection = "tags", .id = "t2" } }, default_limits)).?;
        try tx.commit();
    }
    try testing.expect(try docs.get(&f.store, testing.allocator, "tags", "t2", default_limits) == null);

    // A document that refers to itself can be deleted.
    {
        var tx = try f.store.beginTransaction();
        try docs.ensureLink(&tx, "posts", "parentId", "posts", .restrict, default_limits);
        try tx.commit();
    }
    _ = try f.write(.{ .create = .{ .collection = "posts", .id = "p9", .data = "{\"parentId\":\"p9\"}" } });
    _ = (try f.write(.{ .delete = .{ .collection = "posts", .id = "p9" } })).?;

    // The string check is an index search.
    const plan = try queryPlan(&f, "SELECT id FROM documents WHERE collection = 'posts' AND json_extract(data, '$.authorId') = 'u1'");
    defer testing.allocator.free(plan);
    testing.expect(std.mem.find(u8, plan, "docidx:posts:authorId") != null) catch |err| {
        std.debug.print("plan:\n{s}", .{plan});
        return err;
    };

    // Dropping the link lifts the rule; the index stays.
    {
        var tx = try f.store.beginTransaction();
        try testing.expect(try docs.dropLink(&tx, "posts", "authorId", default_limits));
        try testing.expect(!try docs.dropLink(&tx, "posts", "authorId", default_limits));
        try tx.commit();
    }
    _ = (try f.write(.{ .delete = .{ .collection = "users", .id = "u1" } })).?;

    // Changing the rule replaces it.
    {
        var tx = try f.store.beginTransaction();
        try docs.ensureLink(&tx, "posts", "tagIds", "tags", .ignore, default_limits);
        try tx.commit();
    }
    _ = (try f.write(.{ .delete = .{ .collection = "tags", .id = "t1" } })).?;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.InvalidCollection, blk: {
        var tx = try f.store.beginTransaction();
        defer tx.rollback() catch {};
        break :blk docs.ensureLink(&tx, "posts", "x", "bad name", .restrict, default_limits);
    });
}

test "links: an include without from uses the declared link's target" {
    var f = try Fixture.init();
    defer f.deinit();
    try seedPosts(&f);
    {
        var tx = try f.store.beginTransaction();
        try docs.ensureLink(&tx, "posts", "authorId", "users", .ignore, default_limits);
        try tx.commit();
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const filled = try docs.linkedIncludes(&f.store, a, "posts", &.{ .{ .field = "authorId", .from = "" }, .{ .field = "tagIds", .from = "tags" } });
    try testing.expectEqualStrings("users", filled[0].from);
    try testing.expectEqualStrings("tags", filled[1].from);
    try testing.expectError(error.UnknownLink, docs.linkedIncludes(&f.store, a, "posts", &.{.{ .field = "tagIds", .from = "" }}));
    var page = try docs.query(&f.store, testing.allocator, "posts", .{ .include = filled[0..1] }, default_limits);
    defer page.deinit();
    const users = try includedIds(page.included, "users");
    defer testing.allocator.free(users);
    try testing.expectEqualStrings("u1", users);
}

test "links: a database from before links is migrated" {
    var f = try Fixture.init();
    defer f.deinit();
    {
        // As the previous schema version left it.
        var locked = try f.store.lockConnection();
        defer locked.release();
        try locked.conn.exec("DROP TABLE document_links; DELETE FROM kvstore_internal_schema WHERE version IN (3, 4);");
    }
    f.store.close();
    f.store = try root.Store.open(testing.allocator, f.path, &.{});
    var tx = try f.store.beginTransaction();
    try docs.ensureLink(&tx, "posts", "authorId", "users", .restrict, default_limits);
    try docs.ensureLink(&tx, "posts", "tagIds", "tags", .nullify, default_limits);
    try tx.commit();
    const links = try docs.listLinks(&f.store, testing.allocator, "posts");
    defer docs.freeLinks(testing.allocator, links);
    try testing.expectEqual(docs.OnDelete.restrict, links[0].on_delete);
    try testing.expectEqual(docs.OnDelete.nullify, links[1].on_delete);
}

test "links: schema version 4 keeps the links declared under version 3" {
    var f = try Fixture.init();
    defer f.deinit();
    {
        // Version 3's table, with a link in it.
        var locked = try f.store.lockConnection();
        defer locked.release();
        try locked.conn.exec("DROP TABLE document_links; DELETE FROM kvstore_internal_schema WHERE version = 4;");
        try locked.conn.exec(docs.links_schema_sql);
        try locked.conn.exec("INSERT INTO document_links VALUES ('posts', 'authorId', 'users', 'restrict');");
    }
    f.store.close();
    f.store = try root.Store.open(testing.allocator, f.path, &.{});
    const links = try docs.listLinks(&f.store, testing.allocator, "posts");
    defer docs.freeLinks(testing.allocator, links);
    try testing.expectEqual(@as(usize, 1), links.len);
    try testing.expectEqual(docs.OnDelete.restrict, links[0].on_delete);
    var tx = try f.store.beginTransaction();
    try docs.ensureLink(&tx, "comments", "postId", "posts", .cascade, default_limits);
    try tx.commit();
}

fn declare(f: *Fixture, collection: []const u8, field: []const u8, target: []const u8, on_delete: docs.OnDelete) !void {
    var tx = try f.store.beginTransaction();
    errdefer tx.rollback() catch {};
    try docs.ensureLink(&tx, collection, field, target, on_delete, default_limits);
    try tx.commit();
}

/// The outbox's event ids, in order, joined by spaces.
fn outboxIds(f: *Fixture) ![]u8 {
    var locked = try f.store.lockConnection();
    defer locked.release();
    const statement = try locked.conn.prepare("SELECT event_id FROM outbox ORDER BY rowid;");
    defer statement.deinit();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    while (try statement.next()) {
        if (out.items.len != 0) try out.append(testing.allocator, ' ');
        try out.appendSlice(testing.allocator, statement.readText(0) orelse "");
    }
    return out.toOwnedSlice(testing.allocator);
}

/// The link event the outbox holds under `event_id`.
fn outboxEvent(f: *Fixture, arena: std.mem.Allocator, event_id: []const u8) !docs.LinkEvent {
    const record = (try f.store.getOutboxEvent(arena, event_id)) orelse return error.TestExpectedEvent;
    try testing.expectEqualStrings(docs.link_actions_destination, record.destination);
    try testing.expectEqualStrings(docs.link_actions_event_type, record.event_type);
    const event = try docs.LinkEvent.parse(arena, record.payload);
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s}/{s}", .{ event.collection, event.id }), record.aggregate_id);
    return event;
}

fn exists(f: *Fixture, collection: []const u8, id: []const u8) !bool {
    var document = (try docs.get(&f.store, testing.allocator, collection, id, default_limits)) orelse return false;
    document.deinit();
    return true;
}

fn runBatch(f: *Fixture, event: docs.LinkEvent, max_writes: usize) !docs.LinkBatch {
    var tx = try f.store.beginTransaction();
    errdefer tx.rollback() catch {};
    const batch = try docs.applyLinkActions(&tx, event, max_writes, default_limits);
    try tx.commit();
    return batch;
}

test "link actions: a cascade may not reach a collection a restrict link protects" {
    var f = try Fixture.init();
    defer f.deinit();
    try declare(&f, "comments", "postId", "posts", .cascade);
    try declare(&f, "posts", "tagIds", "tags", .nullify);
    // Deleting a post deletes comments; comments may not be protected.
    try testing.expectError(error.LinkConflict, declare(&f, "likes", "commentId", "comments", .restrict));
    // The other order, and through a chain: users -> posts -> comments.
    try declare(&f, "likes", "postId", "posts", .restrict);
    try testing.expectError(error.LinkConflict, declare(&f, "posts", "authorId", "users", .cascade));
    // A refused declaration changes nothing.
    const links = try docs.listLinks(&f.store, testing.allocator, "posts");
    defer docs.freeLinks(testing.allocator, links);
    try testing.expectEqual(@as(usize, 1), links.len);
    try testing.expectEqualStrings("tagIds", links[0].field);
    // nullify does not delete, so it may meet restrict.
    try declare(&f, "posts", "editorId", "users", .nullify);
    try declare(&f, "audit", "userId", "users", .restrict);
}

test "link actions: a delete enqueues its event; batches nullify and cascade, bounded, and continue" {
    var f = try Fixture.init();
    defer f.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rows = [_][3][]const u8{
        .{ "users", "u1", "{}" },
        .{ "tags", "t1", "{}" },
        .{ "tags", "t2", "{}" },
        .{ "posts", "p1", "{\"tagIds\":[\"t1\",\"t2\"],\"meta\":{\"editorId\":\"u1\"}}" },
        .{ "posts", "p2", "{\"tagIds\":[\"t2\",7,true,null,{\"a\":[1]},\"t2x\",\"t2\"]}" },
        .{ "posts", "p3", "{\"tagIds\":\"t2\"}" },
        .{ "comments", "c1", "{\"postId\":\"p1\"}" },
        .{ "comments", "c2", "{\"postId\":\"p1\"}" },
        .{ "comments", "c3", "{\"postId\":\"p2\"}" },
        .{ "replies", "r1", "{\"commentId\":\"c1\"}" },
    };
    for (rows) |row| _ = try f.write(.{ .create = .{ .collection = row[0], .id = row[1], .data = row[2] } });
    try declare(&f, "posts", "tagIds", "tags", .nullify);
    try declare(&f, "posts", "meta.editorId", "users", .nullify);
    try declare(&f, "comments", "postId", "posts", .cascade);
    try declare(&f, "replies", "commentId", "comments", .cascade);

    // Without an outbox tenant the work could not be queued: refused.
    try testing.expectError(error.LinkActionsUnavailable, f.write(.{ .delete = .{ .collection = "tags", .id = "t2" } }));
    try testing.expect(try exists(&f, "tags", "t2"));
    f.store.link_outbox_tenant = "acme";

    // A rolled-back delete leaves no event; a collection without such
    // links gets none.
    {
        var tx = try f.store.beginTransaction();
        _ = try docs.writeIn(&tx, .{ .delete = .{ .collection = "tags", .id = "t2" } }, default_limits);
        try tx.rollback();
    }
    _ = try f.write(.{ .delete = .{ .collection = "replies", .id = "nothing" } });
    {
        const ids = try outboxIds(&f);
        defer testing.allocator.free(ids);
        try testing.expectEqualStrings("", ids);
    }

    const deleted = (try f.write(.{ .delete = .{ .collection = "tags", .id = "t2" } })).?;
    var buffer: [64]u8 = undefined;
    const first_id = try (docs.LinkEvent{ .collection = "tags", .id = "t2", .seq = deleted.seq }).eventId(&buffer);
    const event = try outboxEvent(&f, arena, first_id);
    try testing.expectEqualStrings("tags", event.collection);
    try testing.expectEqualStrings("t2", event.id);
    try testing.expectEqual(deleted.seq, event.seq);
    try testing.expectEqual(@as(u32, 0), event.part);

    // Three posts refer to t2; two per batch.
    const head = try docs.headSeq(&f.store);
    const first = try runBatch(&f, event, 2);
    try testing.expectEqual(@as(usize, 2), first.nullified);
    try testing.expect(first.more);
    const next = try outboxEvent(&f, arena, try (docs.LinkEvent{ .collection = "tags", .id = "t2", .seq = deleted.seq, .part = 1 }).eventId(&buffer));
    try testing.expectEqual(@as(u32, 1), next.part);
    const second = try runBatch(&f, next, 2);
    try testing.expectEqual(@as(usize, 1), second.nullified);
    try testing.expect(!second.more);
    // The array loses every t2 and keeps its other values and their types;
    // the string becomes null. Each is a versioned update in the feed.
    try f.expectData("posts", "p1", "{\"tagIds\":[\"t1\"],\"meta\":{\"editorId\":\"u1\"}}", 2);
    try f.expectData("posts", "p2", "{\"tagIds\":[7,true,null,{\"a\":[1]},\"t2x\"]}", 2);
    try f.expectData("posts", "p3", "{\"tagIds\":null}", 2);
    try testing.expectEqual(head + 3, try docs.headSeq(&f.store));
    // Run again: nothing more to do.
    const again = try runBatch(&f, event, 10);
    try testing.expectEqual(@as(usize, 0), again.nullified);
    try testing.expect(!again.more);

    // A dotted field.
    const user = (try f.write(.{ .delete = .{ .collection = "users", .id = "u1" } })).?;
    _ = try runBatch(&f, .{ .collection = "users", .id = "u1", .seq = user.seq }, 10);
    try f.expectData("posts", "p1", "{\"tagIds\":[\"t1\"],\"meta\":{\"editorId\":null}}", 3);

    // Cascade: p1's comments go, and c1's delete queues its own event,
    // whose batch removes r1.
    const post = (try f.write(.{ .delete = .{ .collection = "posts", .id = "p1" } })).?;
    const cascade = try runBatch(&f, .{ .collection = "posts", .id = "p1", .seq = post.seq }, 10);
    try testing.expectEqual(@as(usize, 2), cascade.deleted);
    try testing.expect(!cascade.more);
    try testing.expect(!try exists(&f, "comments", "c1"));
    try testing.expect(try exists(&f, "comments", "c3"));
    try testing.expect(try exists(&f, "replies", "r1"));
    const ids = try outboxIds(&f);
    defer testing.allocator.free(ids);
    // The events of c1 and c2, deleted by the cascade.
    var chained: ?docs.LinkEvent = null;
    var it = std.mem.splitScalar(u8, ids, ' ');
    while (it.next()) |id| {
        const candidate = try outboxEvent(&f, arena, id);
        if (std.mem.eql(u8, candidate.collection, "comments") and std.mem.eql(u8, candidate.id, "c1")) chained = candidate;
    }
    const tail = try runBatch(&f, chained.?, 10);
    try testing.expectEqual(@as(usize, 1), tail.deleted);
    try testing.expect(!try exists(&f, "replies", "r1"));

    // A target created again before its batch: the references are valid
    // again and nothing is done.
    const tag = (try f.write(.{ .delete = .{ .collection = "tags", .id = "t1" } })).?;
    _ = try f.write(.{ .create = .{ .collection = "tags", .id = "t1", .data = "{}" } });
    const recreated = try runBatch(&f, .{ .collection = "tags", .id = "t1", .seq = tag.seq }, 10);
    try testing.expect(recreated.recreated);
    try f.expectData("posts", "p2", "{\"tagIds\":[7,true,null,{\"a\":[1]},\"t2x\"]}", 2);
}

test "queries: keyset pagination returns every row once in order" {
    var f = try Fixture.init();
    defer f.deinit();
    try seedNumbers(&f);
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "{}", "id0,id1,id2,id3,id4,id5,id6,id7,id8,id9,nn1,nn2" },
        .{ "{\"orderBy\":\"n\"}", "nn1,nn2,id0,id1,id2,id3,id4,id5,id6,id7,id8,id9" },
        .{ "{\"orderBy\":[\"n\",\"desc\"]}", "id9,id8,id7,id6,id5,id4,id3,id2,id1,id0,nn2,nn1" },
        .{ "{\"orderBy\":\"odd\"}", "nn2,id0,id2,id4,id6,id8,nn1,id1,id3,id5,id7,id9" },
    };
    for (cases) |case| {
        for ([_]usize{ 1, 2, 5, 20 }) |page_size| {
            const ids = try collectAllPages(&f, case[0], page_size);
            defer testing.allocator.free(ids);
            testing.expectEqualStrings(case[1], ids) catch |err| {
                std.debug.print("spec {s}, page size {d}\n", .{ case[0], page_size });
                return err;
            };
        }
    }

    // A cursor continues only the query that produced it.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var page = try docs.query(&f.store, testing.allocator, "nums", .{ .order = .{ .field = "n" }, .limit = 2 }, default_limits);
    defer page.deinit();
    try testing.expectError(error.InvalidCursor, docs.query(&f.store, testing.allocator, "nums", .{ .order = .{ .field = "n", .direction = .desc }, .cursor = page.cursor.? }, default_limits));
    try testing.expectError(error.InvalidCursor, docs.query(&f.store, testing.allocator, "nums", .{ .cursor = "!!!" }, default_limits));
}

fn queryPlan(f: *Fixture, sql: []const u8) ![]u8 {
    var locked = try f.store.lockConnection();
    defer locked.release();
    const explain = try std.fmt.allocPrint(testing.allocator, "EXPLAIN QUERY PLAN {s}", .{sql});
    defer testing.allocator.free(explain);
    const statement = try locked.conn.prepare(explain);
    defer statement.deinit();
    var out: std.ArrayList(u8) = .empty;
    while (try statement.next()) {
        try out.appendSlice(testing.allocator, statement.readText(3) orelse "");
        try out.append(testing.allocator, '\n');
    }
    return out.toOwnedSlice(testing.allocator);
}

test "indexes: the query builder's expression matches the index definition" {
    var f = try Fixture.init();
    defer f.deinit();
    try seedNumbers(&f);
    {
        var tx = try f.store.beginTransaction();
        try docs.ensureIndex(&tx, "nums", "meta.rank", default_limits);
        try docs.ensureIndex(&tx, "nums", "meta.rank", default_limits);
        try tx.commit();
    }
    const fields = try docs.listIndexes(&f.store, testing.allocator, "nums");
    defer docs.freeStrings(testing.allocator, fields);
    try testing.expectEqual(@as(usize, 1), fields.len);
    try testing.expectEqualStrings("meta.rank", fields[0]);

    // Build the same statement text the query builder emits.
    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(testing.allocator);
    try sql.appendSlice(testing.allocator, "SELECT id FROM documents WHERE collection = 'nums' AND ");
    try docs.writeFieldExpression(&sql, testing.allocator, "meta.rank");
    try sql.appendSlice(testing.allocator, " > 3 ORDER BY ");
    try docs.writeFieldExpression(&sql, testing.allocator, "meta.rank");
    const plan = try queryPlan(&f, sql.items);
    defer testing.allocator.free(plan);
    testing.expect(std.mem.find(u8, plan, "docidx:nums:meta.rank") != null) catch |err| {
        std.debug.print("plan:\n{s}", .{plan});
        return err;
    };
    try expectIds(&f, "{\"where\":[[\"meta.rank\",\">\",7]],\"orderBy\":\"meta.rank\"}", "id2,id1,id0");

    const strict = docs.Limits{ .require_indexes = true };
    const ids = try queryIds(&f, "{\"where\":[[\"meta.rank\",\">\",8]]}", strict);
    defer testing.allocator.free(ids);
    try testing.expectEqualStrings("id0,id1", ids);
    try testing.expectError(error.IndexRequired, queryIds(&f, "{\"where\":[[\"n\",\">\",1]]}", strict));
    {
        var tx = try f.store.beginTransaction();
        try testing.expect(try docs.dropIndex(&tx, "nums", "meta.rank", default_limits));
        try testing.expect(!try docs.dropIndex(&tx, "nums", "meta.rank", default_limits));
        try tx.commit();
    }
    try testing.expectError(error.IndexRequired, queryIds(&f, "{\"where\":[[\"meta.rank\",\">\",8]]}", strict));
}

test "queries: the step budget stops a scan instead of letting it run long" {
    var f = try Fixture.init();
    defer f.deinit();
    try seedNumbers(&f);
    {
        var tx = try f.store.beginTransaction();
        for (0..400) |i| {
            var id_buffer: [16]u8 = undefined;
            _ = try docs.writeIn(&tx, .{ .create = .{ .collection = "nums", .id = try std.fmt.bufPrint(&id_buffer, "bulk{d}", .{i}), .data = "{\"n\":-1}" } }, default_limits);
        }
        try tx.commit();
    }
    const tight = docs.Limits{ .max_query_steps = 1_500 };
    try testing.expectError(error.QueryTooExpensive, queryIds(&f, "{\"where\":[[\"n\",\">\",100]],\"orderBy\":\"meta.rank\"}", tight));
    // The handler is removed afterwards: an ordinary query still works.
    try expectIds(&f, "{\"where\":[[\"n\",\"==\",3]]}", "id3");
}

test "retention: pruning respects cursors, reports laggards, and truncation is explicit" {
    var f = try Fixture.init();
    defer f.deinit();
    for (0..20) |i| {
        var id_buffer: [8]u8 = undefined;
        _ = try f.write(.{ .set = .{ .collection = "c", .id = try std.fmt.bufPrint(&id_buffer, "{d}", .{i % 5}), .data = "{}" } });
    }
    {
        var tx = try f.store.beginTransaction();
        try docs.setCursor(&tx, "slow", 5);
        try docs.setCursor(&tx, "fast", 18);
        try tx.commit();
    }
    // Keep 4 rows, but the slow consumer still needs everything after 5.
    var result = try docs.prune(&f.store, .{ .max_age_ms = null, .max_rows = 4, .hard_max_rows = 100 }, 0);
    try testing.expectEqual(@as(usize, 5), result.deleted);
    try testing.expectEqual(@as(i64, 5), result.pruned_through);
    try testing.expectEqual(@as(usize, 0), result.lagging_consumers);
    try testing.expectError(error.ChangeFeedTruncated, docs.changesSince(&f.store, testing.allocator, 4, 10));
    var page = try docs.changesSince(&f.store, testing.allocator, 5, 100);
    try testing.expectEqual(@as(usize, 15), page.changes.len);
    page.deinit();

    // Past the hard limit the slow consumer is not waited for.
    result = try docs.prune(&f.store, .{ .max_age_ms = null, .max_rows = 4, .hard_max_rows = 10 }, 0);
    try testing.expectEqual(@as(i64, 10), result.pruned_through);
    try testing.expectEqual(@as(usize, 1), result.lagging_consumers);
    try testing.expectError(error.ChangeFeedTruncated, docs.changesSince(&f.store, testing.allocator, 5, 10));

    // Batches bound one call; head never moves backwards.
    {
        var tx = try f.store.beginTransaction();
        try testing.expect(try docs.deleteCursor(&tx, "slow"));
        try tx.commit();
    }
    result = try docs.prune(&f.store, .{ .max_age_ms = null, .max_rows = 0, .batch = 3 }, 0);
    try testing.expectEqual(@as(usize, 3), result.deleted);
    try testing.expectEqual(@as(i64, 13), result.pruned_through);
    result = try docs.prune(&f.store, .{ .max_age_ms = null, .max_rows = 0 }, 0);
    try testing.expectEqual(@as(i64, 18), result.pruned_through);
    try testing.expectEqual(@as(i64, 20), try docs.headSeq(&f.store));

    // Age-based retention.
    result = try docs.prune(&f.store, .{ .max_age_ms = 1, .max_rows = null }, std.math.maxInt(i32) * @as(i64, 1000));
    try testing.expectEqual(@as(i64, 18), result.pruned_through);
    {
        var tx = try f.store.beginTransaction();
        _ = try docs.deleteCursor(&tx, "fast");
        try tx.commit();
    }
    result = try docs.prune(&f.store, .{ .max_age_ms = 1, .max_rows = null }, std.math.maxInt(i32) * @as(i64, 1000));
    try testing.expectEqual(@as(i64, 20), result.pruned_through);
    page = try docs.changesSince(&f.store, testing.allocator, 20, 10);
    try testing.expectEqual(@as(usize, 0), page.changes.len);
    try testing.expectEqual(@as(i64, 20), page.head);
    page.deinit();
}
