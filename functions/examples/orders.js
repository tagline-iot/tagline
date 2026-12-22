// HTTP lambda: POST /fn/<tenant>/orders creates an order document.
// The document write fires order-audit.js (document trigger).
import { db } from "tagline:data";
import { log } from "tagline:log";

export async function handler(event, context) {
    if (typeof event.item !== "string" || typeof event.qty !== "number") {
        return { statusCode: 400, body: { error: "expected {item: string, qty: number}" } };
    }
    const id = event.id ?? `o-${Date.now()}`;
    const created = await db.create("orders", id, {
        item: event.item,
        qty: event.qty,
        status: "new",
    });
    log.info(`order ${id} created by ${context.invocationId}`);
    return { statusCode: 201, body: { id, version: created.version } };
}
