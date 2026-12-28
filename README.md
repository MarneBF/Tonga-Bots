# Tonga-Bots

Bots for Battlefield V servers running TONGA. They join like real players and fill up the teams, so you can play a
full round with only a few friends, or alone.

## What the bots do

- Play the objectives: capture flags, arm and defend MCOMs, push through sectors.
- Fight with real weapons, throw grenades, and fire rockets at tanks.
- Revive teammates, give out ammo and health, and build fortifications.
- Drive tanks and transports, ride along as gunners, and fly planes.
- Land on the beaches of Wake Island and Iwo Jima by boat, or swim ashore.
- Join squads, real players' squads too. If you are in a squad, you are its leader and your bots follow you.
- Leave to make room when a real player joins, and come back when they leave.

## Install

1. Copy the `Tonga-Bots` folder into your Battlefield V `plugins` folder.
2. Open `plugins\modlist.txt` and add a line that says `Tonga-Bots`.
3. Set **Max Players** in the TONGA launcher (`max_players` in `%APPDATA%\TONGA\Tonga.cfg`) to at least the mode's
   size (64 for Conquest and Breakthrough, 32 for Rush), or set `AutoBotCount` in `Shared\Config.lua` to at most
   Max Players. Adding more bots than the server's limit crashes the server.
4. Start your TONGA server and join it. The bots arrive a few seconds after the map has loaded for you.

Only the server needs the plugin. Players who join don't need to install anything.

Running the server with `-Server.InstancePath`? Then the plugin goes in the `plugins` folder inside that instance
folder instead.

Always use the latest TONGA DLL. New bot features need it.

## Maps and modes

Every map works. Pick a mode the map really has. If you pick one it doesn't have, the map loads with no flags and
nobody spawns, and the game shows no error.

| Mode | Mode name | Maps |
|---|---|---|
| Conquest | `Conquest0` | All |
| Breakthrough | `Breakthrough0` | All |
| Rush | `Rush0` | Narvik, Devastation, Twisted Steel, Rotterdam, Operation Underground, Mercury, Wake Island |
| Frontlines | `FrontlinesMedium0` | Most maps. Not on Fjell 652 or Panzerstorm |
| Frontlines (64 players) | `Frontlines0` | Arras, Devastation, Marita |
| Final Stand | `FinalStandAlone0` | Fjell 652, Arras, Devastation, Aerodrome |
| Domination, Team Deathmatch, Squad Conquest, Outpost, Airborne | as named in the game | The maps that have them |

These don't work: Mercury with `FinalStand0`, and Provence with `Conquest1`.

## Something wrong? Report it

When a bot does something odd, type this in chat right away:

```
!bots report what happened
```

For example: `!bots report tank stuck on the rocks near B`

