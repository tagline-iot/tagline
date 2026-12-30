// The diplomacy page: the player's alliance, the others, and defense pacts.
import { html, hx } from "tagline:html";
import { isPact } from "../rules/friends.js";
import { ALLIANCE } from "../world/chat.js";
import { entriesOf, MOST_MEMBERS } from "../world/diplomacy.js";
import { PageLink } from "./layout.js";
import { Action, Face, Live, Panel } from "./parts.js";
import { Status } from "./status.js";

const at = (req, view, path) => req.url(`/p/${view.id}/${path}`);

const Do = (req, view, label, what, more = {}, options = {}) =>
    Action(at(req, view, "diplomacy"), label, { what, ...more }, { kind: "small", ...options });

/** A form of its own: number and text fields, sent with `what`. */
const Ask = (req, view, what, fields, label) =>
    html`<form class="line" ${hx({ post: at(req, view, "diplomacy"), target: "#main" })}>
        <input type="hidden" name="what" value="${what}" />
        ${fields} <button>${label}</button>
    </form>`;

const Who = (value = "") =>
    html`<input
        name="who"
        value="${value}"
        placeholder="Commander"
        aria-label="Commander"
        required
    />`;

const People = (req, view, people, actions) =>
    html`<ul class="people">
        ${people.map(
            ([id, person]) =>
                html`<li>
                    ${Status(view, id)} ${Face(req, person.face)}
                    ${
                        id === view.player.id
                            ? html`<b>${person.name}</b>`
                            : PageLink(at(req, view, `chat?with=${id}`), person.name)
                    }
                    ${actions?.(id, person)}
                </li>`,
        )}
    </ul>`;

function Own(req, view) {
    const { alliance, player } = view;
    const leads = alliance.leaderId === player.id;
    const asked = Object.entries(alliance.asked);
    const invited = Object.entries(alliance.invited);
    const members = Object.entries(alliance.members).sort(([, a], [, b]) => a.at - b.at);
    return Panel(
        html`[${alliance.tag}] ${alliance.name}`,
        html`${People(req, view, members, (id, { name }) => [
                id === alliance.leaderId && html`<small class="quiet">leader</small>`,
                leads &&
                    id !== player.id &&
                    Do(
                        req,
                        view,
                        "Remove",
                        "remove",
                        { who: name },
                        { confirm: `Remove ${name}?` },
                    ),
            ])}
            ${
                leads &&
                asked.length > 0 &&
                html`<h3>Want to join</h3>
                    ${People(req, view, asked, (id, { name }) => [
                        Do(req, view, "Admit", "admit", { who: name }),
                        Do(req, view, "Decline", "turnAway", { who: name }),
                    ])}`
            }
            ${
                leads &&
                invited.length > 0 &&
                html`<h3>Invited</h3>
                    ${People(req, view, invited, (id, { name }) =>
                        Do(req, view, "Take back", "turnAway", { who: name }),
                    )}`
            }
            <p class="actions">
                ${PageLink(at(req, view, `chat?with=${ALLIANCE}`), "alliance chat")}
                ${Do(req, view, "Leave", "leave", {}, { confirm: "Leave the alliance?" })}
            </p>`,
        html` <small>${members.length} of ${MOST_MEMBERS} members</small>`,
    );
}

function Others(req, view) {
    const { alliances, player } = view;
    const others = alliances.filter(({ id }) => id !== player.alliance);
    if (others.length === 0) return html`<p class="quiet">There are no others.</p>`;
    return html`<ul class="people">
        ${others.map(
            ({ id, data }) =>
                html`<li>
                    <b>[${data.tag}]</b> ${data.name}
                    <small class="quiet">${Object.keys(data.members).length} members</small>
                    ${
                        data.asked[player.id]
                            ? html`<small class="quiet">has your application</small>`
                            : !player.alliance && Do(req, view, "Join", "apply", { alliance: id })
                    }
                </li>`,
        )}
    </ul>`;
}

const PACTS = { active: "defend each other", offered: "waits for an answer", asked: "asks you" };

const Pact = (req, view, id, { name, status }) => [
    html`<small class="quiet">${PACTS[status]}</small>`,
    status === "asked" && Do(req, view, "Sign", "pact", { who: name }),
    Do(
        req,
        view,
        { active: "End", offered: "Take back", asked: "Decline" }[status],
        "endPact",
        { who: name },
        isPact({ status }) ? { confirm: `End the pact with ${name}?` } : {},
    ),
];

/** What others change: the parts without a form. */
export function Standing(req, view) {
    const { player, alliance } = view;
    const pacts = entriesOf(player.pacts);
    const invites = entriesOf(player.invites);
    return Live(
        at(req, view, "parts/standing"),
        ["diplomacy"],
        html`${
            !alliance &&
            invites.length > 0 &&
            Panel(
                "Invitations",
                html`<ul class="people">
                    ${invites.map(
                        ([id, { tag, name }]) =>
                            html`<li>
                                <b>[${tag}]</b> ${name}
                                ${Do(req, view, "Accept", "apply", { alliance: id })}
                                ${Do(req, view, "Decline", "refuseInvite", { alliance: id })}
                            </li>`,
                    )}
                </ul>`,
            )
        }
        ${alliance && Own(req, view)}
        ${Panel(
            "Defense pacts",
            pacts.length > 0
                ? People(req, view, pacts, (id, pact) => Pact(req, view, id, pact))
                : html`<p class="quiet">None yet.</p>`,
        )}
        ${Panel("Alliances", Others(req, view))}`,
    );
}

// The parts are outside World(): they follow the player's own stream.
export function DiplomacyPage(req, view) {
    const { alliance, player, query } = view;
    const leads = alliance?.leaderId === player.id;
    return html`${Standing(req, view)}
    ${Panel(
        "Offer a defense pact",
        html`<p class="quiet">
                Allies do not attack each other, hear of attacks on each other, and may send fleets
                that stay and fight: the mission Defend.
            </p>
            ${Ask(req, view, "pact", Who(query.with), "Offer")}`,
    )}
    ${leads && Panel("Invite to the alliance", Ask(req, view, "invite", Who(), "Invite"))}
    ${
        !alliance &&
        Panel(
            "Found an alliance",
            Ask(
                req,
                view,
                "found",
                html`<input
                        name="tag"
                        placeholder="Tag"
                        aria-label="Tag"
                        maxlength="5"
                        size="5"
                        required
                    />
                    <input
                        name="name"
                        placeholder="Name"
                        aria-label="Name"
                        maxlength="30"
                        required
                    />`,
                "Found",
            ),
        )
    } `;
}
