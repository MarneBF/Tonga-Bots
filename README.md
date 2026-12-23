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
| `!bots behavior help` | [Tune behavior for one team or both during a round](#changing-bot-behavior-during-a-round) |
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

## Changing bot behavior during a round

Type `!bots behavior help` in chat. For example, to send team 1 toward fights while encouraging
side approaches, then let team 2 engage from farther away, run these one at a time.

```text
!bots behavior set team1 battle 85
!bots behavior set team1 flank 80
!bots behavior set team2 range 70
!bots behavior get all battle
```

Anyone can read the settings. Changing or resetting them uses the same `Admins` list as `!bots set`.
**An empty list lets everyone make changes.** Values are saved in the existing `data/settings.txt`.
Bots use their current team number when they next make a decision. A task already in progress may finish first.

| Command | Effect |
|---|---|
| `!bots behavior settings [scope]` | List the global values by default. A star marks an explicit team override. |
| `!bots behavior get all range` | Read the global value and each team's effective value. |
| `!bots behavior set global range 65` | Change the shared value. Keep team overrides. |
| `!bots behavior set team1 range 80` | Override just team 1. Use `team2` for the other side. `1` and `2` work too. |
| `!bots behavior set all range 65` | Set the shared value and clear both overrides for this key. |
| `!bots behavior reset team1 range` | Make team 1 inherit the shared value again. Omit the key to clear all overrides for that team. |
| `!bots behavior reset global range` | Restore the shared value from `Config.lua`, keeping team overrides. |
| `!bots behavior reset all range` | Restore this setting from `Config.lua` for both teams. |
| `!bots behavior reset all` | Reset the 20 behavior settings only. Leave other settings, including bot count, alone. |

Use either the short name or the full setting name, in any case. The original `!bots set` and
`!bots reset` accept full setting names for global changes. The original `!bots reset all` also
clears team overrides.

### Behavior settings

The following 16 settings take whole numbers from **0 to 100**, with **50** as the neutral value.
They change decisions. A value of 100 still depends on available routes, equipment, game mode and orders.
For instance, raising both `battle` and `flank` favors a flanking approach to a busy flag.
Raising `focus` limits how far bots will go out of their way to join a fight.

| Short name | Setting | What higher values change |
|---|---|---|
| `attack` | `AttackPressure` | Assign more attackers and keep pushing under fire. |
| `battle` | `BattleAttraction` | Favor contested flags and recent groups of spotted enemies. Allow short detours toward a fight. |
| `range` | `EngagementDistance` | Acquire targets farther away and hold fire less often at range with pistols and automatic weapons. |
| `flank` | `FlankingAbility` | Favor less defended flags and try wider routes, including rear approaches when enemy facing is known. |
| `defense` | `DefenseCommitment` | Assign more guards, reinforce threatened flags from farther away and respond to armed objectives sooner. |
| `focus` | `ObjectiveDiscipline` | Stay with an assignment longer and limit detours and armor pursuits. |
| `squad` | `SquadCohesion` | Favor squadmates' objectives, stay closer to a human leader and prioritize squad support. |
| `awareness` | `Awareness` | Widen peripheral detection, hear more distant fire and notice enemies sooner. |
| `reaction` | `ReactionSpeed` | Shorten reaction and sight-settling delays, including gunner reaction time. |
| `aim` | `Marksmanship` | Reduce aiming error and its growth during bursts. |
| `cover` | `CoverDiscipline` | Seek cover, crouch, go prone or consider smoke sooner under pressure. |
| `revive` | `ReviveWillingness` | Accept longer rescue runs and persist longer when blocked. |
| `supply` | `ResupplyWillingness` | Seek ammo earlier, look farther for suppliers and offer pouches and crates more often. |
| `engineer` | `EngineeringWillingness` | Repair friendly vehicles sooner and assign more construction work. |
| `antitank` | `AntiVehicleWillingness` | Pursue armor farther and let more squads and rocket users engage the same vehicle. |
| `vehicle` | `VehicleUtilization` | Look farther for rides and increase the chance of driving or deploying a tank. |

Four existing settings also take team overrides, in their original units.

| Short name | Setting | Values and shipped default |
|---|---|---|
| `respawn` | `RespawnDelay` | Seconds before attempting to deploy, 0 or more. Default 1. |
| `giveup` | `GiveUpSeconds` | Seconds to wait for a revive, 0 or more. Default 15. Incoming revivers and mode-specific rules still apply. |
| `spawn` | `SquadSpawnChance` | Base chance to try a squad spawn, 0 to 1. Default 0.5. A valid spawn is still required. |
| `order` | `DefaultOrder` | `objective` (default), `roam` or `stop`. Stopping ordinary movement orders still allows combat. |

To run the offline checks with Python 3 and the standalone Luau CLI, run
`python tests/run_behavior.py /path/to/luau` from the repository root. Omit the path if `luau` is on your PATH.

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
