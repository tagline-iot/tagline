// A linear pipeline of three functions: start -> price -> finish. Each step
// receives the previous step's output as its event and hands its own output
// to the next with publish("function:<next>"), inside a transaction that
// also records the run's progress in the pipeline_runs collection, so the
// hand-off is queued if and only if the progress commits.
//
// This is the HTTP entry: POST /fn/<tenant>/pipeline-start
//   {"orderId": "o-1", "items": [{"sku": "a", "qty": 2, "price": 5}]}
// answers 202 {runId}; GET /api/data/<tenant>/pipeline_runs/<runId> shows
// the run: status validated -> priced -> done. A step is retried with
// backoff; one that fails every attempt leaves the run at the status before
// it, and its event dead in the outbox.
import { transaction } from "tagline:data";

function invalid(event) {
    if (typeof event?.orderId !== "string" || event.orderId === "")
        return "orderId must be a non-empty string";
    if (!Array.isArray(event.items) || event.items.length === 0)
        return "items must be a non-empty array";
    for (const item of event.items) {
        if (typeof item?.sku !== "string" || !(item.qty > 0) || !(item.price >= 0))
            return "each item needs sku, qty > 0 and price >= 0";
    }
    return null;
}

export function handler(event, context) {
    const problem = invalid(event);
    if (problem) return { statusCode: 400, body: { error: problem } };
    // The invocation id names the run: unique, and the same on a retry.
    const runId = context.invocationId;
    const order = { orderId: event.orderId, items: event.items };
    transaction((tx) => {
        tx.db.set("pipeline_runs", runId, { status: "validated", order, startedAtMs: Date.now() });
        tx.publish("function:pipeline-price", "pipeline.validated", { runId, order });
    });
    return { statusCode: 202, body: { runId } };
}
