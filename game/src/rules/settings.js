// What the administrator can tune (src/admin.js): every setting with its
// limits, and how a form with them is read. The values are kept in the
// document game_settings/universe; `bots` is not, because the computer players
// themselves say who of them plays.
import { GALAXIES, SYSTEMS } from "./fleet.js";

export const DEFAULTS = {
    economySpeed: 1,
    researchSpeed: 1,
    fleetSpeed: 1,
    // Pause between the rounds of a battle.
    roundMs: 2000,
    startResources: { metal: 500, crystal: 500, deuterium: 0 },
    // The part of space in use: for new homes, colonies and the map.
    galaxies: GALAXIES,
    systems: SYSTEMS,
    // So many systems have a planet of pirates.
    pirates: 20,
    // Multiplies the pauses of computer players; tests make them short.
    botPace: 1,
    // How long they sleep, each at its own time of the day.
    botSleepHours: 8,
    signup: true,
    // How many people may take part; 0 is no limit.
    maxPlayers: 0,
    // Of a new commander, at speed 1 (rules/protection.js).
    protectionHours: 72,
    // How many levels of a star gate win the round.
    gateLevels: 10,
    debrisHours: 72,
    reportDays: 7,
};

export const MOST_PIRATES = 100;
export const MOST_BOTS = 12;

const number = (name, title, min, max, more = {}) => ({ name, title, min, max, ...more });

/** The form: groups of fields. A name with a dot is a field within a field. */
export const GROUPS = [
    {
        title: "Speed",
        about: "How much faster than real time. What is being built or flies already keeps its time.",
        fields: [
            number("economySpeed", "Economy: mines, building, research", 0.1, 10_000, {
                fraction: true,
            }),
            number("researchSpeed", "Research, on top of the economy", 0.1, 1000, {
                fraction: true,
            }),
            number("fleetSpeed", "Fleets, and how fast loyalty recovers", 0.1, 10_000, {
                fraction: true,
            }),
            number("roundMs", "Pause between the rounds of a battle, in ms", 100, 60_000),
        ],
    },
    {
        title: "Resources at the start",
        about: "Of those who join from now on.",
        fields: ["metal", "crystal", "deuterium"].map((name) =>
            number(`startResources.${name}`, name, 0, 10_000_000),
        ),
    },
    {
        title: "Map",
        about: "Where new homes and colonies may be. It cannot be made smaller than what is inhabited.",
        fields: [
            number("galaxies", "Galaxies", 1, GALAXIES),
            number("systems", "Systems in each galaxy", 10, SYSTEMS),
        ],
    },
    {
        title: "Pirates and computer players",
        about: "With fewer pirates, the furthest planets they still hold are removed. Computer players who stop keep their planets.",
        fields: [
            number("pirates", "Planets of pirates", 0, MOST_PIRATES),
            number("bots", "Computer players", 0, MOST_BOTS),
            number("botPace", "Pauses of computer players: 2 is twice as slow", 0.01, 100, {
                fraction: true,
            }),
            number("botSleepHours", "Hours a day that each of them sleeps", 0, 12),
        ],
    },
    {
        title: "Players",
        about: "Whoever takes part already is not affected.",
        fields: [
            { name: "signup", title: "New players may join", flag: true },
            number("maxPlayers", "Most players, without computer players; 0 is no limit", 0, 10_000),
            number("protectionHours", "Beginner's protection in hours, at speed 1", 0, 10_000),
        ],
    },
    {
        title: "Round and cleaning up",
        fields: [
            number("gateLevels", "Levels of a star gate that win the round", 1, 50),
            number("debrisHours", "Hours until debris is gone", 1, 10_000),
            number("reportDays", "Days until reports, messages and offers are gone", 1, 365),
        ],
    },
];

const FIELDS = GROUPS.flatMap(({ fields }) => fields);

/** The value of a field in the settings. */
export const valueOf = (settings, name) =>
    name.split(".").reduce((within, key) => within?.[key], settings);

/** `{ values, errors }` of a form that was sent; errors by the name of the field. */
export function readForm(body = {}) {
    const values = {};
    const errors = {};
    for (const { name, min, max, flag, fraction } of FIELDS) {
        const text = String(body?.[name] ?? "").trim();
        let value = flag ? text === "on" : Number(text);
        if (!flag) {
            const fits = text !== "" && Number.isFinite(value) && value >= min && value <= max;
            if (!fits || !(fraction || Number.isInteger(value))) {
                errors[name] = `${fraction ? "A number" : "A whole number"} from ${min} to ${max}`;
                value = text;
            }
        }
        const [first, second] = name.split(".");
        if (second) values[first] = { ...values[first], [second]: value };
        else values[first] = value;
    }
    if (!errors.pirates && !errors.systems && values.pirates > values.systems)
        errors.pirates = "There is one in a system at most: more than there are systems";
    return { values, errors };
}

/** Whether a place is within the part of space that is in use. */
export const isWithin = ({ galaxy, system }, { galaxies, systems }) =>
    galaxy <= galaxies && system <= systems;
