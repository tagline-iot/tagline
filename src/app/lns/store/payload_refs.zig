//! Internal SQL and row decoding for pinned schema identities (OCaml
//! `lib/lns_store/payload_refs.ml`).

const std = @import("std");
const Db = @import("../../../lib/db/lns_storage.zig").Db;
const PayloadSchemaRef = @import("../domain.zig").PayloadSchemaRef;

/// Insert the binding for the given tenant, uplink ID, device EUI and FPort.
/// Return the pinned schema identity if a binding exists.
pub const resolve_uplink_sql =
    \\
    \\INSERT INTO uplink_payload_refs (tenant_id, uplink_id, schema_id, schema_version)
    \\SELECT b.tenant_id, ?2, b.schema_id, b.schema_version
    \\FROM devices d JOIN payload_bindings b
    \\  ON b.tenant_id = d.tenant_id AND b.device_profile_id = d.device_profile_id
    \\WHERE d.tenant_id = ?1 AND d.dev_eui = ?3 AND b.direction = 'uplink' AND b.fport = ?4
    \\RETURNING schema_id, schema_version,
    \\  (SELECT s.content_hash FROM payload_schemas s
    \\   WHERE s.tenant_id = ?1 AND s.schema_id = uplink_payload_refs.schema_id
    \\     AND s.version = uplink_payload_refs.schema_version)
    \\
;

/// Read schema ID, version and content hash from three consecutive columns.
/// An invalid identity fails the protected region with a storage error. The
/// schema ID is copied into `gpa`.
pub fn ofRow(gpa: std.mem.Allocator, rows: *const Db.Rows, offset: usize) (Db.Fail || std.mem.Allocator.Error)!PayloadSchemaRef {
    const schema_id = rows.columnText(offset);
    const version = rows.columnInt(offset + 1);
    const content_hash = rows.columnText(offset + 2);
    const reference = PayloadSchemaRef.make(schema_id, version, content_hash) catch
        return rows.db.fail(Db.Error.storageText("invalid persisted payload schema reference"));
    var owned = reference;
    owned.schema_id = try gpa.dupe(u8, schema_id);
    return owned;
}

// PORT STATUS
// source: lib/lns_store/payload_refs.ml (+ .mli)
// todos: 0    confidence: high
// note: `of_row` takes an allocator for the schema ID and returns
//       `error.Db` (OCaml `Storage.Db.fail`)
