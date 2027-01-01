// A commander's level. Experience is counted in resources: those put into
// finished buildings and research, and those the enemy lost in battle.
//
//   player.experience   absent on players from before there were levels
//
// Building prices double and so do the levels: the first takes 10,000, each
// one after it twice as much as the one before.
const FIRST = 10_000;
export const MAX_LEVEL = 20;

// In percent, per level above the first. Only what is settled when something
// begins: mines are not here, because what they yielded is worked out later,
// and a new level would change the past.
const PER_LEVEL = { building: 2, research: 2, yard: 2, attack: 1, shield: 1, hull: 1 };

/** The experience that `level` takes in all. */
export const neededFor = (level) => FIRST * (2 ** (level - 1) - 1);

export function levelOf(experience = 0) {
    let level = 1;
    while (level < MAX_LEVEL && experience >= neededFor(level + 1)) level += 1;
    return level;
}

/** The traits a level adds to those of race and character. */
export const levelTraits = (level) =>
    Object.fromEntries(Object.entries(PER_LEVEL).map(([name, each]) => [name, each * (level - 1)]));
