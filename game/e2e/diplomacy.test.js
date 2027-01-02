// Alliances, defense pacts and the market, among people and computer players.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { Commander } from "./commander.js";
import { until } from "./server.js";
import {
    failures,
    fleet,
    keepOnline,
    missionsOf,
    planetOf,
    playerOf,
    reportsOf,
    rich,
    useServer,
    world,
} from "./support.js";

useServer({ deploy: ["--bots", "1"] });

const refused = async (commander, path, fields, why) => {
    const answer = await commander.order(path, fields);
    assert.equal(answer.status, 422);
    assert.match(commander.error(answer), why);
};
const negotiate = (commander, what, more = {}) =>
    commander.mustOrder("diplomacy", { what, ...more });

test("an alliance is founded, grows, talks, and passes to the oldest member", async () => {
    const [ann, bob, cat] = await Promise.all(
        ["Ann", "Bob", "Cat"].map((name) => Commander.register(world.server, name)),
    );
    await refused(ann, "diplomacy", { what: "found", tag: "a-b", name: "Nope" }, /2 to 5/);
    await refused(ann, "diplomacy", { what: "constructor" }, /no such order/);
    await negotiate(ann, "found", { tag: "ORB", name: "Orbital League" });
    await refused(bob, "diplomacy", { what: "found", tag: "orb", name: "Copy" }, /taken/);

    // Bob asks, Cat is invited.
    await negotiate(bob, "apply", { alliance: "orb" });
    await refused(bob, "diplomacy", { what: "admit", who: "Bob" }, /no alliance/);
    await negotiate(ann, "admit", { who: "Bob" });
    await refused(bob, "diplomacy", { what: "invite", who: "Cat" }, /Only the leader/);
    await negotiate(ann, "invite", { who: "Cat" });
    assert.match((await cat.get(`/p/${cat.planet}/diplomacy`)).text, /Invitations/);
    await negotiate(cat, "apply", { alliance: "orb" });
    assert.equal((await playerOf(cat)).alliance, "orb");

    // The tag stands beside names, and the alliance has a room of its own.
    const [galaxy, system] = bob.planet.split("-");
    const table = `/p/${ann.planet}/galaxy?view=table&galaxy=${galaxy}&system=${system}`;
    assert.match((await ann.get(table)).text, /\[ORB\]/);
    await bob.listen();
    const said = await ann.order("say?with=@alliance", { text: "Only for us" });
    assert.equal(said.status, 200);
    await until(() => bob.heard("toast", "Only for us"), { what: "the message" });
    assert.match((await cat.get(`/p/${cat.planet}/chat?with=@alliance`)).text, /Only for us/);
    const dan = await Commander.register(world.server, "Dan");
    assert.equal((await dan.get(`/p/${dan.planet}/chat?with=@alliance`)).status, 404);
    assert.doesNotMatch((await dan.get(`/p/${dan.planet}/chat`)).text, /Only for us/);

    await refused(ann, "fleet", fleet("attack", bob.planet, { cruiser: 1 }), /not that many/);
    await negotiate(ann, "leave");
    const alliance = await world.server.document("game_alliances", "orb");
    assert.equal(alliance.leaderId, "bob");
    assert.deepEqual(Object.keys(alliance.members).sort(), ["bob", "cat"]);
    assert.equal((await playerOf(ann)).alliance ?? null, null);
    await negotiate(bob, "remove", { who: "Cat" });
    await negotiate(bob, "leave");
    assert.equal(await world.server.document("game_alliances", "orb"), null);
    bob.close();
});

