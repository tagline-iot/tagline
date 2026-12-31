import assert from "node:assert/strict";
import { test } from "bun:test";
import { gateProblem, gatesOf, phaseOf } from "../src/rules/rounds.js";

test("the phases of a round", () => {
    assert.equal(phaseOf({}, 5), "running");
    assert.equal(phaseOf({ opensAt: 6 }, 5), "early");
    assert.equal(phaseOf({ opensAt: 5 }, 5), "running");
    assert.equal(phaseOf({ opensAt: 1, endedAt: 4 }, 5), "over");
    assert.equal(phaseOf({ opensAt: 9, preparing: true }, 5), "preparing");
});

test("a gate stands on a colony and has so many levels", () => {
    const universe = { gateLevels: 10 };
    assert.match(gateProblem({ home: true }, 1, universe), /colony/);
    assert.equal(gateProblem({ home: false }, 10, universe), null);
    assert.match(gateProblem({ home: false }, 11, universe), /every level/);
});

test("the furthest gate comes first", () => {
    const gates = { "1-2-3": { level: 2 }, "1-1-1": { level: 4 } };
    assert.deepEqual(
        gatesOf({ gates }).map(({ planetId }) => planetId),
        ["1-1-1", "1-2-3"],
    );
});
