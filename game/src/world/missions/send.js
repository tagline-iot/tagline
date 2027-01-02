// Fleets set out, and are called back.
import { randomUUID } from "tagline:crypto";
import { start } from "tagline:workflow";
import { countUnits } from "../../rules/combat.js";
import { canMove, DEPARTED, move } from "../../rules/fleet-state.js";
import {
    cargoSpace,
    fleetSlots,
    flightTime,
    fuelFor,
    parseCoordinate,
    planetId,
    showCoordinate,
} from "../../rules/fleet.js";
import { areAllies, isAtPeace } from "../../rules/friends.js";
import { isHostile, MISSION_TYPES } from "../../rules/missions.js";
import { objectOf, SHIPS } from "../../rules/objects.js";
import { isProtected } from "../../rules/protection.js";
import { add, covers, resources, subtract, total } from "../../rules/resources.js";
import { without } from "../../rules/units.js";
import { ownPlanet, placeOf, planetNow, savePlanet } from "../planets.js";
import { playerNow, updatePlayer } from "../players.js";
import { MISSIONS, PIRATES, PLAYERS, read, refuse } from "../store.js";
import { wage } from "../wars.js";
import { flyHome, saveMission } from "./flight.js";
import { MISSIONS_BY_TYPE } from "./types.js";

/** The refusal a mission would meet at its target, or null. */
export function objection(tx, { type, player, units, target, planet, universe, now }) {
    const mine = planet?.ownerId === player.id;
    const owner = planet && { ...read(tx, PLAYERS, planet.ownerId), id: planet.ownerId };
    const ally = !mine && owner && areAllies(player, owner);
    if (isHostile({ type }) && owner && !mine) {
        if (ally) return `${owner.name} is your ally.`;
        if (isAtPeace(player, owner.id)) return `You have signed peace with ${owner.name}.`;
        if (isProtected(owner, now)) return `${owner.name} is new here and still protected.`;
    }
    const mission = MISSIONS_BY_TYPE[type];
    if (!mission?.objection) return "There is no such mission.";
    return mission.objection({ tx, player, units, target, planet, mine, ally, universe });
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
        status: DEPARTED,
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

/** Calls an outbound fleet back: it needs as long as it has flown. */
export function recallFleet(tx, { missionId, player, now }) {
    const mission = read(tx, MISSIONS, missionId);
    if (mission?.ownerId !== player.id) refuse("That is not one of your fleets.");
    if (mission.type === "trade") refuse("Convoys belong to the market.");
    if (mission.battle) refuse("The fleet is in battle.");
    if (!canMove(mission, "recall", now)) refuse("It is too late to call the fleet back.");
    const wayBack = mission.status === "holding" ? mission.flightMs : now - mission.departedAt;
    // The run that waits for the arrival finds itself replaced and ends.
    flyHome(tx, missionId, move(mission, "recall", now), now + wayBack);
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
        status: DEPARTED,
        departedAt: now,
        flightMs,
        arrivesAt,
        returnsAt: null,
        run,
    });
    start("game-mission", { missionId, arrivesAt }, { runId: run });
}
