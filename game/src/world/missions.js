// Fleets in the air. A mission is a document while its ships fly and is
// deleted when they land; the game-mission workflow moves it along.
//
//   mission = { type, ownerId, ownerName, from, to, targetOwnerId, units,
//               cargo, status, departedAt, flightMs, arrivesAt, returnsAt, run }
//   standing is the id of the standing order that sent it, if one did
//   status  = "outbound" -> "fighting" (attack, conquer) -> "returning"
//             "outbound" -> "holding" (defend) -> "returning"
//
// A fleet that holds stays at an ally's planet until it is called back, and
// fights there: `battle` names the one it is in (world/battles.js).
// A convoy of the market (type "trade") has no ships and ends where it arrives.
//
// Units and cargo leave the planet in the transaction that starts the
// workflow, and come back in the one that deletes the mission, so ships are
// always in exactly one place.
import { randomUUID } from "tagline:crypto";
import { start } from "tagline:workflow";
import { countUnits, present } from "../rules/combat.js";
import { insight, probesLost, shotDown, spyLevel } from "../rules/espionage.js";
import {
    capacityOf,
    cargoSpace,
    fleetSlots,
    flightTime,
    fuelFor,
    parseCoordinate,
    planetId,
    showCoordinate,
} from "../rules/fleet.js";
import { areAllies, isAtPeace } from "../rules/friends.js";
import { planetLimit } from "../rules/galaxy.js";
import { loyaltyAt } from "../rules/loyalty.js";
import { objectOf, SHIPS } from "../rules/objects.js";
import { isProtected } from "../rules/protection.js";
import { randomFrom } from "../rules/random.js";
import { add, covers, fill, resources, subtract, total } from "../rules/resources.js";
import { isWithin } from "../rules/settings.js";
import { openBattle } from "./battles.js";
import { tell } from "./live.js";
import { chart } from "./map.js";
import { MAX_UNITS, ownPlanet, placeOf, planetNow, savePlanet } from "./planets.js";
import { foundPlanet, playerNow, updatePlayer } from "./players.js";
import { report } from "./reports.js";
import { DEBRIS, MISSIONS, PIRATES, PLANETS, PLAYERS, read, refuse } from "./store.js";
import { wage } from "./wars.js";

export const MISSION_TYPES = {
    attack: "Attack",
    transport: "Transport",
    deploy: "Deploy",
    defend: "Defend",
    spy: "Espionage",
    colonize: "Colonize",
    conquer: "Conquer",
    recycle: "Recycle",
};

/** With those nobody can order. */
export const MISSION_NAMES = { ...MISSION_TYPES, trade: "Trade convoy" };

const HOSTILE = new Set(["attack", "conquer", "spy"]);
const FRIENDLY = new Set(["transport", "defend", "trade"]);
export const isHostile = ({ type }) => HOSTILE.has(type);

// The allies' ships at one planet: with its own, a battle fits its limits.
const MOST_GUESTS = MAX_UNITS / 2;

/** Adds units to units. */
export function join(...groups) {
    const sum = {};
    for (const units of groups)
        for (const [id, count] of Object.entries(units ?? {})) sum[id] = (sum[id] ?? 0) + count;
    return present(sum);
}

/** Takes units from units. */
export function without(units, taken) {
    const left = { ...units };
    for (const [id, count] of Object.entries(taken)) left[id] = (left[id] ?? 0) - count;
    return present(left);
}

export function saveMission(tx, id, mission) {
    tx.db.set(MISSIONS, id, { ...mission, dueAt: nextStop(mission) });
    tell(tx, mission.ownerId, "fleet");
    if (HOSTILE.has(mission.type) || FRIENDLY.has(mission.type))
        tell(tx, mission.targetOwnerId, "fleet");
}

/** When the repair job should worry; 0 for a fleet that waits for its owner. */
function nextStop({ status, arrivesAt, returnsAt }) {
    if (status === "holding") return 0;
    return status === "outbound" ? arrivesAt : (returnsAt ?? arrivesAt);
}

