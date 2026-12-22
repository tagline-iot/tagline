// Step 2 of the pipeline (see start.js): event = {runId, order} from start.
// Prices the order and hands {runId, order, pricing} to pipeline-finish.
import { db, transaction } from "tagline:data";

const taxRate = 0.2;

export async function handler(event) {
    const run = await db.get("pipeline_runs", event.runId);
    // A hand-off delivered twice (at least once) finds the run moved on.
    if (!run || run.data.status !== "validated") return { skipped: event.runId };
    const subtotal = event.order.items.reduce((sum, item) => sum + item.qty * item.price, 0);
    const pricing = { subtotal, tax: Math.round(subtotal * taxRate * 100) / 100 };
    pricing.total = subtotal + pricing.tax;
    transaction((tx) => {
        // The version read above: a concurrent change fails the transaction,
        // and the step is retried.
        tx.db.update("pipeline_runs", event.runId, { status: "priced", pricing }, run.version);
        tx.publish("function:pipeline-finish", "pipeline.priced", {
            runId: event.runId,
            order: event.order,
            pricing,
        });
    });
    return pricing;
}
