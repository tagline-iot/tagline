// The map of the galaxy page. assets/map.js draws it with PixiJS; the page
// gives it data, in two live parts. The planets change rarely and concern
// everyone, so they follow the `world` channel; the fleets are the player's
// own and those flying to them, and follow the player's.
import { html, raw } from "tagline:html";
import { placeAt } from "../rules/chart.js";
import { parseCoordinate } from "../rules/fleet.js";
import { relationOf } from "../rules/friends.js";
import { objectOf } from "../rules/objects.js";
import { isHostile, MISSION_NAMES } from "../world/missions.js";
import { PIRATES } from "../world/store.js";
import { Live } from "./parts.js";

const at = (req, view, path) => req.url(`/p/${view.id}/${path}`);

/** JSON for the script. A `<` in a name must not end the element. */
const Data = (name, value) =>
    html`<script type="application/json" data-of="${name}">
        ${raw(JSON.stringify(value).replaceAll("<", "\\u003c"))}
    </script>`;

export const Toolbar = (view) => {
    const go = (target, label, title) =>
        html`<button type="button" class="small" data-map="${target}" title="${title}">
            ${label}
        </button>`;
    return html`<p class="toolbar">
        ${go("in", "+", "Closer")} ${go("out", "−", "Further away")}
        ${go("here", "Here", `System ${view.galaxy}:${view.system}`)}
        ${go("all", "All", "Every galaxy")}
        ${Array.from({ length: view.universe.galaxies }, (_, index) =>
            go(index + 1, `Galaxy ${index + 1}`, `The whole of galaxy ${index + 1}`),
        )}
        <span class="key mine">yours</span> <span class="key other">commanders</span>
        <span class="key friend">allies, peace</span>
        <span class="key war">at war</span> <span class="key pirates">pirates</span>
    </p>`;
};

/** Every planet, as [id, name, whose, look]. */
export function Planets(req, view) {
    const { planets, player, universe, tags, now } = view;
    const kind = (ownerId) => {
        if (ownerId === player.id) return "mine";
        if (ownerId === PIRATES) return "pirates";
        const relation = relationOf(player, ownerId, { tag: tags.get(ownerId), now });
        return { ally: "friend", peace: "friend", war: "war" }[relation] ?? "other";
    };
    const list = Object.entries(planets).map(([id, { name, ownerId, look }]) => [
        id,
        name,
        kind(ownerId),
        look,
    ]);
    return Live(
        at(req, view, "parts/map"),
        ["map"],
        Data("planets", { galaxies: universe.galaxies, systems: universe.systems, planets: list }),
        { spreadMs: 2000 },
    );
}

const largest = (units) =>
    Object.keys(units).reduce((a, b) => (objectOf(b).structure > objectOf(a).structure ? b : a));

/**
 * The fleets. They say when they arrive and how long they fly, not where they
 * are: the script works that out for every frame.
 */
export function Flights(req, view) {
    const { missions, player } = view;
    // Those that hold somewhere do not fly.
    const flying = missions.filter(({ data }) => data.status !== "holding");
    const list = flying.map(({ data: mission }) => {
        const { type, status, flightMs, arrivesAt, returnsAt, units } = mission;
        const mine = mission.ownerId === player.id;
        const back = status === "returning";
        return {
            title: `${MISSION_NAMES[type]}${back ? ", home in" : ""}`,
            kind: mine ? "mine" : isHostile(mission) ? "hostile" : "other",
            // What others send is not known until it arrives.
            ship: mine ? (type === "trade" ? "small_cargo" : largest(units)) : null,
            from: placeAt(parseCoordinate(mission.from)),
            to: placeAt(parseCoordinate(mission.to)),
            end: back ? returnsAt : arrivesAt,
            takes: flightMs,
            back,
            fighting: status === "fighting",
        };
    });
    return Live(at(req, view, "parts/flights"), ["fleet"], Data("flights", list));
}
