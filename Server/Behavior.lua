-- Shared by the command parser and the brain. Only rebuild profiles on settings changes.
-- Every bot reads by its current team, including after a team swap or a level change.
local Config = require('../Shared/Config')

local Behavior = {}
-- Keep canonical names, chat aliases and units together. A missing unit means a 0..100 slider.
local settings = {
    { key = "AttackPressure", alias = "attack" },
    { key = "BattleAttraction", alias = "battle" },
    { key = "EngagementDistance", alias = "range" },
    { key = "FlankingAbility", alias = "flank" },
    { key = "DefenseCommitment", alias = "defense" },
    { key = "ObjectiveDiscipline", alias = "focus" },
    { key = "SquadCohesion", alias = "squad" },
    { key = "Awareness", alias = "awareness" },
    { key = "ReactionSpeed", alias = "reaction" },
    { key = "Marksmanship", alias = "aim" },
    { key = "CoverDiscipline", alias = "cover" },
    { key = "ReviveWillingness", alias = "revive" },
    { key = "ResupplyWillingness", alias = "supply" },
    { key = "EngineeringWillingness", alias = "engineer" },
    { key = "AntiVehicleWillingness", alias = "antitank" },
    { key = "VehicleUtilization", alias = "vehicle" },
    { key = "RespawnDelay", alias = "respawn", unit = "seconds" },
    { key = "GiveUpSeconds", alias = "giveup", unit = "seconds" },
    { key = "SquadSpawnChance", alias = "spawn", unit = "probability" },
    { key = "DefaultOrder", alias = "order", unit = "order" },
}
Behavior.Keys = {}
local originalDefaults = { RespawnDelay = 1, GiveUpSeconds = 15, SquadSpawnChance = 0.5, DefaultOrder = "objective" }
local sliders = {}
local lookup, units = {}, {}
local overrides = { {}, {} }
local profiles = {}
local orders = { objective = true, roam = true, stop = true }

for _, setting in ipairs(settings) do
    -- Preserve an older user Config.lua when the launcher upgrades the plugin.
    if Config[setting.key] == nil then
        Config[setting.key] = originalDefaults[setting.key] or 50
    end
    table.insert(Behavior.Keys, setting.key)
    lookup[setting.key:lower()] = setting.key
    lookup[setting.alias] = setting.key
    units[setting.key] = setting.unit
    if not setting.unit then
        table.insert(sliders, setting.alias)
    end
end
Behavior.Sliders = table.concat(sliders, " ")

function Behavior.Key(name)
    return name and lookup[name:lower()]
end

function Behavior.Hint(key)
    local unit = units[key]
    if unit == "order" then
        return "objective, roam or stop"
    elseif unit == "probability" then
        return "probability 0..1"
    elseif unit == "seconds" then
        return "seconds >= 0"
    end
    return "integer 0..100"
end

function Behavior.Parse(key, text)
    local unit = units[key]
    if unit == "order" then
        local kind = text:lower()
        return orders[kind] and kind or nil
    end
    local n = tonumber(text)
    if not n or not (n >= 0 and n < math.huge) then
        return nil
    elseif unit == "probability" then
        return n <= 1 and n or nil
    elseif unit == "seconds" then
        return n
    end
    return n <= 100 and n == math.floor(n) and n or nil
end

function Behavior.Default(key)
    return originalDefaults[key] or 50
end

function Behavior.Override(team, key)
    return overrides[team][key]
end

function Behavior.Value(team, key)
    local t = overrides[team]
    return (t and t[key]) or Config[key]
end

-- A team reset removes its override. A global write keeps overrides. "all" clears them too.
function Behavior.Set(scope, key, value)
    if overrides[scope] then
        overrides[scope][key] = value
    else
        Config[key] = value
        if scope == "all" then
            overrides[1][key], overrides[2][key] = nil, nil
        end
    end
end

local function build(team)
    local p = {}
    for _, setting in ipairs(settings) do
        local v = Behavior.Value(team, setting.key)
        -- Signed axes: -1..1. The four existing settings keep their units.
        p[setting.alias] = setting.unit and v or math.clamp((v - 50) / 50, -1, 1)
    end

    -- Team allocation and individual commitment are separate. Equal attack and defense
    -- adjustments leave the normal garrison budget alone, while still changing local actions.
    p.guardDelta = 0.19 * (p.defense - p.attack)
    p.pushScale = math.clamp(1 - 0.40 * p.attack - 0.25 * p.focus + 0.25 * p.range, 0.35, 1.75)
    p.distraction = math.clamp(1 + 0.55 * p.battle - 0.65 * p.focus, 0.15, 2)
    p.rangeScale = 1 + 0.55 * p.range
    p.reactionScale = 1 - 0.55 * p.reaction
    p.errorScale = 1 - 0.70 * p.aim
    p.supplyRange = 80 * (1 + 0.50 * p.supply)
    p.supplyInterval = 1 - 0.40 * p.supply
    p.vehicleChance = 0.35 + (p.vehicle > 0 and 0.60 or 0.35) * p.vehicle
    p.vehicleReach = 1 + 0.5 * p.vehicle
    p.huntScale = math.clamp(1 + 0.55 * p.antitank - 0.15 * p.focus, 0.3, 1.6)
    p.flankScale = 1 - 0.25 * p.flank
    p.viewCos = p.awareness == 0 and 0.5 or math.cos(math.rad(60 + 30 * p.awareness))
    return p
end

function Behavior.Refresh()
    for team = 0, 2 do
        profiles[team] = build(team)
    end
end

function Behavior.For(team)
    return profiles[team] or profiles[0]
end

Behavior.Refresh()
return Behavior
