// Alliances, defense pacts and peace.
//
//   game_alliances/<tag, lower case> = { tag, name, leaderId, createdAt,
//                                        members, asked, invited }
//                                      each { <player id>: { name, face, at } }
//   game_alliances/all-members       = { tags: { <player id>: tag } }   for the
//                                      marks beside names on every page
//
// A player holds what the rules ask for often, so that whether two are allies
// needs no document but theirs (rules/friends.js, areAllies):
//
//   player.alliance = the id of the alliance, or null
//   player.pacts    = { <player id>: { name, status, at } }
//   player.peace    = the same for peace: no attacks, but no help either
//   status          = "offered" (by me), "asked" (by them) or "active": all that can
//                     become of it is in rules/treaty-state.js
//   player.invites  = { <alliance id>: { tag, name, at } }
//
// Both sides change in one transaction.
import { randomUUID } from "tagline:crypto";
import { areAllies, isPact } from "../rules/friends.js";
import { after, canDo, isAsked } from "../rules/treaty-state.js";
import { tell, tellWorld } from "./live.js";
import { recallGuests } from "./missions/guests.js";
import { playerIdOf, playerNow } from "./players.js";
import { report } from "./reports.js";
import { ALLIANCES, PIRATES, PLAYERS, read, refuse } from "./store.js";
import { noWar } from "./wars.js";