This saves a file in `plugins\Tonga-Bots\data\`. Send that file along with your message. It tells us the map, where
you were standing and what the bots around you were doing. Nobody else sees the command in chat.

`!bots perf` shows how much work the bots are giving the server.

## Chat commands

Type these in chat. Nobody else sees them.

| Command | What it does |
|---|---|
| `!bots report what happened` | Saves a problem report (see above) |
| `!bots perf` | How much work the bots are giving the server |
| `!bots settings` | Lists every setting and its value |
| `!bots set RespawnDelay 3` | Changes a setting. It stays changed after a restart |
| `!bots set amount 20` | Sets how many bots play, right away: missing bots join one by one, extra ones leave one at a time (dead ones first). It stays set for the next maps too. `!bots set amount auto` goes back to the mode's normal size |
| `!bots reset RespawnDelay` | Puts a setting back. `!bots reset all` puts them all back |
| `!bots add 5` | Adds 5 bots now. `!bots add 5 2` adds them to team 2 |
| `!bots kickall` | Removes every bot until the next map |
| `!bots help` | Lists the commands |

At first, everyone can use every command. On a public server, open `Shared\Config.lua` in a text editor and put
your name in `Admins`, e.g. `Admins = { "YourName" },`. Then only the players listed there can change settings or
add and remove bots. Everyone can still send reports.

## Settings

The settings you might want to change, with `!bots set` or in `Shared\Config.lua`:

| Setting | What it does |
|---|---|
| `AutoBotCount` | How many bots join. `auto` (the default) fills the server to the mode's normal size (Rush 32, Conquest 64). A number, like `32`, puts that many bots on every map. Keep it at or below **Max Players** in the TONGA launcher (going over crashes the server). `!bots set` applies it right away |
| `AutoBotsWaitForHuman` | `true`: bots wait for a real player. `false`: bots start on an empty server |
| `BotsMakeRoomForHumans` | `true`: a bot leaves when a real player joins its team |
| `RespawnDelay` | Seconds before a dead bot spawns again |
| `GiveUpSeconds` | Seconds a downed bot waits for a revive |
| `NamePrefix` | Text in front of new bots' names, e.g. `!bots set NamePrefix "[BOT] "` |

Settings changed in chat are saved in `plugins\Tonga-Bots\data\settings.txt`, and they win over `Config.lua`.
Delete that file, or use `!bots reset all`, to go back to `Config.lua`'s values.

### Server equipment rules

Bots choose their infantry class, weapons and fixed equipment from the server's applied equipment rules.
Disabled weapon categories also apply to tanker and pilot inventories. A restricted slot with no legal choice is
explicitly emptied, including melee weapons. Firestorm keeps its melee-only deployment rules.

In Tonga-Pilot, save the server rules and select **Start next round** to apply them. Bots read the game's active
rules when deploying. Saving a draft leaves the current round and living bots' equipment unchanged.
If the runtime cannot provide the equipment rules or a safe empty slot, bots wait to deploy and report the reason.

## Known issues

- On Wake Island and Iwo Jima Breakthrough, about one boat crew a round gets killed for leaving the combat area near
  the beach.
- In Rush and Breakthrough, a few defenders die when their sector falls while they are still in it.
- Mercury Rush is hard for attackers: bots struggle with enemies above and below them.
- A few bot planes crash each round.
- Vehicles sometimes get stuck on rocks, and the crew gets out.

## Questions

**No bots join.** Check that `Tonga-Bots` is in `modlist.txt`, then wait a few seconds after the map has loaded. With an older TONGA, the bots come once you spawn.

**The map loads but nobody spawns.** The map doesn't have that mode. See [Maps and modes](#maps-and-modes).

**The server crashes while bots are joining.** **Max Players** in the TONGA launcher (`max_players` in
`%APPDATA%\TONGA\Tonga.cfg`) is lower than the bot count (for example, `32` on a Conquest server with
`AutoBotCount = "auto"`, which tries to fill to 64). Raise **Max Players** to at least the mode's size, or set
`AutoBotCount` in `Shared\Config.lua` to at most Max Players. (If `BotsMakeRoomForHumans` is `false`, leave room
for human players too.)

**The server feels slow.** Type `!bots perf`, then lower the bot amount, e.g. `!bots set amount 32`.

**I want to see everything the bots do.** Set `DebugLog = true`. The TONGA log, in `%APPDATA%\TONGA\logs\`, then
lists every bot decision. This is meant for developers, and the log gets very long.

## Credits

- **[xOnlyFadi](https://github.com/xOnlyFadi)**: creator and main developer.
- **[dm_tomhe](https://github.com/DmTomHL)**: contributor (spawn and navigation fixes, cover search, tank and gun-post gunners).
- **[fun-bots](https://github.com/Joe91/fun-bots)** (Venice Unleashed): the idea of server bots that play like real players.
- **[TONGA](https://marne.io)**: the server platform the bots run on.

## AI use

AI was used in making Tonga-Bots. Every change is tested on a real server before it is released.

## Offline equipment tests

With Python 3 and the standalone Luau CLI installed, run `python Tests/run_server_rules.py <path-to-luau>`.
Keep `luau-compile` beside `luau`. The runner compiles the plugin and tests the actual rules, loadout, infantry
selection, native infantry deployment and vehicle crew deployment modules against a synthetic host.
See [Server equipment rules](docs/ServerEquipmentRules.md) for the integration and timing contract.
