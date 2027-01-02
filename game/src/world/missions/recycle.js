// Recycle: recyclers collect the debris that battles have left.
import { capacityOf, cargoSpace, planetId } from "../../rules/fleet.js";
import { add, fill, resources, subtract, total } from "../../rules/resources.js";
import { DEBRIS, read } from "../store.js";
import { turnBack } from "./flight.js";
import { tellBoth } from "./reports.js";

/** Why the fleet may not leave, or null. */
export function objection({ tx, units, target }) {
    if (!units.recycler) return "Send recyclers.";
    return read(tx, DEBRIS, planetId(target)) ? null : "There is no debris at that place.";
}

export function arrive(arrival) {
    const { tx, missionId, mission, at, player } = arrival;
    const field = read(tx, DEBRIS, mission.to);
    const free = cargoSpace(mission.units, player.research, player.traits) - total(mission.cargo);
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
}