/** The refusal a mission would meet at its target, or null. */
export function objection(tx, { type, player, units, target, planet, universe, now }) {
    const mine = planet?.ownerId === player.id;
    const owner = planet && { ...read(tx, PLAYERS, planet.ownerId), id: planet.ownerId };
    const ally = !mine && owner && areAllies(player, owner);
    if (ally && HOSTILE.has(type)) return `${owner.name} is your ally.`;
    if (!mine && owner && HOSTILE.has(type) && isAtPeace(player, owner.id))
        return `You have signed peace with ${owner.name}.`;
    if (!mine && HOSTILE.has(type) && isProtected(owner, now))
        return `${owner.name} is new here and still protected.`;
    switch (type) {
        case "attack":
            if (!planet) return "There is nothing to attack at that place.";
            return mine ? "You cannot attack your own planet." : null;
        case "spy":
            if (Object.keys(units).some((id) => id !== "espionage_probe"))
                return "Only espionage probes can spy.";
            if (!planet) return "There is nothing to spy on at that place.";
            return mine ? "You cannot spy on your own planet." : null;
        case "transport":
            return planet ? null : "There is no planet at that place.";
        case "defend":
            if (!planet) return "There is no planet at that place.";
            if (mine) return "Use Deploy for your own planets.";
            return ally
                ? null
                : "You can only defend allies: members of your alliance, or by a pact.";
        case "deploy":
            return mine ? null : "You can only deploy to your own planets.";
        case "colonize":
            if (!units.colony_ship) return "Send a colony ship.";
            if (planet) return "That place is taken.";
            if (!isWithin(target, universe)) return "That place is beyond the edge of the universe.";
            return player.planets.length < planetLimit(player.research)
                ? null
                : "Research astrophysics to hold more planets.";
        case "conquer":
            if (!planet) return "There is no planet at that place.";
            if (mine) return "That planet is yours already.";
            if (planet.home) return "A homeworld cannot be conquered.";
            if (!units.governor_ship) return "Send a governor ship.";
            return player.planets.length < planetLimit(player.research)
                ? null
                : "Research astrophysics to hold more planets.";
        case "recycle":
            if (!units.recycler) return "Send recyclers.";
            return read(tx, DEBRIS, planetId(target)) ? null : "There is no debris at that place.";
        default:
            return "There is no such mission.";
    }
}

/** Sends a fleet: `{ missionId, mission, exposed }`, exposed if it cost the sender the protection. */
export function sendFleet(tx, order) {
    const { planetId: from, player, type, to, percent, universe, now } = order;
    if (!Object.hasOwn(MISSION_TYPES, type)) refuse("There is no such mission.");
    const target = parseCoordinate(to);
    if (!target) refuse("Give a target such as 1:42:8.");
    const id = planetId(target);
    if (id === from) refuse("The fleet is already there.");
    if (![10, 20, 30, 40, 50, 60, 70, 80, 90, 100].includes(percent))
        refuse("The speed is 10 to 100 percent.");
    const { planet, events } = ownPlanet(tx, from, player.id, universe, now);

    const units = {};
    for (const [unit, count] of Object.entries(order.units)) {
        if (!count) continue;
        if (!SHIPS.includes(unit) || !Number.isSafeInteger(count) || count < 0)
            refuse("Choose how many ships to send.");
        if (count > (planet.units[unit] ?? 0))
            refuse(`There are not that many of ${objectOf(unit).title} here.`);
        units[unit] = count;
    }
    if (countUnits(units) === 0) refuse("Choose at least one ship.");
    if (player.fleets >= fleetSlots(player))
        refuse("Every fleet slot is in use; research computer technology for more.");

    const destination = planetNow(tx, id, universe, now)?.planet ?? null;
    const no = objection(tx, { type, player, units, target, planet: destination, universe, now });
    if (no) refuse(no);

    const cargo = { ...resources(), ...order.cargo };
    if (Object.values(cargo).some((amount) => !Number.isSafeInteger(amount) || amount < 0))
        refuse("Cargo is counted in whole units.");
    if (total(cargo) > cargoSpace(units, player.research, player.traits))
        refuse("The cargo does not fit in these ships.");
    const fuel = fuelFor(planet, target, units, player.research, percent, player.traits);
    const taken = add(cargo, resources(0, 0, fuel));
    if (!covers(planet.resources, taken))
        refuse(`Not enough resources: the flight burns ${fuel} deuterium.`);

    const flightMs = flightTime(
        planet,
        target,
        units,
        player.research,
        percent,
        universe,
        player.traits,
    );
    const missionId = randomUUID();
    const run = randomUUID();
    const mission = {
        type,
        ownerId: player.id,
        ownerName: player.name,
        from,
        fromName: placeOf(planet),
        to: id,
        toName: destination ? placeOf(destination) : showCoordinate(target),
        targetOwnerId: destination?.ownerId ?? null,
        units,
        cargo,
        status: "outbound",
        departedAt: now,
        flightMs,
        arrivesAt: now + flightMs,
        returnsAt: null,
        run,
        ...(order.standing && { standing: order.standing }),
    };
    savePlanet(
        tx,
        from,
        {
            ...planet,
            units: without(planet.units, units),
            resources: subtract(planet.resources, taken),
        },
        events,
    );
    // Who attacks other commanders is no beginner any more.
    const hostile = ["attack", "conquer"].includes(type) && destination.ownerId !== PIRATES;
    const exposed = hostile && isProtected(player, now);
    if (hostile)
        wage(tx, { attacker: player, target: playerNow(tx, destination.ownerId, now), now });
    updatePlayer(tx, player.id, {
        fleets: player.fleets + 1,
        ...(exposed && { protectedUntil: 0 }),
    });
    saveMission(tx, missionId, mission);
    start("game-mission", { missionId, arrivesAt: mission.arrivesAt }, { runId: run });
    return { missionId, mission, exposed };
}

