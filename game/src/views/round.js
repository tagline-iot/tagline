// What pages show of the round: the line above every page, and the panel with
// the star gates and the hall of fame.
import { html, hx } from "tagline:html";
import { parseCoordinate, showCoordinate } from "../rules/fleet.js";
import { gatesOf, phaseOf } from "../rules/rounds.js";
import { Countdown, Face, number, Panel } from "./parts.js";

const where = (planetId) => `[${showCoordinate(parseCoordinate(planetId))}]`;

const Early = (round, now) =>
    html`Round ${round.number} opens in ${Countdown(round.opensAt, now)}.`;

/** For those who are not in the world yet: when it opens, if it has not. */
export function OpeningNote(round, now) {
    const phase = phaseOf(round, now);
    if (phase === "early") return html`<p class="notice">${Early(round, now)}</p>`;
    if (phase === "over")
        return html`<p class="notice">Round ${round.number} is over. The next one opens soon.</p>`;
    return "";
}

/** The line above the page; when the countdown ends, the page loads again. */
export function Banner(req, view) {
    const { round, universe, now } = view;
    const phase = phaseOf(round, now);
    if (phase === "early") {
        const page = req.url(`/p/${view.id}/${view.page}`);
        return html`<div
            class="notice live"
            ${hx({ get: page, trigger: "late", target: "#main", swap: "innerHTML" })}
        >
            ${Early(round, now)} Until then you can look around, talk and found alliances.
        </div>`;
    }
    if (phase === "over")
        return html`<p class="notice">
            Round ${round.number} is over: ${round.winner?.name} has finished the star gate at
            ${where(round.winner?.planetId)}.
        </p>`;
    const [first] = gatesOf(round);
    return (
        first &&
        html`<p class="notice">
            ${first.ownerId === view.player.id ? "Your" : html`${first.ownerName}'s`} star gate at
            ${where(first.planetId)} has level ${first.level} of ${universe.gateLevels}.
        </p>`
    );
}

const Victory = (req, { number: count, endedAt, winner, commanders, players }) => {
    const won = winner?.alliance;
    return html`<li>
        <b>Round ${count}</b>
        ${
            winner
                ? html`${Face(req, winner.face)}
                      <b>${winner.name}</b>
                      ${won && html`<span title="${won.members.join(", ")}">for [${won.tag}] ${won.name}</span>`}`
                : html`<span class="quiet">nobody won</span>`
        }
        <small class="quiet"
            >${new Date(endedAt).toISOString().slice(0, 10)} · ${commanders} commanders
            ${players[0] && html`· most points: ${players[0].name}, ${number(players[0].total)}`}</small
        >
    </li>`;
};

export function RoundPanel(req, view) {
    const { round, universe, history } = view;
    const gates = gatesOf(round);
    return html`${Panel(
        html`Round ${round.number}`,
        html`<p>
                Whoever finishes a star gate with ${universe.gateLevels} levels wins the round, and
                their alliance with them. It stands on a colony, and a conquered colony comes with
                its gate.
            </p>
            ${
                gates.length > 0
                    ? html`<ul class="reports">
                          ${gates.map(
                              ({ planetId, level, ownerName }) =>
                                  html`<li>
                                      <b>${ownerName}</b> ${where(planetId)}
                                      <span>level ${level} of ${universe.gateLevels}</span>
                                  </li>`,
                          )}
                      </ul>`
                    : html`<p class="quiet">Nobody has begun one.</p>`
            }`,
    )}
    ${
        history.length > 0 &&
        Panel(
            "Hall of fame",
            html`<ul class="reports">
                ${history.map((round) => Victory(req, round))}
            </ul>`,
        )
    }`;
}
