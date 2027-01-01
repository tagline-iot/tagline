// Espionage: armed units and technology against probes.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { insight, probesLost, shotDown, spyLevel } from "../src/rules/espionage.js";
import { randomFrom } from "../src/rules/random.js";

test("only armed units shoot, and a level doubles or halves what they hit", () => {
    assert.equal(shotDown({}), 0);
    assert.equal(shotDown({ espionage_probe: 500, small_cargo: 500 }, 9), 0);
    assert.equal(shotDown({ rocket_launcher: 60, light_fighter: 40, small_cargo: 9 }), 0.25);
    assert.equal(shotDown({ rocket_launcher: 100 }, 1), 0.5);
    assert.equal(shotDown({ rocket_launcher: 100 }, -2), 0.0625);
    assert.equal(shotDown({ rocket_launcher: 100_000 }, 5), 0.9);
});

test("the share is lost, and its fraction is up to the dice", () => {
    let lost = 0;
    for (let seed = 0; seed < 1000; seed += 1) {
        assert.equal(probesLost(10, 0.9, randomFrom(seed)), 9);
        assert.equal(probesLost(5, 0, randomFrom(seed)), 0);
        const some = probesLost(5, 0.5, randomFrom(seed));
        assert.ok(some === 2 || some === 3, String(some));
        lost += probesLost(1, 0.25, randomFrom(seed));
    }
    assert.ok(lost > 200 && lost < 300, String(lost));
});

test("what is seen depends on the probes that are left and on both levels", () => {
    assert.deepEqual(insight(1, 0), { units: false, buildings: false, research: false });
    assert.deepEqual(insight(5, 3), { units: true, buildings: false, research: false });
    assert.deepEqual(insight(1, -5), { units: true, buildings: true, research: true });
    assert.equal(spyLevel({ research: { espionage_technology: 3 }, traits: { spying: 1 } }), 4);
    assert.equal(spyLevel(null), 0);
});
