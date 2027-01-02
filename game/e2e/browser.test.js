// Pages in a real browser: that htmx puts answers where they belong, and that
// pages change by themselves. Skipped where there is no Firefox.
import assert from "node:assert/strict";
import { afterAll, beforeAll, test } from "bun:test";
import { Browser, FIREFOX } from "./browser.js";
import { until } from "./server.js";
import { failures, useServer, world } from "./support.js";

useServer({ speed: 1000 });

const inBrowser = test.skipIf(!FIREFOX);
let browser;
beforeAll(async () => {
    if (FIREFOX) browser = await Browser.start();
    else console.log("skipped: no Firefox; set FIREFOX to its path");
});
afterAll(() => browser?.stop());

async function signUp(name) {
    const tab = await browser.tab();
    tab.base = `${world.server.url}/fn/game/game`;
    await tab.open(`${tab.base}/register`);
    await tab.type("[name=name]", name);
    await tab.type("[name=password]", "correct horse");
    await tab.click("form button");
    await until(() => tab.text("#menu").catch(() => null), { what: "the first page" });
    tab.planet = await tab.run("return location.pathname.match(/\\/p\\/([\\d-]+)/)[1]");
    await world.server.patch("game_players", name.toLowerCase(), { protectedUntil: 0 });
    return tab;
}
/** Waits until htmx has nothing in hand: until then new content does not react yet. */
const quiet = (tab) =>
    until(() =>
        tab.run(
            `return !document.querySelector(".htmx-request, .htmx-added, .htmx-swapping, .htmx-settling")`,
        ),
    );
/** Waits until `selector` shows `text`. */
async function shows(tab, selector, text, seconds = 15) {
    await until(async () => (await tab.text(selector))?.includes(text), {
        seconds,
        what: `${selector} to show "${text}"`,
    });
    await quiet(tab);
}
async function go(tab, page, title) {
    await tab.click("#menu a", page);
    await shows(tab, "#main", title);
}
async function say(tab, text) {
    await tab.type("#chat-text", text);
    await tab.click("#chat-form button");
    await shows(tab, ".log", text);
}

inBrowser("every page stays as it was loaded", async () => {
    const tab = await signUp("Nova");
    await world.server.patch("game_planets", tab.planet, {
        units: { light_fighter: 100, small_cargo: 5, rocket_launcher: 3 },
        buildings: { shipyard: 4, robot_factory: 3, solar_plant: 9, research_lab: 3 },
        resources: { metal: 90000, crystal: 90000, deuterium: 90000 },
    });
    // The first click is on the page that is open: it must not still show the old stores.
    await tab.open(await tab.run("return location.href"));
    const pages = await tab.run(
        `return [...document.querySelectorAll("#menu > a")].map((link) => link.innerText)`,
    );
    assert.equal(pages.length, 12);
    // Everything that is on the page has to be there a while later, whether
    // the page came by a click or by its address.
    const parts = `return [...document.querySelectorAll("#main h2, #main form, #menu > a, .hud, .log, .tabs")]
        .map((element) => element.tagName + " " + element.innerText.slice(0, 12))`;
    for (const page of pages) {
        await tab.click("#menu a", page);
        await until(async () => (await tab.text("#menu a[aria-current]")) === page, { what: page });
        for (const how of ["click", "address"]) {
            if (how === "address") await tab.open(await tab.run("return location.href"));
            await quiet(tab);
            const before = await tab.run(parts);
            assert.ok(before.length > 13, `${page}: ${before}`);
            await Bun.sleep(700);
            assert.deepEqual(await tab.run(parts), before, `${page} by ${how}`);
        }
    }
    await tab.close();
});

