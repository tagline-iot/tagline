// The settings page of the administrator, in a running universe.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { Commander } from "./commander.js";
import { failures, fleet, planetOf, rich, useServer, world } from "./support.js";

useServer({ speed: 1000 });

const LOGIN = { authorization: `Basic ${btoa("admin:admin")}` };
const ask = (options = {}) =>
    fetch(`${world.server.url}/fn/game/game-admin/`, {
        // bun may send a request on a connection that the server has just closed
        // after refusing the one before.
        keepalive: false,
        redirect: "manual",
        ...options,
    });

/** The page as a browser has it: its cookie, and the fields of its form. */
async function load() {
    const answer = await ask({ headers: LOGIN });
    assert.equal(answer.status, 200);
    const text = await answer.text();
    const fields = {};
    for (const [tag] of text.matchAll(/<input[^>]*>/g)) {
        const of = (name) => new RegExp(`\\s${name}="([^"]*)"`).exec(tag)?.[1];
        if (of("type") !== "checkbox") fields[of("name")] = of("value");
        else if (/\schecked/.test(tag)) fields[of("name")] = "on";
    }
    const cookie = answer.headers.getSetCookie().map((line) => line.split(";")[0]);
    return { text, fields, cookie: cookie.join("; ") };
}

async function save(change) {
    const { fields, cookie } = await load();
    const body = new URLSearchParams({ ...fields, ...change });
    for (const [name, value] of Object.entries(change)) if (value === null) body.delete(name);
    const answer = await ask({ method: "POST", headers: { ...LOGIN, cookie }, body });
    return { status: answer.status, text: await answer.text() };
}
const mustSave = async (change) => {
    const { status, text } = await save(change);
    assert.equal(status, 303, /role="alert"\s*>([^<]+)/.exec(text)?.[1]);
};
const settings = () => world.server.document("game_settings", "universe");
const pirates = async () =>
    (await world.server.all("game_planets")).filter(({ data }) => data.ownerId === "pirates");
const playing = async () =>
    (await world.server.all("game_bots")).filter(({ data }) => data.playing).length;

async function signUp(name) {
    const one = new Commander(world.server, name);
    await one.open("/register");
    const answer = await one.post("/register", {
        name,
        password: "correct horse",
        race: "terran",
        character: "engineer",
    });
    return { one, status: answer.status, error: answer.status === 422 && one.error(answer) };
}

test("only the admin login of the server opens it", async () => {
    const ann = await Commander.register(world.server, "Ann");
    const session = [...ann.cookies].map(([name, value]) => `${name}=${value}`).join("; ");
    for (const headers of [{}, { cookie: session }, { authorization: `Basic ${btoa("ann:x")}` }])
        for (const method of ["GET", "POST"])
            assert.equal((await ask({ method, headers })).status, 401);
    assert.match((await ask()).headers.get("www-authenticate"), /^Basic/);

    // Another site cannot make the administrator's browser send the form.
    const { fields, cookie } = await load();
    const { _csrf, ...rest } = fields;
    assert.ok(_csrf);
    const body = new URLSearchParams({ ...rest, economySpeed: "1" });
    const forged = await ask({ method: "POST", headers: { ...LOGIN, cookie }, body });
    assert.equal(forged.status, 403);
    assert.equal((await settings()).economySpeed, 1000);
});

test("the page shows what is set, and refuses what does not fit", async () => {
    const { fields, text } = await load();
    assert.equal(fields.economySpeed, "1000");
    assert.equal(fields.roundMs, "200");
    assert.equal(fields.pirates, "8");
    assert.equal(fields["startResources.metal"], "500");
    assert.match(text, /1 players/);
    const before = await settings();
    const no = await save({ economySpeed: "-3", systems: "9999", fleetSpeed: "7" });
    assert.equal(no.status, 422);
    assert.match(no.text, /Nothing was saved/);
    assert.match(no.text, /value="-3"/);
    assert.match(no.text, /from 10 to 499/);
    assert.deepEqual(await settings(), before);
});

