// Document trigger: runs after every create/update/delete in "orders".
// event = {collection, id, op, seq, version, data, committedAtMs}
// Writes an audit entry and pushes a live event to the "orders" stream.
import { db } from "tagline:data";
import { publish } from "tagline:events";

export async function handler(event, context) {
    // The audit id is derived from the change sequence, so a retry rewrites
    // the same document instead of adding a duplicate.
    await db.set("audit", `${event.collection}-${event.seq}`, {
        order: event.id,
        op: event.op,
        version: event.version,
        status: event.data?.status ?? null,
        at: event.committedAtMs,
    });
    await publish("stream:orders", "order", {
        id: event.id,
        op: event.op,
        qty: event.data?.qty ?? 0,
    });
    return { audited: event.seq, trigger: context.trigger };
}
