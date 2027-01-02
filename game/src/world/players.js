// Players: signing up, their research, and the founding of planets.
import { randomUUID } from "tagline:crypto";
import { start } from "tagline:workflow";
import { costOf, missing, researchTime } from "../rules/build.js";
import { planetId } from "../rules/fleet.js";
import { survey } from "../rules/galaxy.js";
import { levelOf, levelTraits } from "../rules/level.js";
import { objectOf } from "../rules/objects.js";
import { protectionMs } from "../rules/protection.js";
import { addTraits, CHARACTERS, faceOf, RACES, traitsOf } from "../rules/people.js";
import { covers, subtract, total } from "../rules/resources.js";
import { randomFrom } from "../rules/random.js";
import { learn } from "./experience.js";
import { tell } from "./live.js";
import { chart } from "./map.js";
import { ownPlanet, planetNow, savePlanet } from "./planets.js";
import { report } from "./reports.js";
import { roundOf } from "./rounds.js";
import { ACCOUNTS, PIRATES, PLANETS, PLAYERS, read, refuse, SETTINGS } from "./store.js";

const NAME = /^[A-Za-z][A-Za-z0-9_-]{2,19}$/;

/** A player's id: the name in lower case. It is also the name of their stream channel. */
export function playerIdOf(name) {
    const text = String(name ?? "").trim();
    return NAME.test(text) ? text.toLowerCase() : null;
}

/**
 * The player with a finished research applied, not saved; `finished` names it.
 * `face` follows from race and character, `traits` from these and the `level`.
 */
export function playerNow(tx, id, now) {
    const stored = read(tx, PLAYERS, id);
    if (!stored) return null;
    const level = levelOf(stored.experience);
    const traits = addTraits(traitsOf(stored), levelTraits(level));
    const player = { id, ...stored, level, traits, face: faceOf(stored) };
    const { researching } = stored;
    if (!researching || researching.finishesAt > now) return player;
    return {
        ...player,
        research: { ...stored.research, [researching.tech]: researching.level },
        researching: null,
        finished: researching,
    };
}

/**
 * Changes some fields of a player. A patch, not the whole document: `player`
 * objects from playerNow() hold a finished research that only
 * completeResearch() may write.
 */
export function updatePlayer(tx, id, patch) {
    tx.db.update(PLAYERS, id, patch);
    tell(tx, id, "planet");
}

/** A new planet document. */
export function foundPlanet(
    tx,
    coordinate,
    owner,
    { name, home = false, resources, now, ...rest },
) {
    const id = planetId(coordinate);
    tx.db.create(PLANETS, id, {
        ownerId: owner.id,
        ownerName: owner.name,
        ownerFace: owner.face ?? null,
        ...coordinate,
        name,
        home,
        ...survey(coordinate.position, randomFrom(id), { home }),
        buildings: {},
        units: {},
        resources,
        updatedAt: now,
        queue: [],
        yard: [],
        runs: {},
        battle: null,
        dueAt: 0,
        ...rest,
    });
    return id;
}

// Homes fill the universe system by system, two to a system, in temperate
// orbits; places that are taken are passed over.
const HOME_ORBITS = [8, 5, 10, 6, 9, 4];

function findHome(tx, { galaxies, systems }) {
    let next = read(tx, SETTINGS, "homes")?.next ?? 0;
    for (; ; next += 1) {
        const index = Math.floor(next / 2);
        const coordinate = {
            galaxy: 1 + Math.floor(index / systems),
            system: 1 + (index % systems),
            position: HOME_ORBITS[(index * 2 + (next % 2)) % HOME_ORBITS.length],
        };
        if (coordinate.galaxy > galaxies) refuse("The universe is full.");
        if (read(tx, PLANETS, planetId(coordinate))) continue;
        tx.db.set(SETTINGS, "homes", { next: next + 1 });
        return coordinate;
    }
}

function checkIdentity(race, character) {
    if (!Object.hasOwn(RACES, race)) refuse("Choose one of the races.");
    if (!Object.hasOwn(CHARACTERS, character)) refuse("Choose one of the characters.");
}

/** Creates the account, the player and the home planet. */
export function register(tx, { name, hash, race, character, universe, now }) {
    const id = playerIdOf(name);
    if (!id) refuse("A name has 3 to 20 letters, digits, - or _, and starts with a letter.");
    // Pirates and computer players have no account, but a name.
    if (id === PIRATES || read(tx, ACCOUNTS, id) || read(tx, PLAYERS, id))
        refuse("That name is taken.");
    checkIdentity(race, character);
    const player = { id, name: String(name).trim(), race, character };
    tx.db.create(ACCOUNTS, id, { hash, name: player.name });
    return settle(tx, player, { universe, now });
}

/** Someone with an account from an earlier round takes part in this one. */
export function join(tx, { id, race, character, universe, now }) {
    const account = read(tx, ACCOUNTS, id);
    if (!account || read(tx, PLAYERS, id)) refuse("You are in this round already.");
    checkIdentity(race, character);
    return settle(tx, { id, name: account.name ?? id, race, character }, { universe, now });
}

