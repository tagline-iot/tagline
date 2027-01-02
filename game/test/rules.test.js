// The rules against values from OGameX's own unit tests
// (tests/Unit/ResourceProductionTest, CoordinateDistanceCalculatorTest,
// ObjectPropertiesTest) and hand-worked ones.
import { isGood, yields } from "../src/rules/economy.js";
import assert from "node:assert/strict";
import { test } from "bun:test";
import { buildingTime, costOf, missing, researchTime, unitTime } from "../src/rules/build.js";
import {
    countUnits,
    debrisOf,
    fighter,
    fightRound,
    isOver,
    repaired,
    side,
    winner,
} from "../src/rules/combat.js";
import { accrue, HOUR_MS, production, storageCapacity } from "../src/rules/economy.js";
import {
    capacityOf,
    distance,
    flightTime,
    fuelFor,
    parseCoordinate,
    shipSpeed,
    SYSTEMS,
} from "../src/rules/fleet.js";
import { levelForMore, noRoom, planetLimit, survey } from "../src/rules/galaxy.js";
import { BUILDINGS, DEFENSES, objectOf, OBJECTS, RESEARCH, SHIPS } from "../src/rules/objects.js";
import { randomFrom } from "../src/rules/random.js";
import { fill, total } from "../src/rules/resources.js";
import { score } from "../src/rules/score.js";

const mines = { metal_mine: 20, crystal_mine: 20, deuterium_synthesizer: 20 };
const planet = (over = {}) => ({
    position: 5,
    temperature: 67,
    buildings: {},
    resources: { metal: 0, crystal: 0, deuterium: 0 },
    ...over,
});

test("the tables hold together", () => {
    assert.equal(BUILDINGS.length + RESEARCH.length + SHIPS.length + DEFENSES.length, 48);
    for (const object of Object.values(OBJECTS)) {
        for (const id of [...Object.keys(object.requires), ...Object.keys(object.rapidfire ?? {})])
            assert.ok(objectOf(id), id);
    }
    assert.equal(objectOf("constructor"), undefined);
});

test("costs grow by the factor of each level", () => {
    assert.deepEqual(costOf("metal_mine", 1), { metal: 60, crystal: 15, deuterium: 0 });
    assert.deepEqual(costOf("metal_mine", 3), { metal: 135, crystal: 33, deuterium: 0 });
    assert.deepEqual(costOf("astrophysics", 2), { metal: 7000, crystal: 14000, deuterium: 7000 });
    assert.deepEqual(costOf("cruiser"), { metal: 20000, crystal: 7000, deuterium: 2000 });
});

test("production matches OGameX: orbit and plasma bonuses at speed 8", () => {
    const research = { plasma_technology: 12 };
    const buildings = { ...mines, solar_plant: 50 };
    const at = (position) =>
        production(planet({ position, buildings }), research, { economySpeed: 8 }).perHour;
    assert.deepEqual(at(8), { metal: 49149, crystal: 23353, deuterium: 14010 });
    assert.deepEqual(at(1), { metal: 36407, crystal: 32694, deuterium: 14010 });
});

test("without energy only the basic income is left; level 1 mines at speed 1", () => {
    assert.deepEqual(production(planet({ buildings: mines }), {}, { economySpeed: 8 }).perHour, {
        metal: 240,
        crystal: 120,
        deuterium: 0,
    });
    const buildings = {
        metal_mine: 1,
        crystal_mine: 1,
        deuterium_synthesizer: 1,
        solar_plant: 3,
    };
    assert.deepEqual(production(planet({ buildings })).perHour, {
        metal: 63,
        crystal: 37,
        deuterium: 14,
    });
});

test("a fusion plant needs deuterium, from the store or from production", () => {
    const energy = (synthesizer, deuterium, solarPlant = 0) =>
        production(
            planet({
                buildings: {
                    deuterium_synthesizer: synthesizer,
                    fusion_plant: 20,
                    solar_plant: solarPlant,
                },
                resources: { metal: 0, crystal: 0, deuterium },
            }),
        ).energy.produced;
    assert.equal(energy(20, 1000), 1591);
    assert.equal(energy(0, 500), 1591);
    assert.equal(energy(30, 0, 30), 10_469 + 1591);
    // Synthesizers that make less than the plant burns cannot run it.
    assert.equal(energy(10, 0), 0);
});

test("storage caps production and keeps what is above", () => {
    assert.deepEqual([0, 1, 2, 5].map(storageCapacity), [10000, 20000, 40000, 255000]);
    const perHour = { metal: 100, crystal: 100, deuterium: -50 };
    const stored = planet({ resources: { metal: 9950, crystal: 12000, deuterium: 20 } });
    assert.deepEqual(accrue(stored, perHour, HOUR_MS), {
        metal: 10000,
        crystal: 12000,
        deuterium: 0,
    });
});