inBrowser("what was too dear can be ordered once the stores have filled", async () => {
    const button = (tab, id) =>
        tab.run(`const button = document.querySelector("#card-${id} button");
            return { disabled: button.disabled,
                short: document.querySelectorAll("#card-${id} .short").length };`);
    const dear = { disabled: true, short: 1 };
    const payable = { disabled: false, short: 0 };
    // Each on a planet of its own: a building that is finished loads the page again.
    for (const [name, page, title, id, order, lacking, have] of [
        ["Mira", "buildings", "Robot factory", "robot_factory", "Build 1", "metal", 100],
        ["Atria", "research", "Energy technology", "energy_technology", "Research 1", "crystal", 500],
    ]) {
        const tab = await signUp(name);
        // All but 300 metal or crystal, which the mines bring within seconds.
        await world.server.patch("game_planets", tab.planet, {
            buildings: { metal_mine: 5, crystal_mine: 5, solar_plant: 12, research_lab: 1 },
            resources: { metal: 5000, crystal: 5000, deuterium: 5000, [lacking]: have },
            updatedAt: Date.now(),
        });
        await tab.open(`${tab.base}/p/${tab.planet}/${page}`);
        assert.deepEqual(await button(tab, id), dear);
        // The same elements all along: nothing may have loaded them again.
        await tab.run(`document.querySelector("#card-${id}").same = true`);
        await until(async () => !(await button(tab, id)).disabled, { what: `${id} to be payable` });
        assert.deepEqual(await button(tab, id), payable);
        assert.equal(await tab.run(`return document.querySelector("#card-${id}").same`), true);
        await tab.click(`#card-${id} button`, order);
        await shows(tab, ".queue", title);
        assert.equal(await tab.text("#main .error"), null);
        await tab.close();
    }
});

inBrowser("the stores show what comes in an hour, and when they are full", async () => {
    const tab = await signUp("Lyra");
    await world.server.patch("game_planets", tab.planet, {
        buildings: { metal_mine: 5, crystal_mine: 5, solar_plant: 12 },
        // Stores without a building hold 10,000: metal is full within seconds.
        resources: { metal: 9800, crystal: 0, deuterium: 0 },
        updatedAt: Date.now(),
    });
    await tab.open(await tab.run("return location.href"));
    assert.match(await tab.text(".hud .metal .rate"), /^\+[\d,]{5,} an hour$/);
    assert.match(await tab.text(".hud .crystal .rate"), /^\+[\d,]{5,} an hour$/);
    assert.equal(await tab.text(".hud .deuterium .rate"), "0 an hour");
    assert.match(await tab.text(".hud .energy .rate"), /^[\d,]+ made, [\d,]+ used$/);
    if (process.env.GAME_SHOTS) await tab.screenshot(`${process.env.GAME_SHOTS}/stores.png`);
    await shows(tab, ".hud .metal .rate", "stores full");
    assert.match(await tab.text(".hud .crystal .rate"), /an hour$/);
    await tab.close();
});

inBrowser("the menu counts the reports that came since the list was seen", async () => {
    const tab = await signUp("Carina");
    const badge = "#menu [hx-get$='parts/unseen'] .badge";
    const none = () => until(async () => (await tab.text(badge)) === null, { what: "no badge" });
    // The welcome.
    assert.equal(await tab.text(badge), "1");
    await go(tab, "Reports", "Welcome");
    await none();
    // One comes while the player is elsewhere: research is finished.
    await world.server.patch("game_planets", tab.planet, {
        buildings: { research_lab: 3 },
        resources: { metal: 9000, crystal: 9000, deuterium: 9000 },
    });
    await go(tab, "Research", "Energy technology");
    assert.equal(await tab.text(badge), null);
    await tab.click("#card-energy_technology button", "Research 1");
    await shows(tab, badge, "1");
    if (process.env.GAME_SHOTS) await tab.screenshot(`${process.env.GAME_SHOTS}/badge.png`);
    await go(tab, "Reports", "Energy technology");
    await none();
    // One that comes onto the list in front of the player has been seen, too.
    await tab.run(`htmx.ajax("POST", "${tab.base}/p/${tab.planet}/research",
        { values: { tech: "computer_technology" }, swap: "none" })`);
    await shows(tab, "#main .reports", "Computer technology");
    await none();
    assert.equal((await world.server.document("game_inbox", "carina")).unseen, 0);
    // "seen" often comes while the badge loads; it must not be lost (game.js, asks).
    for (let n = 1; n <= 8; n += 1) {
        await world.server.patch("game_inbox", "carina", { unseen: 1 });
        await world.server.admin("PUT", `/api/data/game/game_reports/quick-${n}`, {
            playerId: "carina",
            kind: "landed",
            title: `Quick report ${n}`,
            at: Date.now(),
            read: false,
            details: {},
        });
        await shows(tab, "#main .reports", `Quick report ${n}`);
        await Bun.sleep(600);
        assert.equal(await tab.text(badge), null, `after report ${n}`);
    }
    await tab.close();
});

