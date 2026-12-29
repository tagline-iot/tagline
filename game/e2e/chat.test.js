// Chat and who is online, over HTTP and SSE.
import assert from "node:assert/strict";
import { test } from "bun:test";
import { Commander } from "./commander.js";
import { until } from "./server.js";
import { failures, useServer, world } from "./support.js";

useServer();

/** A commander with the page's stream open, and one more on the world channel. */
async function join(name) {
    const commander = await Commander.register(world.server, name);
    await commander.listen();
    const page = await commander.open(`/p/${commander.planet}/chat`);
    const ear = new Commander(world.server, name);
    ear.stream = /sse-connect="([^"]*\/world\?[^"]+)"/.exec(page.text)[1].replaceAll("&amp;", "&");
    await ear.listen();
    commander.world = ear;
    return commander;
}
const leave = (commander) => {
    commander.close();
    commander.world.close();
};
const part = async (commander, path) =>
    (await commander.get(`/p/${commander.planet}/parts/${path}`)).text;

test("everyone hears the room, and nobody but two hears a conversation", async () => {
    const [ann, ben, eve] = [await join("Ann"), await join("Ben"), await join("Eve")];
    await ann.mustOrder("say", { text: "  Hello <b>there</b>\u0007 " });
    for (const one of [ann, ben, eve]) {
        const { data } = await until(() => one.world.heard("chat"), { what: "the message" });
        assert.match(data, /<b>Ann<\/b> <span>Hello &lt;b&gt;there&lt;\/b&gt;<\/span>/);
    }
    assert.match(await part(eve, "log"), /Hello &lt;b&gt;there/);

    await ann.mustOrder("say?with=ben", { text: "Attack Eve at dawn" });
    await until(() => ben.heard("toast", "Attack Eve at dawn"));
    await until(() => ben.heard("dm") && ann.heard("dm"));
    assert.match(await part(ben, "unread"), /1 unread/);
    assert.match(await part(ben, "conversations"), /1 unread/);
    assert.match(await part(ben, "log?with=ann"), /Attack Eve at dawn/);
    // Now it is read, and every page of Ben's is told so.
    assert.doesNotMatch(await part(ben, "unread"), /\d unread/);
    await until(() => ben.events.filter(({ type }) => type === "dm").length === 2);

    // Whatever Eve asks for, it is one of her own rooms.
    for (const path of ["log", "log?with=ann", "log?with=ben", "conversations", "unread"])
        assert.doesNotMatch(await part(eve, path), /dawn/, path);
    assert.equal((await eve.get(`/p/${eve.planet}/parts/log?with=ann:ben`)).status, 404);
    for (const { data } of [...eve.events, ...eve.world.events]) assert.doesNotMatch(data, /dawn/);
    [ann, ben, eve].forEach(leave);
});

test("what may not be said", async () => {
    const flo = await Commander.register(world.server, "Flo");
    const say = async (text, path = "say") => {
        const answer = await flo.order(path, { text });
        return answer.status === 200 ? "said" : `${answer.status} ${flo.error(answer)}`;
    };
    assert.equal(await say("  "), "422 Write something first.");
    assert.equal(await say("x".repeat(301)), "422 A message has at most 300 characters.");
    for (const nobody of ["nobody", "pirates", "flo"])
        assert.match(await say("Hi", `say?with=${nobody}`), /^404/);
    const burst = await Promise.all([1, 2, 3, 4, 5, 6, 7].map((n) => say(`Line ${n}`)));
    assert.equal(burst.filter((answer) => answer === "said").length, 5);
    assert.ok(burst.includes("422 Not so fast. Wait a few seconds."));
});

test("a commander is online while a page is open, over a killed server too", async () => {
    const gus = await join("Gus");
    const hal = await join("Hal");
    const mark = (text, id) =>
        new RegExp(`sse-swap="status-${id}"[^>]*><i\\s+class="(\\w+)"`).exec(text)?.[1];
    const heard = (kind) => gus.world.heard("status-hal", `class="${kind}"`);
    await until(() => heard("online"), { what: "Hal to be online" });
    assert.equal(mark(await part(gus, "commanders"), "hal"), "online");

    // The next page follows at once: nobody is told that Hal left.
    hal.close();
    await hal.reader;
    await hal.listen();
    await Bun.sleep(5000);
    assert.equal(heard("offline"), undefined);

    gus.world.events.length = 0;
    leave(hal);
    await until(() => heard("offline"), { what: "Hal to be offline" });
    assert.equal(mark(await part(gus, "commanders"), "hal"), "offline");

    // A server that is killed hears of no page that closes.
    const ivy = await join("Ivy");
    await until(async () => mark(await part(gus, "commanders"), "ivy") === "online");
    await world.server.kill();
    leave(ivy);
    await world.server.boot();
    assert.equal(mark(await part(gus, "commanders"), "ivy"), "offline");
    await until(() => gus.world.heard("status-gus", 'class="online"'), { what: "Gus again" });
    leave(gus);
});

test("nothing failed on the way", async () => {
    assert.deepEqual(await failures(), []);
});