test("partners of a pact defend each other, and their fleets fight together", async () => {
    const eve = await rich("Eve", { rocket_launcher: 5 });
    const fay = await rich("Fay", { cruiser: 120 });
    const max = await rich("Max", { light_fighter: 150, cruiser: 20 });
    await refused(fay, "fleet", fleet("defend", eve.planet, { cruiser: 1 }), /only defend allies/);

    await negotiate(eve, "pact", { who: "Fay" });
    await refused(eve, "diplomacy", { what: "pact", who: "Fay" }, /not answered/);
    await negotiate(fay, "pact", { who: "Eve" });
    await refused(fay, "fleet", fleet("attack", eve.planet, { cruiser: 1 }), /is your ally/);

    await fay.mustOrder("fleet", fleet("defend", eve.planet, { cruiser: 100 }));
    const guest = await until(
        async () => (await missionsOf(fay)).find(({ data }) => data.status === "holding"),
        { seconds: 40, what: "the guard" },
    );
    assert.match((await eve.get(`/p/${eve.planet}/fleet`)).text, /on guard/);

    await max.mustOrder("fleet", fleet("attack", eve.planet, { light_fighter: 150 }));
    await until(() => fay.heard("toast", "Your ally Eve is under attack"), { what: "the alarm" });
    const report = await until(
        async () => (await reportsOf(fay)).find(({ data }) => data.kind === "battle"),
        { seconds: 60, what: "the battle" },
    );
    assert.match(report.data.title, /defended Homeworld.*victory/);
    const battle = await world.server.document("game_battles", report.data.details.battleId);
    assert.equal(battle.start.defender.cruiser, 100);
    const after = await world.server.document("game_missions", guest.id);
    assert.equal(after.battle, null);
    assert.equal(after.units.cruiser, battle.state.defender.units.cruiser);
    assert.equal((await planetOf(eve)).units.cruiser ?? 0, 0, "guests stay guests");
    // Another step of the workflow writes hers, at the same time.
    const path = `/p/${eve.planet}/reports/${report.data.details.battleId}-defender`;
    await until(async () => /Defended by/.test((await eve.get(path)).text), {
        what: "the report of the host",
    });

    // The end of the pact sends the guard home.
    await negotiate(eve, "endPact", { who: "Fay" });
    await until(async () => (await playerOf(fay)).fleets === 0, { seconds: 40, what: "home" });
    assert.equal((await planetOf(fay)).units.cruiser, 20 + after.units.cruiser);

    // A guard can be called back, too.
    await negotiate(eve, "pact", { who: "Fay" });
    await negotiate(fay, "pact", { who: "Eve" });
    await fay.mustOrder("fleet", fleet("defend", eve.planet, { cruiser: 5 }));
    const second = await until(
        async () => (await missionsOf(fay)).find(({ data }) => data.status === "holding"),
        { seconds: 40, what: "the second guard" },
    );
    await fay.mustOrder("recall", { mission: second.id });
    await until(async () => (await playerOf(fay)).fleets === 0, { seconds: 40, what: "recall" });
    for (const one of [eve, fay, max]) one.close();
});

