-- Getting a bot to a goal along a navmesh path: requests paths, resumes a finished one where the bot now is, follows
-- its waypoints on a per-bot lane, and re-plans when the goal moves, the bot gets stuck or a search fails.
-- Also door exits, unreachable-goal tracking (BadGoals) and window shortcuts. Each leg is driven by Steering.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Steering = require('Steering')
local Water = require('Water')
local Doors = require('Doors')
local Windows = require('Windows')
local BadGoals = require('BadGoals')
local LocalNav = require('LocalNav')
local Mcoms = require('../Objectives/Mcoms')
local Config = require('../../Shared/Config')
local Perf = require('../Perf')

local function flatDistance(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

-- (Declared before the functions below use it - after them it would be a nil global.)
local OBSTACLE_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)

-- Something low/medium on the line from feet to point to vault/mantle over (fence, sandbags, low wall up to ~2.0 m):
-- waist- or chest-high blocked, clear at VAULT_CLEAR, navmesh just past it. Returns spot, direction, key; or nil.
local VAULT_CLEAR = 2.05
local function lowObstacleAcross(feet, point)
    local dx, dz = point.x - feet.x, point.z - feet.z
    local length = math.sqrt(dx * dx + dz * dz)
    if length < 1 then
        return nil
    end
    dx, dz = dx / length, dz / length
    local hit = RaycastManager:Raycast(feet + vector.create(0, 0.9, 0), vector.create(point.x, feet.y + 0.9, point.z), OBSTACLE_FLAGS)
        or RaycastManager:Raycast(feet + vector.create(0, 1.45, 0), vector.create(point.x, feet.y + 1.45, point.z), OBSTACLE_FLAGS)
    if not hit then
        return nil -- nothing waist/chest-high: the detour is for something else
    end
    local at = hit.position
    local toHit = flatDistance(at, feet)
    if toHit < 0.4 or toHit > length - 0.5 then
        return nil
    end
    if RaycastManager:Raycast(feet + vector.create(0, VAULT_CLEAR, 0), vector.create(point.x, feet.y + VAULT_CLEAR, point.z), OBSTACLE_FLAGS) then
        return nil -- too high to vault (a wall)
    end
    local past = vector.create(at.x + dx * 1.2, feet.y + 0.5, at.z + dz * 1.2)
    local landing = NavMesh:Snap(past)
    if not landing or math.abs(landing.y - feet.y) > 1.0 or flatDistance(landing, past) > 1.0 then
        return nil
    end
    if RaycastManager:Raycast(landing + vector.create(0, 0.9, 0), vector.create(point.x, landing.y + 0.9, point.z), OBSTACLE_FLAGS) then
        return nil -- more in the way after it
    end
    local key = string.format("vault:%d:%d", math.floor(at.x), math.floor(at.z))
    if Windows.IsFailed(key) then
        return nil
    end
    return vector.create(at.x, feet.y, at.z), dx, dz, key
end