test("building in two steps gives the same resources as in one", () => {
    const perHour = { metal: 1234, crystal: 77, deuterium: 5 };
    const start = planet();
    const half = { ...start, resources: accrue(start, perHour, 1_700_000) };
    const once = accrue(start, perHour, 3_000_000);
    const twice = accrue(half, perHour, 1_300_000);
    for (const name of Object.keys(once)) assert.ok(Math.abs(once[name] - twice[name]) < 1e-6);
});

test("times shrink with robots, nanites, shipyard, laboratory and speed", () => {
    assert.equal(buildingTime("metal_mine", 1), 30_000);
    assert.equal(buildingTime("nano_factory", 1), 2_160_000_000);
    assert.equal(buildingTime("nano_factory", 1, { robot_factory: 9 }), 216_000_000);
    assert.equal(buildingTime("metal_mine", 1, {}, { economySpeed: 1e9 }), 1000);
    assert.equal(unitTime("light_fighter", { shipyard: 1 }), 2_880_000);
    assert.equal(researchTime("energy_technology", 1, 1), 1_440_000);
});

test("prerequisites name what is missing", () => {
    assert.deepEqual(missing("shipyard", { robot_factory: 1 }), [
        { id: "robot_factory", level: 2, have: 1 },
    ]);
    assert.deepEqual(missing("small_cargo", { shipyard: 2 }, { combustion_drive: 2 }), []);
});

test("distances go round the galaxy", () => {
    const at = (galaxy, system, position) => ({ galaxy, system, position });
    assert.equal(distance(at(1, 490, 5), at(1, 5, 5)), 2700 + 95 * 14);
    assert.equal(distance(at(1, 100, 5), at(1, 103, 5)), 2985);
    assert.equal(distance(at(1, 1, 4), at(1, 1, 9)), 1025);
    assert.equal(distance(at(1, 1, 4), at(3, 1, 4)), 20_000);
    assert.equal(distance(at(1, 1, 4), at(1, 1, 4)), 5);
});

test("coordinates parse only inside the universe", () => {
    assert.deepEqual(parseCoordinate("1-42-8"), { galaxy: 1, system: 42, position: 8 });
    for (const bad of ["", "1-42", "0-1-1", `1-${SYSTEMS + 1}-1`, "1-1-16", "1-1-1x", null])
        assert.equal(parseCoordinate(bad), null, String(bad));
});

test("ships use the best engine the research allows", () => {
    assert.equal(shipSpeed("small_cargo", { combustion_drive: 6 }), 8000);
    assert.equal(shipSpeed("small_cargo", { combustion_drive: 6, impulse_drive: 5 }), 20000);
    assert.equal(shipSpeed("bomber", { impulse_drive: 6 }), 8800);
    assert.equal(shipSpeed("bomber", { impulse_drive: 6, hyperspace_drive: 8 }), 17000);
    assert.equal(capacityOf("large_cargo", { hyperspace_technology: 2 }), 27500);
});

test("flights: time from the slowest ship, fuel not from the universe's speed", () => {
    const from = { galaxy: 1, system: 1, position: 4 };
    const to = { galaxy: 1, system: 1, position: 9 };
    const units = { small_cargo: 2, light_fighter: 5 };
    // 3500 * sqrt(1025 * 10 / 5000) + 10, the cargo ships being slowest.
    assert.equal(flightTime(from, to, units, {}), 5_021_000);
    assert.equal(flightTime(from, to, units, {}, 50), 10_032_000);
    assert.equal(flightTime(from, to, units, {}, 100, { fleetSpeed: 1e9 }), 1000);
    assert.ok(fuelFor(from, to, units, {}) > fuelFor(from, to, units, {}, 50));
    assert.ok(fuelFor(from, to, units, {}) > 0);
});

test("a hold takes an even share, then what still fits", () => {
    const loot = { metal: 1000, crystal: 100, deuterium: 5000 };
    assert.deepEqual(fill(loot, 9999), loot);
    const taken = fill(loot, 900);
    assert.equal(total(taken), 900);
    assert.deepEqual(taken, { metal: 400, crystal: 100, deuterium: 400 });
    assert.deepEqual(fill(loot, 0), { metal: 0, crystal: 0, deuterium: 0 });
    assert.equal(total(fill({ metal: 10, crystal: 10, deuterium: 10 }, 5)), 5);
});