test("an attack begins a war, and a peace pact ends it", async () => {
    const lou = await rich("Lou", { rocket_launcher: 5, cruiser: 9, espionage_probe: 2 });
    const mia = await rich("Mia", { light_fighter: 300 });
    const see = async (one, part) => (await one.get(`/p/${one.planet}/parts/${part}`)).text;
    assert.match(await see(lou, "standing"), /at war with nobody/);
    assert.doesNotMatch(await see(lou, "war"), /at-war/);

    await mia.mustOrder("fleet", fleet("attack", lou.planet, { light_fighter: 20 }));
    await until(() => lou.heard("diplomacy"), { what: "word of the war" });
    for (const [one, other] of [
        [lou, "Mia"],
        [mia, "Lou"],
    ]) {
        assert.match(await see(one, "standing"), new RegExp(`${other}[^]*over in`));
        assert.match(await see(one, "war"), /at-war/);
        assert.match(await see(one, "relations"), new RegExp(`at war with ${other}`));
    }
    const card = `place?at=${lou.planet}`;
    assert.match(await see(mia, card), /relation war[^]*type=attack[^]*treaty/);
    const wars = (await reportsOf(lou)).filter(({ data }) => data.kind === "war");
    assert.deepEqual(
        wars.map(({ data }) => data.title),
        ["Mia attacks you: you are at war"],
    );

    // An offer changes nothing yet.
    await negotiate(lou, "peace", { who: "Mia" });
    await refused(lou, "diplomacy", { what: "peace", who: "Mia" }, /not answered/);
    assert.match(await see(lou, "war"), /at-war/);
    await until(async () => (await missionsOf(mia)).length === 0, { seconds: 60, what: "return" });
    // A fleet that is on its way when it is signed turns back.
    await world.server.patch("game_settings", "universe", { fleetSpeed: 500 });
    await mia.mustOrder("fleet", fleet("attack", lou.planet, { light_fighter: 200 }));
    await negotiate(mia, "peace", { who: "Lou" });
    for (const one of [lou, mia]) {
        assert.doesNotMatch(await see(one, "war"), /at-war/);
        assert.match(await see(one, "relations"), /nobody[^]*treaties with/);
    }
    await until(
        async () =>
            (await reportsOf(mia)).some(({ data }) => /There is peace with Lou/.test(data.title)),
        { seconds: 60, what: "the fleet to turn back" },
    );
    await world.server.patch("game_settings", "universe", { fleetSpeed: 5000 });
    // What she had may have been lost in the battle.
    await world.server.patch("game_planets", lou.planet, {
        units: { cruiser: 9, espionage_probe: 2 },
    });
    for (const [type, ships] of [
        ["attack", { cruiser: 1 }],
        ["spy", { espionage_probe: 1 }],
    ])
        await refused(lou, "fleet", fleet(type, mia.planet, ships), /signed peace with Mia/);
    assert.doesNotMatch(await see(mia, card), /type=attack/);
    // Peace is no alliance.
    await refused(lou, "fleet", fleet("defend", mia.planet, { cruiser: 1 }), /only defend allies/);

    await negotiate(lou, "endPeace", { who: "Mia" });
    assert.match(await see(mia, card), /type=attack/);
    for (const one of [lou, mia]) one.close();
});

test("an offer is taken back, declined or signed, and both sides see the same", async () => {
    const [pam, quin] = [await rich("Pam"), await rich("Quin")];
    for (const [field, sign, end, title] of [
        ["peace", "peace", "endPeace", /peace pact/],
        ["pacts", "pact", "endPact", /defense pact/],
    ]) {
        const both = async () => [
            (await playerOf(pam))[field]?.quin?.status ?? null,
            (await playerOf(quin))[field]?.pam?.status ?? null,
        ];
        const heard = async (one, what) =>
            (await reportsOf(one)).some(
                ({ data }) => what.test(data.title) && title.test(data.title),
            );
        await refused(pam, "diplomacy", { what: end, who: "Quin" }, /You have no/);
        await negotiate(pam, sign, { who: "Quin" });
        assert.deepEqual(await both(), ["offered", "asked"]);
        await negotiate(pam, end, { who: "Quin" });
        assert.deepEqual(await both(), [null, null], "taken back");

        await negotiate(pam, sign, { who: "Quin" });
        await negotiate(quin, end, { who: "Pam" });
        assert.deepEqual(await both(), [null, null], "declined");
        assert.ok(await heard(pam, /Quin declines/));

        await negotiate(quin, sign, { who: "Pam" });
        assert.deepEqual(await both(), ["asked", "offered"]);
        await negotiate(pam, sign, { who: "Quin" });
        assert.deepEqual(await both(), ["active", "active"]);
        await refused(quin, "diplomacy", { what: sign, who: "Pam" }, /already/);
        await negotiate(pam, end, { who: "Quin" });
        assert.deepEqual(await both(), [null, null], "over");
        assert.ok(await heard(quin, /Pam has ended/));
    }
    for (const one of [pam, quin]) one.close();
});

