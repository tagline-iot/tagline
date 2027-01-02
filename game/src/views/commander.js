// Who a commander is: the choice of race and character, and the page that
// shows them, with everyone else there is to meet.
import { html, raw } from "tagline:html";
import { csrfField } from "tagline:htmx";
import { levelTraits, MAX_LEVEL, neededFor } from "../rules/level.js";
import { captainFace, CAPTAINS, CHARACTERS, faceTitle, RACES, TRAITS } from "../rules/people.js";
import { isProtected } from "../rules/protection.js";
import { PageLink } from "./layout.js";
import { Countdown, Face, Live, number, Panel } from "./parts.js";
import { Relations } from "./relations.js";

const signed = (amount) => `${amount > 0 ? "+" : "−"}${Math.abs(amount)}`;

/** Good and bad traits, each marked. */
export const Traits = (traits) =>
    html`<span class="traits"
        >${Object.entries(traits).map(
            ([name, amount]) =>
                html`<span class="${amount > 0 ? "up" : "down"}"
                    >${signed(amount)}${name !== "spying" && "%"} ${TRAITS[name]}</span
                > `,
        )}</span
    >`;

const Choice = (field, id, checked, picture, { title, about, traits }) =>
    html`<label class="choice">
        <input type="radio" name="${field}" value="${id}" required ${checked && html`checked`} />
        <span class="pictures">${picture}</span>
        <span><b>${title}</b> <small>${about}</small> ${Traits(traits)}</span>
    </label>`;

/**
 * The fields of a form that chooses race and character. The pictures of the
 * characters follow the race that is chosen: all are there, and the style
 * below shows those of one race.
 */
export function IdentityFields(req, { race = "terran", character = "engineer" } = {}) {
    const races = Object.keys(RACES);
    const style = races.map(
        (id) => `form:has([name=race][value=${id}]:checked) .of-${id} { display: block }`,
    );
    return html`<style>
            ${raw(style.join("\n"))}
        </style>
        <fieldset class="choices">
            <legend>Race</legend>
            ${races.map((id) =>
                Choice("race", id, id === race, Face(req, `${id}-overseer`, 64), RACES[id]),
            )}
        </fieldset>
        <fieldset class="choices">
            <legend>Character</legend>
            ${Object.keys(CHARACTERS).map((id) =>
                Choice(
                    "character",
                    id,
                    id === character,
                    races.map(
                        (one) =>
                            html`<span class="of-${one}">${Face(req, `${one}-${id}`, 64)}</span>`,
                    ),
                    CHARACTERS[id],
                ),
            )}
        </fieldset>`;
}

const Person = (req, face, { title, about, traits }) =>
    html`<article class="card">
        ${Face(req, face, 64)}
        <h3>${title}</h3>
        <p class="quiet">${about}</p>
        ${Traits(traits)}
    </article>`;

/** The level, and how far it is to the next one. */
export function Level(req, view) {
    const { level, experience = 0 } = view.player;
    const [from, to] = [neededFor(level), neededFor(level + 1)];
    const share = Math.min(1, (experience - from) / (to - from));
    return Live(
        req.url(`/p/${view.id}/parts/level`),
        ["planet"],
        level === MAX_LEVEL
            ? html`${level}, the highest`
            : html`<span title="Experience: resources put into buildings and research, and destroyed in battle"
                      >${level}
                      <small>${number(experience)} of ${number(to)} experience</small></span
                  >
                  <div class="bar"><i style="width: ${(share * 100).toFixed(1)}%"></i></div>`,
    );
}

/** Who the player is, on the overview. */
export const Identity = (req, view) => {
    const { player, alliance } = view;
    const link = (page, label) => PageLink(req.url(`/p/${view.id}/${page}`), label);
    const [race, character] = [RACES[player.race], CHARACTERS[player.character]];
    return Panel(
        html`Commander ${player.name}`,
        html`<div class="planet">
            ${Face(req, player.face, 128)}
            <dl>
                <dt>Level</dt>
                <dd>${Level(req, view)}</dd>
                <dt>Race</dt>
                <dd>${race?.title ?? link("commander", "choose yours")}</dd>
                ${
                    character &&
                    html`<dt>Character</dt>
                        <dd>${character.title}</dd>
                        <dt>Traits</dt>
                        <dd>${Traits(player.traits)}</dd>`
                }
                <dt>Alliance</dt>
                <dd>
                    ${alliance ? html`[${alliance.tag}] ${alliance.name}` : "none"}
                    ${link("diplomacy", "diplomacy")}
                </dd>
                <dt>Relations</dt>
                <dd>${Relations(req, view)}</dd>
                ${
                    isProtected(player, view.now) &&
                    html`<dt>Protected</dt>
                        <dd
                            title="Nobody can attack you, unless you attack another commander first"
                        >
                            for ${Countdown(player.protectedUntil, view.now)}
                        </dd>`
                }
            </dl>
        </div>`,
    );
};

export function CommanderPage(req, view) {
    const { player } = view;
    const me = player.race
        ? html`<div class="planet">
              ${Face(req, player.face, 128)}
              <dl>
                  <dt>Level</dt>
                  <dd>${Level(req, view)}</dd>
                  <dt>Each level gives</dt>
                  <dd>${Traits(levelTraits(2))}</dd>
                  <dt>Race and character</dt>
                  <dd>${faceTitle(player.face)}</dd>
                  <dt>Traits, with the level</dt>
                  <dd>${Traits(player.traits)}</dd>
              </dl>
          </div>`
        : html`<form method="post" action="${req.url(`/p/${view.id}/identity`)}">
              ${csrfField(req)}
              <p>Who are you? You can choose once.</p>
              ${IdentityFields(req)}
              <button class="main">This is me</button>
          </form>`;
    const all = (people, face) =>
        html`<div class="cards">
            ${Object.entries(people).map(([id, person]) => Person(req, face(id), person))}
        </div>`;
    return html`${Panel(player.name, me)}
        <h2>Races</h2>
        ${all(RACES, (id) => `${id}-overseer`)}
        <h2>Characters</h2>
        ${all(CHARACTERS, (id) => `${player.race ?? "terran"}-${id}`)}
        <h2>Pirate captains</h2>
        ${all(CAPTAINS, captainFace)}`;
}