function flyHome(tx, missionId, mission, returnsAt) {
    const run = randomUUID();
    saveMission(tx, missionId, { ...mission, status: "returning", returnsAt, run });
    start("game-return", { missionId, returnsAt }, { runId: run });
}

/** Calls an outbound fleet back: it needs as long as it has flown. */
export function recallFleet(tx, { missionId, player, now }) {
    const mission = read(tx, MISSIONS, missionId);
    if (mission?.ownerId !== player.id) refuse("That is not one of your fleets.");
    if (mission.type === "trade") refuse("Convoys belong to the market.");
    if (mission.battle) refuse("The fleet is in battle.");
    if (mission.status === "holding")
        return flyHome(tx, missionId, mission, now + mission.flightMs);
    if (mission.status !== "outbound" || mission.arrivesAt <= now)
        refuse("It is too late to call the fleet back.");
    // The run that waits for the arrival finds itself replaced and ends.
    flyHome(tx, missionId, mission, now + (now - mission.departedAt));
}

/** The fleets of allies that hold at a planet, as `[{ id, data }]`. */
export function guestsAt(tx, planetId) {
    const { docs } = tx.db.query(MISSIONS, { where: [["to", "==", planetId]], limit: 100 });
    return docs.filter(({ data }) => data.status === "holding");
}

/** Sends a guest home if its owner and its host are not allies any more. */
export function partIfStrangers(tx, id, mission, now) {
    const owner = playerNow(tx, mission.ownerId, now);
    const host = playerNow(tx, mission.targetOwnerId, now);
    if (host && areAllies(owner, host)) return false;
    flyHome(tx, id, mission, now + mission.flightMs);
    return true;
}

/** After a pact or a membership has ended: guests of and at the player go home. */
export function recallGuests(tx, playerId, now) {
    for (const field of ["ownerId", "targetOwnerId"]) {
        const { docs } = tx.db.query(MISSIONS, { where: [[field, "==", playerId]], limit: 100 });
        for (const { id, data } of docs)
            // Those in battle are looked at when it is over.
            if (data.status === "holding" && !data.battle) partIfStrangers(tx, id, data, now);
    }
}

// How fast the market's convoys are.
const CONVOY = { ships: { small_cargo: 1 }, research: { combustion_drive: 5 } };

/** A convoy between two planets, each `{ id, planet }`. */
export function sendConvoy(tx, { from, to, cargo, universe, now }) {
    const { ships, research } = CONVOY;
    const flightMs = flightTime(from.planet, to.planet, ships, research, 100, universe);
    const missionId = randomUUID();
    const run = randomUUID();
    const arrivesAt = now + flightMs;
    saveMission(tx, missionId, {
        type: "trade",
        ownerId: from.planet.ownerId,
        ownerName: from.planet.ownerName,
        from: from.id,
        fromName: placeOf(from.planet),
        to: to.id,
        toName: placeOf(to.planet),
        targetOwnerId: to.planet.ownerId,
        // Whose goods these are, whatever happens to the planet meanwhile.
        buyerId: to.planet.ownerId,
        units: {},
        cargo,
        status: "outbound",
        departedAt: now,
        flightMs,
        arrivesAt,
        returnsAt: null,
        run,
    });
    start("game-mission", { missionId, arrivesAt }, { runId: run });
}

