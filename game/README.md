# Star Settlers

A multiplayer space strategy game in the browser that runs on tagline alone:
functions, documents, workflows, jobs and streams. It is there to prove that
they carry a real application, and to measure them.

Players sign up, raise buildings, research, build ships, and send them to
trade, spy, settle, recycle, attack or conquer. They chat with everyone or in private,
and see who is online. Everything goes on while nobody is
looking, and open pages hear of it at once. How each part is built, with code,
is in
[Building an application on functions](../docs/reference/functions-application-patterns.md).

## Start it

You need Zig, [bun](https://bun.sh), `curl` and `openssl`.

```sh
make tagline-game-build        # the server, and tagline-fn

TAGLINE_ADMIN_USER=admin TAGLINE_ADMIN_PASS=admin TAGLINE_HTTP_PORT=9080 \
TAGLINE_STREAM_SECRET=change-me TAGLINE_DB_PATH=/tmp/game/control.db \
    output/game/build/bin/tagline

# in another terminal
export TAGLINE_URL=http://127.0.0.1:9080 TAGLINE_ADMIN_USER=admin TAGLINE_ADMIN_PASS=admin
make tagline-game-deploy
```

Open <http://127.0.0.1:9080/fn/game/game/>, choose "I am new here", and order
a metal mine. To see pages updated live, sign up a second commander in a
private window, find the first one under Galaxy, and attack.

`deploy.sh` takes options, through `TAGLINE_GAME_DEPLOY_ARGS`:

| Option | Default | |
| --- | --- | --- |
| `--tenant` | `game` | The tenant to deploy to |
| `--speed` | 100 in a new universe, then unchanged | How much faster than real time the universe runs |
| `--pirates` | 20 in a new universe, then unchanged | Systems with a planet of pirates |
| `--bots` | 6 in a new universe, then unchanged | Computer players, 0 to 12 |
| `--opens` | at once | When a new universe opens, as `date -d` reads it: `"2027-01-15 18:00"` or `"+2 days"` |
| `--new-round` | | Begin the next round. **Deletes the world**; see below |
| `--round-ms` | 2000 | Pause between the rounds of a battle; set together with `--speed` |

Running it again deploys what changed and keeps the world.

## Settings

<http://127.0.0.1:9080/fn/game/game-admin/> tunes a running universe: speeds,
resources at the start, the size of the map, pirates, computer players, how many
people may join, protection, the levels of the star gate, and when old things
are deleted. It asks for the **admin login of the server**
(`TAGLINE_ADMIN_USER`), not for an account of the game.

- Every planet is brought up to date before a speed changes, so the new speed
  counts from that moment. What is being built, and fleets in the air, keep
  their time.
- The map cannot be made smaller than what is inhabited. Distances stay as they
  are in the full map.
- With fewer pirates, the furthest planets they still hold are removed. Those
  that were conquered stay.

The settings and their limits are in
[src/rules/settings.js](src/rules/settings.js).

## Rounds

The game is played in rounds, as in Travian. It does not wait for a number of
players: it opens at a set time, and people may join until the end.

1. **Before the opening** (`--opens`) commanders sign up, choose a planet name,
   chat and found alliances. Nothing is produced and no other order is taken.
   A line on every page counts down.
2. **Beginner's protection** keeps a new commander from being attacked,
   conquered or spied on for 72 hours, divided by the speed of the universe,
   but at least 15 minutes. It begins with the round or on joining, and ends at
   once when they attack another commander. Pirates do not count.
3. **The goal** is a *star gate*, a building with 10 levels. It needs robot
   factory 5, energy technology 5 and astrophysics 3, and stands on colonies
   only. A colony can be conquered, and its gate comes with it. Every page
   shows the furthest gate, and the Ranking page all of them.
4. **The end** comes with the last level. The commander who finished it has won,
   with their alliance. No more orders are taken, and within a minute the round
   is in the hall of fame on the Ranking page.
5. **The next round** begins when you say so:

   ```sh
   make tagline-game-deploy TAGLINE_GAME_DEPLOY_ARGS='--new-round --opens "+1 day"'
   ```

   This deletes planets, fleets, alliances and messages. Accounts, settings and
   the hall of fame stay; whoever signs in chooses a race and gets a new
   planet. While nobody has won it refuses, unless you add `--abandon`.

Hours of protection and levels of the gate are on the settings page.

## The map

The galaxy page has two tabs. **Map** shows every planet of all three
galaxies, **Table** one system. Each galaxy is a spiral with system 1 at its
centre.

- Drag to move, turn the wheel or pinch to zoom, or use the buttons. With the
  map in focus, the arrow keys, + and - do the same.
- Click a planet for its card. Click a star to go to its system: its table
  opens beside it, and its free places can be clicked, too.
- Spy, attack and the other missions open the fleet form in a window, so you
  stay where you are.
- Ships fly over the map as they move: your fleets, and those on their way to
  you. Fleets of others are not shown; that is what spying is for.

- The card of a place and the table say what mines yield there and how many
  fields it has, also where nobody lives yet: 100% is ordinary, and what is
  clearly better is green. Orbits 6 to 10 are rich in metal (135% in orbit 8),
  1 to 3 in crystal (140% in orbit 1), and the colder a planet, the more
  deuterium (about 200% in orbit 15).

The map needs WebGL, which every current browser has. The table does not.

## Move ships between your planets

The mission **Deploy** stations ships at another planet of yours: on the map or
in the table, choose *move ships here* on the planet they shall go to. They may
take cargo along. From then on they belong to that planet: they defend it, and
it is the one that sends them. The mission needs a fleet slot only until they
arrive. **Transport** is for cargo alone: its ships come back.

Defenses cannot be moved.

## Standing orders

On the Fleet page, **New standing order** sends the same fleet again and again,
also while you are away. Choose the mission, the target, the ships and the cargo
of each flight, and what must always stay on the planet.

- The fleet sets out within seconds once the planet has all its ships, the cargo,
  the fuel and what has to stay. Until then the order says what it waits for.
- Each order has one fleet in the air at a time, and each takes a fleet slot. You may
  also set the minutes from one launch to the next, and have 10 orders.
- Transport, Deploy, Attack, Espionage and Recycle can be repeated. Found and
  conquer planets by hand.
- An order is paused, with a report, when an attack is not won, when the target has
  a new owner, or when you lose its planet. Calling its fleet back pauses it, too.
- Routine deliveries and landings write no reports; battles and espionage do.

## Conquer a planet

Winning an attack brings loot. To take the planet itself, wear down its
loyalty, which works much as in Travian:

1. Research astrophysics to level 3 and have room for another planet: you may
   hold 2 at level 1, 3 at level 3, 4 at level 5.
2. Build **governor ships** (shipyard 8, impulse drive 5).
3. Send at least one with a strong escort on the mission **Conquer**. If you
   win and a governor survives, the planet loses 20 to 30 points of loyalty,
   however many governors were there.
4. Do it again. Loyalty starts at 100 and comes back by 2 points an hour,
   times the universe's fleet speed, so send the waves close together, each
   with its own governor. Each fleet needs a slot (computer technology).
   The galaxy, the window that sends the fleet and the report of each battle
   show the loyalty and how many wins are missing.
5. At 0 the planet is yours. The last fleet stays there, and one governor
   ship is used up.

Buildings, stores and repaired defenses come with the planet, but what was
being built is lost. It starts with a loyalty of 50 to you, so defend it. The
former owner's fleets that are away fly to their homeworld.

A homeworld cannot be conquered. Pirates' planets can.

## Spies, and how to stop them

Espionage probes always show a planet's stores. Its loyalty is no secret: the
galaxy shows it to everyone. What else they see depends on the probes that get
through, plus the spy's level of espionage technology, less the level of the
planet's commander: 2 show ships and defenses, 4 buildings, 6 research.

Armed ships and defenses shoot at probes before they see anything, and so do
the fleets of allies that defend the planet. Cargo ships, recyclers and shield
domes do not count. Of a spy of the same level, 100 armed units shoot down 25%.
Each level the commander is ahead doubles that, and each level behind halves
it, up to 90%. If no probe is left, the spy learns nothing. The Overview page
shows the share for your planet, without allies. The rules are in
[src/rules/espionage.js](src/rules/espionage.js).

## Races, characters and captains

A new commander chooses a race and a character, once. Their traits add up, and
the picture is drawn from both. The Commander page lists everyone with their
numbers. Commanders from before there were races choose there, too.

| Race | Good at | Bad at |
| --- | --- | --- |
| Terrans | A little of research, shipyard and cargo | |
| Vorrak | Attack, hull | Research |
| Zikk | Shipyard, flight speed | Hull, shields |
| Sylith | Deuterium, crystal | Attack |
| Quorl | Crystal, shields | Flight speed |
| Axiom | Construction, energy | Deuterium |

The characters are admiral, engineer, scientist, trader, scout and overseer.
Computer players have races, too, and some speak like it.

Pirate planets belong to captains: Redbeard Vox comes with fighters, Mother
Static with guns, The Magpie with full stores and few guards, Captain Null
with cruisers and Broodqueen Ixx with a swarm.

All of them are data in [src/rules/people.js](src/rules/people.js). To add
one, write an entry there, draw it in [tools/sprites.js](tools/sprites.js) and
run `bun run sprites`.

## Levels

Commanders gain experience: one for each resource put into a building or a
research, when it is finished, and one for each that the enemy's destroyed
ships and defenses were worth. Allies who defend a planet share what its battle
teaches. Level 2 takes 10,000, and each level twice as much as the one before,
up to level 20.

Each level above the first adds 2% to the speed of construction, research and
shipyard, and 1% to attack, shields and hull. What has been started keeps its
time. Levels last until the end of the round, also if planets are lost; the
numbers are in [src/rules/level.js](src/rules/level.js).

## Alliances and defense pacts

Commanders are at war, at peace, allies, or nothing to each other. Races never are.
The Diplomacy page shows all of it; the relation also stands beside names and in
colour on the map, and the menu says *war* for as long as you are in one.

- A **war** begins with an attack or an attempt to conquer, by either side. It is over
  when both sign a treaty, or a day after the last attack.
- A **peace pact** needs both to sign. Neither can attack, conquer or spy on the other
  any more, and fleets on their way turn back. It is no alliance: nobody has to
  help. Either can end it at any time.
- Anyone else is neutral, which is no promise: they can attack.

Two ties make allies:

- An **alliance** has a tag that stands beside its members' names, a leader and
  up to 20 members. Join by asking or by invitation. It has a chat room of its
  own. When the leader leaves, the oldest member leads.
- A **defense pact** is between two commanders and needs both to sign.

Allies of either kind cannot attack, conquer or spy on each other, and hear at
once when one of them is attacked. The mission **Defend** sends a fleet to an
ally's planet, where it stays until you recall it and fights in every battle.
It fights with the host's research and traits; the survivors are shared out by
what each has sent. It takes one of your fleet slots. When the alliance or pact
ends, the fleets go home.

## Trade

On the Market page you offer one resource for another. The goods leave your
stores at once and come back if you withdraw the offer, or after a week. When
someone takes it, convoys bring both sides their goods; they need no ships and
no fleet slots. *Value* compares an offer with what mines yield. To give
something away, use the mission Transport.

## Computer players

Some commanders are played by the computer and carry the mark **CPU**. They
play by your rules: they pay the same prices, wait the same times and give
their orders through the same functions. They know only what their own pages
would show, so they send probes before they attack.

- They come online for some minutes, do one thing at a time with pauses in
  between, and leave again.
- Each has a character: miner, raider, warlord or turtle.
- Each has a skill from 15 to 95. It rises while the active people within 50
  systems have more points than the bot, and falls when they have fewer or have just
  lost a good part of their fleet. It is looked at every five hours of the
  universe, but not more often than every half hour. The settings page shows it.
- Skill changes only decisions, never rules: how long a bot saves for a mine
  that pays off, how many ships it risks in a raid (31% to 9% of their price),
  how many turns it lets pass, how long it stays away, and how soon it notices an
  attack, if at all.
- One that notices an attack builds defenses. If the sender has clearly more military
  points than the planet is worth in units, its ships leave with what they can
  carry, and come back after the battle. Like you, it sees who is coming, but
  not with what.
- From a skill of 65 on, it sends its fleet away before it leaves. Without a
  second planet the ships fly to pirates and back with empty holds.
- Each sleeps 8 hours a day at its own time, and only those with a skill of
  85 or more wake up for an attack. Settings change the hours; 0 is no sleep.
- Write to one and it answers. It may agree to a truce of two hours if you ask
  for peace, and it says that it is a computer player when asked.
- Attack one and it remembers you for an hour.
- They leave you alone while you are protected, offline or a beginner (fewer than 30
  points, or fewer than 30% of theirs), and for 15 minutes after any of them
  has raided you. If you attacked first, only being offline or a beginner
  protects you, and the pause is 5 minutes.
- They answer offers of peace and of a pact, and invitations to an alliance by their
  character. With a pact, they send half of their fighters when you are
  attacked, if these can be there in time.
- They take fair offers on the market and make some of their own.
- They do not conquer planets, found alliances or build star gates.

`--bots 0` sends them all to sleep. Their planets stay, and a later `--bots`
wakes them.

## Test and measure it

| Command | |
| --- | --- |
| `make tagline-game-test` | The rules, without a server; part of `make tagline-host-ci` |
| `make tagline-game-e2e` | The whole game on servers of its own, one with `kill -9` in the middle of a battle, and the pages in Firefox if there is one. About a minute after the build |
| `make tagline-game-bench` | 100 players: throughput, latency of events, restart. Options in `TAGLINE_GAME_BENCH_ARGS`, such as `--players 200 --seconds 20` |

## Layout

```text
src/rules/     prices, times, production, combat, loyalty, races, rounds: pure functions
               fleet-state.js and treaty-state.js draw the states of fleets
               and treaties (tagline:redux)
src/world/     what may happen, and the documents it changes
  missions/    fleets: send.js, flight.js, arrive.js, and a file for each mission
  bots/        computer players: turn.js, and a file for each thing they do
src/views/     HTML; pushed.js is what reaches open pages by itself
src/web/       sessions, and loading what pages show
src/tasks/     workflow steps, jobs and the trigger
src/app.js     the router
workflows/     queue, mission, return and absence
assets/        style sheet, sprites, fonts, two scripts (game.js, map.js), PixiJS
tools/         sprites.js draws the sprites from text (bun run sprites)
```

## Origin

The rules follow [OGameX](https://github.com/lanedirt/OGameX) (MIT, see
[LICENSE.ogamex](LICENSE.ogamex)): its objects, prices, formulas and combat,
written anew in JavaScript. Names, texts and pictures are this project's own;
nothing here comes from OGame or GameForge. The fonts are Press Start 2P and
VT323, under the SIL Open Font License. The map is drawn with
[PixiJS](https://pixijs.com) 8.24.0 (MIT, see
[assets/pixi-LICENSE.txt](assets/pixi-LICENSE.txt)), unchanged but for the
reference to its source map.
