// Who plays: races, characters and the captains of the pirates. Each brings
// `traits`, percentages that the formulas of the other rules apply. Someone
// without any is what the formulas say, so every one of them takes traits last
// and does without.
//
// A commander is of one race and has one character, chosen when signing up;
// their traits add up. A pirate captain belongs to a planet, not to a player.

/** What a trait is called. All are in percent but `spying`, which counts levels. */
export const TRAITS = {
    metal: "metal",
    crystal: "crystal",
    deuterium: "deuterium",
    energy: "energy",
    building: "construction speed",
    yard: "shipyard speed",
    research: "research speed",
    attack: "attack",
    shield: "shields",
    hull: "hull",
    speed: "flight speed",
    hold: "cargo hold",
    spying: "espionage levels",
};

export const RACES = {
    terran: {
        title: "Terrans",
        about: "Far from home and curious about everything. They never excel, and never fail.",
        traits: { research: 10, yard: 5, hold: 10 },
    },
    vorrak: {
        title: "Vorrak",
        about: "Scaled hunters who count their years in battles. Books bore them.",
        traits: { attack: 15, hull: 10, research: -15 },
    },
    zikk: {
        title: "Zikk",
        about: "One hive, a billion hands. Their ships are thin-skinned, and there is always another.",
        traits: { yard: 25, speed: 10, hull: -10, shield: -5 },
    },
    sylith: {
        title: "Sylith",
        about: "Walking gardens that grow their refineries. They do not care for guns.",
        traits: { deuterium: 20, crystal: 10, attack: -10 },
    },
    quorl: {
        title: "Quorl",
        about: "Living crystal, older than their star. They have never hurried.",
        traits: { crystal: 15, shield: 15, speed: -10 },
    },
    axiom: {
        title: "Axiom",
        about: "Machines whose makers are long gone. They build because nobody told them to stop.",
        traits: { building: 15, energy: 15, deuterium: -15 },
    },
};

export const CHARACTERS = {
    admiral: {
        title: "Admiral",
        about: "Leads from the first ship.",
        traits: { attack: 5, hull: 5 },
    },
    engineer: {
        title: "Engineer",
        about: "Has never seen a finished building.",
        traits: { building: 15 },
    },
    scientist: {
        title: "Scientist",
        about: "Sleeps in the laboratory.",
        traits: { research: 15 },
    },
    trader: {
        title: "Trader",
        about: "Finds room for one more crate.",
        traits: { hold: 30 },
    },
    scout: {
        title: "Scout",
        about: "Was there before you, and left.",
        traits: { speed: 10, spying: 1 },
    },
    overseer: {
        title: "Overseer",
        about: "Counts every ton.",
        traits: { metal: 5, crystal: 5, deuterium: 5 },
    },
};

/**
 * Pirate captains. `garrison(strength, roll)` is what guards a planet of
 * theirs: strength grows with the distance from the centre, and `roll(from,
 * to)` throws dice. `hoard` multiplies what is in the stores.
 */
export const CAPTAINS = {
    vox: {
        title: "Redbeard Vox",
        about: "Attacks first, and asks who it was later.",
        words: "Boarding parties, ready! This one still has paint on it.",
        base: "Rustport",
        traits: { attack: 10 },
        hoard: 1,
        garrison: (strength, roll) => ({
            rocket_launcher: strength * roll(1, 3),
            light_fighter: strength * roll(2, 5),
            ...(strength > 2 && { heavy_fighter: strength * 2, cruiser: strength }),
        }),
    },
    static: {
        title: "Mother Static",
        about: "Sits behind her guns and listens to your radio.",
        words: "I heard you coming three systems ago, dear.",
        base: "Relay",
        traits: { shield: 20 },
        hoard: 1,
        garrison: (strength, roll) => ({
            rocket_launcher: strength * roll(4, 7),
            ...(strength > 2 && { light_laser: strength * 4, heavy_laser: strength }),
        }),
    },
    magpie: {
        title: "The Magpie",
        about: "Hoards what shines and pays too few guards.",
        words: "Mine! All of it! Do not touch the spoons!",
        base: "Vault",
        traits: {},
        hoard: 3,
        garrison: (strength, roll) => ({
            rocket_launcher: strength * roll(2, 3),
            light_fighter: strength * roll(1, 2),
            ...(strength > 2 && { light_laser: strength * 2 }),
        }),
    },
    null: {
        title: "Captain Null",
        about: "Nobody has seen the face under the hood, and nobody wants to.",
        words: "...",
        base: "Dock",
        traits: { hull: 15 },
        hoard: 1,
        garrison: (strength, roll) => ({
            rocket_launcher: strength * roll(2, 4),
            light_fighter: strength * roll(1, 3),
            ...(strength > 2 && { cruiser: strength * 2 }),
        }),
    },
    ixx: {
        title: "Broodqueen Ixx",
        about: "A hive without a home. For each fighter you shoot, two hatch.",
        words: "So many of us. So few of you.",
        base: "Hive",
        traits: { attack: -10 },
        hoard: 1,
        garrison: (strength, roll) => ({
            light_fighter: strength * roll(5, 8),
            ...(strength > 2 && { heavy_fighter: strength * 3 }),
        }),
    },
};

export const captainOf = (random) => {
    const ids = Object.keys(CAPTAINS);
    return ids[Math.floor(random() * ids.length)];
};

/** Adds up the traits of several sources; what cancels out is left out. */
export function addTraits(...sources) {
    const sum = {};
    for (const traits of sources)
        for (const [name, amount] of Object.entries(traits ?? {}))
            sum[name] = (sum[name] ?? 0) + amount;
    return Object.fromEntries(Object.entries(sum).filter(([, amount]) => amount !== 0));
}

/** The traits of a player; none for one who has not chosen a race yet. */
export const traitsOf = ({ race, character }) =>
    addTraits(RACES[race]?.traits, CHARACTERS[character]?.traits);

/** `value` with the bonus of one trait. */
export const boost = (value, traits, name) => (value * (100 + (traits?.[name] ?? 0))) / 100;

// A face names a picture, and who is on it: "vorrak-admiral", "captain-vox".
// Planets, battles and lists keep it beside the name of the owner.
export const faceOf = ({ race, character }) => (race ? `${race}-${character}` : null);
export const captainFace = (id) => `captain-${id}`;

/** Who a face shows: "Vorrak, Admiral". */
export function faceTitle(face) {
    const [first, second] = String(face).split("-");
    if (first === "captain") return CAPTAINS[second]?.title ?? "Pirate";
    return `${RACES[first]?.title}, ${CHARACTERS[second]?.title}`;
}