/** What the workflow goes on with: where the mission stands. */
const standing = (missionId, mission) => ({
    missionId,
    status: mission?.status ?? "gone",
    returnsAt: mission?.returnsAt ?? null,
});

/** The fleet is gone: destroyed, or merged into a planet. */
export function endMission(tx, missionId, mission) {
    tx.db.delete(MISSIONS, missionId);
    if (mission.type !== "trade") {
        const { fleets } = read(tx, PLAYERS, mission.ownerId);
        updatePlayer(tx, mission.ownerId, { fleets: Math.max(0, fleets - 1) });
    }
    tell(tx, mission.ownerId, "fleet");
    if (HOSTILE.has(mission.type) || FRIENDLY.has(mission.type))
        tell(tx, mission.targetOwnerId, "fleet");
    return standing(missionId, null);
}

/** Turns a fleet around; it lands `flightMs` after `from`. */
export function turnBack(tx, missionId, mission, from) {
    const next = { ...mission, status: "returning", returnsAt: from + mission.flightMs };
    saveMission(tx, missionId, next);
    return standing(missionId, next);
}

/**
 * The fleet is at its target. Runs in the workflow, at least once: a second
 * time the mission is no longer outbound, and only its standing is returned.
 */
export function arrive(tx, { missionId, run, universe }) {
    const mission = read(tx, MISSIONS, missionId);
    // Called back, or handed to another run by the repair job.
    if (!mission || mission.run !== run) return standing(missionId, null);
    if (mission.status !== "outbound") {
        return mission.status === "fighting"
            ? { ...standing(missionId, mission), ...openBattle(tx, { missionId, mission }) }
            : standing(missionId, mission);
    }
    // The world as it was on arrival, however late this step runs.
    const at = mission.arrivesAt;
    const target = parseCoordinate(mission.to);
    const current = planetNow(tx, mission.to, universe, at);
    const player = playerNow(tx, mission.ownerId, at);
    const arrival = { tx, missionId, mission, at, target, current, player, universe };
    return ARRIVALS[mission.type](arrival);
}

// What a standing order does every few minutes is no news to who gave it.
const ROUTINE = new Set(["transport", "deploy", "recycle"]);

const tellBoth = ({ tx, missionId, mission, at, current }, title, details) => {
    const base = { kind: mission.type, at, ...details };
    if (!(mission.standing && ROUTINE.has(mission.type)))
        report(tx, `${missionId}-arrived`, mission.ownerId, { ...base, title });
    const other = current?.planet.ownerId;
    if (other && other !== mission.ownerId)
        report(tx, `${missionId}-visited`, other, { ...base, title });
};

function attack(arrival) {
    const { tx, missionId, mission, at, current } = arrival;
    if (!current) return turnBack(tx, missionId, mission, at);
    // An earlier wave of the same player conquered it.
    if (current.planet.ownerId === mission.ownerId) {
        tellBoth(arrival, `${placeOf(current.planet)} is yours already; your fleet turns back`);
        return turnBack(tx, missionId, mission, at);
    }
    const owner = playerNow(tx, current.planet.ownerId, at);
    if (owner && areAllies(arrival.player, owner)) {
        tellBoth(
            arrival,
            `${owner.name} is an ally now; the fleet of ${mission.ownerName} turns back`,
        );
        return turnBack(tx, missionId, mission, at);
    }
    if (owner && isAtPeace(arrival.player, owner.id)) {
        tellBoth(
            arrival,
            `There is peace with ${owner.name}; the fleet of ${mission.ownerName} turns back`,
        );
        return turnBack(tx, missionId, mission, at);
    }
    // A beginner took it from pirates while the fleet was on its way.
    if (isProtected(owner, at)) {
        tellBoth(
            arrival,
            `${owner.name} is protected; the fleet of ${mission.ownerName} turns back`,
        );
        return turnBack(tx, missionId, mission, at);
    }
    // One battle at a time: the workflow retries this error until the
    // planet is free (game-mission.json, state "arrive").
    if (current.planet.battle)
        throw Object.assign(new Error(`${mission.toName} is already under attack`), {
            code: "busy",
        });
    const fighting = { ...mission, status: "fighting", targetOwnerId: current.planet.ownerId };
    saveMission(tx, missionId, fighting);
    return {
        ...standing(missionId, fighting),
        ...openBattle(tx, { missionId, mission: fighting, current }),
    };
}

