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
| `--speed` | 100 | How much faster than real time the universe runs |
| `--pirates` | 20 | Systems with a planet of pirates |
| `--bots` | 6 in a new universe, then unchanged | Computer players, 0 to 12 |
| `--round-ms` | 2000 | Pause between the rounds of a battle; set together with `--speed` |

Running it again deploys what changed and keeps the world.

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

The map needs WebGL, which every current browser has. The table does not.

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
5. At 0 the planet is yours. The last fleet stays there, and one governor
   ship is used up.

Buildings, stores and repaired defenses come with the planet, but what was
being built is lost. It starts with a loyalty of 50 to you, so defend it. The
former owner's fleets that are away fly to their homeworld.

A homeworld cannot be conquered. Pirates' planets can.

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

## Alliances and defense pacts

The Diplomacy page has both.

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
- Write to one and it answers. It may agree to a truce of two hours if you ask
  for peace, and it says that it is a computer player when asked.
- Attack one and it remembers you for an hour.
- They leave you alone while you are offline or a beginner (fewer than 30
  points, or fewer than 30% of theirs), and for 15 minutes after any of them
  has raided you. If you attacked first, only being offline or a beginner
  protects you, and the pause is 5 minutes.
- They answer offers of a pact and invitations to an alliance by their
  character. With a pact, they send half of their fighters when you are
  attacked, if these can be there in time.
- They take fair offers on the market and make some of their own.
- They do not conquer planets or found alliances.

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
src/rules/     prices, times, production, combat, loyalty, races: pure functions
src/world/     what may happen, and the documents it changes
src/views/     HTML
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
