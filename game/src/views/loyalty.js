// How far a planet is from falling: in the galaxy, in the window that sends a
// fleet and in the report of a battle (rules/loyalty.js).
import { html } from "tagline:html";
import { FULL_LOYALTY, loyaltyAt, recovery, winsNeeded } from "../rules/loyalty.js";

/** The loyalty of `planet`, which assets/game.js counts on. */
export function LoyaltyNow(planet, { universe, now }) {
    if (planet.home) return html`<span class="quiet" title="Cannot be conquered">home</span>`;
    const loyalty = loyaltyAt(planet, universe, now);
    const full = loyalty >= FULL_LOYALTY;
    return html`<span
        class="${full ? "quiet" : "loyalty"}"
        title="Loyalty to its commander, of ${FULL_LOYALTY}: at 0 the planet is conquered"
        ${
            !full &&
            html`data-loyalty="${planet.loyalty.value}" data-since="${planet.loyalty.at}"
            data-gain="${recovery(universe)}"`
        }
        >${Math.floor(loyalty)}</span
    >`;
}

/** Said of an attack, which many a commander takes for a conquest. */
export const NotShaken = (planet, { universe, now }) =>
    html`<p class="quiet">
        Loyalty ${LoyaltyNow(planet, { universe, now })} of ${FULL_LOYALTY}: an attack does not lower
        it. That takes the mission Conquer and a governor ship that survives.
    </p>`;

/** What it still takes to conquer `planet`. */
export function ToConquer(planet, { universe, now }) {
    const wins = winsNeeded(loyaltyAt(planet, universe, now));
    const gain = Number((recovery(universe) / 60).toPrecision(2));
    return html`<p>
        Loyalty ${LoyaltyNow(planet, { universe, now })} of ${FULL_LOYALTY} · at least ${wins} more
        ${wins === 1 ? "win" : "wins"} with a governor ship
        <br /><small class="quiet"
            >Each takes 20 to 30, and it regains ${gain} a minute. At 0 the planet is yours.</small
        >
    </p>`;
}
