// Loyalty: it falls by battles, never by one alone, and comes back with time.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { HOUR_MS } from "../src/rules/economy.js";
import { loyaltyAt, shaken, winsNeeded } from "../src/rules/loyalty.js";
import { randomFrom } from "../src/rules/random.js";

const universe = { fleetSpeed: 1 };

test("a planet nobody has shaken, and any homeworld, is loyal", () => {
    assert.equal(loyaltyAt({}, universe, 5), 100);
    assert.equal(loyaltyAt({ home: true, loyalty: { value: 3, at: 0 } }, universe, 5), 100);
});

test("loyalty comes back by 2 an hour at the fleets' speed, up to 100", () => {
    const planet = { loyalty: { value: 40, at: 1000 } };
    assert.equal(loyaltyAt(planet, universe, 1000), 40);
    assert.equal(loyaltyAt(planet, universe, 0), 40);
    assert.equal(loyaltyAt(planet, universe, 1000 + 10 * HOUR_MS), 60);
    assert.equal(loyaltyAt(planet, { fleetSpeed: 10 }, 1000 + HOUR_MS), 60);
    assert.equal(loyaltyAt(planet, universe, 1000 + 1000 * HOUR_MS), 100);
});

test("a battle costs 20 to 30, so a loyal planet takes at least four", () => {
    for (let seed = 0; seed < 200; seed += 1) {
        const { from, to } = shaken(100, randomFrom(seed));
        assert.equal(from, 100);
        assert.ok(to >= 70 && to <= 80, String(to));
        assert.deepEqual(shaken(100, randomFrom(seed)), { from, to });
    }
    assert.deepEqual(shaken(19.9, randomFrom("x")), { from: 19, to: 0 });
});

test("the fewest wins that are missing", () => {
    assert.deepEqual([100, 72, 60.9, 30, 1, 0].map(winsNeeded), [4, 3, 2, 1, 1, 1]);
});