test("research strengthens a unit by a tenth a level", () => {
    assert.deepEqual(fighter("light_fighter"), { hull: 400, shield: 10, attack: 50 });
    const research = { armor_technology: 5, shielding_technology: 10, weapon_technology: 1 };
    assert.deepEqual(fighter("light_fighter", research), { hull: 600, shield: 20, attack: 55 });
});

function fight(attacker, defender, seed) {
    let state = { round: 0, attacker: side(attacker), defender: side(defender) };
    const rounds = [];
    while (!isOver(state)) {
        // Between rounds the state goes through JSON, as in the workflow.
        const next = fightRound(
            JSON.parse(JSON.stringify(state)),
            randomFrom(`${seed}:${rounds.length}`),
        );
        state = next.state;
        rounds.push(next.report);
    }
    return { state, rounds };
}

test("battles: the same seed fights the same battle", () => {
    const run = (seed) => fight({ cruiser: 20 }, { light_fighter: 100, rocket_launcher: 40 }, seed);
    assert.deepEqual(run("a"), run("a"));
    assert.notDeepEqual(run("a").rounds, run("b").rounds);
});

test("battles: outcomes, losses and the round limit", () => {
    const strong = fight({ battle_ship: 50 }, { rocket_launcher: 50 }, "strong");
    assert.equal(winner(strong.state), "attacker");
    assert.equal(strong.state.attacker.units.battle_ship, 50);
    const hopeless = fight({ light_fighter: 1 }, { plasma_turret: 10 }, "hopeless");
    assert.equal(winner(hopeless.state), "defender");
    // A fighter's 50 cannot scratch a large dome's 10000 shield, nor the dome's 1 a fleet.
    const stalemate = fight({ light_fighter: 10 }, { large_shield_dome: 1 }, "stalemate");
    assert.equal(winner(stalemate.state), "draw");
    assert.equal(stalemate.rounds.length, 6);
});

test("battles: rapid fire makes cruisers hit fighters about six times", () => {
    const { rounds } = fight({ cruiser: 200 }, { light_fighter: 5000 }, "rapid");
    const shots = rounds[0].attacker.hits / 200;
    assert.ok(shots > 5 && shots < 7, `${shots} shots each`);
});

test("battles: debris is 30 % of ships, and about 70 % of defenses return", () => {
    assert.deepEqual(debrisOf({ cruiser: 10, rocket_launcher: 100 }, { light_fighter: 1 }), {
        metal: 60_900,
        crystal: 21_300,
        deuterium: 0,
    });
    const back = repaired({ rocket_launcher: 1000, cruiser: 5 }, randomFrom("repair"));
    assert.deepEqual(Object.keys(back), ["rocket_launcher"]);
    assert.ok(back.rocket_launcher > 650 && back.rocket_launcher < 750);
});

test("survey, colonies and points", () => {
    const { fields, temperature } = survey(8, randomFrom("x"));
    assert.ok(fields >= 156 && fields <= 252 && temperature >= 30 && temperature <= 70);
    assert.equal(survey(8, randomFrom("x"), { home: true }).fields, 163);
    assert.deepEqual(
        [0, 1, 2, 3, 5].map((n) => planetLimit({ astrophysics: n })),
        [1, 2, 2, 3, 4],
    );
    assert.deepEqual(
        [0, 1, 2, 3, 4, 5].map((n) => levelForMore({ astrophysics: n })),
        [1, 3, 3, 5, 5, 7],
    );
    const full = { planets: ["1-1-1", "1-1-2", "1-1-3"], research: { astrophysics: 4 } };
    assert.match(noRoom(full), /3 of 3 planets: research astrophysics 5 /);
    assert.equal(noRoom({ ...full, research: { astrophysics: 5 } }), null);
    const points = score({
        planets: [{ buildings: { robot_factory: 2 }, units: { light_fighter: 2 } }],
        research: { computer_technology: 1 },
        flying: [{ cruiser: 1 }],
    });
    assert.deepEqual(points, { total: 40, economy: 2, research: 1, military: 37 });
    assert.equal(countUnits({ a: 2, b: 3 }), 5);
});

test("orbit and climate decide what mines yield", () => {
    assert.deepEqual(yields({ position: 8, temperature: 20 }), {
        metal: 1.35,
        crystal: 1,
        deuterium: 1.44,
    });
    assert.equal(yields({ position: 1, temperature: 240 }).crystal, 1.4);
    assert.ok(yields({ position: 15, temperature: -110 }).deuterium > 1.9);
    assert.equal(yields({ position: 1, temperature: 999 }).deuterium, 0);
    assert.ok(isGood("metal", 1.17) && !isGood("crystal", 1) && !isGood("deuterium", 1.4));
});