test("goods change hands on the market, once", async () => {
    const [gil, hal, ida] = await Promise.all(["Gil", "Hal", "Ida"].map((name) => rich(name)));
    // No mines: what they have is only what they trade.
    const stock = { metal: 50000, crystal: 50000, deuterium: 50000 };
    for (const one of [gil, hal, ida])
        await world.server.patch("game_planets", one.planet, {
            resources: stock,
            buildings: { metal_mine: 0, crystal_mine: 0 },
        });
    const bargain = {
        what: "offer",
        give: "deuterium",
        amount: 4000,
        want: "crystal",
        price: 7000,
    };
    await refused(gil, "market", { ...bargain, amount: 60000, price: 60000 }, /not that much/);
    await refused(gil, "market", { ...bargain, price: 1 }, /smallest/);
    await gil.mustOrder("market", bargain);
    await gil.mustOrder("market", { ...bargain, amount: 1000, price: 9000 });
    assert.ok((await planetOf(gil)).resources.deuterium <= 45000);

    const offers = await world.server.all("game_offers");
    const [good, bad] = [4000, 1000].map((n) => offers.find(({ data }) => data.amount === n).id);
    assert.match((await hal.get(`/p/${hal.planet}/market`)).text, /4,000/);
    await refused(gil, "market", { what: "take", offer: good }, /your own/);
    await refused(hal, "market", { what: "withdraw", offer: good }, /not your offer/);
    // Two take it in the same moment: one gets it.
    const both = await Promise.all(
        [hal, ida].map((one) => one.order("market", { what: "take", offer: good })),
    );
    assert.deepEqual(both.map(({ status }) => status).sort(), [200, 422]);
    const buyer = both[0].status === 200 ? hal : ida;
    await gil.mustOrder("market", { what: "withdraw", offer: bad });

    for (const one of [gil, buyer])
        await until(async () => (await reportsOf(one)).some(({ data }) => data.kind === "trade"), {
            seconds: 40,
            what: "a convoy",
        });
    const [sold, bought] = [await planetOf(gil), await planetOf(buyer)];
    assert.equal(Math.floor(sold.resources.deuterium), 46000);
    assert.ok(sold.resources.crystal >= 57000);
    assert.equal(Math.floor(bought.resources.deuterium), 54000);
    assert.equal((await playerOf(gil)).fleets, 0);
    assert.deepEqual(await missionsOf(gil, buyer), []);
    for (const one of [gil, hal, ida]) one.close();
});

test("a computer player answers a pact, comes to help, and trades", async () => {
    await world.server.patch("game_settings", "universe", { botPace: 0.02, botSleepHours: 0 });
    const jon = await rich("Jon", { rocket_launcher: 2 });
    await keepOnline("oldboris");
    const { home } = await world.server.document("game_players", "oldboris");
    await world.server.patch("game_planets", home, {
        units: { cruiser: 40 },
        resources: { metal: 900000, crystal: 100, deuterium: 300000 },
    });
    // It answers an offer of peace, either way.
    const ned = await rich("Ned");
    await ned.mustOrder("diplomacy", { what: "peace", who: "OldBoris" });
    const isSigned = ({ data }) => /OldBoris (has signed|declines) .*peace pact/.test(data.title);
    await until(async () => (await reportsOf(ned)).some(isSigned), {
        seconds: 60,
        what: "its answer",
    });
    ned.close();
    // Some say no: it is asked until it agrees.
    await until(
        async () => {
            const pact = (await playerOf(jon)).pacts?.oldboris;
            if (!pact) await jon.order("diplomacy", { what: "pact", who: "OldBoris" });
            return pact?.status === "active";
        },
        { seconds: 60, what: "the pact" },
    );
    await until(
        async () =>
            (await world.server.all("game_offers")).some(
                ({ data }) => data.sellerId === "oldboris",
            ),
        { seconds: 60, what: "an offer" },
    );
    const [offer] = await world.server.all("game_offers");
    assert.equal(offer.data.give, "metal");

    // A slow fleet flies at Jon: OldBoris, warned, is there first.
    const kim = await rich("Kim", { light_fighter: 30 });
    await world.server.patch("game_settings", "universe", { fleetSpeed: 700 });
    const slow = { percent: 10 };
    await kim.mustOrder("fleet", fleet("attack", jon.planet, { light_fighter: 30 }, slow));
    await until(
        async () =>
            (await world.server.all("game_missions")).some(
                ({ data }) => data.ownerId === "oldboris" && data.type === "defend",
            ),
        { seconds: 40, what: "help" },
    );
    kim.close();
    jon.close();
});

test("nothing failed on the way", async () => {
    assert.deepEqual(await failures(), []);
    assert.doesNotMatch(world.server.log(), /turn of \w+ failed/);
});