-- A new path checked against real geometry (one navmesh per level misses a mode's own walls): along the first
-- PATH_CHECK_RANGE m, chest, knee and over-the-top rays between waypoints; a body-wide wall that isn't a door is marked
-- an obstacle for paths and the bot asks again. The side rays keep path corners grazing a post from counting.
local PATH_CHECK_RANGE = 30.0
local PATH_CHECK_MARKS = 1
local PATH_CHECK_SIDE = 0.4
-- A spot is marked once: a path into a wall already marked within PATH_MARK_NEAR m is kept (a re-plan changes nothing).
local PATH_MARK_NEAR = 2.0
local PATH_MARK_SECONDS = 120
-- No marks near the goal or a live MCOM: an indoor objective is reached through a doorway whose frame the rays hit,
-- and marks there made the objective unreachable.
local PATH_MARK_GOAL_CLEAR = 15.0
local function nearObjective(nav, at)
    if nav.goal and flatDistance(at, nav.goal) < PATH_MARK_GOAL_CLEAR then
        return true
    end
    for _, m in ipairs(Mcoms.List()) do
        if not m.destroyed and flatDistance(at, m.position) < PATH_MARK_GOAL_CLEAR then
            return true
        end
    end
    return false
end
local recentMarks = {} -- { position, untilTime }
local function markedNear(at)
    local now = Clock.now
    for i = #recentMarks, 1, -1 do
        local mark = recentMarks[i]
        if now > mark.untilTime then
            table.remove(recentMarks, i)
        elseif flatDistance(mark.position, at) < PATH_MARK_NEAR and math.abs(mark.position.y - at.y) < 2.0 then
            return true
        end
    end
    return false
end

local function checkPath(bot, nav, feet)
    local path = nav.path
    local from, walked, marks = feet, 0, 0
    for k = nav.index, #path do
        local to = path[k]
        local length = flatDistance(from, to)
        -- (Level segments only: on stairs the rays meet the steps.)
        if length > 1.0 and math.abs(to.y - from.y) < 0.5 then
            local chestFrom, chestTo = from + vector.create(0, 1.2, 0), to + vector.create(0, 1.2, 0)
            local hit = RaycastManager:Raycast(chestFrom, chestTo, OBSTACLE_FLAGS)
            if hit then
                local at = hit.position
                local away = flatDistance(at, from) > 0.6 and flatDistance(at, to) > 0.6
                    and not nearObjective(nav, at)
                local knee = away and RaycastManager:Raycast(from + vector.create(0, 0.5, 0), to + vector.create(0, 0.5, 0), OBSTACLE_FLAGS)
                local overTop = away and knee and RaycastManager:Raycast(from + vector.create(0, VAULT_CLEAR, 0), to + vector.create(0, VAULT_CLEAR, 0), OBSTACLE_FLAGS)
                local wide = false
                if overTop then
                    local sx, sz = -(to.z - from.z) / length * PATH_CHECK_SIDE, (to.x - from.x) / length * PATH_CHECK_SIDE
                    local side = vector.create(sx, 0, sz)
                    wide = RaycastManager:Raycast(chestFrom + side, chestTo + side, OBSTACLE_FLAGS) ~= nil
                        and RaycastManager:Raycast(chestFrom - side, chestTo - side, OBSTACLE_FLAGS) ~= nil
                end
                if away and knee and overTop and wide and not Doors.Near(at, 1.5) and markedNear(vector.create(at.x, from.y, at.z)) then
                    Stats.Add("pathWallKnown")
                elseif away and knee and overTop and wide and not Doors.Near(at, 1.5) then
                    table.insert(recentMarks, { position = vector.create(at.x, from.y, at.z), untilTime = Clock.now + PATH_MARK_SECONDS })
                    NavMesh:MarkObstacle(vector.create(at.x, from.y, at.z), 1.0, PATH_MARK_SECONDS)
                    marks += 1
                    Stats.Add("pathWallBlocks")
                    Log.Limited("path wall", string.format("%s: its path runs into something solid at [%.1f, %.1f, %.1f] (between waypoints %.1f m apart) - blocked for paths, asking again",
                        bot.name, at.x, at.y, at.z, length))
                    if marks >= PATH_CHECK_MARKS then
                        break
                    end
                end
            end
        end
        walked += length
        if walked > PATH_CHECK_RANGE then
            break
        end
        from = to
    end
    if marks > 0 then
        nav.path = {}
        nav.retryTimer = 0
        nav.stuck = true
    end
end

-- A new path checked against the combat area (the navmesh runs past it): where it leaves, the spot is blocked for paths
-- for 5 min and the bot asks again; after AREA_REPLANS tries, for an in-bounds goal we search for an in-bounds lateral
-- bypass waypoint around the concave boundary indentation before falling back to cutting the path short of the line.
-- (Bounds alone only looks 8 m ahead, too late to stop a path that crosses.)
local AREA_STEP = 5.0
local AREA_RANGE = 400.0
local AREA_BLOCK = 10.0
local AREA_REPLANS = 3
local AREA_MARGIN = 8.0 -- m: a path cut at the combat area ends this far short of the line
local AREA_BYPASS_OFFSETS = { 25.0, 50.0, 85.0, 125.0 }
local AREA_BYPASS_FRACS = { 0.35, 0.55, 0.15 }
local AREA_BYPASS_TTL = 18.0 -- s max duration for a single lateral bypass leg
local AREA_BYPASS_ARRIVE = 10.0 -- m arrival radius for a bypass waypoint
local AREA_BYPASS_ARRIVE_MARGIN = 6.0 -- m extra clearance beyond AREA_BYPASS_ARRIVE so snap drift cannot complete on tick 1
local AREA_BYPASS_MAX_SNAPS = 6 -- hard NavMesh:Snap cap per bypass search
local AREA_BYPASS_MIN_DIST = 16.0 -- m min feet-to-goal distance, cut clearance, and snap drift
local AREA_BYPASS_MIN_GOAL_DIST = 20.0 -- m min real-goal distance before triggering a lateral bypass
local AREA_BYPASS_GOAL_CHANGE = 12.0 -- m goal shift that resets bypass state and retry counter
local AREA_BYPASS_MIN_PROGRESS = 8.0 -- m min progress toward bypass before pastBypass can complete it
local AREA_BYPASS_MIN_PROGRESS_FRAC = 0.4 -- fraction of initial bypass distance required for pastBypass
local AREA_BYPASS_MAX_RETRIES = 2 -- max bypass retries per objective before falling back to line cut
local AREA_BYPASS_COOLDOWN = 4.0 -- s cooldown between Bounds-escalated bypass searches
local AREA_CUT_HOLD_TIME = 4.0 -- s window after an area cut where no-path steering will not sprint across OOB
local AREA_CUT_STEP_AHEAD = 4.5 -- m look-ahead probe to block sprinting across a cut OOB border
local AREA_CUT_BACK_STEP = 5.0 -- m step away from the cut border before escalating to bypass

local function segmentInsideArea(a, b, team)
    for k = 1, 3 do
        local t = k * 0.25
        local p = vector.create(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.z + (b.z - a.z) * t)
        if Game:IsOutsideCombatArea(p, team) then
            return false
        end
    end
    return true
end

-- Finds an in-bounds NavMesh bypass waypoint to route around a concave combat-area indentation between `feet` and `goal`.
-- Cheap polygon checks filter OOB spots first; NavMesh:Snap is capped at AREA_BYPASS_MAX_SNAPS calls.
local function findAreaBypass(nav, feet, goal, cutAt, team)
    if not feet or not goal or not team or not NavMesh or not NavMesh.Snap then
        return nil, nil
    end
    local dx, dz = goal.x - feet.x, goal.z - feet.z
    local dist = math.sqrt(dx * dx + dz * dz)
    if dist < AREA_BYPASS_MIN_DIST then
        return nil, nil
    end
    local ux, uz = dx / dist, dz / dist
    local lx, lz = -uz, ux
    local prefSide = nav.areaBypassSide or ((math.random() < 0.5) and 1 or -1)
    local midY = (feet.y + goal.y) * 0.5 + 1.0
    local snaps = 0
    -- (A point whose first leg leaves the area is no bypass: only such a candidate is returned, or the bot walks
    -- toward it for up to 18 s and burns a retry.)
    local bestPos, bestSide, bestScore, bestLeg1In = nil, prefSide, -1e9, false

    for sideTry = 1, 2 do
        local side = (sideTry == 1) and prefSide or -prefSide
        for oi = 1, #AREA_BYPASS_OFFSETS do
            local lat = AREA_BYPASS_OFFSETS[oi] * side
            for fi = 1, #AREA_BYPASS_FRACS do
                if snaps >= AREA_BYPASS_MAX_SNAPS then
                    return bestLeg1In and bestPos or nil, bestSide
                end
                local frac = AREA_BYPASS_FRACS[fi]
                local qx = feet.x + ux * (dist * frac) + lx * lat
                local qz = feet.z + uz * (dist * frac) + lz * lat
                local probe = vector.create(qx, midY, qz)
                if not Game:IsOutsideCombatArea(probe, team) then
                    -- Skip candidates right on top of the known cut point.
                    if not cutAt or flatDistance(probe, cutAt) > AREA_BYPASS_MIN_DIST then
                        snaps += 1
                        local onMesh = NavMesh:Snap(probe)
                        if onMesh and flatDistance(onMesh, probe) < AREA_BYPASS_MIN_DIST
                            and flatDistance(feet, onMesh) >= AREA_BYPASS_ARRIVE + AREA_BYPASS_ARRIVE_MARGIN
                            and not Game:IsOutsideCombatArea(onMesh, team)
                            and not Water.IsDeep(onMesh) then
                            local leg1In = segmentInsideArea(feet, onMesh, team)
                            local leg2In = segmentInsideArea(onMesh, goal, team)
                            local cutClear = cutAt and flatDistance(onMesh, cutAt) or 40.0
                            local score = (leg1In and 60.0 or 0.0) + (leg2In and 80.0 or 0.0)
                                + math.min(cutClear, 60.0) * 0.5 - math.abs(lat) * 0.25
                                - flatDistance(onMesh, probe) * 1.2
                            if score > bestScore then
                                bestScore, bestPos, bestSide, bestLeg1In = score, onMesh, side, leg1In
                            end
                            if leg1In and leg2In then
                                return bestPos, bestSide
                            end
                        end
                    end
                end
            end
        end
    end
    return bestLeg1In and bestPos or nil, bestSide
end

local function checkArea(bot, nav, feet)
    local team = bot.player.teamId
    local path = nav.path
    local startK = nav.index
    local from, walked = feet, 0
    if Game:IsOutsideCombatArea(feet, team) then
        -- Already outside (e.g. sector retreat): skip the leading outside leg and only check after the route
        -- re-enters the combat area so retreating soldiers don't have their way back in cut to 0 waypoints.
        while startK <= #path and Game:IsOutsideCombatArea(path[startK], team) do
            startK += 1
        end
        if startK > #path then
            return
        end
        from = path[startK]
        startK += 1
    end
    local lastInside = startK - 1
    for k = startK, #path do
        local to = path[k]
        local length = flatDistance(from, to)
        local steps = math.max(1, math.ceil(length / AREA_STEP))
        for s = 1, steps do
            local t = s / steps
            local at = vector.create(from.x + (to.x - from.x) * t, from.y + (to.y - from.y) * t, from.z + (to.z - from.z) * t)
            if Game:IsOutsideCombatArea(at, team) then
                local realGoal = nav.areaBypassFor or nav.goal
                local goalOutside = realGoal ~= nil and Game:IsOutsideCombatArea(realGoal, team)
                -- (The count is per goal: a goal that moved over GOAL_MOVED_REPATH m is a new one.)
                local sameGoal = nav.areaGoal and nav.goal and flatDistance(nav.areaGoal, nav.goal) < 6.0
                nav.areaReplans = sameGoal and (nav.areaReplans or 0) or 0
                nav.areaGoal = nav.goal
                if realGoal and nav.areaBypassGoal and flatDistance(nav.areaBypassGoal, realGoal) > AREA_BYPASS_GOAL_CHANGE then
                    nav.areaBypassRetries = 0
                    nav.areaBypassGoal = nil
                end
                if goalOutside or nav.areaReplans >= AREA_REPLANS then
                    -- Concave combat-area bypass: when the real objective is inside the combat area, try routing via
                    -- a lateral in-bounds waypoint before truncating to a stub that stalls on Bounds.
                    if not goalOutside and realGoal ~= nil and flatDistance(feet, realGoal) > AREA_BYPASS_MIN_GOAL_DIST then
                        local retries = nav.areaBypassRetries or 0
                        if nav.areaBypass then
                            -- Active bypass leg also left the area: clear bypass state, flip side, and retry before giving up.
                            nav.areaBypass = nil
                            nav.areaBypassFor = nil
                            nav.areaBypassStartDist = nil
                            nav.areaBypassTimer = 0
                            nav.areaBypassSide = -(nav.areaBypassSide or 1)
                            retries += 1
                            nav.areaBypassRetries = retries
                            nav.areaBypassGoal = realGoal
                        end
                        if retries < AREA_BYPASS_MAX_RETRIES then
                            local bypass, chosenSide = findAreaBypass(nav, feet, realGoal, at, team)
                            if bypass then
                                nav.areaBypass = bypass
                                nav.areaBypassFor = realGoal
                                nav.areaBypassGoal = realGoal
                                nav.areaBypassStartDist = flatDistance(feet, bypass)
                                nav.areaBypassTimer = AREA_BYPASS_TTL
                                nav.areaBypassSide = chosenSide
                                nav.areaReplans = 0
                                nav.areaCutAt = nil
                                nav.areaCutTimer = 0.0
                                nav.areaCutStub = false
                                nav.path = {}
                                nav.retryTimer = 0.0
                                nav.requestCooldown = 0.0
                                nav.stuck = true
                                Stats.Add("navAreaBypassStarted")
                                Log.Limited("path area bypass", string.format("%s: concave combat area at [%.1f, %.1f] - bypassing via in-bounds [%.0f, %.0f] toward [%.0f, %.0f]",
                                    bot.name, at.x, at.z, bypass.x, bypass.z, realGoal.x, realGoal.z))
                                return
                            end
                        end
                    end
                    -- Cut at the last waypoint inside (none: no path - keep away from the OOB line instead of sprinting over it).
                    for j = #path, math.max(lastInside, nav.index - 1) + 1, -1 do
                        table.remove(path, j)
                    end
                    -- And AREA_MARGIN m short of the line (a cut right at it still got soldiers killed as deserters).
                    while #path >= nav.index and flatDistance(path[#path], at) < AREA_MARGIN do
                        table.remove(path, #path)
                    end
                    nav.areaCutAt = at
                    nav.areaCutTimer = AREA_CUT_HOLD_TIME
                    nav.areaCutStub = #path >= nav.index
                    Stats.Add("pathsCutAtArea")
                    Log.Limited("path area cut", string.format("%s: its path to [%.0f, %.0f] leaves the combat area at [%.1f, %.1f]%s - cut at the line (%d waypoint(s) left)",
                        bot.name, nav.goal and nav.goal.x or 0, nav.goal and nav.goal.z or 0, at.x, at.z,
                        goalOutside and ", the goal is outside" or string.format(" after %d re-plans", nav.areaReplans), #path - nav.index + 1))
                    if #path < nav.index then
                        nav.path = {}
                        nav.retryTimer = 3.0 -- (not a request every tick toward a goal past the line)
                    end
                    return
                end
                nav.areaReplans += 1
                NavMesh:MarkBlocked(at, AREA_BLOCK, 300)
                Stats.Add("pathsOutOfArea")
                Log.Limited("path area", string.format("%s: its path leaves the combat area at [%.1f, %.1f] %.0f m along - blocked for paths, asking again",
                    bot.name, at.x, at.z, walked + length * t))
                nav.path = {}
                nav.retryTimer = 0
                nav.stuck = true
                return
            end
        end
        lastInside = k
        walked += length
        if walked > AREA_RANGE then
            return
        end
        from = to
    end
end

-- The vault limits for a low obstacle (Steering's window press): wide (a fence has no frame), short.
local LOW_OBSTACLE_VAULT = { width = 1.5, depth = 0.5, cosMax = math.cos(math.rad(50)) }

-- Window / vault shortcuts: off for playing bots (failed ones left bots facing an opening under fire); passive test
-- bots still take them. Steering's long-stuck window escape is separate.
local SHORTCUTS = false

-- A path that detours round (via a door or street) where a window or vaultable wall/fence is straight ahead.
local function considerWindow(bot, nav, feet)
    local allowWindow = SHORTCUTS or bot.passive
    local calmShortcut = LocalNav.IsCalmForShortcut(bot)
    if (not allowWindow and not calmShortcut) or bot.steer.windowTimer > 0 or bot.steer.water.swimming then
        return
    end
    local path = nav.path
    local walked = flatDistance(feet, path[nav.index])
    local detours = 0
    for j = nav.index, math.min(#path, nav.index + 10) do
        if j > nav.index then
            walked += flatDistance(path[j - 1], path[j])
        end
        local point = path[j]
        local straight = flatDistance(feet, point)
        if straight > 2.2 and straight < 14 and walked > straight * 1.45 + 3.0 and math.abs(point.y - feet.y) < 1.8 then
            detours += 1
            if allowWindow then
                local wall, dx, dz, key, window = Windows.Across(feet, point)
                if wall then
                    Steering.TakeWindow(bot, wall, dx, dz, key, window)
                    Stats.Add("windowShortcuts")
                    Log.Limited("window shortcut", string.format("%s: the path walks %.0f m round to a point %.0f m away - through the window at [%.1f, %.1f] instead",
                        bot.name, walked, straight, wall.x, wall.z))
                    return
                end
            end
            -- Something vaultable on the straight line (a fence, railing, sandbags, low/mid wall up to ~2.0 m).
            local spot, vx, vz, key = lowObstacleAcross(feet, point)
            if spot then
                Steering.TakeWindow(bot, spot, vx, vz, key, LOW_OBSTACLE_VAULT)
                Stats.Add("vaultShortcuts")
                Log.Limited("vault shortcut", string.format("%s: the path walks %.0f m round to a point %.0f m away - vaulting the low obstacle at [%.1f, %.1f, %.1f] instead",
                    bot.name, walked, straight, spot.x, spot.y, spot.z))
                return
            end
            if bot.passive then
                Log.Info(string.format("window test: %s's path walks %.0f m round to a point %.0f m away, no window taken - %s",
                    bot.name, walked, straight, Windows.Explain(feet, point)))
            end
        end
    end
    if bot.passive and detours == 0 and not nav.noDetourLogged then
        nav.noDetourLogged = true
        -- (A test bot: the path, so the detour test can be checked against what the navmesh gave.)
        local parts = {}
        for j = nav.index, math.min(#path, nav.index + 8) do
            table.insert(parts, string.format("[%.1f, %.1f, %.1f]", path[j].x, path[j].y, path[j].z))
        end
        Log.Info(string.format("window test: %s's new path from [%.1f, %.1f, %.1f] has no detour to check - %d waypoint(s): %s",
            bot.name, feet.x, feet.y, feet.z, #path - nav.index + 1, table.concat(parts, " ")))
    end
end

local Navigator = {}

-- The nearest navmesh point at a position's own level (within MESH_LEVEL_DY up or down), up to 5 m away, or nil.
-- NavMesh:Snap projects vertically, so off-mesh on a slope it can return a terrace above; a ring of snaps finds the
-- ground at the position's own level.
local MESH_LEVEL_DY = 1.0
local MESH_RINGS = { 0.75, 1.5, 3.0, 5.0 }
function Navigator.NearestMeshAtLevel(position)
    local here = NavMesh:Snap(position)
    if here and math.abs(here.y - position.y) < MESH_LEVEL_DY and flatDistance(here, position) <= 0.5 then
        return here
    end
    for _, r in ipairs(MESH_RINGS) do
        local best, bestDistance = nil, math.huge
        for k = 0, 7 do
            local angle = k * math.pi / 4
            local query = vector.create(position.x + math.cos(angle) * r, position.y + 0.5, position.z + math.sin(angle) * r)
            local onMesh = NavMesh:Snap(query)
            if onMesh and math.abs(onMesh.y - position.y) < MESH_LEVEL_DY and flatDistance(onMesh, query) < 0.75 then
                local d = flatDistance(onMesh, position)
                if d < bestDistance then
                    best, bestDistance = onMesh, d
                end
            end
        end
        if best then
            return best
        end
    end
    return nil
end

-- Trapped-bot registry (playerId -> Clock.now expiry): prevents BotSpawner.besideTeammate from spawning fresh
-- squadmates onto a teammate currently pinned in a NavMesh dead-end pocket or repeated long-stuck loop.
local trappedUntil = {}

local function botPlayerId(bot)
    return bot and (bot.id or (bot.player and bot.player.isValid and bot.player.id)) or nil
end

local function markTrapped(bot, duration)
    local pid = botPlayerId(bot)
    if pid then
        local untilT = Clock.now + (duration or 15.0)
        if untilT > (trappedUntil[pid] or 0) then
            trappedUntil[pid] = untilT
        end
    end
end

local function clearTrapped(bot)
    local pid = botPlayerId(bot)
    if pid then
        trappedUntil[pid] = nil
    end
end

function Navigator.IsTrapped(playerId)
    if not playerId then
        return false
    end
    local untilT = trappedUntil[playerId]
    return untilT ~= nil and Clock.now < untilT
end

local GOAL_MOVED_REPATH = 6.0
local WAYPOINT_REACH = 1.6
local PATH_END_NEAR_DIST = 4.5 -- m goal distance below which end-of-path uses the longer retry cooldown
local PATH_END_NEAR_RETRY = 1.25 -- s retry cooldown when reaching end of path near the goal
local PATH_END_RETRY = 0.45 -- s retry cooldown when reaching end of a partial path farther from the goal

-- Level generation incremented on Level:Loaded so per-bot level state (failedDoors, floorLock*, areaBypass*) resets cleanly.
local levelGen = 0

-- Per-bot navigation state.
local function newState()
    return {
        request = 0,
        requestFrom = nil,
        path = {},
        index = 1,
        goal = nil,
        goalBefore = nil,
        requestCooldown = 0.0,
        retryTimer = 0.0,
        waitTimer = 0.0,
        failed = 0,
        stuck = false, -- set by Steering: re-plan from where the bot is now
        laneOffset = (math.random() - 0.5) * 6 + 0.001,
        laneIndex = 0,
        lanePath = nil,
        laneTarget = nil,
        doorExit = nil, -- walking out through a door: { door, point, timer, fromStuck } (Doors.FindExit)
        doorExitCheck = 0.0, -- next off-navmesh check while there is no path
        doorExitWanted = false, -- long-stuck just now (Steering): look for a door within 6 m, with a path too
        levelGen = levelGen,
    }
end

local function clearLevelState(nav)
    nav.failedDoors = nil
    nav.routeBans = nil
    nav.floorLockTimer = 0
    nav.floorLockCount = 0
    nav.floorLockAnchor = nil
    nav.floorLockAt = nil
    nav.meshRecoverCooldown = 0
    nav.areaBypass = nil
    nav.areaBypassFor = nil
    nav.areaBypassGoal = nil
    nav.areaBypassStartDist = nil
    nav.areaBypassTimer = 0
    nav.areaBypassSide = nil
    nav.areaBypassRetries = 0
    nav.areaBypassWanted = false
    nav.areaBypassCooldown = 0
    nav.areaCutAt = nil
    nav.areaCutTimer = 0
    nav.areaCutStub = false
    nav.levelGen = levelGen
end

-- Drops the path and cancels a pending request (death, a new soldier).
-- Level:Loaded: the last level's wall marks (TONGA clears its own with the level).
function Navigator.ResetMarks()
    recentMarks = {}
    trappedUntil = {}
    levelGen += 1
    LocalNav.Reset()
end

function Navigator.Reset(bot)
    clearTrapped(bot)
    if bot and bot.steer and bot.steer.water and Water.CancelCrossing then
        Water.CancelCrossing(bot.steer.water)
    end
    local nav = bot.nav
    if nav and nav.request ~= 0 then
        NavMesh:CancelPath(nav.request)
    end
    if not nav then
        bot.nav = newState()
        bot.nav.levelGen = levelGen
        return
    end
    -- The request, path, goal, route and door exit go; the lane, failed count and bad goals stay with the bot.
    nav.request, nav.requestFrom = 0, nil
    nav.path, nav.index = {}, 1
    nav.goal = nil
    nav.liveGoal = nil
    nav.deadEndGoal = nil
    nav.stuck = false
    nav.doorExit, nav.doorExitWanted = nil, false
    nav.route, nav.routeWant = nil, nil
    clearLevelState(nav)
end

-- Pulls a bot out of a NavMesh dead-end pocket / disconnected island along its own walked breadcrumbs, or — when no
-- breadcrumb sits outside the pocket (e.g. spawned directly into a corner) — probes 8 directions for an open same-floor
-- navmesh corridor 4-10 m away and steers out toward it.
local function startEscapeMove(bot, feet)
    local st = bot and bot.steer
    if not st or st.backtrackTimer > 0 then
        return false
    end
    if st.crumbs and #st.crumbs >= 2 then
        local bestCrumb = nil
        for ci = #st.crumbs, 1, -1 do
            local c = st.crumbs[ci]
            local cd = flatDistance(feet, c)
            if cd >= 4.0 and cd <= 16.0 and math.abs(c.y - feet.y) <= 2.5 then
                bestCrumb = c
                break
            elseif not bestCrumb and cd >= 2.0 and cd < 4.0 and math.abs(c.y - feet.y) <= 2.0 then
                bestCrumb = c
            end
        end
        if bestCrumb then
            st.backtrackTo = bestCrumb
            st.backtrackTimer = 3.5
            st.backtrackWater = false
            st.detourTimer = 0
            return true, "crumb"
        end
    end
    -- No usable breadcrumb outside the pocket: probe 6 directions with lightweight RaycastHits (zero hit-table allocs)
    -- and exit early as soon as a clear >= 7.5 m same-floor corridor is found (slashes worst-case spike by ~65%!).
    local startAng = math.random() * 6.2831853
    local chestFrom = vector.create(feet.x, feet.y + 1.2, feet.z)
    local bestSpot, bestDist = nil, 0.0
    for i = 0, 5 do
        local ang = startAng + 1.0471976 * i
        local ux, uz = math.cos(ang), math.sin(ang)
        for _, dist in ipairs({ 8.5, 5.0 }) do
            local tx, tz = feet.x + ux * dist, feet.z + uz * dist
            if RaycastManager:RaycastHits(OBSTACLE_FLAGS, chestFrom, vector.create(tx, feet.y + 1.2, tz), 0.98) == false then
                local snap = NavMesh:Snap(vector.create(tx, feet.y + 0.5, tz))
                if snap and math.abs(snap.y - feet.y) <= 1.8 and not Water.IsDeep(snap) then
                    local sd = flatDistance(snap, feet)
                    if sd >= 3.5 and sd > bestDist then
                        bestSpot, bestDist = snap, sd
                    end
                end
                break
            end
        end
        if bestDist >= 7.5 then
            break
        end
    end
    if bestSpot then
        markTrapped(bot, 15.0)
        st.backtrackTo = bestSpot
        st.backtrackTimer = 3.5
        st.backtrackWater = false
        st.detourTimer = 0
        Stats.Add("navEscapeProbeBacktracks")
        return true, "probe"
    end
    return false
end

-- A finished search: resume at the segment nearest the bot (it moved during the search), measured to the line, not the
-- points (paths only have corner points). 12 m+ from all of it: stale, request again.
local function takeFinished(bot, nav, feet, goal, state, waypoints)
    nav.request = 0
    if state == "ready" or state == "partial" then
        local deadEnd = false
        if state == "partial" and #waypoints > 0 then
            local finish = waypoints[#waypoints]
            if flatDistance(finish, feet) < 3.0 and flatDistance(goal, feet) > 12.0 and flatDistance(finish, goal) > 10.0 then
                deadEnd = true
            end
            -- Two tries (an escape on the second) per goal. After that the goal is off the navmesh from here (a roof,
            -- an islet): take the path as before, or the bot backtracks and comes back forever.
            if deadEnd then
                if nav.deadEndGoal and flatDistance(nav.deadEndGoal, goal) < 2.0 then
                    nav.deadEnds = (nav.deadEnds or 0) + 1
                else
                    nav.deadEndGoal, nav.deadEnds = goal, 1
                end
                deadEnd = nav.deadEnds <= 2
            end
        end
        if deadEnd then
            -- NavMesh returned a 1-wp / micro partial path ending right next to the bot while the goal is still far
            -- away (e.g. wedged in a dead-end pocket or disconnected island): do NOT clear nav.failed or spam 30 Hz
            -- re-requests while walking straight into the wall.
            nav.path = {}
            nav.failed += 1
            nav.retryTimer = math.min(1.5 + nav.failed * 0.75, 4.0)
            Stats.Add("pathsPartial")
            Stats.Add("pathsPartialDeadEnd")
            -- (No obstacle lifting here: the marks near the bot are what its stuck handling just placed.)
            if nav.failed >= 2 and not (bot.steer.water and (bot.steer.water.crossing or bot.steer.water.swimming)) then
                markTrapped(bot, 15.0)
                local escaped, kind = startEscapeMove(bot, feet)
                if escaped and kind == "crumb" then
                    Stats.Add("navPartialDeadEndBacktracks")
                end
                if not escaped and not nav.doorExit then
                    nav.doorExitWanted = true
                end
            end
        else
            nav.failed = 0
            if #waypoints >= 2 then
                clearTrapped(bot)
            end
            local nearest, nearestDistance, nearestScore = 1, math.huge, math.huge
            local from = nav.requestFrom
            for k, point in ipairs(waypoints) do
                local sx, sz = point.x - from.x, point.z - from.z
                local length2 = sx * sx + sz * sz
                local t = length2 > 1e-4 and math.clamp(((feet.x - from.x) * sx + (feet.z - from.z) * sz) / length2, 0, 1) or 1
                local d = math.sqrt((from.x + sx * t - feet.x) ^ 2 + (from.z + sz * t - feet.z) ^ 2)
                local segY = from.y + (point.y - from.y) * t
                local dy = math.abs(segY - feet.y)
                local score = d + (dy > 1.85 and dy * 4.0 or 0.0)
                if score < nearestScore then
                    nearestScore, nearestDistance, nearest = score, d, k
                end
                from = point
            end
            if #waypoints > 0 and nearestDistance < 12 then
                nav.path = waypoints
                nav.index = nearest
                nav.shortcutLastIdx = nil
                Stats.Add(state == "ready" and "pathsReady" or "pathsPartial")
                if Config.PathWallMarks then
                    checkPath(bot, nav, feet)
                end
                if #nav.path > 0 then
                    local start = Perf.Start()
                    checkArea(bot, nav, feet)
                    Perf.Stop("pathAreaCheck", start)
                end
                if #nav.path > 0 then
                    considerWindow(bot, nav, feet)
                end
                if #nav.path >= 3 and state == "ready" and not nav.requestMoving then
                    LocalNav.PublishSquadPath(bot, goal, nav.path)
                end
            else
                nav.path = {}
                nav.stuck = true
                Stats.Add("pathsStale")
            end
        end
    else
        nav.path = {}
        nav.retryTimer = 3.0
        nav.failed += 1
        Stats.Add("pathsFailed")
        local onMesh = NavMesh:Snap(feet)
        Log.Limited("path failed", string.format("%s: no path from [%.1f, %.1f, %.1f] (%s) to [%.1f, %.1f, %.1f] %.0f m away", bot.name,
            feet.x, feet.y, feet.z, onMesh and string.format("navmesh %.1f m off", math.sqrt((onMesh.x - feet.x) ^ 2 + (onMesh.z - feet.z) ^ 2 + (onMesh.y - feet.y) ^ 2))
                or "off the navmesh", goal.x, goal.y, goal.z, flatDistance(goal, feet)))
        -- No path at all: obstacles blocked by repeated long stucks next to the bot left it no way out - lift them.
        -- (A parked vehicle's block is renewed within 2 s.)
        local lifted = NavMesh:ClearObstaclesNear(feet, 4.0)
        if lifted > 0 then
            Stats.Add("obstaclesLifted")
            Log.Limited("lifted", string.format("%s: no path from [%.1f, %.1f, %.1f] - lifting %d blocked obstacle cell(s) near it",
                bot.name, feet.x, feet.y, feet.z, lifted))
            nav.retryTimer = 0
        elseif onMesh and not Water.IsDeep(onMesh) and bot.steer.backtrackTimer <= 0 and (nav.meshRecoverCooldown or 0) <= 0
            and not Water.InWater(feet.x, feet.y, feet.z)
            and not (bot.steer.water and (bot.steer.water.swimming or bot.steer.water.crossing))
            and Water.Depth(feet.x, feet.y, feet.z) < 0.5 then
            if nav.failed >= 2 then
                markTrapped(bot, 15.0)
            end
            local offD = flatDistance(onMesh, feet)
            if offD >= 1.0 and offD <= 8.0 and math.abs(onMesh.y - feet.y) < 2.6 then
                -- Off-mesh on a canal embankment or rubble pocket: step squarely inside the nearest dry navmesh.
                local ux, uz = (onMesh.x - feet.x) / offD, (onMesh.z - feet.z) / offD
                local deep = NavMesh:Snap(vector.create(onMesh.x + ux * 1.2, onMesh.y + 0.5, onMesh.z + uz * 1.2))
                local dest = (deep and not Water.IsDeep(deep) and math.abs(deep.y - onMesh.y) < 1.5) and deep or onMesh
                bot.steer.backtrackTo = dest
                bot.steer.backtrackTimer = 2.5
                bot.steer.backtrackWater = false
                nav.meshRecoverCooldown = 5.0
            elseif nav.failed >= 2 and not (bot.steer.water and bot.steer.water.crossing) and startEscapeMove(bot, feet) then
                -- On a disconnected NavMesh island or dead-end pocket: pull back out along breadcrumbs or open corridor.
                Stats.Add("navNoPathBacktracks")
                nav.meshRecoverCooldown = 5.0
            end
        end
    end
    Log.Limited("path", string.format("%s: path %s, %d waypoint(s) toward [%.1f, %.1f, %.1f]", bot.name,
        state == "failed" and "FAILED" or state, #nav.path, goal.x, goal.y, goal.z))
end

-- This bot's own lane: the waypoint shifted sideways by its lane offset (up to +-3 m) where that is navmesh and open, so
-- bots on the same path don't walk it in single file.
local function updateLane(nav, waypoint, team)
    if nav.onStairs then
        nav.laneTarget = nil
        return
    end
    if nav.laneIndex == nav.index and nav.lanePath == nav.path then
        return
    end
    nav.laneIndex, nav.lanePath, nav.laneTarget = nav.index, nav.path, nil
    local from = nav.index > 1 and nav.path[nav.index - 1] or nav.requestFrom
    if math.abs(waypoint.y - from.y) >= 0.45 then
        return
    end
    local sx, sz = waypoint.x - from.x, waypoint.z - from.z
    local length = math.sqrt(sx * sx + sz * sz)
    if length <= 2 then
        return
    end
    sx, sz = sx / length, sz / length
    local query = vector.create(waypoint.x - sz * nav.laneOffset, waypoint.y + 0.5, waypoint.z + sx * nav.laneOffset)
    local onMesh = NavMesh:Snap(query)
    -- ...and only where it's walkable straight from both the leg's start and the waypoint, dry, and inside combat area:
    -- the chest ray alone passes over slopes the navmesh leaves out.
    if onMesh and math.abs(onMesh.y - waypoint.y) < 1.5 and flatDistance(onMesh, query) < 1
        and not Water.IsDeep(onMesh)
        and not (team and Game:IsOutsideCombatArea(onMesh, team))
        and not RaycastManager:Raycast(waypoint + vector.create(0, 1.2, 0), onMesh + vector.create(0, 1.2, 0), OBSTACLE_FLAGS, 0.98)
        and NavMesh:CanGoStraight(waypoint, onMesh) and NavMesh:CanGoStraight(from, onMesh) then
        nav.laneTarget = onMesh
        Stats.Add("laneWaypoints")
    end
end

-- Starts a door exit: out through a reachable door within `range` with navmesh past it. True when one was picked.
local function startDoorExit(bot, nav, feet, range, fromStuck)
    local exit, why = Doors.FindExit(feet, range, nav.failedDoors)
    if not exit then
        if fromStuck then
            Log.Limited("door exit none", string.format("%s: long-stuck at [%.1f, %.1f, %.1f] - no door exit: %s", bot.name, feet.x, feet.y, feet.z, why))
        end
        return false
    end
    exit.timer, exit.fromStuck = 12.0, fromStuck
    exit.bestDist = flatDistance(exit.door, feet)
    exit.noProgressTimer = 0.0
    nav.doorExit = exit
    Stats.Add(fromStuck and "stuckDoorExits" or "doorExits")
    Log.Limited("door exit", string.format("%s: %s at [%.1f, %.1f, %.1f] - out through the door at [%.1f, %.1f] (%.1f m) to the navmesh at [%.1f, %.1f]",
        bot.name, fromStuck and "long-stuck" or "off the navmesh / no path", feet.x, feet.y, feet.z, exit.door.x, exit.door.z,
        exit.bestDist, exit.point.x, exit.point.z))
    return true
end

-- A door exit under way: to the door, then through it to the navmesh point past it; done there, stalled for 4.5 s, or
-- after 12 s, then a new path from where the bot stands. Failed doors are blacklisted for 60 s so bots never loop on a
-- wall-blocked door in an adjacent room. True while it steers the bot.
local function followDoorExit(bot, nav, transform, feet, deltaTime)
    local exit = nav.doorExit
    if not exit then
        return false
    end
    exit.timer -= deltaTime
    local toExit, toDoor = flatDistance(exit.point, feet), flatDistance(exit.door, feet)
    if toDoor < (exit.bestDist or toDoor) - 0.5 then
        exit.bestDist = toDoor
        exit.noProgressTimer = 0.0
    else
        exit.noProgressTimer = (exit.noProgressTimer or 0.0) + deltaTime
    end
    local stalled = exit.noProgressTimer >= 4.5 and toExit >= 1.5
    if toExit < 1 or exit.timer <= 0 or stalled then
        if toExit < 1 then
            Stats.Add(exit.fromStuck and "stuckDoorExitsDone" or "doorExitsDone")
        else
            if exit.id then
                nav.failedDoors = nav.failedDoors or {}
                nav.failedDoors[exit.id] = Clock.now + 60.0
            end
            nav.doorExitCheck = 6.0
            Stats.Add("doorExitTimeouts")
            startEscapeMove(bot, feet)
        end
        Log.Limited("door exit end", string.format("%s: door exit at [%.1f, %.1f] %s, %.1f m from the point past it", bot.name,
            exit.door.x, exit.door.z, toExit < 1 and "done - through it" or (stalled and "stalled after 4.5 s" or "given up after 12 s"), toExit))
        nav.doorExit = nil
        nav.retryTimer = 0 -- a new path from the navmesh, now
        nav.stuck = true
        return false
    end
    local target = (toDoor > 0.8 and toDoor < toExit) and exit.door or exit.point
    bot.steer.steerGoalY = target.y
    Steering.Steer(bot, transform, target, deltaTime, false, false)
    return true
end

-- Moves the bot toward `goal` (a vector) for this tick. `transform` is the soldier's worldTransform. `moving`: the goal
-- is something that moves (an enemy, a vehicle, an ammo source) - unreachable, it isn't put on the bad-goal list.
function Navigator.NavigateTo(bot, transform, goal, deltaTime, allowSprint, moving)
    local nav = bot.nav
    if nav.levelGen ~= levelGen then
        clearLevelState(nav)
    end
    local feet = transform.trans
    -- A goal in or by the game's water, or one bots couldn't reach, onto ground toward the bot (Water.DryGoal).
    goal = Water.DryGoal(bot, feet, goal)
    local team = bot.player and bot.player.teamId
    local realGoal = goal
    nav.retryTimer -= deltaTime
    nav.requestCooldown -= deltaTime
    nav.meshRecoverCooldown = math.max(0, (nav.meshRecoverCooldown or 0) - deltaTime)
    nav.areaCutTimer = math.max(0, (nav.areaCutTimer or 0) - deltaTime)

    -- Reset per-objective bypass retries whenever the bot switches to a different objective, even if no bypass is active.
    if nav.areaBypassGoal and flatDistance(realGoal, nav.areaBypassGoal) > AREA_BYPASS_GOAL_CHANGE then
        nav.areaBypassRetries = 0
        nav.areaBypassGoal = nil
        nav.areaBypassCooldown = 0
    end

    -- Manage active concave combat-area bypass waypoint (routes around OOB indentations instead of stalling at the edge).
    if nav.areaBypass then
        nav.areaBypassTimer = (nav.areaBypassTimer or 0) - deltaTime
        local goalChanged = not nav.areaBypassFor or flatDistance(realGoal, nav.areaBypassFor) > AREA_BYPASS_GOAL_CHANGE
        local bypassDist = flatDistance(feet, nav.areaBypass)
        local startDist = nav.areaBypassStartDist or bypassDist
        local madeProgress = (startDist - bypassDist) >= math.min(AREA_BYPASS_MIN_PROGRESS, startDist * AREA_BYPASS_MIN_PROGRESS_FRAC)
        local arrivedBypass = bypassDist < AREA_BYPASS_ARRIVE
        local pastBypass = madeProgress
            and flatDistance(feet, realGoal) < flatDistance(nav.areaBypass, realGoal)
            and team ~= nil and segmentInsideArea(feet, realGoal, team)
        if goalChanged or arrivedBypass or pastBypass or nav.areaBypassTimer <= 0 then
            nav.areaBypass = nil
            nav.areaBypassFor = nil
            nav.areaBypassStartDist = nil
            nav.areaBypassTimer = 0
            if nav.request ~= 0 then
                NavMesh:CancelPath(nav.request)
                nav.request = 0
            end
            nav.path = {}
            nav.requestCooldown = 0
            nav.retryTimer = 0
            if goalChanged then
                nav.areaBypassRetries = 0
                nav.areaBypassGoal = nil
            elseif pastBypass then
                nav.areaBypassRetries = 0
                nav.areaBypassGoal = nil
                nav.areaReplans = 0
                Stats.Add("navAreaBypassDone")
            elseif arrivedBypass then
                -- (Reaching the bypass point says nothing about progress to the goal: keep the retry count, or the
                -- bypass -> cross the line -> replan -> bypass loop never caps out for the same goal.)
                nav.areaBypassGoal = realGoal
                nav.areaReplans = 0
                Stats.Add("navAreaBypassDone")
            else
                -- 18 s TTL expired without reaching or passing the bypass: count as a failed retry so unreachable goals cap out.
                nav.areaBypassRetries = (nav.areaBypassRetries or 0) + 1
                nav.areaBypassGoal = realGoal
                nav.areaBypassSide = -(nav.areaBypassSide or 1)
            end
        end
    end

    -- Escalate repeated Bounds ahead-blocks, OOB ping-pong, or reaching a cut stub into a lateral in-bounds bypass.
    if nav.areaBypassWanted then
        nav.areaBypassWanted = false
        local retries = nav.areaBypassRetries or 0
        if team ~= nil and retries < AREA_BYPASS_MAX_RETRIES
            and not Game:IsOutsideCombatArea(feet, team) and not Game:IsOutsideCombatArea(realGoal, team)
            and flatDistance(feet, realGoal) > AREA_BYPASS_MIN_GOAL_DIST and Clock.now >= (nav.areaBypassCooldown or 0) then
            nav.areaBypassCooldown = Clock.now + AREA_BYPASS_COOLDOWN
            nav.areaBypassSide = -(nav.areaBypassSide or 1)
            nav.areaBypassRetries = retries + 1
            nav.areaBypassGoal = realGoal
            local bypass, chosenSide = findAreaBypass(nav, feet, realGoal, nav.areaCutAt, team)
            if bypass then
                if nav.request ~= 0 then
                    NavMesh:CancelPath(nav.request)
                    nav.request = 0
                end
                nav.areaBypass = bypass
                nav.areaBypassFor = realGoal
                nav.areaBypassGoal = realGoal
                nav.areaBypassStartDist = flatDistance(feet, bypass)
                nav.areaBypassTimer = AREA_BYPASS_TTL
                nav.areaBypassSide = chosenSide
                nav.areaBypassRetries = retries + 1
                nav.areaReplans = 0
                nav.areaCutAt = nil
                nav.areaCutTimer = 0.0
                nav.areaCutStub = false
                nav.path = {}
                nav.requestCooldown = 0.0
                nav.retryTimer = 0.0
                nav.stuck = true
                Stats.Add("navAreaBypassStarted")
            end
        end
    end

    if nav.areaBypass then
        goal = nav.areaBypass
    end

    if nav.request ~= 0 then
        local state, waypoints = NavMesh:TakePath(nav.request)
        if state ~= "pending" then
            local requestGoal = nav.goal or goal
            BadGoals.OnPathResult(bot, nav, feet, requestGoal, state, waypoints or {}, nav.requestMoving)
            takeFinished(bot, nav, feet, requestGoal, state, waypoints)
            goal = nav.areaBypass or realGoal
        end
    end

    -- Re-plan when the goal moved by more than 6 m or a quarter of the way to it; with a path to walk at most every 1.5 s,
    -- with none (or stuck) at once (capped to ~1 Hz after repeated failures so an off-mesh bot never spams RequestPath).
    local goalDistance = flatDistance(goal, feet)
    local goalMoved = not nav.goal or flatDistance(goal, nav.goal) > math.max(GOAL_MOVED_REPATH, goalDistance * 0.25)
    local emptyRetry = #nav.path == 0 and nav.retryTimer <= 0
    local throttled = (#nav.path > 0 and not nav.stuck and nav.requestCooldown > 0)
        or (#nav.path == 0 and nav.failed >= 2 and nav.requestCooldown > 0.5)
    if nav.request == 0 and not throttled and (goalMoved or nav.stuck or emptyRetry) then
        -- Try reusing a fresh same-objective squad corridor before issuing a redundant NavMesh search.
        local reusedPath, reusedIdx = nil, nil
        if not moving and not nav.stuck and goalDistance > 10 then
            reusedPath, reusedIdx = LocalNav.TryReuseSquadPath(bot, feet, goal)
        end
        if reusedPath then
            nav.path = reusedPath
            nav.index = reusedIdx
            nav.shortcutLastIdx = nil
            nav.requestFrom = feet
            nav.goal = goal
            nav.goalBefore = goal
            nav.requestCooldown = 1.5
            nav.waitTimer = 0
            nav.failed = 0
            nav.stuck = false
        else
            Stats.Add(nav.stuck and "repathStuck" or goalMoved and "repathGoalMoved" or "repathRetry")
            nav.requestCooldown = 1.5
            -- Slightly off the navmesh: search from the nearest navmesh point at the bot's level (from the bot's own spot
            -- the search fails, and it would walk straight at the goal).
            local from = feet
            local onMesh = Navigator.NearestMeshAtLevel(feet)
            if onMesh and flatDistance(onMesh, feet) > 0.5 then
                from = onMesh
                Stats.Add("pathsFromNearestMesh")
            end
            nav.request = NavMesh:RequestPath(from, goal, math.random(1, 1073741823))
            nav.requestFrom = from
            nav.goal = goal
            nav.requestMoving = moving == true
            nav.stuck = false
            -- A goal that only shifted keeps the old path until the new one comes; one somewhere else drops it.
            if goalMoved and (not nav.goalBefore or flatDistance(goal, nav.goalBefore) > 20) then
                nav.path = {}
            end
            nav.goalBefore = goal
            nav.waitTimer = 0
        end
    end

    local steerGoal
    if #nav.path == 0 then
        nav.onStairs = false
        bot.steer.onStairs = false
        -- Walking straight at a near goal with no path yet: take a window on the straight line, once per goal.
        if (SHORTCUTS or bot.passive) and goalDistance < 14 and nav.windowCheckedGoal ~= nav.goal and bot.steer.windowTimer <= 0
            and not bot.steer.water.swimming then
            nav.windowCheckedGoal = nav.goal
            local wall, dx, dz, key, window = Windows.Across(feet, goal)
            if wall then
                Steering.TakeWindow(bot, wall, dx, dz, key, window)
                Stats.Add("windowShortcuts")
                Log.Limited("window shortcut", string.format("%s: straight at a goal %.0f m away - through the window at [%.1f, %.1f]",
                    bot.name, goalDistance, wall.x, wall.z))
            elseif bot.passive then
                Log.Info(string.format("window test: %s straight at a goal %.0f m away, no window taken - %s", bot.name, goalDistance,
                    Windows.Explain(feet, goal)))
            end
        end
        -- Waiting for a path: hold for up to 1.5 s on dry land (walking straight at a far goal meanwhile sent bots
        -- into houses), then walk straight at the goal; swimmers/crossers keep swimming instead of treading water.
        local wetMove = bot.steer.water and (bot.steer.water.swimming or bot.steer.water.crossing)
        if not wetMove and nav.request ~= 0 and nav.waitTimer < 1.5 and goalDistance > 8 then
            nav.waitTimer += deltaTime
            bot.steer.progressMark = nil
            Stats.Add("pathWaitTicks")
            return
        end
        -- Off the navmesh with no path, or the last search failed: out through the nearest door with navmesh past it,
        -- not straight at the goal (into a fence or a house wall).
        nav.doorExitCheck -= deltaTime
        if nav.doorExitWanted and not nav.doorExit and not wetMove then
            nav.doorExitWanted = false
            markTrapped(bot, 15.0)
            startDoorExit(bot, nav, feet, 6.0, true)
        end
        if not wetMove and not nav.doorExit and nav.doorExitCheck <= 0 and goalDistance > 10 then
            nav.doorExitCheck = 2.0
            local onMesh = NavMesh:Snap(feet)
            local offMesh = not onMesh or math.abs(onMesh.y - feet.y) > 1.5 or flatDistance(onMesh, feet) > 1.0
            if offMesh or nav.failed >= 1 then
                startDoorExit(bot, nav, feet, 8.0, false)
            end
        end
        if followDoorExit(bot, nav, transform, feet, deltaTime) then
            return
        end
        -- After an area cut reduced the path to 0 waypoints, do not sprint blindly across the OOB line toward the goal
        -- (caused repeated out-of-bounds ping-pong and Deserter deaths on concave Airborne boundaries).
        if (nav.areaCutTimer or 0) > 0 and nav.areaCutAt ~= nil and team ~= nil and not Game:IsOutsideCombatArea(feet, team) then
            local gdx, gdz = goal.x - feet.x, goal.z - feet.z
            local gd = math.sqrt(gdx * gdx + gdz * gdz)
            if gd > 0.5 then
                local stepAhead = vector.create(feet.x + gdx / gd * AREA_CUT_STEP_AHEAD, feet.y, feet.z + gdz / gd * AREA_CUT_STEP_AHEAD)
                if Game:IsOutsideCombatArea(stepAhead, team) then
                    Stats.Add("navAreaCutNoSprint")
                    local ax, az = feet.x - nav.areaCutAt.x, feet.z - nav.areaCutAt.z
                    local ad = math.sqrt(ax * ax + az * az)
                    if ad > 0.2 then
                        local safeBack = vector.create(feet.x + ax / ad * AREA_CUT_BACK_STEP, feet.y, feet.z + az / ad * AREA_CUT_BACK_STEP)
                        if not Game:IsOutsideCombatArea(safeBack, team) then
                            bot.steer.steerGoalY = feet.y
                            Steering.Steer(bot, transform, safeBack, deltaTime, false, false)
                            nav.areaBypassWanted = true
                            return
                        end
                    end
                    Steering.Hold(bot)
                    nav.areaBypassWanted = true
                    return
                end
            end
        end
        bot.steer.steerGoalY = goal.y
        Steering.Steer(bot, transform, goal, deltaTime, allowSprint, false)
        return
    end
    nav.waitTimer = 0
    -- Long-stuck with a path: out through a door within 6 m with navmesh past it; that exit overrides the path.
    if nav.doorExitWanted and not nav.doorExit then
        nav.doorExitWanted = false
        startDoorExit(bot, nav, feet, 6.0, true)
    end
    if nav.doorExit and nav.doorExit.fromStuck then
        if followDoorExit(bot, nav, transform, feet, deltaTime) then
            return
        end
    else
        nav.doorExit = nil
    end

    -- Floor-locked monotonic waypoint advancement: never skip an upper/lower story waypoint just because flat 2D
    -- distance is small (Operation Underground, Rotterdam, Devastation).
    LocalNav.AdvanceFloorLockedCursor(nav, feet, WAYPOINT_REACH)
    nav.onStairs = LocalNav.IsOnStairs(nav, feet)

    -- Unified wrong-floor / roof-over-waypoint deadlock escape (single floorLock counter/timer owned here):
    -- if the bot is horizontally over/under the active waypoint on a different floor (|dy| > 1.85 m flat within 2.2 m,
    -- or |dy| > 1.05 m on stairs within 0.5 m), drop the stale path after 0.75 s and replan from the bot's real level.
    local activeWp = nav.path[nav.index]
    if activeWp then
        local wpFlat = flatDistance(activeWp, feet)
        local wpDy = math.abs(activeWp.y - feet.y)
        local flatLimit = nav.onStairs and 0.5 or 2.2
        local dyLimit = nav.onStairs and 1.05 or 1.85
        if wpFlat < flatLimit and wpDy > dyLimit then
            nav.floorLockTimer = (nav.floorLockTimer or 0) + deltaTime
            if nav.floorLockTimer >= 0.75 then
                nav.floorLockTimer = 0
                local sameSpot = nav.floorLockAnchor and Clock.now - (nav.floorLockAt or -1e9) < 15.0
                    and flatDistance(nav.floorLockAnchor, feet) < 3.0
                nav.floorLockCount = sameSpot and ((nav.floorLockCount or 0) + 1) or 1
                nav.floorLockAnchor = feet
                nav.floorLockAt = Clock.now
                if nav.floorLockCount <= 2 then
                    if nav.request ~= 0 then
                        NavMesh:CancelPath(nav.request)
                        nav.request = 0
                    end
                    nav.path = {}
                    nav.index = 1
                    nav.onStairs = false
                    nav.failed += 1
                    nav.stuck = true
                    nav.requestCooldown = nav.floorLockCount >= 2 and 2.5 or 0
                    bot.steer.onStairs = false
                    Stats.Add("navFloorLockRepaths")
                    if nav.floorLockCount >= 2 then
                        startEscapeMove(bot, feet)
                    end
                    return
                end
            end
        else
            nav.floorLockTimer = 0
        end
    else
        nav.floorLockTimer = 0
    end

    -- Periodically scan ahead en-route (~1.2 Hz) for fence/sandbag/window shortcuts, skipping on stairs or when the
    -- bot is still on the same waypoint and has moved less than 2.5 m since the previous scan.
    nav.shortcutScanTimer = (nav.shortcutScanTimer or 0) - deltaTime
    if not nav.onStairs and nav.shortcutScanTimer <= 0 and nav.index < #nav.path then
        nav.shortcutScanTimer = 0.85
        local sx, sz = nav.shortcutLastX, nav.shortcutLastZ
        local movedSq = sx and ((feet.x - sx) * (feet.x - sx) + (feet.z - sz) * (feet.z - sz)) or math.huge
        if nav.shortcutLastIdx ~= nav.index or movedSq >= 6.25 then
            nav.shortcutLastIdx = nav.index
            nav.shortcutLastX, nav.shortcutLastZ = feet.x, feet.z
            considerWindow(bot, nav, feet)
        end
    end

    local waypoint = nav.path[nav.index]
    if nav.index == #nav.path and flatDistance(waypoint, feet) < WAYPOINT_REACH and math.abs(waypoint.y - feet.y) <= 1.85 then
        -- End of a (partial) path: straight for the goal, with a brief retry cooldown so bots already inside the
        -- goal's arrival radius do not spam A* every tick. If this path was truncated at a concave OOB line,
        -- request a lateral in-bounds bypass instead of walking straight into Bounds.
        if nav.areaCutStub then
            nav.areaCutStub = false
            nav.areaBypassWanted = true
        end
        nav.path = {}
        nav.retryTimer = goalDistance < PATH_END_NEAR_DIST and PATH_END_NEAR_RETRY or PATH_END_RETRY
        nav.onStairs = false
        bot.steer.onStairs = false
        bot.steer.steerGoalY = goal.y
        Steering.Steer(bot, transform, goal, deltaTime, allowSprint, false)
        return
    end

    -- What is left of the walk along the path, for the sprint decision.
    local remaining = flatDistance(waypoint, feet)
    for k = nav.index + 1, #nav.path do
        remaining += flatDistance(nav.path[k], nav.path[k - 1])
    end
    bot.steer.sprintRunDistance = remaining
    bot.steer.onStairs = nav.onStairs

    updateLane(nav, waypoint, team)
    steerGoal = LocalNav.CornerLeadTarget(nav, feet, nav.laneTarget or waypoint)
    bot.steer.steerGoalY = steerGoal.y
    nav.liveGoal = goal
    Steering.Steer(bot, transform, steerGoal, deltaTime, allowSprint, NavMesh:IsAvailable())
    nav.liveGoal = nil
end

-- Timed for TEST PERF ("navigator", Steering included).
do
    local navigate = Navigator.NavigateTo
    Navigator.NavigateTo = function(...)
        local start = Perf.Start()
        local a, b, c = navigate(...)
        Perf.Stop("navigator", start)
        return a, b, c
    end
end

return Navigator
