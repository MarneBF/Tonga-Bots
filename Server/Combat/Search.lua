-- Going after an enemy the bot was fighting and lost sight of: first to a spot near where it was last seen that looks at
-- it from a new angle, then to spots around it the bot can't see from where it stands. Ends when an enemy is seen (the
-- fight takes over), at half health, or after SEARCH_SECONDS. Then its order goes on.

local Clock = require('../Clock')
local Config = require('../../Shared/Config')
local GameMode = require('../Objectives/GameMode')
local Log = require('../Log')
local Stats = require('../Stats')
local Perception = require('Perception')
local Weapon = require('Weapon')

local Search = {}

local START_AFTER = 2.0        -- s after losing the enemy (the watch and its short burst come first)
local START_WITHIN = 12.0      -- ... and no search starts later than this
local TRACK_SECONDS = 1.0      -- s its movement is still followed after it went out of sight (which way it went)
local MAX_DISTANCE = 50.0      -- m from the bot to where the enemy was
local MIN_HEALTH = 0.5
local OBJECTIVE_NEAR = 50.0    -- m: a bot this near its order's point stays with it ...
local OBJECTIVE_KEEP = 25.0    -- ... and only searches spots within this of it
local FLUSH_RADIUS = 20.0      -- m round where the enemy was
local FLUSH_TRIES = 8
local FLUSH_MIN_ANGLE, FLUSH_MAX_ANGLE = math.rad(20), math.rad(120) -- between the bot's line to it and the new one
local AROUND_RADIUS = 20.0
local AROUND_TRIES = 4
local AROUND_SPOTS = 2         -- spots searched after the flush
local SEARCH_SECONDS = 20.0
local SPOT_SECONDS = 10.0      -- on the way to one spot
local ARRIVED = 1.5            -- m

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

-- Reachable and, near an objective, not away from it.
local function pick(me, center, radius, objective)
    local spot = NavMesh:FindRandomReachable(center, radius, me.feet)
    if spot and math.abs(spot.y - center.y) < 4 and (not objective or flat(spot, objective) <= OBJECTIVE_KEEP) then
        return spot
    end
    return nil
end

local function flushSpot(me, lost, objective)
    local best, bestDistance = nil, math.huge
    local chest = lost + vector.create(0, Perception.ChestHeight(0), 0)
    local ax, az = me.feet.x - lost.x, me.feet.z - lost.z
    local al = math.max(math.sqrt(ax * ax + az * az), 1e-3)
    for _ = 1, FLUSH_TRIES do
        local spot = pick(me, lost, FLUSH_RADIUS, objective)
        if spot then
            local bx, bz = spot.x - lost.x, spot.z - lost.z
            local bl = math.max(math.sqrt(bx * bx + bz * bz), 1e-3)
            local angle = math.acos(math.clamp((ax * bx + az * bz) / (al * bl), -1, 1))
            local distance = flat(spot, me.feet)
            if bl > 3 and angle >= FLUSH_MIN_ANGLE and angle <= FLUSH_MAX_ANGLE and distance < bestDistance
                and not Perception.IsSightBlocked(spot + vector.create(0, Perception.EyeHeight(0), 0), chest) then
                best, bestDistance = spot, distance
            end
        end
    end
    return best
end

local function aroundSpot(me, lost, objective)
    for _ = 1, AROUND_TRIES do
        local spot = pick(me, lost, AROUND_RADIUS, objective)
        if spot and flat(spot, me.feet) > 3
            and Perception.IsSightBlocked(me.eye, spot + vector.create(0, Perception.ChestHeight(0), 0)) then
            return spot
        end
    end
    return nil
end

local function stop(bot, why)
    bot.search = nil
    Stats.Add("search" .. why)
    return nil
end

-- An enemy came into view during a search.
function Search.Found(bot)
    if bot.search then
        stop(bot, "Found")
    end
end

-- No enemy in sight and nothing to watch: the spot to walk to, or nil (its order goes on).
function Search.Update(bot, soldier, combat, me, alive, objective)
    if not Config.SearchLostEnemies or GameMode.HasPlantObjectives() then
        return nil
    end
    local search = bot.search
    if not search then
        local lost = combat.lostPosition
        if not lost or Clock.now - combat.lostTargetAt < START_AFTER or combat.searchedLossAt == combat.lostTargetAt or Clock.now - combat.lostTargetAt > START_WITHIN then
            return nil
        end
        local live = Weapon.Live(soldier)
        if live and live.reloading then
            return nil -- (it may start once the gun is loaded)
        end
        combat.searchedLossAt = combat.lostTargetAt
        local skip = not Perception.Find(alive, combat.lostTargetId) and "Dead" or flat(lost, me.feet) > MAX_DISTANCE and "Far"
            or bot.steer.water.swimming and "Water"
            or Perception.HealthFraction(soldier.health, soldier.maxHealth) <= MIN_HEALTH and "LowHealth"
        if skip then
            Stats.Add("searchSkip" .. skip)
            return nil
        end
        local near = objective and flat(objective, me.feet) < OBJECTIVE_NEAR and objective or nil
        local spot = flushSpot(me, lost, near)
        search = { lost = lost, objective = near, spot = spot or aroundSpot(me, lost, near), spots = spot and 0 or 1,
            startedAt = Clock.now, spotAt = Clock.now }
        if not search.spot then
            Stats.Add("searchNoSpot")
            return nil
        end
        bot.search = search
        Stats.Add("searches")
        Stats.Add(spot and "searchFlushes" or "searchArounds")
        Log.Limited("search", string.format("%s lost its target %.0f m away - searching from %s, %.0f m to walk", bot.name,
            flat(lost, me.feet), spot and "a new angle" or "a hidden spot", flat(search.spot, me.feet)))
    end
    if Perception.HealthFraction(soldier.health, soldier.maxHealth) <= MIN_HEALTH then
        return stop(bot, "Hurt")
    end
    if Clock.now - search.startedAt > SEARCH_SECONDS then
        return stop(bot, "TimedOut")
    end
    if flat(search.spot, me.feet) <= ARRIVED or Clock.now - search.spotAt > SPOT_SECONDS then
        search.spot = search.spots < AROUND_SPOTS and aroundSpot(me, search.lost, search.objective) or nil
        if not search.spot then
            return stop(bot, "Empty")
        end
        search.spots += 1
        search.spotAt = Clock.now
        Stats.Add("searchArounds")
    end
    Stats.Add("searchTicks")
    return search.spot
end

-- The first second after losing an enemy: where it went.
function Search.Track(combat, alive)
    if combat.lostTargetId and Clock.now - combat.lostTargetAt < TRACK_SECONDS then
        local enemy = Perception.Find(alive, combat.lostTargetId)
        combat.lostPosition = enemy and enemy.position or combat.lostPosition
    end
end

return Search
