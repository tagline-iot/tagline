// Chat: one room for everyone, one for each alliance, and conversations of two.
//
//   game_messages/<id>       { room, from, fromName, to, text, at }
//   game_chats/<player id>   { recent, peers }: when they wrote lately, and
//                            { name, at, unread } for each conversation
//
// A message in the room reaches every open chat page as HTML on the `world`
// channel. A conversation is private: only the two channels of its players
// get a signal, and their pages load it again.
import { randomUUID } from "tagline:crypto";
import { tell, tellWorld } from "./live.js";
import { ALLIANCES, CHATS, MESSAGES, PIRATES, PLAYERS, read, refuse } from "./store.js";

export const WORLD_ROOM = "world";
/** Stands for the player's alliance where the id of a player would be. */
export const ALLIANCE = "@alliance";
export const allianceRoom = (id) => `alliance:${id}`;
export const MAX_TEXT = 300;
const PEERS = 50;
// At most 5 messages in 10 s.
const BURST = 5;
const BURST_MS = 10_000;

/** The room of two players: the same whoever asks. */
export const roomOf = (one, other) => (other ? [one, other].sort().join(":") : WORLD_ROOM);

const chatsOf = (tx, id) => ({ recent: [], peers: {}, ...read(tx, CHATS, id) });

function remember(chats, peer, name, now, unread) {
    const peers = Object.entries({ ...chats.peers, [peer]: { name, at: now, unread } });
    peers.sort(([, a], [, b]) => b.at - a.at);
    return { ...chats, peers: Object.fromEntries(peers.slice(0, PEERS)) };
}

/**
 * Sends a message to the player `to`, or to everyone. `show` makes the HTML
 * (views/pushed.js): the message in the room, or the note a recipient gets on
 * whatever page they are.
 */
export function say(tx, { player, to, text, now, show }) {
    // Control characters would break lines of the log.
    const clean = String(text ?? "")
        .replace(/\p{Cc}+/gu, " ")
        .trim();
    if (!clean) refuse("Write something first.");
    if (clean.length > MAX_TEXT) refuse(`A message has at most ${MAX_TEXT} characters.`);
    const alliance = to === ALLIANCE;
    if (alliance && !player.alliance) refuse("You are in no alliance.");
    const recipient = to && !alliance ? read(tx, PLAYERS, to) : null;
    if (to && !alliance && (!recipient || to === PIRATES)) refuse("There is no such commander.");
    if (to === player.id) refuse("You cannot write to yourself.");

    let mine = chatsOf(tx, player.id);
    const recent = mine.recent.filter((at) => at > now - BURST_MS);
    if (recent.length >= BURST) refuse("Not so fast. Wait a few seconds.");
    mine = { ...mine, recent: [...recent, now] };

    const id = randomUUID();
    const message = {
        room: alliance ? allianceRoom(player.alliance) : roomOf(player.id, to),
        from: player.id,
        fromName: player.name,
        to: to || null,
        text: clean,
        at: now,
    };
    tx.db.create(MESSAGES, id, message);
    if (alliance) {
        for (const member of Object.keys(read(tx, ALLIANCES, player.alliance).members)) {
            tell(tx, member, "dm");
            if (member !== player.id)
                tell(tx, member, "toast", show.note(message, read(tx, PLAYERS, member)));
        }
    } else if (recipient) {
        const theirs = chatsOf(tx, to);
        const unread = (theirs.peers[player.id]?.unread ?? 0) + 1;
        tx.db.set(CHATS, to, remember(theirs, player.id, player.name, now, unread));
        mine = remember(mine, to, recipient.name, now, 0);
        tell(tx, to, "dm");
        tell(tx, player.id, "dm");
        tell(tx, to, "toast", show.note(message, recipient));
    } else {
        tellWorld(tx, "chat", show.message({ id, ...message }));
    }
    tx.db.set(CHATS, player.id, mine);
}

/** The player has the conversation in front of them. */
export function markRead(tx, playerId, peer) {
    const chats = chatsOf(tx, playerId);
    if (!chats.peers[peer]?.unread) return;
    const peers = { ...chats.peers, [peer]: { ...chats.peers[peer], unread: 0 } };
    tx.db.set(CHATS, playerId, { ...chats, peers });
    tell(tx, playerId, "dm");
}

export const conversationsOf = (tx, id) =>
    Object.entries(chatsOf(tx, id).peers).map(([peer, about]) => ({ id: peer, ...about }));

export const unreadOf = (tx, id) =>
    conversationsOf(tx, id).reduce((sum, { unread }) => sum + unread, 0);
