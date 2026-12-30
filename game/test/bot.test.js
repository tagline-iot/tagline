// How computer players think, without a server.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { CHARACTERS, fairGame, ideas, line, raid, topicOf } from "../src/rules/bot.js";
import { costOf, missing, researchTime, unitTime } from "../src/rules/build.js";
import { objectOf, OBJECTS } from "../src/rules/objects.js";
import { advance, startNext } from "../src/rules/planet.js";
import { randomFrom } from "../src/rules/random.js";
import { covers, scale, subtract } from "../src/rules/resources.js";

const universe = { economySpeed: 100, researchSpeed: 1, fleetSpeed: 100 };

/** Plays `turns` orders, 15 seconds apart, as world/bots.js does. */
function play(character, turns) {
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
        const [idea] = ideas({ planet, player, owned, character, universe });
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
    const planet = { units: { light_fighter: 60, small_cargo: 5, espionage_probe: 3 } };
    const rich = { metal: 40_000, crystal: 20_000, deuterium: 0 };
    const report = { units: { rocket_launcher: 3 }, resources: rich, research: null };
    const go = (over) => raid({ planet, player, report: { ...report, ...over }, seed: "r" });
    assert.deepEqual(go(), { light_fighter: 60, small_cargo: 5 });
    assert.equal(go({ units: null }), null, "the units were not seen");
    assert.equal(go({ units: { plasma_turret: 20 } }), null, "it would be lost");
    assert.equal(go({ resources: { metal: 100, crystal: 0, deuterium: 0 } }), null, "it is poor");
    assert.equal(raid({ planet: { units: {} }, player, report, seed: "r" }), null);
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
