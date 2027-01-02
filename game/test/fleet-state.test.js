// The states of a fleet: each move that is allowed, and that no other is.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { canMove, DEPARTED, move } from "../src/rules/fleet-state.js";

const NOW = 1000;
const mission = { type: "defend", status: DEPARTED, arrivesAt: NOW + 1, units: { cruiser: 2 } };

test("every move there is, and no other", () => {
    const allowed = {
        outbound: {
            fight: "fighting",
            hold: "holding",
            recall: "returning",
            turnBack: "returning",
            end: "gone",
        },
        fighting: { turnBack: "returning", end: "gone" },
        holding: { recall: "returning", turnBack: "returning", end: "gone" },
        returning: { end: "gone" },
        gone: {},
    };
    for (const [status, moves] of Object.entries(allowed))
        for (const type of ["fight", "hold", "recall", "turnBack", "end"]) {
            const from = { ...mission, status };
            assert.equal(canMove(from, type, NOW), type in moves, `${status}: ${type}`);
            if (type in moves) assert.equal(move(from, type, NOW).status, moves[type]);
            else assert.throws(() => move(from, type, NOW), { code: "invalid-transition" });
        }
});

test("a move changes the status alone, and not the mission it is given", () => {
    const home = move(mission, "turnBack");
    assert.deepEqual(home, { ...mission, status: "returning" });
    assert.equal(mission.status, "outbound");
});

test("a fleet is called back before it arrives, a convoy never", () => {
    assert.equal(canMove(mission, "recall", NOW), true);
    assert.equal(canMove(mission, "recall", NOW + 1), false);
    assert.equal(canMove({ ...mission, type: "trade" }, "recall", NOW), false);
});

test("a guest in battle stays until it is over, or destroyed", () => {
    const guest = { ...mission, status: "holding", battle: "b-1" };
    for (const type of ["recall", "turnBack"])
        assert.throws(() => move(guest, type, NOW), { code: "guard-rejected" });
    assert.equal(move(guest, "end").status, "gone");
    assert.equal(move({ ...guest, battle: null }, "turnBack").status, "returning");
});

test("a move nobody knows is an error", () => {
    assert.equal(canMove(mission, "explode", NOW), false);
    assert.throws(() => move(mission, "explode", NOW));
});
