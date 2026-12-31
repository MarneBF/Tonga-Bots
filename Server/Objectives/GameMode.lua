-- The mode family of Game:GetGameMode() ("Conquest0", "SquadConquest0", "Rush0", ...): variants share a prefix.

local GameMode = {}

local frontlinesPlantPhase = false -- (GameMode.SetFrontlinesPlantPhase)

local PREFIXES = {
    { "Breakthrough", "Breakthrough" },
    { "SquadConquest", "Conquest" },
    { "Conquest", "Conquest" },
    { "Frontlines", "Frontlines" },
    { "Domination", "Domination" },
    { "TeamDeathMatch", "TeamDeathMatch" },
    { "SquadDeathMatch", "TeamDeathMatch" },
    { "Rush", "Rush" },
    { "Airborne", "Airborne" },
    { "Outpost", "Outpost" },
    { "FinalStand", "FinalStand" },
}

local tickMode = nil -- the mode while a tick runs (GameMode.BeginTick): the bots ask for it over 1000 times a tick
local readMode

-- Around a simulation tick (init.lua): the mode is read once for it.
function GameMode.BeginTick()
    tickMode = readMode()
end

function GameMode.EndTick()
    tickMode = nil
end

-- "Conquest", "Breakthrough", "Rush", ... ("Unknown" before a level, "Other" for a mode not listed).
function GameMode.Current()
    return tickMode or readMode()
end

function readMode()
    local name = Game:GetGameMode()
    if not name or name == "" then
        return "Unknown"
    end
    for _, entry in ipairs(PREFIXES) do
        if name:sub(1, #entry[1]) == entry[1] then
            return entry[2]
        end
    end
    return "Other"
end

function GameMode.IsRush()
    return GameMode.Current() == "Rush"
end

function GameMode.IsAirborne()
    return GameMode.Current() == "Airborne"
end

function GameMode.IsOutpost()
    return GameMode.Current() == "Outpost"
end

-- Final Stand: one life each (deploy only in the short pre-round), and the combat area shrinks over 300 s.
function GameMode.IsFinalStand()
    return GameMode.Current() == "FinalStand"
end

-- Plant / defuse modes (Rush's MCOMs, Airborne's guns, Frontlines' end phase; read by Mcoms.lua): attackers arm,
-- defenders defuse. In Airborne only the bomb carrier may plant.
function GameMode.HasPlantObjectives()
    local mode = GameMode.Current()
    return mode == "Rush" or mode == "Airborne" or (mode == "Frontlines" and frontlinesPlantPhase)
end

-- Frontlines' end phase: on while a team may arm an objective (set each tick by Objectives.BeginTick); plays as Rush.
function GameMode.SetFrontlinesPlantPhase(on)
    frontlinesPlantPhase = on
end

function GameMode.IsFrontlines()
    return GameMode.Current() == "Frontlines"
end

-- Rush, or Frontlines in its end phase - played the same way (Rush.lua).
function GameMode.IsRushLike()
    return GameMode.IsRush() or (GameMode.IsFrontlines() and frontlinesPlantPhase)
end

-- What a plant / defuse objective is called in log lines.
function GameMode.ObjectiveName()
    return GameMode.IsAirborne() and "artillery gun" or "MCOM"
end

-- Sector modes: the next sector's flags switch on when one falls (Rush too: its spawn points switch on before the MCOMs).
function GameMode.HasSectors()
    local mode = GameMode.Current()
    return mode == "Breakthrough" or mode == "Frontlines" or mode == "Rush"
end

return GameMode
