// Step 3 of the pipeline (see start.js): event = {runId, order, pricing}.
// Stores the order and marks the run done, in one transaction.
import { db, transaction } from "tagline:data";

export async function handler(event) {
    const run = await db.get("pipeline_runs", event.runId);
    if (!run || run.data.status !== "priced") return { skipped: event.runId };
    transaction((tx) => {
        tx.db.set("orders", event.order.orderId, {
            items: event.order.items,
            ...event.pricing,
            runId: event.runId,
        });
        tx.db.update(
            "pipeline_runs",
            event.runId,
            { status: "done", finishedAtMs: Date.now() },
            run.version,
        );
    });
    return { done: event.runId };
}
