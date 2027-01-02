// The states of a treaty: what each side can do, and that both sides agree.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { isPact } from "../src/rules/friends.js";
import { after, canDo, isAsked } from "../src/rules/treaty-state.js";

const held = (status) => (status === "none" ? undefined : { name: "Bob", status, at: 1 });

test("every move there is, and no other", () => {
    const allowed = {
        none: { sign: { mine: "offered", theirs: "asked" } },
        offered: { end: { mine: "none", theirs: "none" } },
        asked: {
            sign: { mine: "active", theirs: "active" },
            end: { mine: "none", theirs: "none" },
        },
        active: { end: { mine: "none", theirs: "none" } },
    };
    for (const [status, moves] of Object.entries(allowed))
        for (const type of ["sign", "end"]) {
            assert.equal(canDo(held(status), type), type in moves, `${status}: ${type}`);
            if (type in moves) assert.deepEqual(after(held(status), type), moves[type]);
            else assert.throws(() => after(held(status), type), { code: "invalid-transition" });
        }
    assert.throws(() => after(held("asked"), "burn"), TypeError);
    // Taken out of the map of a player by null.
    assert.equal(canDo(null, "sign"), true);
});

test("it takes both sides to sign, and one to end it", () => {
    const offer = after(undefined, "sign");
    assert.equal(canDo(held(offer.mine), "sign"), false, "nobody signs for the other");
    assert.equal(isAsked(held(offer.theirs)), true);
    const signed = after(held(offer.theirs), "sign");
    for (const side of [signed.mine, signed.theirs]) {
        assert.equal(isPact(held(side)), true);
        assert.deepEqual(after(held(side), "end"), { mine: "none", theirs: "none" });
    }
    for (const status of ["none", "offered", "active"]) assert.equal(isAsked(held(status)), false);
});