const ARRIVALS = {
    attack,
    conquer: attack,

    transport(arrival) {
        const { tx, missionId, mission, at, current } = arrival;
        if (!current) return turnBack(tx, missionId, mission, at);
        const { planet, events } = current;
        savePlanet(
            tx,
            mission.to,
            { ...planet, resources: add(planet.resources, mission.cargo) },
            events,
        );
        tellBoth(arrival, `${mission.ownerName} delivered cargo to ${placeOf(planet)}`, {
            cargo: mission.cargo,
        });
        return turnBack(tx, missionId, { ...mission, cargo: resources() }, at);
    },

    trade(arrival) {
        const { tx, missionId, mission, at, universe } = arrival;
        let { to } = mission;
        let { current } = arrival;
        if (current?.planet.ownerId !== mission.buyerId) {
            to = read(tx, PLAYERS, mission.buyerId).home;
            current = planetNow(tx, to, universe, at);
        }
        settle(tx, to, current, mission);
        report(tx, `${missionId}-arrived`, mission.buyerId, {
            kind: "trade",
            title: `A convoy from ${mission.ownerName} arrived at ${placeOf(current.planet)}`,
            at,
            cargo: mission.cargo,
        });
        return endMission(tx, missionId, mission);
    },

    defend(arrival) {
        const { tx, missionId, mission, at, current, player } = arrival;
        const owner = current && playerNow(tx, current.planet.ownerId, at);
        const back = (why) => {
            tellBoth(
                { ...arrival, current: null },
                `Your fleet turns back from ${mission.toName}: ${why}`,
            );
            return turnBack(tx, missionId, mission, at);
        };
        if (!owner || !areAllies(player, owner)) return back("no ally lives there");
        const guests = guestsAt(tx, mission.to).map(({ data }) => data.units);
        if (countUnits(join(...guests, mission.units)) > MOST_GUESTS)
            return back("the orbit is full of allies");
        settle(tx, mission.to, current, { ...mission, units: {} });
        const holding = {
            ...mission,
            cargo: resources(),
            status: "holding",
            targetOwnerId: owner.id,
            battle: null,
        };
        saveMission(tx, missionId, holding);
        tellBoth(arrival, `The fleet of ${mission.ownerName} defends ${placeOf(current.planet)}`, {
            units: mission.units,
        });
        return standing(missionId, holding);
    },

    deploy(arrival) {
        const { tx, missionId, mission, at, current } = arrival;
        if (current?.planet.ownerId !== mission.ownerId)
            return turnBack(tx, missionId, mission, at);
        settle(tx, mission.to, current, mission);
        tellBoth(arrival, `Your fleet is stationed at ${placeOf(current.planet)}`, {
            units: mission.units,
            cargo: mission.cargo,
        });
        return endMission(tx, missionId, mission);
    },

    spy({ tx, missionId, mission, at, current, universe }) {
        if (!current) return turnBack(tx, missionId, mission, at);
        const { planet } = current;
        const owner = playerNow(tx, planet.ownerId, at);
        const spy = playerNow(tx, mission.ownerId, at);
        const lead = spyLevel(owner) - spyLevel(spy);
        const guests = guestsAt(tx, mission.to).map(({ data }) => data.units);
        const units = join(planet.units, ...guests);
        // Whoever is there shoots before the probes have seen anything.
        const probes = mission.units.espionage_probe;
        const lost = probesLost(probes, shotDown(units, lead), randomFrom(`${missionId}:probes`));
        const left = probes - lost;
        const seen = insight(left, lead);
        const place = placeOf(planet);
        report(tx, `${missionId}-arrived`, mission.ownerId, {
            kind: "spy",
            title: left > 0 ? `Espionage of ${place}` : `Your probes were shot down at ${place}`,
            at,
            target: mission.to,
            owner: planet.ownerName,
            face: planet.ownerFace ?? null,
            probes,
            lost,
            ...(left > 0 && {
                resources: planet.resources,
                loyalty: Math.floor(loyaltyAt(planet, universe, at)),
                units: seen.units ? units : null,
                buildings: seen.buildings ? planet.buildings : null,
                research: seen.research ? (owner?.research ?? {}) : null,
            }),
        });
        report(tx, `${missionId}-visited`, planet.ownerId, {
            kind: "spied",
            title: `Espionage probes from ${mission.fromName} were ${left > 0 ? "seen" : "shot down"} at ${place}`,
            at,
            probes,
            lost,
        });
        if (left === 0) return endMission(tx, missionId, mission);
        return turnBack(tx, missionId, { ...mission, units: { espionage_probe: left } }, at);
    },

    colonize(arrival) {
        const { tx, missionId, mission, at, target, current, player } = arrival;
        if (current || player.planets.length >= planetLimit(player.research)) {
            tellBoth(
                { ...arrival, current: null },
                `${mission.toName} could not be colonized: ${current ? "it is taken" : "you hold as many planets as you can"}`,
            );
            return turnBack(tx, missionId, mission, at);
        }
        const id = foundPlanet(tx, target, player, {
            name: "Colony",
            resources: add(resources(500, 500, 0), mission.cargo),
            now: at,
        });
        updatePlayer(tx, player.id, { planets: [...player.planets, id] });
        chart(tx, id, read(tx, PLANETS, id));
        tellBoth(arrival, `A colony was founded at ${mission.toName}`, { planetId: id });
        // The colony ship becomes the colony; its escort flies home.
        const units = without(mission.units, { colony_ship: 1 });
        const rest = { ...mission, units, cargo: resources() };
        if (countUnits(units) === 0) return endMission(tx, missionId, rest);
        return turnBack(tx, missionId, rest, at);
    },

    recycle(arrival) {
        const { tx, missionId, mission, at, player } = arrival;
        const field = read(tx, DEBRIS, mission.to);
        const free =
            cargoSpace(mission.units, player.research, player.traits) - total(mission.cargo);
        const recyclers =
            capacityOf("recycler", player.research, player.traits) * (mission.units.recycler ?? 0);
        const taken = fill({ ...resources(), ...field }, Math.min(free, recyclers));
        if (field) {
            const left = subtract({ ...resources(), ...field }, taken);
            if (total(left) < 1) tx.db.delete(DEBRIS, mission.to);
            else tx.db.set(DEBRIS, mission.to, { ...field, ...left });
        }
        tellBoth({ ...arrival, current: null }, `Your recyclers worked at ${mission.toName}`, {
            cargo: taken,
        });
        const cargo = add(mission.cargo, taken);
        return turnBack(tx, missionId, { ...mission, cargo }, at);
    },
};