inBrowser("a fleet is sent with the form, and the page follows it", async () => {
    const tab = await signUp("Rigel");
    await world.server.patch("game_planets", tab.planet, {
        units: { light_fighter: 100 },
        resources: { metal: 0, crystal: 0, deuterium: 90000 },
    });
    await go(tab, "Fleet", "Launch");
    await tab.type("[name=type]", "attack");
    await tab.type("[name=to]", "1:1:13");
    await tab.type("[name='ship.light_fighter']", "60");
    await until(async () => /Flight \d+/.test(await tab.text("#estimate")), {
        what: "the estimate",
    });
    await tab.type("[name=to]", "");
    await until(async () => (await tab.text("#estimate")) === "", { what: "no estimate" });
    assert.ok(await tab.text("#fleet-form"));
    await tab.type("[name=to]", "1:1:13");
    await tab.click("#fleet-form button", "");
    await shows(tab, "#main", "The fleet is on its way");
    await shows(tab, ".missions", "Attack");
    await shows(tab, "#main", "No fleets in the air", 40);
    assert.ok(await tab.text("#fleet-form"));
    await tab.close();
});

inBrowser("a standing order is filled in, paused and deleted", async () => {
    const tab = await signUp("Rhea");
    await world.server.patch("game_planets", tab.planet, {
        units: { small_cargo: 1 },
        resources: { metal: 9000, crystal: 9000, deuterium: 9000 },
    });
    await tab.open(`${tab.base}/p/${tab.planet}/fleet`);
    const [pirates] = (await world.server.all("game_planets")).filter(
        ({ data }) => data.ownerId === "pirates",
    );
    await tab.click("#main summary", "New standing order");
    await tab.type('#standing-form [name="to"]', pirates.id.replaceAll("-", ":"));
    // More ships than there are: it waits for them.
    await tab.run(`const form = document.querySelector("#standing-form");
        form.elements["ship.small_cargo"].value = 2;
        form.elements["cargo.metal"].value = 500;`);
    await tab.click("#standing-form button", "Repeat");
    await shows(tab, ".standing", "Waits until the planet has 2 Small cargo");
    await tab.click(".standing button", "Pause");
    await shows(tab, ".standing", "Paused");
    await tab.click(".standing button", "Resume");
    await shows(tab, ".standing", "Waits until");
    await tab.close();
});

