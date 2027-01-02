// How good computer players are, and when they are there.
import assert from "node:assert/strict";
import { test } from "bun:test";
import {
    asleepUntil,
    dawdles,
    judge,
    judgedEvery,
    noticesAt,
    patienceOf,
    rivalsOf,
    skillOf,
    stands,
} from "../src/rules/habits.js";

const HOUR = 3_600_000;
const half = () => 0.5;

test("the skill follows the people around, and stays within its limits", () => {
    const rivals = { total: 1000, military: 300 };
    const at = (own, more) => judge(0.5, { own, rivals, before: null, ...more });
    assert.equal(at(500), 0.54, "people are ahead");
    assert.equal(at(1000), 0.5);
    assert.equal(at(2000), 0.45, "people are behind");
    const before = { total: 1200, military: 900 };
    assert.equal(at(500, { before }), 0.42, "ahead, but they have just lost a fleet");
    assert.equal(at(500, { rivals: null }), 0.5, "nobody is there");
    assert.equal(judge(0.94, { own: 1, rivals }), 0.95);
    assert.equal(judge(0.16, { own: 9000, rivals }), 0.15);
});

test("rivals are the ones in the middle", () => {
    const people = [1, 9, 5].map((total) => ({ total, military: total * 2 }));
    assert.deepEqual(rivalsOf(people), { total: 5, military: 10 });
    assert.deepEqual(rivalsOf(people.slice(0, 2)), { total: 5, military: 10 });
    assert.equal(rivalsOf([]), null);
});

test("a bot that was never judged has a skill of its own", () => {
    const skills = ["tycho", "sable", "hektor"].map((id) => skillOf(id, {}));
    for (const skill of skills) assert.ok(skill >= 0.35 && skill <= 0.65);
    assert.equal(new Set(skills).size, 3);
    assert.equal(skillOf("tycho"), skills[0]);
    assert.equal(skillOf("tycho", { skill: 0.9 }), 0.9);
});

test("an attack is noticed during the flight, sooner by the better ones", () => {
    for (const flightMs of [20_000, 10 * HOUR]) {
        const mission = { departedAt: 1e9, flightMs };
        for (const skill of [0.15, 0.5, 0.95])
            for (const dice of [0, 0.2, 0.4]) {
                const at = noticesAt(mission, skill, () => dice);
                assert.ok(at > 1e9 && at < 1e9 + flightMs);
            }
        assert.ok(noticesAt(mission, 0.9, () => 0.3) < noticesAt(mission, 0.2, () => 0.3));
        assert.equal(noticesAt(mission, 0.2, () => 0.9), 0, "it may not see it at all");
    }
    assert.ok(stands(900, 1000) && !stands(500, 1000));
});

test("one sleeps so many hours a day, at its own time", () => {
    const start = Date.UTC(2027, 0, 1);
    const minutes = Array.from({ length: 24 * 60 }, (_, n) => start + n * 60_000);
    const asleep = minutes.filter((now) => asleepUntil("tycho", 14, 8, now) > 0);
    assert.ok(Math.abs(asleep.length - 8 * 60) <= 45);
    assert.equal(asleepUntil("tycho", 14, 8, start + 13 * HOUR), 0);
    const until = asleepUntil("tycho", 14, 8, start + 15 * HOUR);
    assert.ok(until >= start + 22 * HOUR && until <= start + 22.75 * HOUR);
    assert.equal(asleepUntil("tycho", 14, 8, until), 0);
    // Over midnight.
    assert.ok(asleepUntil("tycho", 21, 8, start + 26 * HOUR) > 0);
    assert.equal(asleepUntil("tycho", 14, 0, start + 15 * HOUR), 0);
});

test("skill is patience, and fewer turns let pass", () => {
    assert.ok(patienceOf(0.9, half) > 2 * patienceOf(0.3, half));
    const passed = (skill) =>
        Array.from({ length: 100 }, (_, n) => dawdles(skill, () => n / 100)).filter(Boolean).length;
    assert.ok(passed(0.95) < 5 && passed(0.15) > 30);
    assert.equal(judgedEvery({ economySpeed: 1 }), 5 * HOUR);
    assert.equal(judgedEvery({ economySpeed: 100 }), HOUR / 2);
});
