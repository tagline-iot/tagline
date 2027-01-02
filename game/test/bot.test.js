// How computer players think, without a server.
import assert from "node:assert/strict";
import { test } from "bun:test";
import {
    acceptedLoss,
    bestInvestment,
    brace,
    CHARACTERS,
    escape,
    fairGame,
    ideas,
    line,
    PATIENCE,
    raid,
    topicOf,
} from "../src/rules/bot.js";
import { costOf, missing, researchTime, unitTime } from "../src/rules/build.js";
import { objectOf, OBJECTS } from "../src/rules/objects.js";
import { cargoSpace, flightTime } from "../src/rules/fleet.js";
import { score } from "../src/rules/score.js";
import { advance, startNext } from "../src/rules/planet.js";
import { randomFrom } from "../src/rules/random.js";
import { covers, scale, subtract } from "../src/rules/resources.js";

const universe = { economySpeed: 100, researchSpeed: 1, fleetSpeed: 100 };

/** Plays `turns` orders, 15 seconds apart, as world/bots/turn.js does. */
function play(character, turns, patience) {
    let planet = {
        home: true,
        position: 8,
        temperature: 40,
        fields: 163,
        buildings: {},
        units: {},
        resources: { metal: 500, crystal: 500, deuterium: 0 },
        updatedAt: 0,
        queue: [],
        yard: [],
    };
    let player = { research: {}, researching: null };
    for (let turn = 1; turn <= turns; turn += 1) {
        const now = turn * 15_000;
        ({ planet } = advance(planet, player.research, universe, now));
        const { researching } = player;
        if (researching?.finishesAt <= now)
            player = {
                research: { ...player.research, [researching.tech]: researching.level },
                researching: null,
            };
        const owned = { ...planet.units };
        for (const { unit, count, delivered } of planet.yard)
            owned[unit] = (owned[unit] ?? 0) + count - delivered;
        const [idea] = ideas({ planet, player, owned, character, universe, patience });
        if (!idea) continue;
        const { kind, id, count } = idea;
        assert.deepEqual(missing(id, planet.buildings, player.research), [], id);
        const level = (kind === "research" ? player.research : planet.buildings)[id] ?? 0;
        const price = scale(costOf(id, level + 1), count ?? 1);
        assert.ok(covers(planet.resources, price), `${id} can be paid for`);
        if (kind === "build") {
            const item = { id, building: id, level: level + 1, startedAt: null, finishesAt: null };
            planet = startNext({ ...planet, queue: [item] }, universe, now);
            continue;
        }
        planet = { ...planet, resources: subtract(planet.resources, price) };
        if (kind === "research") {
            const time = researchTime(id, level + 1, planet.buildings.research_lab, universe);
            player = {
                ...player,
                researching: { tech: id, level: level + 1, finishesAt: now + time },
            };
        } else {
            const unitMs = unitTime(id, planet.buildings, universe);
            const startedAt = planet.yard.length === 0 ? now : null;
            const order = { id, unit: id, count, delivered: 0, unitMs, startedAt };
            planet = { ...planet, yard: [...planet.yard, order] };
        }
    }
    return { planet, player };
}

test("goals name things that exist", () => {
    for (const { goals } of Object.values(CHARACTERS))
        for (const group of goals) for (const id of Object.keys(group)) assert.ok(OBJECTS[id], id);
});

test("every character gets somewhere from nothing, and never stops growing", () => {
    const at = (turns) =>
        Object.fromEntries(Object.keys(CHARACTERS).map((name) => [name, play(name, turns)]));
    const levels = ({ planet, player }) =>
        [planet.buildings, player.research].flatMap(Object.values).reduce((a, b) => a + b, 0);
    const [early, late] = [at(400), at(1600)];
    for (const name of Object.keys(CHARACTERS)) {
        const { buildings, units } = early[name].planet;
        assert.ok(
            buildings.metal_mine >= 4 && buildings.shipyard >= 1,
            JSON.stringify([name, buildings]),
        );
        assert.ok(Object.keys(units).length > 0, `${name} has units`);
        assert.ok(levels(late[name]) > levels(early[name]) + 5, `${name} grows`);
    }
    assert.ok(early.raider.planet.units.espionage_probe > 0, "a raider can scout");
    const defenses = (units) =>
        Object.entries(units).reduce(
            (n, [id, c]) => n + (objectOf(id).kind === "defense" ? c : 0),
            0,
        );
    assert.ok(defenses(late.turtle.planet.units) > defenses(late.raider.planet.units));
});

test("a raid is sent only when it was scouted, is won, and pays", () => {
    const player = { research: {} };
    const planet = {
        ...{ galaxy: 1, system: 5, position: 8 },
        units: { light_fighter: 60, small_cargo: 5, espionage_probe: 3 },
    };
    const rich = { metal: 40_000, crystal: 20_000, deuterium: 0 };
    const report = {
        target: "1-6-8",
        units: { rocket_launcher: 3 },
        resources: rich,
        research: null,
    };
    const go = (over, more) =>
        raid({ planet, player, report: { ...report, ...over }, seed: "r", universe, ...more });
    assert.deepEqual(go().units, { light_fighter: 60, small_cargo: 5 });
    assert.equal(go({ units: null }), null, "the units were not seen");
    assert.equal(go({ units: { plasma_turret: 20 } }), null, "it would be lost");
    assert.equal(go({ resources: { metal: 100, crystal: 0, deuterium: 0 } }), null, "it is poor");
    assert.equal(go({}, { planet: { ...planet, units: {} } }), null);
    assert.ok(go().worth > go({ target: "1-30-8" }).worth, "the nearer one is worth more");
});

