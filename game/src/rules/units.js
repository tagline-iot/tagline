// Ships and defenses as { <unit>: count }.
import { present } from "./combat.js";

/** Adds units to units. */
export function join(...groups) {
    const sum = {};
    for (const units of groups)
        for (const [id, count] of Object.entries(units ?? {})) sum[id] = (sum[id] ?? 0) + count;
    return present(sum);
}

/** Takes units from units. */
export function without(units, taken) {
    const left = { ...units };
    for (const [id, count] of Object.entries(taken)) left[id] = (left[id] ?? 0) - count;
    return present(left);
}
