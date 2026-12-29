// How the platform does under the game: `bun bench/load.js [--players 100]
// [--seconds 8] [--clients 16]`. Starts a server of its own, signs up the
// players, opens a page's event stream for each, and measures:
//
//   pages    concurrent htmx requests for page parts, streams open
//   mixed    the same with one order in five requests: writers against readers
//   push     from an order's transaction to the event in the player's browser
//   burst    one building per player, ordered together and so done within
//            moments of each other: how late the pages hear of it
//   restart  kill -9 with every building under construction
import { Commander } from "../e2e/commander.js";
import { Server, until } from "../e2e/server.js";

const option = (name, fallback) => {
    const at = process.argv.indexOf(`--${name}`);
    return at < 0 ? fallback : Number(process.argv[at + 1]);
};
const PLAYERS = option("players", 100);
const SECONDS = option("seconds", 8);
const CLIENTS = option("clients", 16);

const summary = (times) => {
    const sorted = times.toSorted((a, b) => a - b);
    const at = (part) =>
        Math.round(sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * part))]);
    return sorted.length === 0
        ? "none"
        : `p50 ${at(0.5)} ms, p95 ${at(0.95)} ms, p99 ${at(0.99)} ms, max ${at(1)} ms (${sorted.length})`;
};
const line = (name, text) => console.log(`${name.padEnd(9)}${text}`);
const pick = (list) => list[Math.floor(Math.random() * list.length)];

/** Runs `work` in CLIENTS loops for SECONDS. */
async function load(work) {
    const times = [];
    const statuses = {};
    const end = performance.now() + SECONDS * 1000;
    await Promise.all(
        Array.from({ length: CLIENTS }, async () => {
            while (performance.now() < end) {
                const from = performance.now();
                const { status } = await work();
                times.push(performance.now() - from);
                statuses[status] = (statuses[status] ?? 0) + 1;
            }
        }),
    );
    return `${Math.round(times.length / SECONDS)} requests/s, ${summary(times)}, statuses ${JSON.stringify(statuses)}`;
}

const server = await Server.start({ deploy: ["--speed", "1000", "--pirates", "20"] });
try {
    const names = Array.from({ length: PLAYERS }, (_, n) => `Bench${n}`);
    const players = [];
    const from = performance.now();
    await Promise.all(
        Array.from({ length: 4 }, async () => {
            for (let name = names.pop(); name; name = names.pop())
                players.push(await Commander.register(server, name));
        }),
    );
    line("sign-up", `${players.length} players in ${Math.round(performance.now() - from)} ms`);
    for (const one of players)
        await server.patch("game_planets", one.planet, {
            resources: { metal: 5000000, crystal: 5000000, deuterium: 5000000 },
            buildings: { robot_factory: 2, solar_plant: 10, metal_mine: 8 },
        });
    await Promise.all(players.map((one) => Promise.race([one.listen(), Bun.sleep(2000)])));
    const listening = players.filter((one) => !one.streamError);
    line(
        "streams",
        `${listening.length} open, ${players.length - listening.length} refused ${players.find((one) => one.streamError)?.streamError.message ?? ""}`,
    );

    const part = (one) => one.get(`/p/${one.planet}/parts/${pick(["buildings", "fleets", "hud"])}`);
    line("pages", await load(() => part(pick(players))));

    const pushes = [];
    line(
        "mixed",
        await load(async () => {
            const one = pick(listening);
            if (Math.random() > 0.2 || one.ordering) return part(one);
            one.ordering = true;
            const seen = one.events.length;
            const sent = Date.now();
            const answer = await one.order("rename", { name: `P${sent % 100000}` });
            if (answer.status === 200)
                pushes.push(
                    until(() => one.events.slice(seen).find(({ type }) => type === "planet"), {
                        seconds: 20,
                    })
                        .then(({ at }) => at - sent)
                        .catch(() => 20000),
                );
            one.ordering = false;
            return answer;
        }),
    );
    line("push", summary(await Promise.all(pushes)));

    async function burst(name, between = async () => {}) {
        const from = new Map(listening.map((one) => [one, one.events.length]));
        const ordering = [...listening];
        await Promise.all(
            Array.from({ length: CLIENTS }, async () => {
                for (let one = ordering.pop(); one; one = ordering.pop())
                    await one.mustOrder("build", { building: "crystal_mine" });
            }),
        );
        const waiting = [];
        await Promise.all(
            listening.map(async (one) => {
                const { queue } = await server.document("game_planets", one.planet);
                if (queue.length > 0) waiting.push({ one, due: queue[0].finishesAt });
            }),
        );
        const readAt = Date.now();
        await between();
        // The event is looked for from before the order: it may come while the
        // planets are being read.
        const heard = ({ one, due }) =>
            one.events.slice(from.get(one)).find(({ type, at }) => type === "planet" && at >= due);
        const late = [];
        let early = 0;
        await Promise.all(
            waiting.map(async (each) => {
                const event = await until(() => heard(each), { seconds: 40 }).catch(() => null);
                if (!event) {
                    const planet = await server.document("game_planets", each.one.planet);
                    line(name, `never heard of: due ${each.due} ${JSON.stringify(planet)}`);
                    return;
                }
                late.push(event.at - each.due);
                if (event.at <= readAt) early += 1;
            }),
        );
        line(
            name,
            `buildings heard of after their time: ${summary(late)}, never ${waiting.length - late.length}, while reading ${early}`,
        );
    }
    await burst("burst");
    await burst("restart", async () => {
        await server.kill();
        await server.boot();
    });
    const { invocations } = await server.admin(
        "GET",
        "/api/invocations/game?status=failed&limit=100",
    );
    line(
        "failures",
        JSON.stringify(
            Object.entries(
                Object.groupBy(
                    invocations,
                    (one) => `${one.function}: ${one.status} ${one.error?.message ?? ""}`,
                ),
            ).map(([what, all]) => `${all.length}x ${what}`),
        ),
    );
    for (const one of players) one.close();
} catch (error) {
    console.error(
        error,
        `\nserver exit code: ${server.process.exitCode} ${server.process.signalCode}\n${server.log().slice(-3000)}`,
    );
    process.exitCode = 1;
} finally {
    await server.stop();
}
process.exit(process.exitCode ?? 0);
