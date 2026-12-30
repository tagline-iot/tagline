// Races, characters and pirate captains, without a server.
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { test } from "bun:test";
import { buildingTime, researchTime, unitTime } from "../src/rules/build.js";
import { fighter } from "../src/rules/combat.js";
import { production } from "../src/rules/economy.js";
import { cargoSpace, shipSpeed } from "../src/rules/fleet.js";
import { OBJECTS } from "../src/rules/objects.js";
import {
    addTraits,
    captainFace,
    CAPTAINS,
    CHARACTERS,
    faceOf,
    faceTitle,
    RACES,
    TRAITS,
    traitsOf,
} from "../src/rules/people.js";
import { advance } from "../src/rules/planet.js";

test("every trait has a name, and every face a picture", () => {
    const people = [RACES, CHARACTERS, CAPTAINS].flatMap(Object.values);
    for (const { title, traits } of people)
        for (const name of Object.keys(traits)) assert.ok(TRAITS[name], `${title}: ${name}`);
    const faces = Object.keys(CAPTAINS).map(captainFace);
    for (const race of Object.keys(RACES))
        for (const character of Object.keys(CHARACTERS)) faces.push(faceOf({ race, character }));
    for (const face of faces) {
        const picture = new URL(`../assets/sprites/face-${face}.png`, import.meta.url);
        assert.ok(existsSync(picture), `${face}: run bun run sprites`);
        assert.doesNotMatch(faceTitle(face), /undefined/);
    }
});

test("no race is better at everything, or far from the others", () => {
    for (const { title, traits } of Object.values(RACES)) {
        const sum = Object.values(traits).reduce((a, b) => a + b, 0);
        assert.ok(sum >= 10 && sum <= 25, `${title}: ${sum}`);
    }
});

test("race and character add up; without them nothing changes", () => {
    assert.deepEqual(addTraits({ attack: 15 }, undefined, { attack: 5, hull: 5 }), {
        attack: 20,
        hull: 5,
    });
    assert.deepEqual(traitsOf({ race: "vorrak", character: "admiral" }), {
        attack: 20,
        hull: 15,
        research: -15,
    });
    assert.deepEqual(addTraits({ speed: -10 }, { speed: 10 }), {});
    assert.deepEqual(traitsOf({}), {});
    assert.equal(faceOf({}), null);
    assert.deepEqual(fighter("cruiser", {}, {}), fighter("cruiser"));
});

test("traits change what the formulas say", () => {
    const plain = fighter("cruiser");
    const vorrak = fighter("cruiser", {}, RACES.vorrak.traits);
    assert.deepEqual([plain.attack, vorrak.attack], [400, 460]);
    assert.deepEqual([plain.hull, vorrak.hull], [2700, 2970]);
    assert.equal(shipSpeed("light_fighter", {}, { speed: -10 }), 11250);
    assert.equal(cargoSpace({ small_cargo: 2 }, {}, { hold: 30 }), 13000);
    const time = (traits) => [
        buildingTime("metal_mine", 20, {}, {}, traits),
        unitTime("cruiser", {}, {}, traits),
        researchTime("astrophysics", 3, 1, {}, traits),
    ];
    const quick = time({ building: 25, yard: 25, research: 25 });
    time().forEach((ms, index) => assert.ok(Math.abs(quick[index] - ms / 1.25) <= 1000));

    const planet = {
        position: 12,
        temperature: 40,
        buildings: { metal_mine: 10, solar_plant: 20, metal_store: 5 },
        resources: { metal: 0, crystal: 0, deuterium: 0 },
        updatedAt: 0,
        queue: [],
        yard: [],
    };
    const mined = (traits) => production(planet, {}, {}, traits).perHour.metal - 30;
    assert.ok(Math.abs(mined({ metal: 10 }) - mined() * 1.1) <= 2);
    const later = (traits) => advance(planet, {}, {}, 3_600_000, traits).planet.resources.metal;
    assert.ok(later({ metal: 10 }) > later());
});

test("the garrisons of captains are made of units, and grow", () => {
    const size = (units) => Object.values(units).reduce((a, b) => a + b, 0);
    for (const { title, garrison } of Object.values(CAPTAINS)) {
        const [near, far] = [garrison(1, (a) => a), garrison(6, (a) => a)];
        for (const id of Object.keys(far)) assert.ok(OBJECTS[id], id);
        assert.ok(size(near) > 0 && size(far) > size(near), title);
    }
});