export const MEMBER_LIST = "all-members";
export const MOST_MEMBERS = 20;
// Of each kind, with offers.
const MOST_PACTS = 10;
const TAG = /^[A-Za-z0-9]{2,5}$/;
const NAME = /^[\p{L}\p{N}][\p{L}\p{N} '-]{2,29}$/u;

const card = ({ name, face }, now) => ({ name, face: face ?? null, at: now });

/** The entries of a map of which some were taken out by setting them to null. */
export const entriesOf = (map) => Object.entries(map ?? {}).filter(([, value]) => value);

function change(tx, id, patch) {
    tx.db.update(PLAYERS, id, patch);
    tell(tx, id, "diplomacy");
}

/** Leaves word for a player: a message now, and a report to find later. */
const inform = (tx, id, title, now) =>
    report(tx, `${id}-diplomacy-${randomUUID()}`, id, { kind: "diplomacy", title, at: now });

function commander(tx, who, player, now) {
    const id = playerIdOf(who);
    const other = id && id !== PIRATES ? playerNow(tx, id, now) : null;
    if (!other) refuse("There is no such commander.");
    if (other.id === player.id) refuse("That is you.");
    return other;
}

// --- Alliances --------------------------------------------------------------------------

function saveAlliance(tx, id, alliance) {
    tx.db.set(ALLIANCES, id, alliance);
    for (const member of Object.keys(alliance.members)) tell(tx, member, "diplomacy");
}

function mark(tx, playerId, tag) {
    const { tags } = read(tx, ALLIANCES, MEMBER_LIST) ?? { tags: {} };
    const others = Object.fromEntries(Object.entries(tags).filter(([id]) => id !== playerId));
    tx.db.set(ALLIANCES, MEMBER_LIST, { tags: tag ? { ...others, [playerId]: tag } : others });
    tellWorld(tx, "commanders");
}

function allianceOf(tx, player) {
    const alliance = player.alliance && read(tx, ALLIANCES, player.alliance);
    if (!alliance) refuse("You are in no alliance.");
    return alliance;
}

function led(tx, player) {
    const alliance = allianceOf(tx, player);
    if (alliance.leaderId !== player.id) refuse("Only the leader can do that.");
    return alliance;
}

const drop = (map, id) => Object.fromEntries(Object.entries(map).filter(([key]) => key !== id));

function join(tx, id, alliance, player, now) {
    if (player.alliance) refuse(`${player.name} is in an alliance already.`);
    if (Object.keys(alliance.members).length >= MOST_MEMBERS)
        refuse(`An alliance has at most ${MOST_MEMBERS} members.`);
    const next = {
        ...alliance,
        members: { ...alliance.members, [player.id]: card(player, now) },
        asked: drop(alliance.asked, player.id),
        invited: drop(alliance.invited, player.id),
    };
    for (const member of Object.keys(alliance.members))
        inform(tx, member, `${player.name} joined [${alliance.tag}] ${alliance.name}`, now);
    change(tx, player.id, { alliance: id, invites: { [id]: null } });
    saveAlliance(tx, id, next);
    mark(tx, player.id, alliance.tag);
}

/** Takes a member out. The oldest member follows a leader; nobody left ends it. */
function part(tx, id, alliance, memberId, now) {
    const members = drop(alliance.members, memberId);
    change(tx, memberId, { alliance: null });
    mark(tx, memberId, null);
    const [next] = Object.entries(members).sort(([, a], [, b]) => a.at - b.at);
    if (!next) {
        for (const invited of Object.keys(alliance.invited))
            change(tx, invited, { invites: { [id]: null } });
        tx.db.delete(ALLIANCES, id);
        return;
    }
    const leaderId = alliance.leaderId === memberId ? next[0] : alliance.leaderId;
    saveAlliance(tx, id, { ...alliance, members, leaderId });
    recallGuests(tx, memberId, now);
}

// The two treaties: where players hold them, and what they say.
const DEFENSE = {
    field: "pacts",
    title: "defense pact",
    signed: (name) => `You and ${name} defend each other now.`,
};
const PEACE = {
    field: "peace",
    title: "peace pact",
    signed: (name) => `There is peace between you and ${name}.`,
};

/** Offers a treaty, or accepts the one the other has offered. Signed, it ends their war. */
function sign(tx, { field, title, signed }, { player, who, now }) {
    const other = commander(tx, who, player, now);
    const mine = player[field]?.[other.id];
    if (!canDo(mine, "sign"))
        refuse(
            isPact(mine)
                ? `You have a ${title} with ${other.name} already.`
                : `${other.name} has not answered yet.`,
        );
    if (entriesOf(player[field]).length - (mine ? 1 : 0) >= MOST_PACTS)
        refuse(`You can have ${MOST_PACTS} pacts and offers of a kind.`);
    const next = after(mine, "sign");
    const active = isPact({ status: next.mine });
    const entry = ({ id, name }, status) => ({
        [field]: { [id]: { name, status, at: now } },
        ...(active && noWar(id)),
    });
    change(tx, player.id, entry(other, next.mine));
    change(tx, other.id, entry(player, next.theirs));
    const what = active ? `has signed the ${title}` : `offers you a ${title}`;
    inform(tx, other.id, `${player.name} ${what}`, now);
    return active ? signed(other.name) : `${other.name} has your offer.`;
}

/** Ends a treaty, takes an offer back or declines one. */
function end(tx, { field, title }, { player, who, now }) {
    const other = commander(tx, who, player, now);
    const mine = player[field]?.[other.id];
    if (!canDo(mine, "end")) refuse(`You have no ${title} with ${other.name}.`);
    // On both sides nothing is left of it, whatever it was: "none".
    change(tx, player.id, { [field]: { [other.id]: null } });
    change(tx, other.id, { [field]: { [player.id]: null } });
    if (isPact(mine)) {
        inform(tx, other.id, `${player.name} has ended your ${title}`, now);
        if (field === DEFENSE.field) recallGuests(tx, player.id, now);
        return `The ${title} with ${other.name} is over.`;
    }
    if (isAsked(mine)) inform(tx, other.id, `${player.name} declines your ${title}`, now);
    return null;
}

const DEEDS = {
    found(tx, { player, tag, name, now }) {
        if (player.alliance) refuse("Leave your alliance first.");
        if (!TAG.test(tag ?? "")) refuse("A tag has 2 to 5 letters or digits.");
        const title = String(name ?? "").trim();
        if (!NAME.test(title)) refuse("A name has 3 to 30 letters, digits, spaces or dashes.");
        const id = tag.toLowerCase();
        if (read(tx, ALLIANCES, id)) refuse("That tag is taken.");
        const alliance = {
            tag,
            name: title,
            leaderId: player.id,
            createdAt: now,
            members: { [player.id]: card(player, now) },
            asked: {},
            invited: {},
        };
        saveAlliance(tx, id, alliance);
        change(tx, player.id, { alliance: id });
        mark(tx, player.id, tag);
        return `[${tag}] ${title} is founded.`;
    },

    /** Asks to be admitted; with an invitation it is the last word. */
    apply(tx, { player, alliance: id, now }) {
        const alliance = TAG.test(id ?? "") && read(tx, ALLIANCES, id);
        if (!alliance) refuse("There is no such alliance.");
        if (player.alliance) refuse("Leave your alliance first.");
        if (alliance.invited[player.id]) {
            join(tx, id, alliance, player, now);
            return `Welcome to [${alliance.tag}] ${alliance.name}.`;
        }
        if (alliance.asked[player.id]) refuse("They have not answered yet.");
        if (Object.keys(alliance.asked).length >= 50) refuse("Too many are waiting already.");
        const asked = { ...alliance.asked, [player.id]: card(player, now) };
        saveAlliance(tx, id, { ...alliance, asked });
        inform(tx, alliance.leaderId, `${player.name} wants to join your alliance`, now);
        tell(tx, player.id, "diplomacy");
        return `[${alliance.tag}] has your application.`;
    },

    refuseInvite(tx, { player, alliance: id }) {
        const alliance = TAG.test(id ?? "") && read(tx, ALLIANCES, id);
        change(tx, player.id, { invites: { [String(id)]: null } });
        if (!alliance?.invited[player.id]) return null;
        saveAlliance(tx, id, { ...alliance, invited: drop(alliance.invited, player.id) });
        return "Declined.";
    },

    invite(tx, { player, who, now }) {
        const alliance = led(tx, player);
        const other = commander(tx, who, player, now);
        if (alliance.asked[other.id]) return DEEDS.admit(tx, { player, who, now });
        if (other.alliance) refuse(`${other.name} is in an alliance already.`);
        if (alliance.invited[other.id]) refuse(`${other.name} has not answered yet.`);
        if (Object.keys(alliance.invited).length >= 50) refuse("Too many are invited already.");
        const { tag, name } = alliance;
        const invited = { ...alliance.invited, [other.id]: card(other, now) };
        saveAlliance(tx, player.alliance, { ...alliance, invited });
        change(tx, other.id, { invites: { [player.alliance]: { tag, name, at: now } } });
        inform(tx, other.id, `${player.name} invites you to [${tag}] ${name}`, now);
        return `${other.name} is invited.`;
    },

    admit(tx, { player, who, now }) {
        const alliance = led(tx, player);
        const other = commander(tx, who, player, now);
        if (!alliance.asked[other.id]) refuse(`${other.name} has not asked to join.`);
        join(tx, player.alliance, alliance, other, now);
        inform(tx, other.id, `You are a member of [${alliance.tag}] ${alliance.name} now`, now);
        return `${other.name} is one of you now.`;
    },

    turnAway(tx, { player, who, now }) {
        const alliance = led(tx, player);
        const other = commander(tx, who, player, now);
        const asked = drop(alliance.asked, other.id);
        const invited = drop(alliance.invited, other.id);
        saveAlliance(tx, player.alliance, { ...alliance, asked, invited });
        change(tx, other.id, { invites: { [player.alliance]: null } });
        return null;
    },

    remove(tx, { player, who, now }) {
        const alliance = led(tx, player);
        const other = commander(tx, who, player, now);
        if (!alliance.members[other.id]) refuse(`${other.name} is not a member.`);
        part(tx, player.alliance, alliance, other.id, now);
        inform(tx, other.id, `You are no longer a member of [${alliance.tag}]`, now);
        return `${other.name} has left.`;
    },

    leave(tx, { player, now }) {
        part(tx, player.alliance, allianceOf(tx, player), player.id, now);
        return "You have left the alliance.";
    },

    // --- Treaties ---------------------------------------------------------------------

    pact: (tx, deed) => sign(tx, DEFENSE, deed),
    endPact: (tx, deed) => end(tx, DEFENSE, deed),
    peace(tx, deed) {
        const other = commander(tx, deed.who, deed.player, deed.now);
        if (areAllies(deed.player, other)) refuse(`${other.name} is your ally already.`);
        return sign(tx, PEACE, deed);
    },
    endPeace: (tx, deed) => end(tx, PEACE, deed),
};

/** One step in diplomacy, `what`, by `player`. Returns a message or null. */
export function negotiate(tx, { what, ...deed }) {
    if (!Object.hasOwn(DEEDS, what)) refuse("There is no such order.");
    return DEEDS[what](tx, deed);
}

/** The ids of everyone who is an ally of the player. */
export function alliesOf(tx, player) {
    const members = player.alliance ? read(tx, ALLIANCES, player.alliance)?.members : null;
    const partners = entriesOf(player.pacts)
        .filter(([, pact]) => isPact(pact))
        .map(([id]) => id);
    return [...new Set([...Object.keys(members ?? {}), ...partners])].filter(
        (id) => id !== player.id,
    );
}
