// A convoy of the market: brings goods that are paid for. Nobody orders one.
import { placeOf, planetNow } from "../planets.js";
import { report } from "../reports.js";
import { PLAYERS, read } from "../store.js";
import { endMission, unload } from "./flight.js";

export function arrive(arrival) {
    const { tx, missionId, mission, at, universe } = arrival;
    let { to } = mission;
    let { current } = arrival;
    if (current?.planet.ownerId !== mission.buyerId) {
        to = read(tx, PLAYERS, mission.buyerId).home;
        current = planetNow(tx, to, universe, at);
    }
    unload(tx, to, current, mission);
    report(tx, `${missionId}-arrived`, mission.buyerId, {
        kind: "trade",
        title: `A convoy from ${mission.ownerName} arrived at ${placeOf(current.planet)}`,
        at,
        cargo: mission.cargo,
    });
    return endMission(tx, missionId, mission);
}
