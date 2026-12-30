// The map: every place has a point of its own.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { centre, ORBIT, placeAt, RADIUS, STEP, systemAt } from "../src/rules/chart.js";
import { SYSTEMS } from "../src/rules/fleet.js";

const far = (a, b) => Math.hypot(a.x - b.x, a.y - b.y);
const stars = Array.from({ length: SYSTEMS }, (_, index) =>
    systemAt({ galaxy: 2, system: index + 1 }),
);

test("systems keep their distance, stay in their galaxy and follow each other", () => {
    for (let a = 0; a < stars.length; a += 1) {
        assert.ok(far(stars[a], centre(2)) + ORBIT < RADIUS);
        if (a > 0) assert.ok(far(stars[a], stars[a - 1]) < 1.3 * STEP, `${a}`);
        for (let b = 0; b < a; b += 1)
            assert.ok(far(stars[a], stars[b]) > 2 * ORBIT, `${a + 1} and ${b + 1}`);
    }
});

test("planets of a system do not cover each other", () => {
    const planets = Array.from({ length: 15 }, (_, index) =>
        placeAt({ galaxy: 1, system: 7, position: index + 1 }),
    );
    for (const a of planets)
        for (const b of planets) assert.ok(a === b || far(a, b) > 5, JSON.stringify([a, b]));
});