inBrowser("the map: planets to click, a window to act in, ships that fly", async () => {
    const [vega, orion] = [await signUp("Vega"), await signUp("Orion")];
    await world.server.patch("game_planets", vega.planet, {
        units: { light_fighter: 100 },
        resources: { metal: 0, crystal: 0, deuterium: 90000 },
    });
    const drawn = (tab, id) =>
        until(() => tab.run(`return window.game.map?.probe?.planet("${id}") ?? null`), {
            what: `${id} on the map`,
        });
    const flights = (tab) => tab.run("return game.map.probe.flights()");
    const view = () => vega.run("return game.map.probe.view()");
    const pointer = (events) =>
        vega.run(`
            const canvas = document.querySelector("#map canvas");
            for (const [type, clientX, clientY] of ${JSON.stringify(events)})
                canvas.dispatchEvent(new PointerEvent(type, { bubbles: true, pointerId: 1,
                    button: type === "pointermove" ? -1 : 0, clientX, clientY }));`);
    const press = ({ x, y }) =>
        pointer([
            ["pointerdown", x, y],
            ["pointerup", x, y],
        ]);
    await go(vega, "Galaxy", "Galaxy 1");

    // A planet opens a card beside it.
    const home = await drawn(vega, orion.planet);
    assert.deepEqual([home.title, home.kind], ["Homeworld", "other"]);
    await press(home);
    await shows(vega, "#place", "Orion");
    assert.match(await vega.text("#place .actions"), /spy\s+attack\s+transport/);

    // Dragged and zoomed. A drag chooses nothing, and new data leave the view alone.
    const first = await view();
    const { x, y } = home;
    await pointer([
        ["pointerdown", x, y],
        ["pointermove", x - 80, y],
        ["pointerup", x - 80, y],
    ]);
    await vega.click("[data-map=in]");
    const moved = await view();
    assert.ok(moved.x > first.x && moved.unit < first.unit, JSON.stringify([first, moved]));
    await orion.type(".planet [name=name]", "New Rigel");
    await orion.click(".planet button", "Rename");
    await until(async () => (await drawn(vega, orion.planet)).title === "New Rigel", {
        what: "the new name on the map",
    });
    await shows(vega, "#place", "New Rigel");
    assert.deepEqual(await view(), moved);

    // An action opens a window; a refusal is shown in it, and what was typed stays.
    await go(orion, "Galaxy", "Galaxy 1");
    await vega.front();
    const address = await vega.run("return location.href");
    const open = () => vega.run(`return document.querySelector("#modal").open`);
    await vega.click("#place .actions a", "transport");
    await shows(vega, "#modal", "Transport");
    assert.equal(await open(), true);
    await vega.type("#modal [name='ship.light_fighter']", "5");
    await vega.type("#modal [name=percent]", "50");
    await vega.type("#modal [name='cargo.metal']", "99999");
    await vega.click("#modal .main");
    await shows(vega, "#modal .problem", "does not fit");
    assert.equal(
        await vega.run(`return document.querySelector("[name='ship.light_fighter']").value`),
        "5",
    );
    await vega.type("#modal [name='cargo.metal']", "0");
    if (process.env.GAME_SHOTS) await vega.screenshot(`${process.env.GAME_SHOTS}/modal.png`);
    await vega.click("#modal .main");
    await shows(vega, "#toasts", "The fleet is on its way");
    assert.equal(await open(), false);
    assert.equal(await vega.run("return location.href"), address);

    // The ship is on both maps, without a reload, and moves by itself.
    const [mine] = await until(async () => {
        const found = await flights(vega);
        return found[0]?.text && found;
    });
    assert.deepEqual([mine.kind, mine.ship], ["mine", "light_fighter"]);
    assert.match(mine.text, /^Transport \d+s$/);
    await until(async () => (await flights(vega))[0]?.x !== mine.x, {
        seconds: 3,
        what: "it to move",
    });
    if (process.env.GAME_SHOTS) await vega.screenshot(`${process.env.GAME_SHOTS}/map.png`);
    await orion.front();
    const [theirs] = await until(async () => {
        const found = await flights(orion);
        return found[0]?.text && found;
    });
    assert.deepEqual([theirs.kind, theirs.ship], ["other", null]);
    for (const tab of [vega, orion])
        await until(async () => (await flights(tab)).length === 0, {
            seconds: 40,
            what: "an empty map",
        });

    await vega.front();
    // The table is a tab of its own, and the map is there again afterwards.
    await vega.click(".tabs a", "Table");
    await shows(vega, "#main", "previous");
    assert.equal(await vega.run(`return document.querySelector("#map")`), null);
    await vega.click(".actions a", "attack");
    await shows(vega, "#modal", "Attack");
    await vega.click("#modal .close");
    assert.equal(await open(), false);
    await vega.click(".tabs a", "Map");
    await until(() => vega.run(`return Boolean(document.querySelector("#map canvas"))`));
    assert.deepEqual(await view(), moved);
    await vega.click("[data-map=all]");
    if (process.env.GAME_SHOTS) {
        await Bun.sleep(800);
        await vega.screenshot(`${process.env.GAME_SHOTS}/map-all.png`);
    }

    // A page from before a deployment loads the next page as a whole.
    await vega.run(`document.querySelector("#app").setAttribute("hx-headers", '{"X-Game-Version":"old"}');
        window.old = true;`);
    await vega.click("#menu a", "Reports");
    await until(() =>
        vega.run(`return !window.old && location.pathname.endsWith("/reports")`).catch(() => false),
    );
    await vega.close();
    await orion.close();
});

