// State "reserve": reserves the items. Two simulated warehouse answers show
// the definition's rules:
// - sku "flaky": the warehouse is busy on the first attempt (code busy);
//   the retry rule runs the state again after 200 ms;
// - sku "none": nothing in stock (code out-of-stock); the catch rule sends
//   the order to review with the error at $.problem.
//
// A task runs at least once, so the write is keyed by the run: a second
// delivery sets the same document again.
import { db } from "tagline:data";

export async function handler(order, context) {
    const { runId, attempt } = context.workflow;
    if (order.items.some((item) => item.sku === "none")) {
        throw Object.assign(new Error(`no stock for order ${order.orderId}`), {
            code: "out-of-stock",
        });
    }
    if (attempt === 1 && order.items.some((item) => item.sku === "flaky")) {
        throw Object.assign(new Error("the warehouse is busy"), { code: "busy" });
    }
    await db.set("order_flow_reservations", runId, { orderId: order.orderId, items: order.items });
    return { reservationId: runId, attempt };
}
