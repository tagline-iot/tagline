import assert from "node:assert/strict";
import { test } from "bun:test";
import { fairGame } from "../src/rules/bot.js";
import { isProtected, protectionMs } from "../src/rules/protection.js";

const HOUR = 3_600_000;

test("protection follows the speed of the universe, but is never very short", () => {
    assert.equal(protectionMs({ protectionHours: 72, economySpeed: 1 }), 72 * HOUR);
    assert.equal(protectionMs({ protectionHours: 72, economySpeed: 100 }), 0.72 * HOUR);
    assert.equal(protectionMs({ protectionHours: 72, economySpeed: 5000 }), HOUR / 4);
    assert.equal(protectionMs({ protectionHours: 0, economySpeed: 1 }), 0);
});

test("protection ends at its time; without one there is none", () => {
    assert.equal(isProtected({ protectedUntil: 10 }, 9), true);
    assert.equal(isProtected({ protectedUntil: 10 }, 10), false);
    assert.equal(isProtected({}, 1), false);
    assert.equal(isProtected(null, 1), false);
});

test("computer players leave the protected alone, even with a grudge", () => {
    const target = {
        online: true,
        points: { own: 100, theirs: 100 },
        raidedAt: 0,
        truceUntil: 0,
        now: HOUR,
    };
    assert.equal(fairGame(target), true);
    assert.equal(fairGame({ ...target, sheltered: true }), false);
    assert.equal(fairGame({ ...target, sheltered: true, grudge: true }), false);
});