inBrowser("two commanders chat, and see each other come and go", async () => {
    const [ann, ben] = [await signUp("Ann"), await signUp("Ben")];
    const unread = "#menu [hx-get$='parts/unread'] .badge";
    await go(ann, "Chat", "Commanders");
    const mark = (id) =>
        ann.run(`return document.querySelector("[sse-swap=status-${id}] i")?.className`);
    await until(async () => (await mark("ben")) === "online", { what: "Ben to be online" });

    await go(ben, "Chat", "Commanders");
    await say(ann, "Hello <i>Ben</i>");
    await shows(ben, ".log", "Hello <i>Ben</i>");
    // The page has it already, and the stream sends the latest events again.
    await ben.open(await ben.run("return location.href"));
    await Bun.sleep(1000);
    assert.equal(await ben.run(`return document.querySelectorAll(".log li").length`), 1);

    // A private message reaches Ben on another page.
    await go(ben, "Overview", "Construction");
    // In front: a browser delays the timers of other tabs, which parts of a page wait with.
    await ann.front();
    await ann.click(".commanders a", "Ben");
    await shows(ann, ".chat h2", "Ben");
    await say(ann, "Peace?");
    await ben.front();
    await shows(ben, "#toasts", "Peace?");
    await shows(ben, unread, "1");
    await ben.click("#toasts a", "answer");
    await shows(ben, ".log", "Peace?");
    await until(async () => (await ben.text(unread)) === null, { what: "no badge" });
    assert.equal(await ben.run(`return document.querySelectorAll("#menu").length`), 1);
    await say(ben, "Agreed.");
    await ann.front();
    await shows(ann, ".log", "Agreed.");
    if (process.env.GAME_SHOTS) {
        await ann.screenshot(`${process.env.GAME_SHOTS}/chat-private.png`);
        await go(ann, "Chat", "Everyone");
        await ann.screenshot(`${process.env.GAME_SHOTS}/chat.png`);
        await go(ann, "Chat", "Everyone");
    }

    await ben.close();
    await until(async () => (await mark("ben")) === "offline", { what: "Ben to be offline" });
    await ann.close();
});

inBrowser("the administrator saves the settings", async () => {
    const tab = await browser.tab();
    const url = new URL(`${world.server.url}/fn/game/game-admin/`);
    Object.assign(url, { username: "admin", password: "admin" });
    await tab.open(url.href);
    await tab.type("[name=protectionHours]", "48");
    if (process.env.GAME_SHOTS) await tab.screenshot(`${process.env.GAME_SHOTS}/admin.png`);
    await tab.click("form button.main", "Save");
    await until(async () => /Saved/.test((await tab.text(".notice").catch(() => "")) ?? ""), {
        what: "the answer",
    });
    const { protectionHours } = await world.server.document("game_settings", "universe");
    assert.equal(protectionHours, 48);
    await tab.close();
});

inBrowser("the page opens by itself with the round", async () => {
    const tab = await signUp("Early");
    await world.server.patch("game_rounds", "current", { opensAt: Date.now() + 4000 });
    await tab.open(`${tab.base}/p/${tab.planet}/buildings`);
    await shows(tab, "#main", "opens in");
    await until(async () => !(await tab.text("#main")).includes("opens in"), {
        what: "the round to open",
    });
    await shows(tab, "#main", "Metal mine");
});

inBrowser("no script failed, and no function", async () => {
    assert.deepEqual(browser.errors, []);
    assert.deepEqual(await failures(), []);
});
