// What is pushed to open pages as HTML. The world (src/world/) decides that
// something happened and who hears of it, but not how it looks: whoever starts
// it, a route or a task, hands it this object as `show`.
import { StatusMark } from "./status.js";
import { AllyToast, AttackToast, Message, MessageToast, RoundToast } from "./toasts.js";

/** `links.url(path)` is an address of the web app, as a request of it has. */
export const pushed = (links) => ({
    /** A chat message in the room of everyone, and the note of one on another page. */
    message: (message) => String(Message(message)),
    note: (message, recipient) => String(MessageToast(links, message, recipient)),
    /** Whether a commander is online. */
    mark: (online) => String(StatusMark(online)),
    /** A fleet sets out: for the one it will attack, and for their allies. */
    attack: (mission) => String(AttackToast(mission)),
    attackOnAlly: (mission, target) => String(AllyToast(mission, target)),
    /** A round of a battle. */
    round: (battle, report) => String(RoundToast(battle, report)),
});

/** The same for a task, which has no request: the web app is the function "game". */
export const pushedFrom = ({ tenant }) => pushed({ url: (path) => `/fn/${tenant}/game${path}` });
