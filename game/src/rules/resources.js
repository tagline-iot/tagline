// Amounts of the three resources: {metal, crystal, deuterium}.
export const RESOURCES = ["metal", "crystal", "deuterium"];

const each = (make) => Object.fromEntries(RESOURCES.map((name) => [name, make(name)]));

export const resources = (metal = 0, crystal = 0, deuterium = 0) => ({ metal, crystal, deuterium });
export const add = (a, b) => each((name) => (a[name] ?? 0) + (b[name] ?? 0));
export const subtract = (a, b) => each((name) => (a[name] ?? 0) - (b[name] ?? 0));
export const scale = (a, factor) => each((name) => Math.floor((a[name] ?? 0) * factor));
export const whole = (a) => each((name) => Math.floor(a[name] ?? 0));
export const total = (a) => RESOURCES.reduce((sum, name) => sum + (a[name] ?? 0), 0);
export const covers = (have, cost) =>
    RESOURCES.every((name) => (have[name] ?? 0) >= (cost[name] ?? 0));

/**
 * What a hold of `capacity` takes from `available`: an even share of each
 * resource, then the space left over goes to those that have more.
 */
export function fill(available, capacity) {
    if (total(available) <= capacity) return whole(available);
    const taken = resources();
    let left = Math.max(0, Math.floor(capacity));
    let open = RESOURCES.filter((name) => available[name] >= 1);
    while (left > 0 && open.length > 0) {
        const share = Math.max(1, Math.floor(left / open.length));
        for (const name of open) {
            const amount = Math.min(share, left, Math.floor(available[name]) - taken[name]);
            taken[name] += amount;
            left -= amount;
        }
        open = open.filter((name) => Math.floor(available[name]) > taken[name]);
    }
    return taken;
}
