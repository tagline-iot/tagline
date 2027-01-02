// How a commander stands to others, in words: on the overview and in the menu.
import { html } from "tagline:html";
import { treaties, warsOf } from "../rules/friends.js";
import { Live } from "./parts.js";

const at = (req, view, path) => req.url(`/p/${view.id}/${path}`);
const names = (people) => people.map(([, { name }]) => name).join(", ");

/** With whom there is war and peace. */
export function Relations(req, view) {
    const { player, now } = view;
    const wars = warsOf(player, now);
    const friends = [...treaties(player.pacts), ...treaties(player.peace)];
    return Live(
        at(req, view, "parts/relations"),
        ["diplomacy"],
        html`${
            wars.length > 0
                ? html`<span class="alarm">at war with ${names(wars)}</span>`
                : "at war with nobody"
        }${friends.length > 0 && html`<br /><span class="up">treaties with ${names(friends)}</span>`}`,
    );
}

/** Beside the menu, on every page, for as long as there is a war. */
export function WarMark(req, view) {
    const wars = warsOf(view.player, view.now);
    return Live(
        at(req, view, "parts/war"),
        ["diplomacy"],
        wars.length > 0 && html`<b class="at-war" title="At war with ${names(wars)}">war</b>`,
    );
}
