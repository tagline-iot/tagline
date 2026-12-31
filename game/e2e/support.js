// What the tests of the game share: a server per file, and commanders who do
// not have to wait for their first million.
import { afterAll, beforeAll, setDefaultTimeout } from "bun:test";
import { Commander } from "./commander.js";
import { Server } from "./server.js";

// A test that times out also ends the server: bun stops its child processes.
setDefaultTimeout(100_000);

export const world = { server: null };

/** Starts the file's server before its tests and stops it after them. */
export function useServer({ speed = 5000, env, deploy: more = [] } = {}) {
    beforeAll(async () => {
        const deploy = ["--speed", String(speed), "--round-ms", "200", "--pirates", "8", ...more];
        world.server = await Server.start({ deploy, env });
    });
    afterAll(() => world.server?.stop());
}

export const planetOf = (commander) => world.server.document("game_planets", commander.planet);
export const playerOf = (commander) => world.server.document("game_players", commander.id);

const RICH = {
    resources: { metal: 9000000, crystal: 9000000, deuterium: 9000000 },
    buildings: {
        metal_mine: 10,
        crystal_mine: 10,
        solar_plant: 15,
        robot_factory: 5,
        shipyard: 8,
        research_lab: 8,
    },
};

/** A new commander with resources, buildings and `units`, listening to the page's stream. */
export async function rich(name, units = {}) {
    const commander = await Commander.register(world.server, name);
    await world.server.patch("game_planets", commander.planet, { ...RICH, units });
    await world.server.patch("game_players", commander.id, { protectedUntil: 0 });
    await commander.listen();
    return commander;
}

export async function missionsOf(...commanders) {
    const owners = commanders.map(({ id }) => id);
    const missions = await world.server.all("game_missions");
    return missions.filter(({ data }) => owners.includes(data.ownerId));
}

export async function reportsOf(commander) {
    const reports = await world.server.all("game_reports");
    return reports.filter(({ data }) => data.playerId === commander.id);
}

/** Keeps a computer player at its desk: at a test's pace it would come and go all the time. */
export const keepOnline = (id) =>
    world.server.patch("game_bots", id, { online: true, until: Date.now() + 3_600_000 });

/** The fields of the fleet form. */
export const fleet = (type, to, ships, more = {}) => ({
    type,
    to: to.replaceAll("-", ":"),
    percent: 100,
    ...Object.fromEntries(Object.entries(ships).map(([id, count]) => [`ship.${id}`, count])),
    ...more,
});

/** Invocations that failed, without the ones the workflow retries by design. */
export async function failures() {
    const { invocations } = await world.server.admin(
        "GET",
        "/api/invocations/game?status=failed&limit=100",
    );
    return invocations
        .filter(({ error }) => !/is already under attack$/.test(error?.message))
        .map(({ function: name, status, error }) => `${name}: ${status} ${error?.message}`);
}
