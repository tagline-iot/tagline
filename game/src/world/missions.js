// Fleets in the air. A mission is a document while its ships fly and is
// deleted when they land; the game-mission workflow moves it along.
//
//   mission = { type, ownerId, ownerName, from, to, targetOwnerId, units,
//               cargo, status, departedAt, flightMs, arrivesAt, returnsAt, run }
//   status  = "outbound" -> "fighting" (attack, conquer) -> "returning"
//
// Units and cargo leave the planet in the transaction that starts the
// workflow, and come back in the one that deletes the mission, so ships are
// always in exactly one place.
import { randomUUID } from "tagline:crypto";
import { start } from "tagline:workflow";
import { countUnits, present } from "../rules/combat.js";
import {
    capacityOf,
    cargoSpace,
    flightTime,
    fuelFor,
    parseCoordinate,
    planetId,
    showCoordinate,
} from "../rules/fleet.js";
import { planetLimit } from "../rules/galaxy.js";
import { loyaltyAt } from "../rules/loyalty.js";
import { objectOf, SHIPS } from "../rules/objects.js";
import { add, covers, fill, resources, subtract, total } from "../rules/resources.js";
import { openBattle } from "./battles.js";
import { tell } from "./live.js";
import { chart } from "./map.js";
import { ownPlanet, placeOf, planetNow, savePlanet } from "./planets.js";
import { foundPlanet, playerNow, updatePlayer } from "./players.js";
import { report } from "./reports.js";
import { DEBRIS, MISSIONS, PIRATES, PLANETS, PLAYERS, read, refuse } from "./store.js";

export const MISSION_TYPES = {
    attack: "Attack",
    transport: "Transport",
    deploy: "Deploy",
    spy: "Espionage",
    colonize: "Colonize",
    conquer: "Conquer",
    recycle: "Recycle",
};

const HOSTILE = new Set(["attack", "conquer", "spy"]);

export const fleetSlots = (player) => 1 + (player.research.computer_technology ?? 0);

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
    if (HOSTILE.has(mission.type) || mission.type === "transport")
        tell(tx, mission.targetOwnerId, "fleet");
}

const nextStop = ({ status, arrivesAt, returnsAt }) =>
    status === "outbound" ? arrivesAt : (returnsAt ?? arrivesAt);

/** The refusal a mission would meet at its target, or null. */
function objection(tx, { type, player, units, target, planet }) {
    const mine = planet?.ownerId === player.id;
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
        case "deploy":
            return mine ? null : "You can only deploy to your own planets.";
        case "colonize":
            if (!units.colony_ship) return "Send a colony ship.";
            if (planet) return "That place is taken.";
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

/** Sends a fleet; returns the mission's id. */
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
    const no = objection(tx, { type, player, units, target, planet: destination });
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
    updatePlayer(tx, player.id, { fleets: player.fleets + 1 });
    saveMission(tx, missionId, mission);
    start("game-mission", { missionId, arrivesAt: mission.arrivesAt }, { runId: run });
    return { missionId, mission };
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
    if (mission.status !== "outbound" || mission.arrivesAt <= now)
        refuse("It is too late to call the fleet back.");
    // The run that waits for the arrival finds itself replaced and ends.
    flyHome(tx, missionId, mission, now + (now - mission.departedAt));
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
    const { fleets } = read(tx, PLAYERS, mission.ownerId);
    updatePlayer(tx, mission.ownerId, { fleets: Math.max(0, fleets - 1) });
    tell(tx, mission.ownerId, "fleet");
    if (HOSTILE.has(mission.type)) tell(tx, mission.targetOwnerId, "fleet");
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

const tellBoth = ({ tx, missionId, mission, at, current }, title, details) => {
    const base = { kind: mission.type, at, ...details };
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
        const probes = mission.units.espionage_probe;
        const level = (who) =>
            (who?.research?.espionage_technology ?? 0) + (who?.traits?.spying ?? 0);
        // More probes and better technology than the target's see more.
        const insight = probes + level(playerNow(tx, mission.ownerId, at)) - level(owner);
        report(tx, `${missionId}-arrived`, mission.ownerId, {
            kind: "spy",
            title: `Espionage of ${placeOf(planet)}`,
            at,
            target: mission.to,
            owner: planet.ownerName,
            face: planet.ownerFace ?? null,
            resources: planet.resources,
            loyalty: Math.floor(loyaltyAt(planet, universe, at)),
            units: insight >= 2 ? planet.units : null,
            buildings: insight >= 4 ? planet.buildings : null,
            research: insight >= 6 ? (owner?.research ?? {}) : null,
        });
        report(tx, `${missionId}-visited`, planet.ownerId, {
            kind: "spied",
            title: `Espionage probes from ${mission.fromName} were seen at ${placeOf(planet)}`,
            at,
        });
        return turnBack(tx, missionId, mission, at);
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
