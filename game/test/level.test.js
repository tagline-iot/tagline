// Levels of commanders, without a server.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { levelOf, levelTraits, MAX_LEVEL, neededFor } from "../src/rules/level.js";
import { TRAITS } from "../src/rules/people.js";

test("each level takes twice as much as the one before", () => {
    assert.deepEqual([1, 2, 3, 4].map(neededFor), [0, 10_000, 30_000, 70_000]);
    for (let level = 2; level <= MAX_LEVEL; level += 1) {
        assert.equal(levelOf(neededFor(level)), level);
        assert.equal(levelOf(neededFor(level) - 1), level - 1);
    }
    assert.equal(levelOf(undefined), 1);
    assert.equal(levelOf(Number.MAX_SAFE_INTEGER), MAX_LEVEL);
});

test("the first level gives nothing, and mines never gain", () => {
    assert.ok(Object.values(levelTraits(1)).every((amount) => amount === 0));
    assert.equal(levelTraits(6).building, 10);
    assert.equal(levelTraits(6).attack, 5);
    for (const name of Object.keys(levelTraits(2))) assert.ok(TRAITS[name], name);
    for (const name of ["metal", "crystal", "deuterium", "energy"])
        assert.ok(!(name in levelTraits(9)), name);
});
