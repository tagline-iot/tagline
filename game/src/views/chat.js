// The chat page: a log, the player's conversations, and who is there.
import { html, hx } from "tagline:html";
import { ALLIANCE, MAX_TEXT } from "../world/chat.js";
import { PageLink } from "./layout.js";
import { Ago, Face, Live, Panel } from "./parts.js";
import { Status, World } from "./status.js";

const at = (req, view, path) => req.url(`/p/${view.id}/${path}`);
const within = (path, view) => (view.peer ? `${path}?with=${view.peer.id}` : path);

/**
 * One message. The same HTML is on the page and in the event that adds it;
 * assets/game.js drops one whose id is there already.
 */
export const Message = ({ id, from, fromName, text, at: when }) =>
    html`<li id="msg-${id}" data-from="${from}">
        <time data-clock="${when}">${new Date(when).toISOString().slice(11, 16)}</time>
        <b>${fromName}</b> <span>${text}</span>
    </li>`;

/** A note about a message for a recipient on another page. */
export const MessageToast = (req, { from, fromName, to, text }, recipient) => {
    const room = to === ALLIANCE ? ALLIANCE : from;
    return html`<li class="toast report" data-chat="${room}">
        <b>${fromName}</b> ${to === ALLIANCE && html`<small>to the alliance</small>`} ${text}
        ${PageLink(req.url(`/p/${recipient.home}/chat?with=${room}`), "answer")}
    </li>`;
};

// Newest first; the style sheet turns the list around, so that it stays
// scrolled to its end.
const Lines = (messages) => messages.map(({ id, data }) => Message({ id, ...data }));

export function Log(req, view) {
    const { peer, messages } = view;
    if (!peer)
        return Live(
            at(req, view, "parts/log"),
            [],
            html`<ol
                class="log"
                aria-label="Messages"
                ${hx({ sseSwap: "chat", target: "this", swap: "afterbegin" })}
            >
                ${Lines(messages)}
            </ol>`,
        );
    return Live(
        at(req, view, within("parts/log", view)),
        ["dm"],
        html`<ol class="log" aria-label="Messages" data-with="${peer.id}">
            ${Lines(messages)}
        </ol>`,
    );
}

export const ChatForm = (req, view, { text = "", error, sent } = {}) =>
    html`<form
        id="chat-form"
        ${hx({ post: at(req, view, within("say", view)), target: "this", swap: "outerHTML" })}
    >
        ${error && html`<p class="alarm" role="alert">${error}</p>`}
        <input
            id="chat-text"
            name="text"
            value="${text}"
            maxlength="${MAX_TEXT}"
            autocomplete="off"
            aria-label="Message"
            placeholder="${view.peer ? `To ${view.peer.name}` : "To everyone"}"
            required
            ${(sent || error) && html`autofocus`}
        />
        <button>Send</button>
    </form>`;

export function Conversations(req, view) {
    const { conversations, peer, player, now } = view;
    const row = (to, label, more, current) =>
        html`<li>${PageLink(at(req, view, to), label, { current })} ${more}</li>`;
    return Live(
        at(req, view, within("parts/conversations", view)),
        ["dm"],
        Panel(
            "Rooms",
            html`<ul class="people">
                ${row("chat", "Everyone", "", !peer)}
                ${player.alliance && row(`chat?with=${ALLIANCE}`, "Your alliance", "", peer?.id === ALLIANCE)}
                ${conversations.map(({ id, name, at: when, unread }) =>
                    row(
                        `chat?with=${id}`,
                        name,
                        unread > 0 ? Badge(unread) : Ago(when, now),
                        id === peer?.id,
                    ),
                )}
            </ul>`,
        ),
    );
}

export function Commanders(req, view) {
    const { commanders, online, player, now } = view;
    const here = (id) => id === player.id || online.has(id);
    const sorted = commanders.toSorted((a, b) => here(b.id) - here(a.id));
    return Live(
        at(req, view, "parts/commanders"),
        ["commanders"],
        Panel(
            "Commanders",
            html`<ul class="people">
                ${sorted.map(
                    ({ id, data }) =>
                        html`<li>
                            ${Status(view, id)} ${Face(req, data.face)}
                            ${
                                id === player.id
                                    ? html`<b>${data.name}</b>`
                                    : PageLink(at(req, view, `chat?with=${id}`), data.name)
                            }
                            ${!here(id) && Ago(data.seenAt, now)}
                        </li>`,
                )}
            </ul>`,
        ),
        { spreadMs: 3000 },
    );
}

const Peer = (req, view) => {
    const { peer } = view;
    if (peer.id === ALLIANCE) return peer.name;
    return html`${Status(view, peer.id)} ${peer.name}
        <small>${PageLink(at(req, view, `diplomacy?with=${peer.name}`), "offer a pact")}</small>`;
};

/**
 * The room of everyone and the marks follow the `world` channel, a
 * conversation the player's own: it has to be outside World().
 */
export function Chat(req, view) {
    const { peer } = view;
    const room = html`<section class="panel room">
        ${Log(req, view)} ${ChatForm(req, view)}
    </section>`;
    return html`<div class="chat">
        ${World(
            req,
            html`<h2>${peer ? Peer(req, view) : "Everyone"}</h2>
                ${!peer && room}
                <div class="commanders">${Commanders(req, view)}</div>`,
        )}
        ${peer && room}
        <div class="rooms">${Conversations(req, view)}</div>
    </div>`;
}

export const Badge = (count) => html`<b class="badge" aria-label="${count} unread">${count}</b>`;

/** How many messages wait for the player, beside the menu. */
export const Unread = (req, view) =>
    Live(at(req, view, "parts/unread"), ["dm"], view.unread > 0 && Badge(view.unread));
