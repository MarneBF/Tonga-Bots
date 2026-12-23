-- Tonga-Bots settings. Restart the server after changing one here, or change them in game with
-- "!bots set <setting> <value>" (saved to data\settings.txt, which wins over this file).

local Config = {
    ---------------------------------------------------------------------------------------------------------------
    -- Chat commands
    ---------------------------------------------------------------------------------------------------------------

    -- Players who may change settings and add or remove bots in chat, e.g. { "MyName", "Friend" }.
    -- Empty = everyone (fine for friends; set names on a public server).
    Admins = {},

    ---------------------------------------------------------------------------------------------------------------
    -- Bots
    ---------------------------------------------------------------------------------------------------------------

    -- Text in front of every bot's name, e.g. "[BOT] ". "" = none.
    NamePrefix = "",

    -- Most bots the server may have.
    MaxBots = 64,

    -- Bots added when a map loads. "auto": the mode's normal player count (Rush 32, Conquest 64, ...). A number: that
    -- many bots on every map, e.g. 32. 0 = no bots. Never more than MaxBots.
    AutoBotCount = "auto",
    -- Seconds after the map loads before they join.
    AutoBotDelay = 10.0,
    -- true: bots wait until a real player has loaded in. false: bots start on an empty server.
    AutoBotsWaitForHuman = true,

    -- true: a bot leaves when a real player joins its team, and comes back when the player leaves.
    BotsMakeRoomForHumans = true,

    -- Squad size, and how many squads there can be.
    SquadSize = 4,
    MaxSquads = 32,

    -- Seconds before a dead bot spawns again.
    RespawnDelay = 1.0,

    -- Seconds a downed bot waits for a revive before giving up.
    GiveUpSeconds = 15.0,

    -- Chance a bot spawns next to a squadmate instead of at a flag.
    SquadSpawnChance = 0.5,

    -- Weapon slots a bot gets: 0 primary, 1 sidearm, 2 and 5 gadgets, 6 grenade.
    LoadoutSlots = { 0, 1, 2, 5, 6 },

    -- What bots do: "objective" (play the mode), "roam" (wander) or "stop" (no ordinary movement order, still fights).
    DefaultOrder = "objective",

    -- Team behavior defaults. 0..100, with 50 preserving the original decisions. See !bots behavior help.
    AttackPressure = 50,         -- commit attackers and keep advancing under fire
    BattleAttraction = 50,       -- prefer recently spotted concentrations of enemies
    EngagementDistance = 50,     -- higher means longer infantry engagements
    FlankingAbility = 50,        -- seek weaker flags and approach from the side
    DefenseCommitment = 50,      -- post guards and relieve threatened objectives
    ObjectiveDiscipline = 50,    -- stay on task instead of following distractions
    SquadCohesion = 50,          -- follow squadmates and human leaders
    Awareness = 50,              -- sight cone, hearing, notice time and memory
    ReactionSpeed = 50,          -- time from noticing to being ready to fire
    Marksmanship = 50,           -- infantry aim accuracy and burst control
    CoverDiscipline = 50,        -- cover, stance and smoke
    ReviveWillingness = 50,      -- rescue search radius and risk under fire
    ResupplyWillingness = 50,    -- health/ammo thresholds, search and supply cadence
    EngineeringWillingness = 50, -- repair reach and building jobs
    AntiVehicleWillingness = 50, -- anti-armour class mix, pursuit and engagements
    VehicleUtilization = 50,     -- free vehicles, passenger seats and HQ deployments

    ---------------------------------------------------------------------------------------------------------------
    -- Performance
    ---------------------------------------------------------------------------------------------------------------

    -- Milliseconds of work per second the bots may use. Above it they look around and plan less often.
    BotWorkBudgetMs = 300,

    -- true: bots with nothing going on think half as often. Saves time; they react a little later.
    CalmBotsHalfRate = false,

    ---------------------------------------------------------------------------------------------------------------
    -- Logging
    ---------------------------------------------------------------------------------------------------------------

    -- true: log everything the bots do (for developers; the log gets very long). false: only bots joining, players
    -- joining and rounds. Problem reports (!bots report) work either way.
    DebugLog = false,

    -- With DebugLog: lines per kind of event before that kind goes quiet.
    LogLimit = 40,

    -- With DebugLog: seconds between TEST SUMMARY lines.
    SummaryPeriod = 60,

    ---------------------------------------------------------------------------------------------------------------
    -- Developer tests (leave these off)
    ---------------------------------------------------------------------------------------------------------------

    -- Switch to the next map in this list every TestRotationMinutes while no player is on. {} = off.
    -- Example:
    --   { { "Levels/MP/MP_ArcticFjord/MP_ArcticFjord", "Conquest0" }, { "Levels/MP/MP_Rotterdam/MP_Rotterdam", "Breakthrough0" } }
    TestRotation = {},
    TestRotationMinutes = 7,

    -- Send a bot through a window every 25 s and log the result.
    WindowTest = false,

    -- Drive a free ground vehicle for 8 s and log the result.
    VehicleTest = false,

    -- Have a bot build a fortification every 30 s and log the result.
    BuildTest = false,

    -- Have an enemy bot fire at a supply / repair station every 60 s and log the result.
    StationRaidTest = false,

    -- Mark walls the map's navigation data misses on a new path. Off: it once blocked the defenders' spawn exit on
    -- Narvik Rush. Helps on Devastation Rush.
    PathWallMarks = false,

    -- Log the map's walkable ground as a height map, for the trails page. false, "auto", or { x0, x1, z0, z1, step, y }.
    NavMapExport = false,

    -- Log every soldier's position every 2 s in Rush, for the trails page.
    TrailLog = false,

    -- Record human pilots' flight paths at 10 Hz into the log, for tuning Flying.lua.
    PlaneRecorder = false,
}

return Config