test("the better a bot, the fewer ships it risks", () => {
    assert.ok(Math.abs(acceptedLoss(0) - 0.35) < 1e-9 && Math.abs(acceptedLoss(1) - 0.08) < 1e-9);
    const planet = {
        ...{ galaxy: 1, system: 5, position: 8 },
        units: { light_fighter: 60, large_cargo: 20 },
    };
    const report = {
        target: "1-6-8",
        units: { light_laser: 25 },
        resources: { metal: 400_000, crystal: 400_000, deuterium: 0 },
    };
    const player = { research: {} };
    const go = (skill) => raid({ planet, player, report, seed: "r", universe, skill });
    assert.ok(go(0), "a careless one goes");
    assert.equal(go(1), null);
});

test("a mine is judged by when it has paid for itself, with the energy it needs", () => {
    const planet = { position: 8, temperature: 40, units: {}, resources: {} };
    const best = (buildings, speed = 1) =>
        bestInvestment({ ...planet, buildings }, { research: {} }, { economySpeed: speed });
    assert.equal(best({}).id, "solar_plant");
    assert.equal(best({ solar_plant: 10 }).id, "metal_mine");
    const grown = { metal_mine: 20, crystal_mine: 18, deuterium_synthesizer: 15 };
    assert.ok(best({ solar_plant: 30 }).hours < best({ solar_plant: 30, ...grown }).hours);
    // In hours of the universe: its speed does not change the choice.
    const [fast, slow] = [best({ solar_plant: 10 }, 100), best({ solar_plant: 10 })];
    assert.ok(Math.abs(fast.hours / slow.hours - 1) < 0.1);
});

test("patience pays", () => {
    const points = ({ planet, player }) =>
        score({ planets: [planet], research: player.research }).total;
    for (const name of Object.keys(CHARACTERS))
        assert.ok(points(play(name, 400, PATIENCE)) > 1.1 * points(play(name, 400, 0)), name);
});

test("ships in danger leave for long enough, and take what they can carry", () => {
    const planet = {
        ...{ galaxy: 1, system: 5, position: 8 },
        units: { light_fighter: 10, small_cargo: 2, rocket_launcher: 5 },
        resources: { metal: 30_000, crystal: 100.5, deuterium: 5000 },
    };
    const player = { research: {} };
    const target = { galaxy: 1, system: 6, position: 8 };
    const go = (more) => escape({ planet, player, target, away: 60_000, universe, ...more });
    const { units, percent, cargo } = go();
    assert.deepEqual(units, { light_fighter: 10, small_cargo: 2 });
    assert.ok(2 * flightTime(planet, target, units, {}, percent, universe) >= 60_000);
    assert.equal(cargo.metal, 0);
    assert.ok(go({ away: 600_000 }).percent < percent);
    const full = go({ carry: true }).cargo;
    const held = full.metal + full.crystal + full.deuterium;
    assert.ok(held > 0 && held <= cargoSpace(units, {}) && Number.isInteger(full.crystal));
    assert.equal(go({ planet: { ...planet, resources: { deuterium: 0 } } }), null, "no fuel");
    assert.equal(go({ planet: { ...planet, units: { rocket_launcher: 5 } } }), null);
});

test("defenses are ordered from what is there", () => {
    const resources = { metal: 10_500, crystal: 3000, deuterium: 0 };
    assert.deepEqual(brace({ buildings: { shipyard: 1 }, resources }, {}), {
        id: "rocket_launcher",
        count: 5,
    });
    assert.equal(brace({ buildings: {}, resources }, {}), null);
});

test("messages are understood by their words, and a bot does not deny it is one", () => {
    assert.equal(topicOf("hello there"), "hello");
    assert.equal(topicOf("Peace?"), "peace");
    assert.equal(topicOf("hi, are you a bot?"), "bot");
    assert.equal(topicOf("I will attack you"), "threat");
    assert.equal(topicOf("this is the ship"), "other");
    for (let seed = 0; seed < 20; seed += 1)
        assert.match(line("bot", randomFrom(seed)), /computer|CPU/);
    assert.equal(
        line("war", () => 0.99),
        "No thanks.",
    );
    assert.match(
        line("revenge", () => 0, { words: { name: "Ann" } }),
        /Ann/,
    );
});

test("beginners, people who are away and partners of a truce are left alone", () => {
    const now = 1e9;
    const someone = {
        online: true,
        points: { own: 100, theirs: 90 },
        raidedAt: 0,
        truceUntil: 0,
        now,
    };
    const fair = (over) => Boolean(fairGame({ ...someone, ...over }));
    assert.equal(fair(), true);
    assert.equal(fair({ own: true }), false);
    assert.equal(fair({ online: false }), false);
    assert.equal(fair({ truceUntil: now + 1 }), false);
    assert.equal(fair({ points: { own: 100, theirs: 20 } }), false);
    assert.equal(fair({ points: { own: 1000, theirs: 90 } }), false);
    assert.equal(fair({ points: { own: 1000, theirs: 90 }, grudge: true }), true);
    assert.equal(fair({ raidedAt: now - 60_000 }), false);
    assert.equal(fair({ online: false, pirate: true }), true);
    assert.equal(fair({ online: false, isBot: true }), true);
});
