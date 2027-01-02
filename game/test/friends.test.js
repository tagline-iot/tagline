// Allies, the sharing of survivors, and bargains, without a server.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { bestOffer, fairGame, relief, surplus } from "../src/rules/bot.js";
import {
    areAllies,
    bargainProblem,
    dealFor,
    relationOf,
    shareOut,
    WAR_MS,
    warsOf,
} from "../src/rules/friends.js";

test("allies are members of one alliance, or have signed a pact", () => {
    const ann = { id: "ann", alliance: "abc", pacts: { cat: { status: "active" } } };
    assert.equal(areAllies(ann, { id: "bob", alliance: "abc" }), true);
    assert.equal(areAllies(ann, { id: "bob", alliance: "xyz" }), false);
    assert.equal(areAllies(ann, { id: "cat" }), true);
    assert.equal(areAllies({ id: "a", alliance: null }, { id: "b", alliance: null }), false);
    for (const status of ["asked", "offered"])
        assert.equal(areAllies({ id: "a", pacts: { b: { status } } }, { id: "b" }), false);
    assert.equal(areAllies({ id: "a", pacts: { b: null } }, { id: "b" }), false);
});

test("two commanders are allies, at peace, at war, or nothing to each other", () => {
    const now = 1e12;
    const war = { name: "Bob", at: now - 1000, by: "bob" };
    const active = { bob: { status: "active" } };
    const to = (me, tag) => relationOf({ id: "ann", ...me }, "bob", { tag, now });
    assert.equal(to({}), null);
    assert.equal(to({ wars: { bob: war } }), "war");
    assert.equal(to({ wars: { bob: { ...war, at: now - WAR_MS } } }), null, "a day later");
    assert.equal(to({ wars: { bob: null } }), null);
    assert.equal(to({ peace: active }), "peace");
    assert.equal(to({ peace: { bob: { status: "offered" } }, wars: { bob: war } }), "war");
    assert.equal(to({ pacts: active, peace: active }), "ally");
    assert.equal(to({ alliance: "orb" }, "ORB"), "ally");
    assert.equal(to({ alliance: "orb" }, "XYZ"), null);
    assert.equal(relationOf({ id: "bob", wars: { bob: war } }, "bob", { now }), null);
    const wars = { bob: war, cat: { ...war, at: now }, dan: { ...war, at: 1 }, eve: null };
    assert.deepEqual(
        warsOf({ wars }, now).map(([id]) => id),
        ["cat", "bob"],
    );
});

test("survivors are shared by what each has sent, and none is lost or made", () => {
    const groups = [{ cruiser: 10, rocket_launcher: 5 }, { cruiser: 20 }, { cruiser: 3 }];
    assert.deepEqual(shareOut({ cruiser: 33, rocket_launcher: 2 }, groups), [
        { cruiser: 10, rocket_launcher: 2 },
        { cruiser: 20 },
        { cruiser: 3 },
    ]);
    assert.deepEqual(shareOut({}, groups), [{}, {}, {}]);
    for (let left = 0; left <= 33; left += 1) {
        const shares = shareOut({ cruiser: left }, groups).map(({ cruiser = 0 }) => cruiser);
        assert.equal(
            shares.reduce((a, b) => a + b, 0),
            left,
        );
        shares.forEach((count, index) => assert.ok(count <= groups[index].cruiser));
    }
});

test("a bargain names two resources, whole amounts and a sane rate", () => {
    const bargain = { give: "metal", amount: 3000, want: "crystal", price: 2000 };
    const problem = (over) => bargainProblem({ ...bargain, ...over });
    assert.equal(problem(), null);
    assert.match(problem({ want: "metal" }), /for another/);
    assert.match(problem({ want: "gold" }), /two resources/);
    for (const amount of [0, -500, 99, 100.5, NaN, Infinity])
        assert.match(problem({ amount }), /smallest amount/);
    assert.match(problem({ price: 299 }), /at most 10/);
    assert.equal(dealFor(bargain), 1);
    assert.ok(dealFor({ ...bargain, price: 1000 }) > 1);
});

test("computer players trade for what they need, and help with half of their fighters", () => {
    const have = { metal: 40_000, crystal: 2000, deuterium: 9000 };
    const offer = surplus(have);
    assert.equal(offer.give, "metal");
    assert.equal(offer.want, "crystal");
    assert.equal(bargainProblem(offer), null);
    assert.ok(Math.abs(dealFor(offer) - 1) < 0.05, "a fair one");
    assert.equal(surplus({ metal: 5000, crystal: 4000, deuterium: 5000 }), null);

    const put = (id, amount, price) => ({
        id,
        data: { give: "crystal", amount, want: "metal", price },
    });
    const offers = [put("bad", 1000, 5000), put("good", 1000, 1200), put("huge", 90_000, 90_000)];
    assert.equal(bestOffer(offers, have).id, "good");
    assert.equal(bestOffer(offers, { ...have, metal: 1000 }), null);

    assert.deepEqual(relief({ cruiser: 9, small_cargo: 5, rocket_launcher: 40 }), { cruiser: 4 });
    assert.equal(relief({ light_fighter: 2 }), null);
    assert.equal(fairGame({ ally: true, isBot: true }), false);
});
