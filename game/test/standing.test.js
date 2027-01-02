// What standing orders may be, and what they wait for.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { lacking, mayLaunchAt, orderProblem } from "../src/rules/standing.js";

const none = { metal: 0, crystal: 0, deuterium: 0 };
const order = {
    from: "1-5-8",
    to: "1:6:8",
    type: "transport",
    units: { small_cargo: 2 },
    cargo: { ...none, metal: 8000 },
    keep: { ...none, metal: 1000 },
    percent: 100,
    every: 0,
};
const player = { research: {} };

test("an order has to make sense", () => {
    const problem = (more) => orderProblem({ ...order, ...more }, player);
    assert.equal(problem(), null);
    assert.match(problem({ type: "colonize" }), /cannot be repeated/);
    assert.match(problem({ type: "toString" }), /cannot be repeated/);
    assert.match(problem({ to: "nowhere" }), /target/);
    assert.match(problem({ to: "1-5-8" }), /itself/);
    assert.match(problem({ units: {} }), /at least one/);
    assert.match(problem({ units: { small_cargo: 1.5 } }), /whole/);
    assert.match(problem({ units: { small_cargo: 1 } }), /does not fit/);
    assert.match(problem({ units: { small_cargo: 2, colony_ship: 1 } }), /cannot be sent/);
    assert.match(problem({ keep: { ...none, metal: -1 } }), /whole/);
    assert.match(problem({ cargo: none }), /what to transport/);
    assert.match(problem({ type: "attack" }), /carry cargo/);
    assert.equal(problem({ type: "attack", cargo: none }), null);
    assert.match(problem({ type: "spy", cargo: none }), /probes/);
    assert.match(problem({ type: "recycle", cargo: none }), /recyclers/);
    assert.match(problem({ percent: 55 }), /speed/);
    assert.match(problem({ every: NaN }), /pause/);
});

test("it waits for its ships, its cargo with the fuel, and what has to stay", () => {
    const planet = {
        ...{ galaxy: 1, system: 5, position: 8 },
        units: { small_cargo: 2 },
        resources: { metal: 9000, crystal: 0, deuterium: 5000 },
    };
    const lacks = (more) => lacking(order, { ...planet, ...more }, player);
    assert.equal(lacks(), null);
    assert.equal(lacks({ units: { small_cargo: 1 } }), "Waits until the planet has 2 Small cargo.");
    assert.equal(
        lacks({ resources: { ...planet.resources, metal: 8999 } }),
        "Waits until the planet has 9,000 metal.",
    );
    assert.match(lacks({ resources: { ...planet.resources, deuterium: 0 } }), /\d deuterium/);
    assert.match(lacks({ battle: "x" }), /battle/);
});

test("the pause counts from the last launch", () => {
    assert.equal(mayLaunchAt({ lastAt: 0, every: 5 }), 0);
    assert.equal(mayLaunchAt({ lastAt: 1000, every: 5 }), 301_000);
});
