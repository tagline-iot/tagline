// State "price": gets the items (inputPath $.items) and returns the
// pricing, which the definition puts at $.pricing. Pure: running it twice
// gives the same result.
const taxRate = 0.2;

export function handler(items) {
    const subtotal = items.reduce((sum, item) => sum + item.qty * item.price, 0);
    const tax = Math.round(subtotal * taxRate * 100) / 100;
    return { subtotal, tax, total: subtotal + tax };
}
