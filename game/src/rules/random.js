// Repeatable random numbers. A workflow task may run twice (it runs at least
// once), and both runs of a battle round must throw the same dice, so the
// generator is seeded with a text that names the round.

// 32-bit FNV-1a: spreads similar texts over the seeds.
function hash(text) {
    let value = 0x811c9dc5;
    for (let i = 0; i < text.length; i += 1) {
        value ^= text.charCodeAt(i);
        value = Math.imul(value, 0x01000193);
    }
    return value >>> 0;
}

/** A function that returns numbers in [0, 1), always the same for one seed (mulberry32). */
export function randomFrom(seed) {
    let state = hash(String(seed));
    return () => {
        state = (state + 0x6d2b79f5) | 0;
        let t = Math.imul(state ^ (state >>> 15), 1 | state);
        t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
        return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
}

/** An integer from `min` to `max`, both included. */
export const between = (random, min, max) => min + Math.floor(random() * (max - min + 1));
