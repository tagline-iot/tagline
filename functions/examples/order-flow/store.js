// State "store", the last: saves the order with its pricing and status
// (confirmed or review) under its id. Setting the same document again is
// harmless, so a repeated delivery is too. Its result ends the run.
import { db } from "tagline:data";

export async function handler(order, context) {
    const { orderId, items, pricing, status, problem = null } = order;
    await db.set("order_flow_orders", orderId, {
        items,
        ...pricing,
        status,
        problem,
        runId: context.workflow.runId,
    });
    return { orderId, status, total: pricing.total };
}
