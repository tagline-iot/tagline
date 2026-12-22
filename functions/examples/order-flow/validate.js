// State "validate": refuses a malformed order with the error code
// invalid-order, which the definition catches and sends to "rejected".
// Its result is discarded (resultPath null): the order passes on as it was.
export function handler(order) {
    const problem = invalid(order);
    if (problem) throw Object.assign(new Error(problem), { code: "invalid-order" });
    return true;
}

function invalid(order) {
    if (!Array.isArray(order.items) || order.items.length === 0)
        return "items must be a non-empty array";
    for (const item of order.items) {
        if (typeof item?.sku !== "string" || !(item.qty > 0) || !(item.price >= 0))
            return "each item needs sku, qty > 0 and price >= 0";
    }
    return null;
}