/** Adds a fleet's units and cargo to a planet. */
function settle(tx, id, { planet, events }, mission) {
    savePlanet(
        tx,
        id,
        {
            ...planet,
            units: join(planet.units, mission.units),
            resources: add(planet.resources, mission.cargo),
        },
        events,
    );
}

/** The fleet is home again. Running it a second time finds no mission. */
export function land(tx, { missionId, run, universe }) {
    const mission = read(tx, MISSIONS, missionId);
    if (!mission || mission.run !== run || mission.status !== "returning") return null;
    let { from, fromName } = mission;
    let home = planetNow(tx, from, universe, mission.returnsAt);
    if (home?.planet.ownerId !== mission.ownerId) {
        // Conquered while the fleet was away. A homeworld never is.
        from = read(tx, PLAYERS, mission.ownerId).home;
        home = planetNow(tx, from, universe, mission.returnsAt);
        fromName = `${placeOf(home.planet)}; ${fromName} is lost`;
    }
    settle(tx, from, home, mission);
    if (!mission.standing || from !== mission.from)
        report(tx, `${missionId}-landed`, mission.ownerId, {
            kind: "landed",
            title: `Your fleet is back at ${fromName}`,
            at: mission.returnsAt,
            units: mission.units,
            cargo: mission.cargo,
        });
    endMission(tx, missionId, mission);
    return null;
}

/** Hands a mission that is overdue to a new run. */
export function repairMission(tx, { id }) {
    const mission = read(tx, MISSIONS, id);
    if (!mission) return;
    if (mission.status === "returning") return flyHome(tx, id, mission, mission.returnsAt);
    const run = randomUUID();
    saveMission(tx, id, { ...mission, run });
    start("game-mission", { missionId: id, arrivesAt: mission.arrivesAt }, { runId: run });
}

/** Puts pirates' ships and defenses back up to strength, a tenth at a time. */
export function reinforce(planet) {
    if (planet.ownerId !== PIRATES || planet.battle || !planet.garrison) return null;
    const units = { ...planet.units };
    let changed = false;
    for (const [id, full] of Object.entries(planet.garrison)) {
        const have = units[id] ?? 0;
        if (have >= full) continue;
        units[id] = Math.min(full, have + Math.ceil(full / 10));
        changed = true;
    }
    return changed ? { ...planet, units } : null;
}