test("a new speed counts from now on, and leaves what was", async () => {
    const bea = await rich("Bea");
    const minutes = 30;
    await world.server.patch("game_planets", bea.planet, {
        buildings: { metal_store: 15, metal_mine: 10, solar_plant: 15 },
        resources: { metal: 0, crystal: 0, deuterium: 0 },
        updatedAt: Date.now() - minutes * 60_000,
    });
    const { text } = await bea.get(`/p/${bea.planet}/parts/hud`);
    const perHour = Number(/data-store="metal"[^>]*data-rate="(\d+)"/.exec(text)[1]);
    await mustSave({ economySpeed: "1", fleetSpeed: "1" });
    const planet = await planetOf(bea);
    const due = (perHour * minutes) / 60;
    assert.ok(due > 100_000, String(due));
    const { metal } = planet.resources;
    assert.ok(metal >= due - 1 && metal < due * 1.02, `${metal} of ${due}`);
    const slow = (await bea.get(`/p/${bea.planet}/parts/hud`)).text;
    const now = Number(/data-store="metal"[^>]*data-rate="(\d+)"/.exec(slow)[1]);
    assert.ok(now * 900 < perHour, `${now} after ${perHour}`);
    await mustSave({ economySpeed: "1000", fleetSpeed: "1000" });
    bea.close();
});

test("who joins, how many, and with what", async () => {
    await mustSave({ "startResources.metal": "7000", "startResources.deuterium": "123" });
    const { one } = await signUp("Cleo");
    await one.home();
    const { resources } = await planetOf(one);
    assert.ok(resources.metal >= 7000 && resources.deuterium === 123, JSON.stringify(resources));

    await mustSave({ signup: null });
    assert.match((await signUp("Dora")).error, /Nobody can join/);
    await mustSave({ signup: "on", maxPlayers: "3" });
    assert.match((await signUp("Dora")).error, /as many players/);
    await mustSave({ maxPlayers: "4" });
    assert.equal((await signUp("Dora")).status, 303);
    await mustSave({ maxPlayers: "0" });
});

test("pirates and computer players come and go", async () => {
    await mustSave({ pirates: "12", bots: "3" });
    assert.match((await load()).text, /<td>OldBoris<\/td>\s*<td>miner<\/td>\s*<td>\d+<\/td>/);
    assert.equal((await pirates()).length, 12);
    assert.equal(await playing(), 3);
    await mustSave({ pirates: "5", bots: "1" });
    const left = await pirates();
    assert.equal(left.length, 5);
    assert.equal(await playing(), 1);
    const map = await world.server.document("game_map", "1-0");
    const shown = Object.entries(map.planets).filter(([, { ownerId }]) => ownerId === "pirates");
    assert.deepEqual(shown.map(([id]) => id).sort(), left.map(({ id }) => id).sort());

    // The next deployment keeps all of it.
    await world.server.admin("POST", "/fn/game/game-seed", {});
    assert.equal((await pirates()).length, 5);
    assert.equal(await playing(), 1);
    await mustSave({ bots: "0" });
});

test("the map can be smaller, but not than what is inhabited", async () => {
    await mustSave({ galaxies: "1", systems: "40" });
    const eve = await rich("Eve", { colony_ship: 2 });
    await world.server.patch("game_players", eve.id, { research: { astrophysics: 3 } });
    for (const place of ["1-41-15", "2-1-15"]) {
        const no = await eve.order("fleet", fleet("colonize", place, { colony_ship: 1 }));
        assert.match(eve.error(no), /beyond the edge/);
    }
    await eve.mustOrder("fleet", fleet("colonize", "1-40-15", { colony_ship: 1 }));
    const page = (await eve.get(`/p/${eve.planet}/galaxy`)).text;
    assert.match(page, /"galaxies":1,"systems":40/);
    assert.doesNotMatch(page, /Galaxy 2/);
    const table = await eve.get(`/p/${eve.planet}/galaxy?view=table&galaxy=1&system=40`);
    assert.match(table.text, /system=1"[^>]*>next/);
    for (let n = 0; !(await world.server.document("game_planets", "1-40-15")); n += 1) {
        assert.ok(n < 200, "the colony");
        await Bun.sleep(100);
    }
    const no = await save({ systems: "39" });
    assert.equal(no.status, 422);
    assert.match(no.text, /has to hold the planet at 1:40:15/);
    await mustSave({ galaxies: "3", systems: "499" });
    eve.close();
});

test("a star gate cannot be finished by a setting", async () => {
    await world.server.patch("game_rounds", "current", {
        gates: { "1-40-15": { level: 4, ownerId: "eve", ownerName: "Eve" } },
    });
    assert.match((await save({ gateLevels: "4" })).text, /has level 4 already/);
    await mustSave({ gateLevels: "5" });
});

test("nothing failed on the way", async () => assert.deepEqual(await failures(), []));