function countPeople(tx) {
    let count = 0;
    let cursor;
    do {
        const page = tx.db.query(PLAYERS, { limit: 100, cursor });
        count += page.docs.filter(({ id, data }) => id !== PIRATES && !data.bot).length;
        cursor = page.cursor;
    } while (cursor);
    return count;
}

function settle(tx, player, { universe, now }) {
    if (roundOf(tx).preparing) refuse("The next round is being prepared. Try again in a minute.");
    if (!universe.signup) refuse("Nobody can join at the moment.");
    if (universe.maxPlayers > 0 && countPeople(tx) >= universe.maxPlayers)
        refuse("The universe has as many players as it takes.");
    const { id } = player;
    const home = createPlayer(tx, player, { universe, now });
    report(tx, `${id}-welcome`, id, {
        kind: "welcome",
        title: `Welcome, commander ${player.name}`,
        at: now,
        planetId: home,
    });
    return { ...player, home };
}

/** The player and the home planet; returns the planet's id. */
export function createPlayer(tx, player, { universe, now, bot = false }) {
    const { id, name, race, character } = player;
    // Before the round opens nothing is produced and no time runs out.
    const since = Math.max(now, roundOf(tx).opensAt);
    const home = foundPlanet(
        tx,
        findHome(tx, universe),
        { id, name, face: faceOf(player) },
        {
            name: "Homeworld",
            home: true,
            resources: universe.startResources,
            now: since,
        },
    );
    tx.db.create(PLAYERS, id, {
        name,
        race,
        character,
        home,
        planets: [home],
        research: {},
        researching: null,
        fleets: 0,
        experience: 0,
        dueAt: 0,
        createdAt: now,
        // Computer players need none.
        ...(bot ? { bot } : { protectedUntil: since + protectionMs(universe) }),
    });
    chart(tx, home, read(tx, PLANETS, home));
    return home;
}

/**
 * Gives a race and a character to a player from before there were any. Once:
 * whoever has them keeps them.
 */
export function chooseIdentity(tx, { player, race, character, universe, now }) {
    if (player.race) refuse("You have chosen already.");
    checkIdentity(race, character);
    // What was produced until now was produced without the traits.
    for (const id of player.planets) {
        const current = planetNow(tx, id, universe, now);
        const planet = { ...current.planet, ownerFace: faceOf({ race, character }) };
        savePlanet(tx, id, planet, current.events);
    }
    updatePlayer(tx, player.id, { race, character });
}

/** Starts a research in the laboratory of one planet, which pays for it. */
export function orderResearch(tx, { planetId: from, player, tech, universe, now }) {
    if (objectOf(tech)?.kind !== "research") refuse("There is no such research.");
    if (player.researching) refuse("Your scientists are busy with another research.");
    // Finished, but its workflow step has not run yet.
    if (player.finished) completeResearch(tx, player, universe);
    const { planet, events } = ownPlanet(tx, from, player.id, universe, now);
    if (missing(tech, planet.buildings, player.research).length > 0)
        refuse(`${objectOf(tech).title} is not available yet.`);
    const level = (player.research[tech] ?? 0) + 1;
    const cost = costOf(tech, level);
    if (!covers(planet.resources, cost))
        refuse(`Not enough resources for ${objectOf(tech).title} level ${level}.`);
    const finishesAt =
        now + researchTime(tech, level, planet.buildings.research_lab, universe, player.traits);
    savePlanet(tx, from, { ...planet, resources: subtract(planet.resources, cost) }, events);
    followResearch(tx, player.id, { tech, level, startedAt: now, finishesAt });
}

function followResearch(tx, id, researching) {
    const run = randomUUID();
    const until = researching.finishesAt;
    start("game-queue", { queue: "research", id, until }, { runId: run });
    updatePlayer(tx, id, { researching, researchRun: run, dueAt: until });
}

function completeResearch(tx, player, universe) {
    const { id, finished } = player;
    // Planets produce with the old level until the moment it was finished.
    for (const planet of player.planets) {
        const before = planetNow(tx, planet, universe, finished.finishesAt - 1);
        if (before) savePlanet(tx, planet, before.planet, before.events);
    }
    learn(tx, id, total(costOf(finished.tech, finished.level)), finished.finishesAt);
    updatePlayer(tx, id, {
        research: { [finished.tech]: finished.level },
        researching: null,
        dueAt: 0,
    });
    report(tx, `${id}-${finished.tech}-${finished.level}`, id, {
        kind: "research",
        title: `${objectOf(finished.tech).title} level ${finished.level} is researched`,
        at: finished.finishesAt,
    });
}

/** A step of the game-queue workflow for research; returns the next deadline or null. */
export function followPlayer(tx, { id, run, universe, now }) {
    const player = playerNow(tx, id, now);
    if (!player || player.researchRun !== run) return null;
    if (!player.finished) return player.researching?.finishesAt ?? null;
    completeResearch(tx, player, universe);
    return null;
}

/** Starts a new run for a research whose deadline has passed unnoticed. */
export function repairPlayer(tx, { id }) {
    const stored = read(tx, PLAYERS, id);
    if (stored?.researching) followResearch(tx, id, stored.researching);
}
