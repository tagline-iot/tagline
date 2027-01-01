// The game's collections and how its documents are read and written.
//
//   game_settings/universe       speeds and starting resources, written by deploy.sh
//   game_accounts/<player id>    { hash }: the password, apart from the player
//   game_players/<player id>     race, character, research, fleets in the air, home
//   game_planets/1-42-8          one per occupied coordinate, so an id is a place
//   game_map/<galaxy>-<block>    what the map shows of each planet
//   game_missions/<uuid>         one per fleet in the air, deleted when it lands
//   game_battles/<mission id>    the state and rounds of a battle
//   game_debris/1-42-8           what battles left in orbit
//   game_reports/<id>            messages to players
//   game_inbox/<player id>       { unseen }: reports since the player last saw the list
//   game_presence/<player id>    when a commander came or left last
//   game_messages/<uuid>         a chat message
//   game_chats/<player id>       a player's conversations and unread messages
//   game_bots/<player id>        what a computer player has in mind
//   game_alliances/<tag>         members, and who wants to be one (diplomacy.js)
//   game_offers/<uuid>           what is on the market
//   game_rankings/current        the leaderboard, written by its cron job
//   game_rounds/current          the round, and /<number> those before (rounds.js)
//
// Everything that changes the world runs in a transaction, and takes the
// transaction object `tx` first.
export const SETTINGS = "game_settings";
export const ACCOUNTS = "game_accounts";
export const PLAYERS = "game_players";
export const PLANETS = "game_planets";
export const MAP = "game_map";
export const MISSIONS = "game_missions";
export const BATTLES = "game_battles";
export const DEBRIS = "game_debris";
export const REPORTS = "game_reports";
export const INBOX = "game_inbox";
export const PRESENCE = "game_presence";
export const MESSAGES = "game_messages";
export const CHATS = "game_chats";
export const BOTS = "game_bots";
export const ALLIANCES = "game_alliances";
export const OFFERS = "game_offers";
export const RANKINGS = "game_rankings";
export const ROUNDS = "game_rounds";

/** The owner of planets that no player holds. */
export const PIRATES = "pirates";

const DEFAULTS = {
    economySpeed: 1,
    researchSpeed: 1,
    fleetSpeed: 1,
    // Pause between the rounds of a battle.
    roundMs: 2000,
    startResources: { metal: 500, crystal: 500, deuterium: 0 },
    // Of a new commander, at speed 1 (rules/protection.js).
    protectionHours: 72,
    // How many levels of a star gate win the round.
    gateLevels: 10,
    debrisHours: 72,
    reportDays: 7,
    // Multiplies the pauses of computer players; tests make them short.
    botPace: 1,
};

export const read = (tx, collection, id) => tx.db.get(collection, id)?.data ?? null;

export const universeOf = (tx) => ({ ...DEFAULTS, ...read(tx, SETTINGS, "universe") });

/**
 * A rule of the game said no. The web app shows the message to the player;
 * the transaction it is thrown from is rolled back.
 */
export class Refusal extends Error {
    constructor(message) {
        super(message);
        this.name = "Refusal";
        this.code = "refused";
    }
}

export function refuse(message) {
    throw new Refusal(message);
}
