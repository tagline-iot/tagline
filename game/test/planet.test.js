// A planet through time: queues, payment and the property everything else
// relies on, that it does not matter how often or how late it is advanced.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { advance, dueAt, startNext } from "../src/rules/planet.js";

const universe = { economySpeed: 1, researchSpeed: 1, fleetSpeed: 1 };
const HOUR = 3_600_000;

const colony = (over = {}) => ({
    position: 5,
    temperature: 60,
    buildings: { metal_mine: 5, crystal_mine: 4, solar_plant: 8 },
    units: {},
    resources: { metal: 5000, crystal: 5000, deuterium: 500 },
    updatedAt: 0,
    queue: [],
    yard: [],
    ...over,
});

const waiting = (building, level) => ({
    id: `${building}-${level}`,
    building,
    level,
    startedAt: null,
    finishesAt: null,
});

const busy = () =>
    startNext(
        colony({
            queue: [
                waiting("metal_mine", 6),
                waiting("robot_factory", 1),
                waiting("solar_plant", 9),
            ],
            yard: [
                {
                    id: "a",
                    unit: "light_fighter",
                    count: 4,
                    delivered: 0,
                    unitMs: 600_000,
                    startedAt: 0,
                },
                {
                    id: "b",
                    unit: "small_cargo",
                    count: 2,
                    delivered: 0,
                    unitMs: 900_000,
                    startedAt: null,
                },
            ],
        }),
        universe,
        0,
    );

test("the queue pays for a building when it starts", () => {
    const planet = busy();
    assert.equal(planet.queue[0].startedAt, 0);
    assert.ok(planet.queue[0].finishesAt > 0);
    assert.equal(planet.queue[1].finishesAt, null);
    assert.equal(planet.resources.metal, 5000 - 455);
});

test("finished buildings are raised in order, and the next starts when the last ended", () => {
    const start = busy();
    const first = start.queue[0].finishesAt;
    const { planet, events } = advance(start, {}, universe, first);
    assert.equal(planet.buildings.metal_mine, 6);
    assert.equal(planet.queue[0].building, "robot_factory");
    assert.equal(planet.queue[0].startedAt, first);
    assert.deepEqual(
        events.filter(({ kind }) => kind === "building"),
        [{ kind: "building", building: "metal_mine", level: 6, at: first }],
    );
    const later = advance(start, {}, universe, 100 * HOUR).planet;
    assert.deepEqual(later.queue, []);
    assert.equal(later.buildings.solar_plant, 9);
});

test("late, early and repeated steps end in the same planet", () => {
    const end = 7 * HOUR;
    const once = advance(busy(), {}, universe, end).planet;
    let often = busy();
    let events = [];
    for (let now = 0; now <= end; now += 420_000) {
        const step = advance(often, {}, universe, now);
        // Stored as JSON between steps.
        often = JSON.parse(JSON.stringify(step.planet));
        events = events.concat(step.events);
    }
    often = advance(often, {}, universe, end).planet;
    for (const name of ["metal", "crystal", "deuterium"]) {
        assert.ok(Math.abs(once.resources[name] - often.resources[name]) < 1e-3, name);
        once.resources[name] = often.resources[name] = 0;
    }
    assert.deepEqual(often, once);
    assert.equal(events.length, 5);
    assert.deepEqual(advance(once, {}, universe, end), { planet: once, events: [] });
});

test("the shipyard delivers units one by one, order after order", () => {
    const at = (now) => advance(busy(), {}, universe, now).planet;
    assert.deepEqual(at(1_250_000).units, { light_fighter: 2 });
    assert.equal(at(1_250_000).yard[0].delivered, 2);
    assert.deepEqual(at(2_400_000).units, { light_fighter: 4 });
    assert.deepEqual(at(2_400_000 + 900_000).units, { light_fighter: 4, small_cargo: 1 });
    assert.deepEqual(at(2_400_000 + 1_800_000).yard, []);
});

test("a building the planet cannot pay for leaves the queue with its later levels", () => {
    const events = [];
    const planet = startNext(
        colony({
            resources: { metal: 500, crystal: 500, deuterium: 0 },
            queue: [
                waiting("robot_factory", 1),
                waiting("robot_factory", 2),
                waiting("solar_plant", 1),
            ],
        }),
        universe,
        1000,
        events,
    );
    assert.deepEqual(events, [
        { kind: "unaffordable", building: "robot_factory", level: 1, at: 1000 },
    ]);
    assert.equal(planet.queue.length, 1);
    assert.equal(planet.queue[0].building, "solar_plant");
    assert.equal(planet.queue[0].startedAt, 1000);
});

test("dueAt is the next deadline, or 0", () => {
    assert.equal(dueAt(colony()), 0);
    assert.equal(dueAt(busy()), Math.min(busy().queue[0].finishesAt, 2_400_000));
});
