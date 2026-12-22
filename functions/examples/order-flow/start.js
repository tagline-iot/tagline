// The pipeline of ../pipeline/ as a workflow (ADR-0016): the order of the
// steps, the retry of a busy warehouse, the fallbacks and the branch for
// large orders are declared in order-flow.json; each step is a function
// that only does its own work. Compare ../pipeline/, where each function
// publishes to the next and records the run's progress itself.
//
// This is the HTTP entry: POST /fn/<tenant>/order-flow-start
//   {"orderId": "o-1", "items": [{"sku": "a", "qty": 2, "price": 5}]}
// answers 202 {runId}. The run is "order-<orderId>", so posting the same
// order again starts nothing new. Follow it with
//   tagline-fn workflow run <tenant> order-flow order-o-1
// or GET /api/workflows/<tenant>/order-flow/runs/order-o-1.
import { start } from "tagline:workflow";

export function handler(event) {
    if (typeof event?.orderId !== "string" || !/^[A-Za-z0-9_.-]{1,58}$/.test(event.orderId)) {
        return {
            statusCode: 400,
            body: { error: "orderId must be 1-58 letters, digits, '-', '_' or '.'" },
        };
    }
    // Validation is the workflow's first state, so a refused order is a run
    // that failed, with the reason in its history.
    const runId = start(
        "order-flow",
        { orderId: event.orderId, items: event.items },
        { runId: `order-${event.orderId}` },
    );
    return { statusCode: 202, body: { runId } };
}
