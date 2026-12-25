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
        nav.pathFrom = nil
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
local AREA_BYPASS = {
    OFFSETS = { 25.0, 50.0, 85.0, 125.0 },
    FRACS = { 0.35, 0.55, 0.15 },
    TTL = 18.0, -- s max duration for a single lateral bypass leg
    ARRIVE = 10.0, -- m arrival radius for a bypass waypoint
    ARRIVE_MARGIN = 6.0, -- m extra clearance beyond ARRIVE so snap drift cannot complete on tick 1
    MAX_SNAPS = 6, -- hard NavMesh:Snap cap per bypass search
    MIN_DIST = 16.0, -- m min feet-to-goal distance, cut clearance, and snap drift
    MIN_GOAL_DIST = 20.0, -- m min real-goal distance before triggering a lateral bypass
    GOAL_CHANGE = 12.0, -- m goal shift that resets bypass state and retry counter
    MIN_PROGRESS = 8.0, -- m min progress toward bypass before pastBypass can complete it
    MIN_PROGRESS_FRAC = 0.4, -- fraction of initial bypass distance required for pastBypass
    MAX_RETRIES = 2, -- max bypass retries per objective before falling back to line cut
    COOLDOWN = 4.0, -- s cooldown between Bounds-escalated bypass searches
}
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
-- Cheap polygon checks filter OOB spots first; NavMesh:Snap is capped at AREA_BYPASS.MAX_SNAPS calls.
local function findAreaBypass(nav, feet, goal, cutAt, team)
    if not feet or not goal or not team or not NavMesh or not NavMesh.Snap then
        return nil, nil
    end
    local dx, dz = goal.x - feet.x, goal.z - feet.z
    local dist = math.sqrt(dx * dx + dz * dz)
    if dist < AREA_BYPASS.MIN_DIST then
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
        for oi = 1, #AREA_BYPASS.OFFSETS do
            local lat = AREA_BYPASS.OFFSETS[oi] * side
            for fi = 1, #AREA_BYPASS.FRACS do
                if snaps >= AREA_BYPASS.MAX_SNAPS then
                    return bestLeg1In and bestPos or nil, bestSide
                end
                local frac = AREA_BYPASS.FRACS[fi]
                local qx = feet.x + ux * (dist * frac) + lx * lat
                local qz = feet.z + uz * (dist * frac) + lz * lat
                local probe = vector.create(qx, midY, qz)
                if not Game:IsOutsideCombatArea(probe, team) then
                    -- Skip candidates right on top of the known cut point.
                    if not cutAt or flatDistance(probe, cutAt) > AREA_BYPASS.MIN_DIST then
                        snaps += 1
                        local onMesh = NavMesh:Snap(probe)
                        if onMesh and flatDistance(onMesh, probe) < AREA_BYPASS.MIN_DIST
                            and flatDistance(feet, onMesh) >= AREA_BYPASS.ARRIVE + AREA_BYPASS.ARRIVE_MARGIN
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
                if realGoal and nav.areaBypassGoal and flatDistance(nav.areaBypassGoal, realGoal) > AREA_BYPASS.GOAL_CHANGE then
                    nav.areaBypassRetries = 0
                    nav.areaBypassGoal = nil
                end
                if goalOutside or nav.areaReplans >= AREA_REPLANS then
                    -- Concave combat-area bypass: when the real objective is inside the combat area, try routing via
                    -- a lateral in-bounds waypoint before truncating to a stub that stalls on Bounds.
                    if not goalOutside and realGoal ~= nil and flatDistance(feet, realGoal) > AREA_BYPASS.MIN_GOAL_DIST then
                        local retries = nav.areaBypassRetries or 0
                        if nav.areaBypass then
                            -- Active bypass leg also left the area: clear bypass state and flip side before trying the other side.
                            nav.areaBypass = nil
                            nav.areaBypassFor = nil
                            nav.areaBypassStartDist = nil
                            nav.areaBypassTimer = 0
                            nav.areaBypassSide = -(nav.areaBypassSide or 1)
                            nav.areaBypassGoal = realGoal
                        end
                        if retries < AREA_BYPASS.MAX_RETRIES then
                            local bypass, chosenSide = findAreaBypass(nav, feet, realGoal, at, team)
                            if bypass then
                                nav.areaBypass = bypass
                                nav.areaBypassFor = realGoal
                                nav.areaBypassGoal = realGoal
                                nav.areaBypassRetries = retries + 1
                                nav.areaBypassStartDist = flatDistance(feet, bypass)
                                nav.areaBypassTimer = AREA_BYPASS.TTL
                                nav.areaBypassSide = chosenSide
                                nav.areaReplans = 0
                                nav.areaCutAt = nil
                                nav.areaCutTimer = 0.0
                                nav.areaCutStub = false
                                nav.path = {}
                                nav.pathFrom = nil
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
                        nav.pathFrom = nil
                        nav.retryTimer = 3.0 -- (not a request every tick toward a goal past the line)
                        return false
                    end
                    return true
                end
                nav.areaReplans += 1
                NavMesh:MarkBlocked(at, AREA_BLOCK, 300)
                Stats.Add("pathsOutOfArea")
                Log.Limited("path area", string.format("%s: its path leaves the combat area at [%.1f, %.1f] %.0f m along - blocked for paths, asking again",
                    bot.name, at.x, at.z, walked + length * t))
                nav.path = {}
                nav.pathFrom = nil
                nav.retryTimer = 0
                nav.stuck = true
                return false
            end
        end
        lastInside = k
        walked += length
        if walked > AREA_RANGE then
            return false
        end
        from = to
    end
    return false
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

-- Trapped-bot registries (playerId -> Clock.now expiry): split between path-failure trapped (cleared by
-- multi-waypoint ready paths) and physical-stuck trapped (cleared only on real escape, floor change, or reset).
-- Navigator.IsTrapped returns their union to prevent BotSpawner from spawning squadmates onto pinned bots.
local pathTrappedUntil = {}
local physTrappedUntil = {}
local lastTrappedClock = nil

local function botPlayerId(bot)
    return bot and (bot.id or (bot.player and bot.player.isValid and bot.player.id)) or nil
end

local function checkTrappedClock()
    local now = Clock.now
    if lastTrappedClock ~= nil and now < lastTrappedClock then
        table.clear(pathTrappedUntil)
        table.clear(physTrappedUntil)
    end
    lastTrappedClock = now
    return now
end

local function markTrapped(bot, duration)
    local pid = botPlayerId(bot)
    if pid then
        local untilT = checkTrappedClock() + (duration or 15.0)
        if untilT > (pathTrappedUntil[pid] or 0) then
            pathTrappedUntil[pid] = untilT
        end
    end
end

local function markPhysicalTrapped(bot, duration)
    local pid = botPlayerId(bot)
    if pid then
        local untilT = checkTrappedClock() + (duration or 15.0)
        if untilT > (physTrappedUntil[pid] or 0) then
            physTrappedUntil[pid] = untilT
        end
    end
end

local function clearPathTrapped(bot)
    local pid = botPlayerId(bot)
    if pid then
        pathTrappedUntil[pid] = nil
    end
end

local function clearPhysicalTrapped(bot)
    local pid = botPlayerId(bot)
    if pid then
        physTrappedUntil[pid] = nil
    end
end

local function clearTrapped(bot)
    local pid = botPlayerId(bot)
    if pid then
        pathTrappedUntil[pid] = nil
        physTrappedUntil[pid] = nil
    end
end

local function onPhysicalTrapped(bot, trapped, duration)
    if trapped then
        markPhysicalTrapped(bot, duration)
    else
        clearPhysicalTrapped(bot)
    end
end
Steering.OnPhysicalTrapped = onPhysicalTrapped

function Navigator.IsTrapped(playerId)
    if not playerId then
        return false
    end
    local now = checkTrappedClock()
    local pt = pathTrappedUntil[playerId]
    if pt ~= nil and now < pt then
        return true
    end
    local ph = physTrappedUntil[playerId]
    return ph ~= nil and now < ph
end

local GOAL_MOVED_REPATH = 6.0
local WAYPOINT_REACH = 1.6
local FLOOR_MISMATCH_DY = 1.85 -- m vertical gap treated as a different floor (matches LocalNav / Steering)
local PATH_END_NEAR_DIST = 4.5 -- m goal distance below which end-of-path uses the longer retry cooldown
local PATH_END_NEAR_RETRY = 1.25 -- s retry cooldown when reaching end of path near the goal
local PATH_END_RETRY = 0.45 -- s retry cooldown when reaching end of a partial path farther from the goal
local DEAD_END_RETRY_BACKOFF = 3.0 -- s backoff when repeated short partial paths keep ending next to the bot
local DEAD_END_FAR_GOAL_DIST = 25.0 -- m minimum goal distance to back off repeated dead-end partials past try 2
local DEAD_END_GOAL_MATCH = 2.0 -- m max flat shift matching a static dead-end goal
local DEAD_END_MOVING_JUMP = 12.0 -- m max single-step flat shift treated as the same moving target without an id
local DEAD_END_ESCAPE_DIST = 3.0 -- m flat displacement from dead-end spot that clears backoff immediately
local DEAD_END_HEIGHT_RESETS_MAX = 2 -- max immediate moving-target vertical-change resets before backoff cooldown
local DEAD_END_HEIGHT_RESET_COOLDOWN = 3.0 -- s cooldown gating repeated moving-target vertical-change resets
local DEAD_END_SWITCH_RESETS_MAX = 2 -- max immediate moving-target id switches at one dead-end spot before holding backoff
local DEAD_END_SWITCH_WINDOW = 4.0 -- s window bounding rapid moving-target id switches from the same dead-end spot
local PATH_WAIT_MAX = 0.65 -- s max full-stop wait while a fresh NavMesh search resolves
local STRAIGHT_GOAL_MAX_DIST = 18.0 -- m distance below which clear CanGoStraight walks immediately without pausing
local REACHABLE_MAX_GOAL_DIST = 10.0 -- m max flat offset from goal for a same-floor GetClosestReachable redirect
local REACHABLE_MIN_DIST = 3.0 -- m minimum horizontal distance from feet for a closest-reachable redirect
local ESCAPE_RANDOM_RADIUS = 9.0 -- m radius for NavMesh:FindRandomReachable pocket escapes
local ESCAPE_PROBE_DISTANCES = { 8.5, 5.0 } -- m probe radii for open-corridor escape fallback
local ESCAPE_SNAP_MAX_DRIFT = 2.5 -- m max horizontal snap drift allowed on radial escape fallback probes
local STALE_REPLAN_MOVE_DIST = 6.0 -- m bot movement during search required for immediate unthrottled stale replan
local STALE_REPLAN_RETRY = 1.5 -- s backoff when a completed path is empty or snapped onto a distant floor layer
local FLOOR_LOCK = {
    WAIT = 0.35, -- s stalled horizontally over/under a different-floor waypoint before dropping the path
    STAIR_WAIT = 0.75, -- s stair floor-lock grace so steep stair-landing pass-through completes before repathing
    REPATH_COOLDOWN = 1.8, -- s minimum interval between repeated same-spot/same-goal floor-lock repaths
    ESCAPE_COOLDOWN = 2.0, -- s cooldown between repeated escape attempts past floorLockCount > 2
    GOAL_MATCH = 2.5, -- m max flat goal shift treated as the same floor-lock target (within BadGoals 3 m)
    MEMORY_TTL = 10.0, -- s memory of floor-lock count across short escapes on the same floor
    GIVEUP_COUNT = 6, -- repeated same-spot wrong-floor locks before escalating backoff and reporting failure
    GIVEUP_COOLDOWN = 3.5, -- s repath backoff once repeated same-spot wrong-floor locks reach GIVEUP_COUNT
}
local REDIRECT_FAIL_COOLDOWN = 8.0 -- s cooldown to bypass GetClosestReachable after a redirected request fails
local REDIRECT_BLOCK_MATCH_DIST = 3.0 -- m max flat shift matching a recently failed redirect goal
local STRAIGHT_CACHE_GOAL_DIST = 1.5 -- m max flat goal shift reusing the cached CanGoStraight answer
local STRAIGHT_CACHE_FEET_DIST = 2.0 -- m max flat bot movement reusing the cached CanGoStraight answer
local DRY_APPROACH_RETRY = 1.5 -- s backoff before re-probing dry-approach resume when no candidate was found
local DRY_APPROACH_FAIL_COOLDOWN = 10.0 -- s backoff after a dry-approach resumed path fails
local DRY_APPROACH_MAX_MISSES = 3 -- consecutive anchor re-probe misses before reporting the bad caller goal failed
local DRY_APPROACH_MIN_CALLER_DIST = 3.5 -- m min flat distance from callerGoal to attempt dry-approach resume
local DRY_APPROACH_MATCH_FLAT = 1.0 -- m max flat drift matching cached dry-approach caller or anchor goal
local DRY_APPROACH_MATCH_DY = 1.0 -- m max vertical drift matching cached dry-approach caller or anchor goal
local DRY_APPROACH_ARRIVE_DIST = 1.0 -- m horizontal arrival radius for a GetClosestReachable dry-approach spot
local DRY_APPROACH_HOLD_DIST = 0.5 -- m horizontal hold radius to pause RequestPath while at a dry-approach spot
local DRY_APPROACH_MAX_TRAVEL = 14.0 -- m minimum flat travel cap from dry-approach anchor before backing off
local DRY_APPROACH_TRAVEL_MARGIN = 6.0 -- m extra flat travel margin beyond accepted dry-approach destination distance
local DRY_APPROACH_ANCHOR_DIST = 1.5 -- m anchor arrival radius and minimum step progress for dry-approach probes
local DRY_APPROACH_SAME_FLOOR_DY = 2.5 -- m max vertical gap to resume directly toward a reachable callerGoal

-- Level generation incremented on Level:Loaded so per-bot level state (failedDoors, usedDoors, floorLock*, areaBypass*) resets cleanly.
local levelGen = 0
local DOOR_USED_COOLDOWN = 20.0 -- s same-goal cooldown after completing a door exit
local DOOR_USED_GOAL_CHANGE = 8.0 -- m of horizontal goal drift allowed after crossing
local DOOR_INFO_RADIUS = 0.5 -- m around the selected door for its facing
local DOOR_PLANE_EPSILON = 1e-4 -- m to exclude points on the plane
local DOOR_SAFE_REACH = 0.5 -- m, minimum clearance after a 1.5 m projection and at most 1 m of snap
local DOOR_APPROACH_RADIUS = 0.8 -- m from the doorway to steer at the far side
local RECOVER_OPT = {
    LIFT_COOLDOWN = 8.0, -- s per-spot cooldown after ClearObstaclesNear lifts >= 1 obstacle
    LIFT_EMPTY_COOLDOWN = 2.0, -- s per-spot cooldown after ClearObstaclesNear returns 0
    LIFT_RADIUS = 3.0, -- m horizontal radius grouping repeated obstacle lifts at the same spot
    LIFT_MAX_DY = 2.5, -- m vertical span grouping repeated obstacle lifts at the same spot
    REPLAN_ANCHOR_SQ = 3.0 * 3.0, -- m^2 anchor radius for physical-stuck replan backoff
    REPLAN_GOAL_SQ = 4.0 * 4.0, -- m^2 goal match radius for physical-stuck same-goal replan backoff
    OFF_MESH_3D_MIN = 1.0, -- m minimum 3D snap offset (matching navmesh-off log) for dry onMesh pull-in
    OFF_MESH_FLAT_MIN = 0.4, -- m minimum horizontal offset to step squarely onto onMesh
    OFF_MESH_WALKABLE_NY = 0.65, -- minimum hit normal.y treated as walkable slope for onMesh pull-in LOS
    CRUMB_ESCALATE_WINDOW = 25.0, -- s window after a crumb escape where repeated no-path prefers open-corridor escape
    ESCAPE_FAIL_COOLDOWN = 3.0, -- s backoff when startEscapeMove finds no valid escape spot
    ESCAPE_PROGRESS_PERIOD = 2.0, -- s fresh stuck-check window granted when starting a Navigator backtrack
    DOOR_NONE_COOLDOWN = 12.0, -- s per-spot cooldown before retrying long-stuck door exit after none in range
    DOOR_NONE_RADIUS = 2.0, -- m horizontal radius grouping repeated no-door-in-range checks
    DOOR_NONE_MAX_DY = 1.85, -- m vertical span grouping repeated no-door-in-range checks
}
local doorIgnoreScratch = {}

local function pruneUsedDoors(nav, goal)
    local used = nav.usedDoors
    local now = Clock.now
    for id, rec in pairs(used) do
        if now >= rec.untilTime or flatDistance(goal, rec.goal) > DOOR_USED_GOAL_CHANGE then
            used[id] = nil
        end
    end
    if not next(used) then
        nav.usedDoors = nil
    end
end

local function clearDoorIgnoreSet()
    for id in pairs(doorIgnoreScratch) do
        doorIgnoreScratch[id] = nil
    end
end

-- FindExit reads the combined deadlines synchronously. Keep each bot's two cooldowns independent.
local function doorIgnoreSet(nav)
    local failed = nav.failedDoors
    if failed then
        for id, untilTime in pairs(failed) do
            if Clock.now >= untilTime then
                failed[id] = nil
            end
        end
    end
    if not nav.usedDoors then
        return failed
    end
    clearDoorIgnoreSet()
    for id, rec in pairs(nav.usedDoors) do
        doorIgnoreScratch[id] = rec.untilTime
    end
    if failed then
        for id, untilTime in pairs(failed) do
            doorIgnoreScratch[id] = math.max(doorIgnoreScratch[id] or 0, untilTime)
        end
    end
    return doorIgnoreScratch
end

-- Per-bot navigation state.
local function newState()
    return {
        request = 0,
        requestFrom = nil,
        pathFrom = nil,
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
        doorExit = nil, -- active approach and crossing of a door selected by Doors.FindExit
        doorExitCheck = 0.0, -- next off-navmesh check while there is no path
        doorExitWanted = false, -- long-stuck just now (Steering): look for a door within 6 m, with a path too
        levelGen = levelGen,
    }
end

local function clearLevelState(nav)
    nav.doorExit = nil
    nav.doorExitCheck = 0.0
    nav.doorExitNonePos = nil
    nav.doorExitNoneAt = -1e9
    nav.lastLiftPos = nil
    nav.lastLiftAt = -1e9
    nav.lastEmptyLiftPos = nil
    nav.lastEmptyLiftAt = -1e9
    nav.lastLiftPendingCheck = false
    nav.localBadGoalAt = nil
    nav.localBadGoalX = nil
    nav.localBadGoalY = nil
    nav.localBadGoalZ = nil
    nav.localBadGoalGoalX = nil
    nav.localBadGoalGoalY = nil
    nav.localBadGoalGoalZ = nil
    nav.lastEscapeCrumb = nil
    nav.lastEscapeAt = -1e9
    nav.crumbEscapeDone = false
    nav.failedDoors = nil
    nav.usedDoors = nil
    nav.routeBans = nil
    nav.floorLockTimer = 0
    nav.floorLockCount = 0
    nav.floorLockAnchor = nil
    nav.floorLockAt = nil
    nav.floorLockGoal = nil
    nav.floorLockMoving = nil
    nav.floorLockOwner = nil
    nav.floorLockTarget = nil
    nav.floorLockIsProbe = nil
    nav.floorLockRetryAt = nil
    nav.floorLockEscapeAt = nil
    nav.floorLockEscaped = false
    nav.floorLockPrevAnchor = nil
    nav.floorLockPocketEscapes = 0
    nav.floorLockSpotHops = 0
    nav.requestGoal = nil
    nav.requestLogicalGoal = nil
    nav.requestRedirected = false
    nav.requestCallerGoal = nil
    nav.requestId = 0
    nav.requestIsProbe = false
    nav.requestOwner = nil
    nav.requestOwnerKey = nil
    nav.requestTarget = nil
    nav.requestTrackX = nil
    nav.requestTrackZ = nil
    nav.requestTrackJumped = false
    nav.requestMoving = false
    nav.requestFrom = nil
    nav.stairPrevX = nil
    nav.stairPrevY = nil
    nav.stairPrevZ = nil
    nav.stairWpX = nil
    nav.stairWpY = nil
    nav.stairWpZ = nil
    nav.deadEndHeightResets = 0
    nav.deadEndHeightResetAt = nil
    nav.deadEndKeepWait = false
    nav.deadEndSwitchCount = 0
    nav.deadEndSwitchAt = nil
    nav.deadEndSwitchFrom = nil
    nav.deadEndSwitchOwner = nil
    nav.deadEndPrevTarget = nil
    nav.deadEndGoal = nil
    nav.deadEndGoalX = nil
    nav.deadEndGoalY = nil
    nav.deadEndGoalZ = nil
    nav.deadEndFrom = nil
    nav.deadEnds = 0
    nav.deadEndMoving = false
    nav.deadEndOwner = nil
    nav.deadEndTarget = nil
    nav.areaReplans = 0
    nav.areaGoal = nil
    nav.probeGoal = nil
    nav.probeCrossing = false
    nav.lastResultGoal = nil
    nav.lastResultState = nil
    nav.lastResultEnd = nil
    nav.lastResultFloorLock = false
    nav.unreachable = nil
    nav.unreachableOrig = nil
    nav.unreachableMoving = nil
    nav.unreachableFromX = nil
    nav.unreachableFromY = nil
    nav.unreachableFromZ = nil
    nav.pathGoal = nil
    nav.pathFrom = nil
    nav.pathCallerGoal = nil
    nav.pathRedirected = false
    nav.pathMoving = false
    nav.pathIsProbe = false
    nav.pathOwner = nil
    nav.goalIsProbe = false
    nav.goalOwner = nil
    nav.steering = false
    nav.failedRedirectGoal = nil
    nav.failedRedirectUntil = nil
    nav.straightClearReq = nil
    nav.straightClearGoal = nil
    nav.straightClearFrom = nil
    nav.straightClearOk = false
    nav.dryApproachGoal = nil
    nav.dryApproachFrom = nil
    nav.dryApproachAnchor = nil
    nav.dryApproachDest = nil
    nav.dryApproachBadVer = nil
    nav.dryApproachCheckAt = nil
    nav.dryApproachActive = false
    nav.dryApproachMisses = 0
    nav.dryApproachReported = false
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
    table.clear(pathTrappedUntil)
    table.clear(physTrappedUntil)
    lastTrappedClock = nil
    clearDoorIgnoreSet()
    levelGen += 1
    LocalNav.Reset()
end

-- True only when NavMesh:IsReachable confirms both endpoints are on the navmesh and disconnected.
function Navigator.IsConfirmedUnreachable(from, to)
    if not NavMesh or NavMesh.IsReachable == nil then
        return false
    end
    local ok, onMesh = NavMesh:IsReachable(from, to)
    return onMesh == true and ok == false
end

function Navigator.Reset(bot)
    clearTrapped(bot)
    clearDoorIgnoreSet()
    if bot and bot.steer and bot.steer.water and Water.CancelCrossing then
        Water.CancelCrossing(bot.steer.water, true)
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
    -- The request, path, goal, route, retry backoff and door exit go; the lane and bad goals stay with the bot.
    nav.request, nav.requestFrom = 0, nil
    nav.path, nav.index, nav.pathFrom = {}, 1, nil
    nav.goal = nil
    nav.liveGoal = nil
    nav.steering = false
    nav.deadEndGoal = nil
    nav.stuck = false
    nav.failed = 0
    nav.requestCooldown = 0.0
    nav.retryTimer = 0.0
    nav.waitTimer = 0.0
    nav.doorExitWanted = false
    nav.route, nav.routeWant = nil, nil
    clearLevelState(nav)
end

local function clearSteerDetour(st)
    st.detourTimer = 0
    st.detourDirX = nil
    st.detourDirZ = nil
    st.detourMinTimer = 0
    st.detourFromStuck = false
    st.detourOnStairs = false
    st.recoveryDetourActive = false
end

local function escapeLineClear(from, to)
    if RaycastManager and RaycastManager.RaycastHits then
        local hit = RaycastManager:RaycastHits(OBSTACLE_FLAGS, from, to, 0.98)
        return hit == false or hit == nil or (type(hit) == "number" and hit >= RECOVER_OPT.OFF_MESH_WALKABLE_NY)
    end
    if RaycastManager and RaycastManager.Raycast then
        return RaycastManager:Raycast(from, to, OBSTACLE_FLAGS, 0.98) == nil
    end
    return true
end

local function armNavigatorBacktrack(bot, st, feet, dest, duration, isCrumb)
    st.backtrackTo = dest
    st.backtrackFrom = feet
    st.backtrackIsCrumb = isCrumb == true
    st.backtrackTimer = duration
    st.backtrackWater = false
    st.progressMark = feet
    st.progressTimer = RECOVER_OPT.ESCAPE_PROGRESS_PERIOD
    clearSteerDetour(st)
    local phys = st.phys
    if phys then
        phys.backtrackExecTicks = 0
        local dx, dz = dest.x - feet.x, dest.z - feet.z
        local len = math.sqrt(dx * dx + dz * dz)
        if len > 1e-3 then
            phys.backtrackDirX, phys.backtrackDirZ = dx / len, dz / len
        else
            phys.backtrackDirX, phys.backtrackDirZ = 0.0, 0.0
        end
    end
    if bot and bot.nav then
        if isCrumb then
            bot.nav.crumbEscapeDone = true
            bot.nav.lastEscapeCrumb = dest
        else
            bot.nav.lastEscapeCrumb = nil
        end
        bot.nav.lastEscapeAt = Clock.now
    end
end

local function pickEscapeCrumb(st, feet)
    if Steering.PickEscapeCrumb then
        return Steering.PickEscapeCrumb(st, feet, 4.0, 16.0, 2.5, true, 2.0, 2.0, false)
    end
    local crumbs = st and st.crumbs
    if not crumbs or #crumbs < 2 then
        return nil
    end
    local best = nil
    for ci = #crumbs, 1, -1 do
        local c = crumbs[ci]
        local cd = flatDistance(feet, c)
        if cd >= 4.0 and cd <= 16.0 and math.abs(c.y - feet.y) <= 2.5 then
            return c
        elseif not best and cd >= 2.0 and cd < 4.0 and math.abs(c.y - feet.y) <= 2.0 then
            best = c
        end
    end
    return best
end

-- Pulls a bot out of a NavMesh dead-end pocket / disconnected island along its own walked breadcrumbs, or — when no
-- breadcrumb sits outside the pocket (or after a recent crumb retreat failed to yield a path) — probes reachable open
-- corridors via FindRandomReachable and radial rays. Falls back to older unfailed breadcrumbs if open probes fail.
local function startEscapeMove(bot, feet, preferOpenFirst)
    local st = bot and bot.steer
    if not st or st.backtrackTimer > 0 then
        return false
    end
    if not preferOpenFirst then
        local bestCrumb = pickEscapeCrumb(st, feet)
        if bestCrumb then
            armNavigatorBacktrack(bot, st, feet, bestCrumb, 3.5, true)
            return true, "crumb"
        end
    end
    -- No usable breadcrumb outside the pocket (or escalating past a prior crumb retreat): prefer
    -- NavMesh:FindRandomReachable for a guaranteed reachable escape before radial probing, excluding
    -- directions that recently failed at this anchor before scoring or early-out.
    local chestFrom = vector.create(feet.x, feet.y + 1.2, feet.z)
    if NavMesh and NavMesh.FindRandomReachable then
        local team = bot and bot.player and bot.player.teamId
        local reachBest, reachDist = nil, 0.0
        local reachFallback, reachFallbackDist = nil, 0.0
        for _ = 1, 4 do
            local cand = NavMesh:FindRandomReachable(feet, ESCAPE_RANDOM_RADIUS, feet)
            if cand and math.abs(cand.y - feet.y) <= 1.8 and not Water.IsDeep(cand)
                and not (team and Game and Game.IsOutsideCombatArea and Game:IsOutsideCombatArea(cand, team)) then
                local hardFailed, softDemoted = false, false
                if Steering.IsEscapeDirFailed then
                    hardFailed, softDemoted = Steering.IsEscapeDirFailed(st, feet, cand)
                end
                if not hardFailed then
                    local sd = flatDistance(cand, feet)
                    if sd >= 3.5 and escapeLineClear(chestFrom, vector.create(cand.x, cand.y + 1.2, cand.z)) then
                        if not softDemoted then
                            if sd > reachDist then
                                reachBest, reachDist = cand, sd
                                if sd >= 6.5 then
                                    break
                                end
                            end
                        elseif sd > reachFallbackDist then
                            reachFallback, reachFallbackDist = cand, sd
                        end
                    end
                end
            end
        end
        local chosenReach = reachBest or reachFallback
        if chosenReach then
            markTrapped(bot, 15.0)
            armNavigatorBacktrack(bot, st, feet, chosenReach, 4.5, false)
            Stats.Add("navEscapeReachableBacktracks")
            return true, "reachable"
        end
    end
    local team = bot and bot.player and bot.player.teamId
    local startAng = math.random() * 6.2831853
    local bestSpot, bestDist = nil, 0.0
    local fallbackSpot, fallbackDist = nil, 0.0
    for i = 0, 5 do
        local ang = startAng + 1.0471976 * i
        local ux, uz = math.cos(ang), math.sin(ang)
        for di = 1, #ESCAPE_PROBE_DISTANCES do
            local dist = ESCAPE_PROBE_DISTANCES[di]
            local tx, tz = feet.x + ux * dist, feet.z + uz * dist
            if escapeLineClear(chestFrom, vector.create(tx, feet.y + 1.2, tz)) then
                local snap = NavMesh:Snap(vector.create(tx, feet.y + 0.5, tz))
                if snap and math.abs(snap.y - feet.y) <= 1.8 and not Water.IsDeep(snap)
                    and math.sqrt((snap.x - tx) ^ 2 + (snap.z - tz) ^ 2) <= ESCAPE_SNAP_MAX_DRIFT
                    and not (team and Game and Game.IsOutsideCombatArea and Game:IsOutsideCombatArea(snap, team)) then
                    local hardFailed, softDemoted = false, false
                    if Steering.IsEscapeDirFailed then
                        hardFailed, softDemoted = Steering.IsEscapeDirFailed(st, feet, snap)
                    end
                    if not hardFailed then
                        local sd = flatDistance(snap, feet)
                        if sd >= 3.5 then
                            if not softDemoted then
                                if sd > bestDist then
                                    bestSpot, bestDist = snap, sd
                                end
                            elseif sd > fallbackDist then
                                fallbackSpot, fallbackDist = snap, sd
                            end
                        end
                    end
                    break
                end
            end
        end
        if bestDist >= 7.5 then
            break
        end
    end
    local chosenProbe = bestSpot or fallbackSpot
    if chosenProbe then
        markTrapped(bot, 15.0)
        armNavigatorBacktrack(bot, st, feet, chosenProbe, 3.5, false)
        Stats.Add("navEscapeProbeBacktracks")
        return true, "probe"
    end
    if preferOpenFirst then
        -- Open probes found no exit (e.g. narrow alley): fall back to any older unfailed breadcrumb.
        local olderCrumb = pickEscapeCrumb(st, feet)
        if olderCrumb then
            armNavigatorBacktrack(bot, st, feet, olderCrumb, 3.5, true)
            return true, "crumb"
        end
    end
    return false
end

local function squadPathOwnerKind(bot, taskOwner)
    if taskOwner == nil then
        return nil, nil
    end
    if bot then
        if bot.revive ~= nil and taskOwner == bot.revive then
            return "revive", nil
        end
        if bot.objective ~= nil then
            local flag = bot.objective.flag
            if flag ~= nil then
                if taskOwner == flag then
                    return "conquest", flag.key
                end
                if flag.supportOwner ~= nil and taskOwner == flag.supportOwner then
                    return "support", flag.supportFor or flag.key
                end
            end
        end
        if bot.combat ~= nil and taskOwner == bot.combat then
            return "combat", nil
        end
        if bot.order ~= nil and taskOwner == bot.order then
            return "order", nil
        end
    end
    return type(taskOwner) == "string" and taskOwner or "other", nil
end

local function deadEndTargetKey(bot, taskOwner, moving)
    if not moving or not bot then
        return nil
    end
    if bot.combat ~= nil and (taskOwner == "hunt" or taskOwner == bot.combat) then
        return bot.combat.targetId
    end
    if bot.supplies ~= nil and taskOwner == "supplies" then
        return bot.supplies.seekTargetId
    end
    local escort = bot.objective and bot.objective.escort
    if escort ~= nil and taskOwner == "squadLeadEscort" then
        return escort.leader
    end
    return nil
end

local function sameDeadEndTarget(nav, goal, moving, owner, targetKey)
    if not nav.deadEndGoal or not goal then
        return false, false
    end
    local isMoving = moving == true
    if (nav.deadEndMoving == true) ~= isMoving then
        return false, false
    end
    if nav.deadEndOwner ~= owner then
        return false, false
    end
    local gx = nav.deadEndGoalX or nav.deadEndGoal.x
    local gy = nav.deadEndGoalY or nav.deadEndGoal.y
    local gz = nav.deadEndGoalZ or nav.deadEndGoal.z
    local dx = gx - goal.x
    local dz = gz - goal.z
    local flatDist = math.sqrt(dx * dx + dz * dz)
    if isMoving then
        if (nav.deadEndTarget ~= nil or targetKey ~= nil) and nav.deadEndTarget ~= targetKey then
            return false, false
        end
        if flatDist > DEAD_END_MOVING_JUMP then
            return false, false
        end
        if math.abs(gy - goal.y) > FLOOR_MISMATCH_DY then
            return false, true
        end
        return true, false
    end
    if math.abs(gy - goal.y) > FLOOR_MISMATCH_DY then
        return false, false
    end
    return flatDist <= DEAD_END_GOAL_MATCH, false
end

local function clearDeadEndState(nav, resetBackoff, keepWait, keepSwitch, keepHeight)
    nav.deadEndGoal = nil
    nav.deadEndGoalX = nil
    nav.deadEndGoalY = nil
    nav.deadEndGoalZ = nil
    nav.deadEndFrom = nil
    nav.deadEnds = 0
    nav.deadEndMoving = false
    nav.deadEndOwner = nil
    nav.deadEndTarget = nil
    if not keepWait and not keepHeight then
        nav.deadEndHeightResets = 0
        nav.deadEndHeightResetAt = nil
    end
    if not keepWait then
        nav.deadEndKeepWait = false
    end
    if not keepSwitch then
        nav.deadEndSwitchCount = 0
        nav.deadEndSwitchAt = nil
        nav.deadEndSwitchFrom = nil
        nav.deadEndSwitchOwner = nil
        nav.deadEndPrevTarget = nil
    end
    if resetBackoff then
        if not keepWait then
            nav.waitTimer = 0.0
        end
        if #nav.path == 0 then
            nav.failed = 0
            nav.requestCooldown = 0.0
            nav.retryTimer = 0.0
        end
    end
end

local function updateDeadEndState(nav, feet, goal, moving, taskOwner, targetKey)
    if not nav.deadEndGoal then
        return
    end
    local sameDeadEnd, movingHeightOnly = sameDeadEndTarget(nav, goal, moving, taskOwner, targetKey)
    local deadEndMovedAway = nav.deadEndFrom ~= nil
        and (flatDistance(nav.deadEndFrom, feet) > DEAD_END_ESCAPE_DIST
            or math.abs(nav.deadEndFrom.y - feet.y) > FLOOR_MISMATCH_DY)
    if deadEndMovedAway then
        clearDeadEndState(nav, true, false, false, false)
    elseif not sameDeadEnd and not movingHeightOnly then
        local targetSwitched = moving == true and nav.deadEndMoving == true
            and nav.deadEndOwner == taskOwner
            and (nav.deadEndTarget ~= targetKey
                or (nav.deadEndTarget == nil and targetKey == nil))
        if targetSwitched then
            local now = Clock.now
            local sameSwitchSpot = nav.deadEndSwitchFrom ~= nil
                and nav.deadEndSwitchOwner == taskOwner
                and nav.deadEndSwitchAt ~= nil and now < nav.deadEndSwitchAt
                and flatDistance(nav.deadEndSwitchFrom, feet) <= DEAD_END_ESCAPE_DIST
                and math.abs(nav.deadEndSwitchFrom.y - feet.y) <= FLOOR_MISMATCH_DY
            if not sameSwitchSpot then
                nav.deadEndSwitchCount = 0
                nav.deadEndPrevTarget = nil
            end
            local returningToPrior = sameSwitchSpot and targetKey ~= nil and nav.deadEndPrevTarget == targetKey
            local switchCount = nav.deadEndSwitchCount or 0
            if returningToPrior or switchCount >= DEAD_END_SWITCH_RESETS_MAX then
                -- Rapid moving-target id or coordinate oscillation at the same dead-end spot: keep backoff and bounded waitTimer.
                nav.deadEndPrevTarget = nav.deadEndTarget
                nav.deadEndSwitchCount = math.max(switchCount + 1, DEAD_END_SWITCH_RESETS_MAX)
                nav.deadEndGoal = goal
                nav.deadEndGoalX = goal.x
                nav.deadEndGoalY = goal.y
                nav.deadEndGoalZ = goal.z
                nav.deadEndTarget = targetKey
                nav.deadEndSwitchAt = now + DEAD_END_SWITCH_WINDOW
                nav.deadEndKeepWait = true
            else
                local keepWait = switchCount > 0
                local keepHeight = nav.deadEndHeightResetAt ~= nil and now < nav.deadEndHeightResetAt
                nav.deadEndSwitchCount = switchCount + 1
                nav.deadEndSwitchAt = now + DEAD_END_SWITCH_WINDOW
                nav.deadEndSwitchFrom = nav.deadEndFrom or feet
                nav.deadEndSwitchOwner = taskOwner
                nav.deadEndPrevTarget = nav.deadEndTarget
                if keepWait then
                    nav.deadEndKeepWait = true
                end
                clearDeadEndState(nav, true, keepWait, true, keepHeight)
            end
        else
            clearDeadEndState(nav, true, false, false, false)
        end
    elseif movingHeightOnly then
        local now = Clock.now
        if nav.deadEndHeightResetAt ~= nil and now >= nav.deadEndHeightResetAt then
            nav.deadEndHeightResets = 0
            nav.deadEndHeightResetAt = nil
        end
        local resets = nav.deadEndHeightResets or 0
        if resets < DEAD_END_HEIGHT_RESETS_MAX then
            -- Allow immediate floor-change re-requests while preserving nav.waitTimer and switch history so
            -- vertical-change + target-switch alternation cannot wipe out either guard.
            nav.deadEndHeightResets = resets + 1
            nav.deadEndHeightResetAt = now + DEAD_END_HEIGHT_RESET_COOLDOWN
            nav.deadEndKeepWait = true
            clearDeadEndState(nav, true, true, true, true)
        else
            nav.deadEndGoalX = goal.x
            nav.deadEndGoalY = goal.y
            nav.deadEndGoalZ = goal.z
        end
    elseif moving then
        nav.deadEndGoalX = goal.x
        nav.deadEndGoalZ = goal.z
    end
end

local function trackMovingRequest(nav, goal, moving, taskOwner, targetKey)
    if nav.request == 0 or not nav.requestMoving or nav.requestTrackJumped then
        return
    end
    if not moving or nav.requestOwner ~= taskOwner or nav.requestTarget ~= targetKey then
        nav.requestTrackJumped = true
        return
    end
    local reqGoal = nav.requestGoal
    if reqGoal and math.abs(reqGoal.y - goal.y) > FLOOR_MISMATCH_DY then
        nav.requestTrackJumped = true
        return
    end
    local tx = nav.requestTrackX or (reqGoal and reqGoal.x)
    local tz = nav.requestTrackZ or (reqGoal and reqGoal.z)
    if tx and tz then
        local dx = tx - goal.x
        local dz = tz - goal.z
        if dx * dx + dz * dz > DEAD_END_MOVING_JUMP * DEAD_END_MOVING_JUMP then
            nav.requestTrackJumped = true
            return
        end
    end
    nav.requestTrackX = goal.x
    nav.requestTrackZ = goal.z
end

-- Rate-limited obstacle lift near `feet` on path failure: 8.0 s after lifting >= 1 obstacle, 2.0 s after an
-- empty scan. Runs before BadGoals.OnPathResult so a live obstacle lift never poisons shared BadGoals.
local function tryLiftObstaclesOnFail(bot, nav, feet)
    local now = Clock.now
    local recentLift = nav.lastLiftPos ~= nil
        and now >= (nav.lastLiftAt or -1e9)
        and now - (nav.lastLiftAt or -1e9) < RECOVER_OPT.LIFT_COOLDOWN
        and flatDistance(feet, nav.lastLiftPos) < RECOVER_OPT.LIFT_RADIUS
        and math.abs(feet.y - nav.lastLiftPos.y) <= RECOVER_OPT.LIFT_MAX_DY
    local recentEmptyLift = nav.lastEmptyLiftPos ~= nil
        and now >= (nav.lastEmptyLiftAt or -1e9)
        and now - (nav.lastEmptyLiftAt or -1e9) < RECOVER_OPT.LIFT_EMPTY_COOLDOWN
        and flatDistance(feet, nav.lastEmptyLiftPos) < RECOVER_OPT.LIFT_RADIUS
        and math.abs(feet.y - nav.lastEmptyLiftPos.y) <= RECOVER_OPT.LIFT_MAX_DY
    if recentLift or recentEmptyLift then
        return false
    end
    local lifted = NavMesh:ClearObstaclesNear(feet, 4.0)
    if lifted > 0 then
        Stats.Add("obstaclesLifted")
        Log.Limited("lifted", string.format("%s: no path from [%.1f, %.1f, %.1f] - lifting %d blocked obstacle cell(s) near it",
            bot.name, feet.x, feet.y, feet.z, lifted))
        nav.lastLiftPos = feet
        nav.lastLiftAt = now
        nav.lastLiftPendingCheck = true
        return true
    end
    nav.lastEmptyLiftPos = feet
    nav.lastEmptyLiftAt = now
    nav.lastLiftPendingCheck = false
    return false
end

-- A finished search: resume at the segment nearest the bot (it moved during the search), measured to the line, not the
-- points (paths only have corner points). 12 m+ from all of it: stale, request again.
local function takeFinished(bot, nav, feet, goal, state, waypoints, finishedOwner, finishedOwnerKey, finishedMoving, finishedTarget, trackX, trackZ, wasRedirected, liftedNow)
    nav.request = 0
    local cutStub = false
    local internalReplan = false
    if state == "ready" or state == "partial" then
        local deadEnd = false
        local repeatDeadEnd = false
        if state == "partial" and #waypoints > 0 then
            local finish = waypoints[#waypoints]
            if flatDistance(finish, feet) < 3.0 and flatDistance(goal, feet) > 12.0 and flatDistance(finish, goal) > 10.0 then
                deadEnd = true
            end
            -- Two escape tries (an escape on the second) per goal. Past try 2 on a near off-mesh goal (<= 25 m, e.g.
            -- a roof or islet) fall through to normal path acceptance; on a far goal (> 25 m) stop re-triggering
            -- escapes so the bot does not backtrack forever, while keeping nav.failed >= 2, renewing trapped status,
            -- rejecting useless < WAYPOINT_REACH 1-wp stubs, and backing off RequestPath to DEAD_END_RETRY_BACKOFF.
            if deadEnd then
                local deadX = (finishedMoving and trackX) or goal.x
                local deadZ = (finishedMoving and trackZ) or goal.z
                local sameDead = false
                local sameOscDead = false
                if nav.deadEndGoal then
                    local savedX, savedZ = nav.deadEndGoalX, nav.deadEndGoalZ
                    if finishedMoving and trackX and trackZ then
                        local mx = (savedX or nav.deadEndGoal.x) - deadX
                        local mz = (savedZ or nav.deadEndGoal.z) - deadZ
                        sameDead = (nav.deadEndMoving == true)
                            and nav.deadEndOwner == finishedOwner
                            and ((nav.deadEndTarget == nil and finishedTarget == nil) or nav.deadEndTarget == finishedTarget)
                            and math.abs((nav.deadEndGoalY or nav.deadEndGoal.y) - goal.y) <= FLOOR_MISMATCH_DY
                            and (mx * mx + mz * mz) <= DEAD_END_MOVING_JUMP * DEAD_END_MOVING_JUMP
                    else
                        sameDead = sameDeadEndTarget(nav, goal, finishedMoving, finishedOwner, finishedTarget)
                    end
                    if not sameDead and finishedMoving and nav.deadEndMoving == true
                        and nav.deadEndOwner == finishedOwner
                        and nav.deadEndSwitchOwner == finishedOwner
                        and (nav.deadEndSwitchCount or 0) >= DEAD_END_SWITCH_RESETS_MAX
                        and nav.deadEndSwitchAt ~= nil and Clock.now < nav.deadEndSwitchAt
                        and nav.deadEndSwitchFrom ~= nil
                        and flatDistance(nav.deadEndSwitchFrom, feet) <= DEAD_END_ESCAPE_DIST
                        and math.abs(nav.deadEndSwitchFrom.y - feet.y) <= FLOOR_MISMATCH_DY then
                        sameDead = true
                        sameOscDead = true
                    end
                end
                if sameDead then
                    nav.deadEnds = (nav.deadEnds or 0) + 1
                    if finishedMoving and not sameOscDead then
                        nav.deadEndGoalX = deadX
                        nav.deadEndGoalY = goal.y
                        nav.deadEndGoalZ = deadZ
                    end
                else
                    nav.deadEndGoal = goal
                    nav.deadEndGoalX = deadX
                    nav.deadEndGoalY = goal.y
                    nav.deadEndGoalZ = deadZ
                    nav.deadEnds = 1
                    nav.deadEndMoving = finishedMoving == true
                    nav.deadEndOwner = finishedOwner
                    nav.deadEndTarget = finishedTarget
                end
                nav.deadEndFrom = feet
                if nav.deadEnds > 2 then
                    deadEnd = false
                    repeatDeadEnd = flatDistance(goal, feet) > DEAD_END_FAR_GOAL_DIST
                end
            end
        end
        if deadEnd then
            -- NavMesh returned a 1-wp / micro partial path ending right next to the bot while the goal is still far
            -- away (e.g. wedged in a dead-end pocket or disconnected island): do NOT clear nav.failed or spam 30 Hz
            -- re-requests while walking straight into the wall.
            nav.path = {}
            nav.pathFrom = nil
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
        elseif repeatDeadEnd and #waypoints == 1 and flatDistance(waypoints[1], feet) < WAYPOINT_REACH then
            nav.path = {}
            nav.pathFrom = nil
            nav.failed = math.max(nav.failed, 2)
            nav.retryTimer = math.max(nav.retryTimer, DEAD_END_RETRY_BACKOFF)
            nav.requestCooldown = math.max(nav.requestCooldown, DEAD_END_RETRY_BACKOFF)
            Stats.Add("pathsPartial")
            if not (bot.steer.water and (bot.steer.water.crossing or bot.steer.water.swimming)) then
                markTrapped(bot, 15.0)
            end
        else
            if repeatDeadEnd then
                nav.failed = math.max(nav.failed, 2)
                nav.retryTimer = math.max(nav.retryTimer, DEAD_END_RETRY_BACKOFF)
                nav.requestCooldown = math.max(nav.requestCooldown, DEAD_END_RETRY_BACKOFF)
                if not (bot.steer.water and (bot.steer.water.crossing or bot.steer.water.swimming)) then
                    markTrapped(bot, 15.0)
                end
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
                nav.lastLiftPendingCheck = false
                if not repeatDeadEnd then
                    nav.failed = 0
                    if state == "ready" or #waypoints >= 2 then
                        nav.crumbEscapeDone = false
                        nav.lastEscapeCrumb = nil
                    end
                    if #waypoints >= 2 then
                        clearPathTrapped(bot)
                    end
                end
                nav.path = waypoints
                nav.index = nearest
                nav.pathFrom = nav.requestFrom
                nav.shortcutLastIdx = nil
                if not repeatDeadEnd and (state == "ready" or flatDistance(waypoints[#waypoints], feet) >= 3.0) then
                    clearDeadEndState(nav, false)
                end
                if state == "ready" and bot.steer and (bot.steer.detourTimer or 0) > 0 and not bot.steer.detourFromStuck then
                    -- Fresh path arrived: drop proactive detour so the bot commits immediately to the new route.
                    clearSteerDetour(bot.steer)
                end
                Stats.Add(state == "ready" and "pathsReady" or "pathsPartial")
                if Config.PathWallMarks then
                    checkPath(bot, nav, feet)
                    if #nav.path == 0 then
                        internalReplan = true
                    end
                end
                if #nav.path > 0 then
                    local start = Perf.Start()
                    local areaResult = checkArea(bot, nav, feet)
                    cutStub = areaResult == true
                    if #nav.path == 0 and areaResult ~= false then
                        internalReplan = true
                    end
                    Perf.Stop("pathAreaCheck", start)
                end
                if #nav.path > 0 then
                    considerWindow(bot, nav, feet)
                end
                if #nav.path >= 3 and state == "ready" and not nav.requestMoving and not cutStub
                    and not wasRedirected and not nav.areaBypass then
                    local ownerKind, ownerKey = squadPathOwnerKind(bot, finishedOwner)
                    if ownerKind == "conquest" or ownerKind == "support" then
                        ownerKey = finishedOwnerKey
                    end
                    if ownerKind ~= "revive" then
                        LocalNav.PublishSquadPath(bot, goal, nav.path, ownerKind, ownerKey)
                    end
                end
            else
                nav.path = {}
                nav.pathFrom = nil
                if not nav.requestFrom or flatDistance(feet, nav.requestFrom) < STALE_REPLAN_MOVE_DIST then
                    nav.failed += 1
                    nav.retryTimer = math.max(nav.retryTimer, STALE_REPLAN_RETRY)
                    nav.requestCooldown = math.max(nav.requestCooldown, STALE_REPLAN_RETRY)
                    nav.waitTimer = math.max(nav.waitTimer, PATH_WAIT_MAX)
                    nav.deadEndKeepWait = true
                else
                    nav.stuck = true
                    internalReplan = true
                end
                Stats.Add("pathsStale")
            end
        end
    else
        nav.path = {}
        nav.pathFrom = nil
        nav.stuck = false
        nav.retryTimer = 3.0
        nav.failed += 1
        Stats.Add("pathsFailed")
        local onMesh = NavMesh:Snap(feet)
        Log.Limited("path failed", string.format("%s: no path from [%.1f, %.1f, %.1f] (%s) to [%.1f, %.1f, %.1f] %.0f m away", bot.name,
            feet.x, feet.y, feet.z, onMesh and string.format("navmesh %.1f m off", math.sqrt((onMesh.x - feet.x) ^ 2 + (onMesh.z - feet.z) ^ 2 + (onMesh.y - feet.y) ^ 2))
                or "off the navmesh", goal.x, goal.y, goal.z, flatDistance(goal, feet)))
        -- No path at all: obstacles blocked by repeated long stucks next to the bot were lifted above before BadGoals.
        local fastRetryAfterLift = liftedNow == true
        if fastRetryAfterLift then
            nav.retryTimer = 0
        end
        if not fastRetryAfterLift and onMesh and not Water.IsDeep(onMesh) and (nav.meshRecoverCooldown or 0) <= 0
            and not (bot.steer.water and (bot.steer.water.swimming or bot.steer.water.crossing))
            and not Water.InWater(feet.x, feet.y, feet.z) then
            if nav.failed >= 2 then
                markTrapped(bot, 15.0)
            end
            local offD = flatDistance(onMesh, feet)
            local offDy = math.abs(onMesh.y - feet.y)
            local off3D = math.sqrt(offD * offD + offDy * offDy)
            local meshDest = nil
            if (offD >= 1.0 or (off3D >= RECOVER_OPT.OFF_MESH_3D_MIN and offD >= RECOVER_OPT.OFF_MESH_FLAT_MIN))
                and offD <= 8.0 and offDy < 2.6 then
                local ux, uz = (onMesh.x - feet.x) / offD, (onMesh.z - feet.z) / offD
                local deep = NavMesh:Snap(vector.create(onMesh.x + ux * 1.2, onMesh.y + 0.5, onMesh.z + uz * 1.2))
                local cand = (deep and not Water.IsDeep(deep) and math.abs(deep.y - onMesh.y) < 1.5) and deep or onMesh
                local dirHardFailed = Steering.IsEscapeDirFailed and Steering.IsEscapeDirFailed(bot.steer, feet, cand) or false
                if not dirHardFailed and flatDistance(cand, feet) >= 1.0
                    and escapeLineClear(vector.create(feet.x, feet.y + 1.2, feet.z), vector.create(cand.x, cand.y + 1.2, cand.z)) then
                    meshDest = cand
                end
            end
            if meshDest and bot.steer.backtrackTimer <= 0 then
                -- Off-mesh on a canal embankment or rubble pocket: step squarely inside the nearest visible dry navmesh.
                armNavigatorBacktrack(bot, bot.steer, feet, meshDest, 2.5, false)
                nav.meshRecoverCooldown = 5.0
            elseif bot.steer.backtrackTimer <= 0 and nav.failed >= 2 then
                local repeatAfterCrumb = nav.crumbEscapeDone == true
                    and Clock.now - (nav.lastEscapeAt or -1e9) < RECOVER_OPT.CRUMB_ESCALATE_WINDOW
                if repeatAfterCrumb and Steering.MarkCrumbFailed and nav.lastEscapeCrumb then
                    Steering.MarkCrumbFailed(bot.steer, nav.lastEscapeCrumb)
                    nav.lastEscapeCrumb = nil
                end
                local escaped, escKind = startEscapeMove(bot, feet, repeatAfterCrumb)
                if escaped then
                    -- On a disconnected NavMesh island or dead-end pocket: pull back out along breadcrumbs or open corridor.
                    -- Keep a short cooldown after a crumb retreat so a post-backtrack no-path in open ground can
                    -- immediately escalate to a lateral reachable escape instead of walking back into the pocket.
                    Stats.Add("navNoPathBacktracks")
                    nav.meshRecoverCooldown = escKind == "crumb" and 1.0 or 5.0
                else
                    nav.meshRecoverCooldown = RECOVER_OPT.ESCAPE_FAIL_COOLDOWN
                end
            end
        end
    end
    Log.Limited("path", string.format("%s: path %s, %d waypoint(s) toward [%.1f, %.1f, %.1f]", bot.name,
        state == "failed" and "FAILED" or state, #nav.path, goal.x, goal.y, goal.z))
    return cutStub, internalReplan
end

-- This bot's own lane: the waypoint shifted sideways by its lane offset (up to +-3 m) where that is navmesh and open, so
-- bots on the same path don't walk it in single file. Skipped on stairs and on the final waypoint so end-of-path reach
-- always converges on the real waypoint instead of stopping on an offset point outside WAYPOINT_REACH.
local function updateLane(nav, waypoint, team)
    if nav.onStairs or nav.index == #nav.path
        or (LocalNav.IsStairWaypoint ~= nil and LocalNav.IsStairWaypoint(nav)) then
        nav.laneTarget = nil
        return
    end
    if nav.laneIndex == nav.index and nav.lanePath == nav.path then
        return
    end
    nav.laneIndex, nav.lanePath, nav.laneTarget = nav.index, nav.path, nil
    local from = nav.index > 1 and nav.path[nav.index - 1] or nav.pathFrom or nav.requestFrom
    if not from or math.abs(waypoint.y - from.y) >= 0.45 then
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
local function startDoorExit(bot, nav, feet, goal, range, fromStuck)
    if not (Doors and Doors.FindExit) then
        return false
    end
    local noDoorFilters = nav.usedDoors == nil and nav.failedDoors == nil
    if fromStuck and noDoorFilters and nav.doorExitNonePos ~= nil
        and Clock.now - (nav.doorExitNoneAt or -1e9) < RECOVER_OPT.DOOR_NONE_COOLDOWN
        and flatDistance(feet, nav.doorExitNonePos) < RECOVER_OPT.DOOR_NONE_RADIUS
        and math.abs(feet.y - nav.doorExitNonePos.y) <= RECOVER_OPT.DOOR_NONE_MAX_DY then
        return false
    end
    local ignore = doorIgnoreSet(nav)
    local hasIgnored = ignore ~= nil and next(ignore) ~= nil
    local exit, why = Doors.FindExit(feet, range, ignore)
    clearDoorIgnoreSet()
    if not exit then
        if why == "no door in range" and not hasIgnored then
            nav.doorExitNonePos = feet
            nav.doorExitNoneAt = Clock.now
        end
        if fromStuck then
            Log.Limited("door exit none", string.format("%s: long-stuck at [%.1f, %.1f, %.1f] - no door exit: %s", bot.name, feet.x, feet.y, feet.z, why))
        end
        return false
    end
    nav.doorExitNonePos = nil
    exit.timer, exit.fromStuck = 12.0, fromStuck
    exit.goal = goal
    -- A sideways snap can move the landing point off the door normal.
    local info = Doors.NearestInfo(exit.door, DOOR_INFO_RADIUS)
    if info and info.id == exit.id then
        local dot = (exit.point.x - exit.door.x) * info.fx + (exit.point.z - exit.door.z) * info.fz
        local side = dot > 0 and 1 or -1
        exit.crossX = info.fx * side
        exit.crossZ = info.fz * side
    end
    exit.bestDist = flatDistance(exit.door, feet)
    exit.noProgressTimer = 0.0
    nav.doorExit = exit
    Stats.Add(fromStuck and "stuckDoorExits" or "doorExits")
    Log.Limited("door exit", string.format("%s: %s at [%.1f, %.1f, %.1f] - out through the door at [%.1f, %.1f] (%.1f m) to the navmesh at [%.1f, %.1f]",
        bot.name, fromStuck and "long-stuck" or "off the navmesh / no path", feet.x, feet.y, feet.z, exit.door.x, exit.door.z,
        exit.bestDist, exit.point.x, exit.point.z))
    return true
end

-- Approach the doorway, cross it, then retry the path. A stall or timeout blocks that door for 60 s
-- across all goals. A successful crossing only blocks an immediate return for the same goal.
local function followDoorExit(bot, nav, transform, feet, goal, deltaTime)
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
    -- Coincident doors can have different normals. Without a matching ID, only the landing's inner radius is safe.
    local crossed = toExit < DOOR_SAFE_REACH
    if exit.crossX then
        local depth = (feet.x - exit.door.x) * exit.crossX + (feet.z - exit.door.z) * exit.crossZ
        crossed = depth > DOOR_PLANE_EPSILON
    end
    local reached = crossed and toExit < 1
    local stalled = exit.noProgressTimer >= 4.5 and (toExit >= 1.5 or not crossed)
    if reached or exit.timer <= 0 or stalled then
        if reached then
            Stats.Add(exit.fromStuck and "stuckDoorExitsDone" or "doorExitsDone")
            if exit.id and flatDistance(goal, exit.goal) <= DOOR_USED_GOAL_CHANGE then
                nav.usedDoors = nav.usedDoors or {}
                nav.usedDoors[exit.id] = { untilTime = Clock.now + DOOR_USED_COOLDOWN, goal = goal }
            end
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
            exit.door.x, exit.door.z, reached and "done - through it" or (stalled and "stalled after 4.5 s" or "given up after 12 s"), toExit))
        nav.doorExit = nil
        nav.retryTimer = 0 -- a new path from the navmesh, now
        nav.stuck = true
        return false
    end
    -- A sideways push can move the bot off centre before it clears the doorway.
    local aimThrough = crossed or toDoor <= DOOR_APPROACH_RADIUS
    if not exit.crossX then
        -- With coincident doors, keep aiming through only while the landing leads away from the centre.
        if exit.atDoor and not aimThrough then
            local dx = feet.x - exit.door.x
            local dz = feet.z - exit.door.z
            aimThrough = dx * (exit.point.x - feet.x) + dz * (exit.point.z - feet.z) > 0
        end
        exit.atDoor = aimThrough
    end
    local target = aimThrough and exit.point or exit.door
    bot.steer.steerGoalY = target.y
    Steering.Steer(bot, transform, target, deltaTime, false, false, nil)
    return true
end

-- Only a fixed navigation destination can drive a crossing, including while a path request is pending.
local function steerToGoal(bot, transform, goal, waypoint, deltaTime, allowSprint, trustPath, moving)
    local nav = bot.nav
    nav.liveGoal = not moving and goal or nil
    nav.steering = true
    bot.steer.steerGoalY = waypoint.y
    Steering.Steer(bot, transform, waypoint, deltaTime, allowSprint, trustPath, nil)
    nav.steering = false
    nav.liveGoal = nil
end

local function reportDryApproachGiveUp(bot, nav, feet, callerGoal, moving)
    local isMoving = moving == true
    nav.lastResultGoal = callerGoal
    nav.lastResultState = "failed"
    nav.lastResultEnd = nil
    nav.lastResultFloorLock = false
    nav.unreachable = callerGoal
    nav.unreachableOrig = callerGoal
    nav.unreachableMoving = isMoving
    if isMoving then
        nav.unreachableOther = callerGoal
        nav.unreachableOtherAt = Clock.now
    end
    if not nav.dryApproachReported then
        nav.dryApproachReported = true
        nav.failed += 1
        if not isMoving and BadGoals.OnBadGoal and callerGoal ~= nav.probeGoal then
            BadGoals.OnBadGoal(bot, feet, callerGoal, BadGoals.BelowY(callerGoal), true)
        end
    end
end

-- If Water.DryGoal relocated a dry BadGoal or shore-adjacent goal away from callerGoal and the bot has already arrived
-- at that approach spot while still > DRY_APPROACH_MIN_CALLER_DIST from the real objective, continue to callerGoal on
-- the same floor or advance to NavMesh:GetClosestReachable (holding there on arrival instead of snapping back to anchor).
local function resolveDryApproach(bot, nav, feet, callerGoal, goal, team, moving)
    local dryBackoffHold = false
    local badVer = BadGoals.version or 0
    local sameCaller = nav.dryApproachGoal ~= nil
        and flatDistance(nav.dryApproachGoal, callerGoal) < DRY_APPROACH_MATCH_FLAT
        and math.abs(nav.dryApproachGoal.y - callerGoal.y) <= DRY_APPROACH_MATCH_DY
    local activeResume = nav.dryApproachActive and nav.dryApproachDest and sameCaller and nav.dryApproachBadVer == badVer
    if activeResume or goal ~= callerGoal then
        if not activeResume and (not sameCaller or nav.dryApproachBadVer ~= badVer) then
            nav.dryApproachActive = false
            nav.dryApproachFrom = nil
            nav.dryApproachMisses = 0
            nav.dryApproachReported = false
            if not sameCaller then
                nav.dryApproachGoal = nil
                nav.dryApproachAnchor = nil
                nav.dryApproachDest = nil
                nav.dryApproachCheckAt = nil
            end
        end
        local sameAnchor = nav.dryApproachAnchor ~= nil
            and flatDistance(nav.dryApproachAnchor, goal) < DRY_APPROACH_MATCH_FLAT
            and math.abs(nav.dryApproachAnchor.y - goal.y) <= DRY_APPROACH_MATCH_DY
        if activeResume then
            local destDist = flatDistance(feet, nav.dryApproachDest)
            local destIsCaller = flatDistance(nav.dryApproachDest, callerGoal) < DRY_APPROACH_MATCH_FLAT
                and math.abs(nav.dryApproachDest.y - callerGoal.y) <= DRY_APPROACH_MATCH_DY
            if destDist <= DRY_APPROACH_ARRIVE_DIST and math.abs(nav.dryApproachDest.y - feet.y) <= FLOOR_MISMATCH_DY then
                goal = nav.dryApproachDest
                if destDist < DRY_APPROACH_HOLD_DIST then
                    local promoted = false
                    if not destIsCaller and NavMesh and NavMesh.IsReachable then
                        if not nav.dryApproachCheckAt then
                            nav.dryApproachCheckAt = Clock.now + DRY_APPROACH_RETRY
                        elseif Clock.now >= nav.dryApproachCheckAt then
                            local r, onMesh = NavMesh:IsReachable(feet, callerGoal)
                            if r == true and onMesh ~= false then
                                local lipBlocked = false
                                if not (not moving and BadGoals.Near(callerGoal)) and Water.StepIntoWater then
                                    local cdx, cdz = callerGoal.x - feet.x, callerGoal.z - feet.z
                                    local cd = math.sqrt(cdx * cdx + cdz * cdz)
                                    if cd > 1e-3 then
                                        local ux, uz = cdx / cd, cdz / cd
                                        local lipCheck = vector.create(callerGoal.x - ux * 1.1, callerGoal.y, callerGoal.z - uz * 1.1)
                                        lipBlocked = Water.StepIntoWater(lipCheck, ux, uz, callerGoal, callerGoal.y, false)
                                    end
                                end
                                if not lipBlocked then
                                    nav.dryApproachDest = callerGoal
                                    nav.dryApproachFrom = feet
                                    nav.dryApproachCheckAt = nil
                                    nav.dryApproachMisses = 0
                                    nav.dryApproachReported = false
                                    nav.stuck = true
                                    goal = callerGoal
                                    promoted = true
                                else
                                    nav.dryApproachCheckAt = Clock.now + DRY_APPROACH_FAIL_COOLDOWN
                                end
                            else
                                nav.dryApproachMisses = (nav.dryApproachMisses or 0) + 1
                                if nav.dryApproachMisses >= DRY_APPROACH_MAX_MISSES then
                                    nav.dryApproachCheckAt = Clock.now + DRY_APPROACH_FAIL_COOLDOWN
                                    reportDryApproachGiveUp(bot, nav, feet, callerGoal, moving)
                                else
                                    nav.dryApproachCheckAt = Clock.now + DRY_APPROACH_RETRY
                                end
                            end
                        end
                    end
                    if not promoted and not destIsCaller then
                        dryBackoffHold = true
                    end
                end
            else
                local maxTravel = DRY_APPROACH_MAX_TRAVEL
                if nav.dryApproachFrom then
                    maxTravel = math.max(
                        DRY_APPROACH_MAX_TRAVEL,
                        flatDistance(nav.dryApproachFrom, nav.dryApproachDest) + DRY_APPROACH_TRAVEL_MARGIN
                    )
                end
                if not nav.dryApproachFrom or flatDistance(feet, nav.dryApproachFrom) < maxTravel then
                    goal = nav.dryApproachDest
                else
                    nav.dryApproachActive = false
                    nav.dryApproachDest = false
                    nav.dryApproachFrom = nil
                    nav.dryApproachCheckAt = Clock.now + DRY_APPROACH_FAIL_COOLDOWN
                end
            end
        elseif flatDistance(feet, callerGoal) > DRY_APPROACH_MIN_CALLER_DIST
            and flatDistance(feet, goal) < DRY_APPROACH_ANCHOR_DIST then
            local backoffActive = sameCaller and sameAnchor and nav.dryApproachDest == false
                and Clock.now < (nav.dryApproachCheckAt or 0)
            if backoffActive and flatDistance(feet, goal) < DRY_APPROACH_HOLD_DIST and math.abs(goal.y - feet.y) <= FLOOR_MISMATCH_DY then
                dryBackoffHold = true
            end
            local canRecheck = not backoffActive and (
                not sameCaller or not sameAnchor or nav.dryApproachBadVer ~= badVer
                or (not nav.dryApproachActive and nav.dryApproachDest ~= false)
                or (nav.dryApproachDest == false and Clock.now >= (nav.dryApproachCheckAt or 0))
            )
            if canRecheck then
                if not sameCaller or not sameAnchor or nav.dryApproachBadVer ~= badVer then
                    nav.dryApproachMisses = 0
                    nav.dryApproachReported = false
                end
                nav.dryApproachGoal = callerGoal
                nav.dryApproachAnchor = goal
                nav.dryApproachBadVer = badVer
                local nextDest = false
                local isBadCaller = not moving and BadGoals.Near(callerGoal)
                local dryTarget = not Water.IsDeep(callerGoal)
                    and not (Water.InWater and Water.InWater(callerGoal.x, callerGoal.y, callerGoal.z))
                local dryBadGoal = isBadCaller and dryTarget and not (Water.Near and Water.Near(callerGoal))
                local lipHeldReachable = false
                if dryBadGoal or (not isBadCaller and dryTarget) then
                    local callerReachable = true
                    local callerOnMesh = true
                    if NavMesh and NavMesh.IsReachable then
                        local r, onMesh = NavMesh:IsReachable(feet, callerGoal)
                        if onMesh == false then
                            callerOnMesh = false
                            callerReachable = false
                        elseif not r then
                            callerReachable = false
                        end
                    end
                    if math.abs(callerGoal.y - feet.y) <= DRY_APPROACH_SAME_FLOOR_DY and callerReachable then
                        if not isBadCaller and Water.StepIntoWater then
                            local cdx, cdz = callerGoal.x - feet.x, callerGoal.z - feet.z
                            local cd = math.sqrt(cdx * cdx + cdz * cdz)
                            if cd > 1e-3 then
                                local ux, uz = cdx / cd, cdz / cd
                                local lipCheck = vector.create(callerGoal.x - ux * 1.1, callerGoal.y, callerGoal.z - uz * 1.1)
                                if Water.StepIntoWater(lipCheck, ux, uz, callerGoal, callerGoal.y, false) then
                                    lipHeldReachable = true
                                    local safeStop = cd > 2.4
                                        and vector.create(callerGoal.x - ux * 1.8, callerGoal.y, callerGoal.z - uz * 1.8) or nil
                                    if safeStop and flatDistance(safeStop, feet) >= DRY_APPROACH_ANCHOR_DIST
                                        and not Water.StepIntoWater(safeStop, ux, uz, safeStop, callerGoal.y, false) then
                                        nextDest = safeStop
                                    end
                                else
                                    nextDest = callerGoal
                                end
                            else
                                nextDest = callerGoal
                            end
                        else
                            nextDest = callerGoal
                        end
                    elseif callerOnMesh and NavMesh and NavMesh.GetClosestReachable then
                        local cand = NavMesh:GetClosestReachable(callerGoal, feet)
                        if cand and flatDistance(cand, feet) >= DRY_APPROACH_ANCHOR_DIST
                            and flatDistance(cand, callerGoal) < flatDistance(feet, callerGoal) - DRY_APPROACH_ANCHOR_DIST
                            and math.abs(cand.y - callerGoal.y) <= FLOOR_MISMATCH_DY
                            and flatDistance(cand, callerGoal) <= REACHABLE_MAX_GOAL_DIST
                            and not Water.IsDeep(cand)
                            and not (Water.InWater and Water.InWater(cand.x, cand.y, cand.z))
                            and (not isBadCaller or not (Water.Near and Water.Near(cand)))
                            and not (team and Game:IsOutsideCombatArea(cand, team)) then
                            nextDest = cand
                        end
                    end
                end
                nav.dryApproachDest = nextDest
                if nextDest then
                    nav.dryApproachActive = true
                    nav.dryApproachFrom = feet
                    nav.dryApproachCheckAt = nil
                    nav.dryApproachMisses = 0
                    nav.dryApproachReported = false
                    Stats.Add("navDryApproachResumed")
                else
                    nav.dryApproachActive = false
                    nav.dryApproachFrom = nil
                    local atAnchor = flatDistance(feet, goal) < DRY_APPROACH_HOLD_DIST
                        and math.abs(goal.y - feet.y) <= FLOOR_MISMATCH_DY
                    if atAnchor then
                        dryBackoffHold = true
                        if not lipHeldReachable then
                            nav.dryApproachMisses = (nav.dryApproachMisses or 0) + 1
                            if nav.dryApproachMisses >= DRY_APPROACH_MAX_MISSES then
                                nav.dryApproachCheckAt = Clock.now + DRY_APPROACH_FAIL_COOLDOWN
                                reportDryApproachGiveUp(bot, nav, feet, callerGoal, moving)
                            else
                                nav.dryApproachCheckAt = Clock.now + ((dryBadGoal or dryTarget) and DRY_APPROACH_RETRY or DRY_APPROACH_FAIL_COOLDOWN)
                            end
                        else
                            nav.dryApproachCheckAt = Clock.now + DRY_APPROACH_FAIL_COOLDOWN
                        end
                    else
                        nav.dryApproachCheckAt = Clock.now + ((dryBadGoal or dryTarget) and DRY_APPROACH_RETRY or DRY_APPROACH_FAIL_COOLDOWN)
                    end
                end
            end
            if nav.dryApproachActive and nav.dryApproachDest then
                goal = nav.dryApproachDest
            end
        end
    else
        nav.dryApproachActive = false
        nav.dryApproachGoal = nil
        nav.dryApproachAnchor = nil
        nav.dryApproachDest = nil
        nav.dryApproachFrom = nil
        nav.dryApproachCheckAt = nil
        nav.dryApproachMisses = 0
        nav.dryApproachReported = false
    end
    return goal, dryBackoffHold
end

-- Backs off dry-approach resume if the resumed path request fails.
local function onDryApproachFailed(nav, feet, actualGoal, realGoal)
    if nav.dryApproachActive and nav.dryApproachDest
        and flatDistance(actualGoal, nav.dryApproachDest) < DRY_APPROACH_ANCHOR_DIST then
        nav.dryApproachActive = false
        nav.dryApproachDest = false
        nav.dryApproachFrom = nil
        nav.dryApproachCheckAt = Clock.now + DRY_APPROACH_FAIL_COOLDOWN
        if nav.dryApproachAnchor then
            realGoal = nav.dryApproachAnchor
            if not nav.areaBypass and flatDistance(feet, realGoal) < DRY_APPROACH_HOLD_DIST
                and math.abs(realGoal.y - feet.y) <= FLOOR_MISMATCH_DY then
                return realGoal, true
            end
        end
    end
    return realGoal, false
end

-- Checks whether a short pending path can walk straight immediately, caching the result per request/pose.
local function checkStraightClear(nav, feet, goal, goalDistance)
    if nav.request == 0 or nav.waitTimer >= PATH_WAIT_MAX or goalDistance <= 8
        or goalDistance > STRAIGHT_GOAL_MAX_DIST or math.abs(goal.y - feet.y) > FLOOR_MISMATCH_DY
        or not NavMesh or not NavMesh.CanGoStraight then
        return false
    end
    local sameStraightQuery = nav.straightClearReq == nav.request
        and nav.straightClearGoal ~= nil
        and flatDistance(nav.straightClearGoal, goal) < STRAIGHT_CACHE_GOAL_DIST
        and math.abs(nav.straightClearGoal.y - goal.y) <= FLOOR_MISMATCH_DY
        and nav.straightClearFrom ~= nil
        and flatDistance(nav.straightClearFrom, feet) < STRAIGHT_CACHE_FEET_DIST
        and math.abs(nav.straightClearFrom.y - feet.y) <= FLOOR_MISMATCH_DY
    if not sameStraightQuery then
        nav.straightClearReq = nav.request
        nav.straightClearGoal = goal
        nav.straightClearFrom = feet
        nav.straightClearOk = NavMesh:CanGoStraight(feet, goal) == true
    end
    return nav.straightClearOk
end

-- Clears in-flight requests, active path, and task-scoped navigation guards when another task takes over navigation.
local function resetTaskNav(nav, bot, taskOwner)
    if nav.request ~= 0 then
        if NavMesh and NavMesh.CancelPath then
            NavMesh:CancelPath(nav.request)
        end
        nav.request = 0
        nav.requestGoal = nil
        nav.requestLogicalGoal = nil
        nav.requestRedirected = false
        nav.requestCallerGoal = nil
        nav.requestId = 0
        nav.requestIsProbe = false
        nav.requestOwner = nil
        nav.requestOwnerKey = nil
        nav.requestTarget = nil
        nav.requestTrackX = nil
        nav.requestTrackZ = nil
        nav.requestTrackJumped = false
    end
    nav.requestMoving = false
    nav.requestFrom = nil
    nav.stairPrevX = nil
    nav.stairPrevY = nil
    nav.stairPrevZ = nil
    nav.stairWpX = nil
    nav.stairWpY = nil
    nav.stairWpZ = nil
    nav.path = {}
    nav.index = 1
    nav.pathGoal = nil
    nav.pathFrom = nil
    nav.pathCallerGoal = nil
    nav.pathRedirected = false
    nav.pathMoving = false
    nav.pathIsProbe = false
    nav.pathOwner = nil
    nav.lastResultGoal = nil
    nav.lastResultState = nil
    nav.lastResultEnd = nil
    nav.lastResultFloorLock = false
    nav.goal = nil
    nav.goalBefore = nil
    nav.goalIsProbe = false
    nav.goalOwner = taskOwner
    nav.requestCooldown = 0.0
    nav.retryTimer = 0.0
    nav.waitTimer = 0.0
    nav.failed = 0
    nav.stuck = false
    clearDeadEndState(nav, false)
    nav.failedRedirectGoal = nil
    nav.failedRedirectUntil = nil
    nav.doorExit = nil
    nav.doorExitCheck = 0.0
    nav.doorExitWanted = false
    nav.areaReplans = 0
    nav.areaGoal = nil
    nav.areaCutAt = nil
    nav.areaCutTimer = 0.0
    nav.areaCutStub = false
    nav.areaBypass = nil
    nav.areaBypassFor = nil
    nav.areaBypassGoal = nil
    nav.areaBypassStartDist = nil
    nav.areaBypassTimer = 0.0
    nav.areaBypassRetries = 0
    nav.areaBypassCooldown = 0.0
    nav.areaBypassWanted = false
    nav.dryApproachActive = false
    nav.dryApproachGoal = nil
    nav.dryApproachAnchor = nil
    nav.dryApproachDest = nil
    nav.dryApproachFrom = nil
    nav.dryApproachCheckAt = nil
    nav.dryApproachMisses = 0
    nav.dryApproachReported = false
    nav.floorLockTimer = 0
    nav.floorLockCount = 0
    nav.floorLockAnchor = nil
    nav.floorLockAt = nil
    nav.floorLockEscapeAt = nil
    nav.floorLockGoal = nil
    nav.floorLockMoving = nil
    nav.floorLockOwner = nil
    nav.floorLockTarget = nil
    nav.floorLockIsProbe = nil
    nav.floorLockRetryAt = nil
    nav.floorLockEscaped = false
    nav.floorLockPrevAnchor = nil
    nav.floorLockPocketEscapes = 0
    nav.floorLockSpotHops = 0
    nav.straightClearReq = nil
    nav.straightClearGoal = nil
    nav.straightClearFrom = nil
    nav.straightClearOk = false
    nav.crumbEscapeDone = false
    nav.lastEscapeCrumb = nil
    nav.lastEscapeAt = -1e9
    nav.lastLiftPendingCheck = false
    nav.doorExitNonePos = nil
    nav.doorExitNoneAt = -1e9
    if bot and bot.steer then
        if Steering.OnTaskReset then
            Steering.OnTaskReset(bot)
        end
        bot.steer.progressMark = nil
        bot.steer.progressTimer = 0.0
        bot.steer.stuckStreak = 0
        bot.steer.stuckAnchor = nil
        bot.steer.trafficStuckStreak = 0
        bot.steer.snagMark = nil
        bot.steer.snagTimer = 0.0
        bot.steer.windowTimer = 0.0
        bot.steer.windowWall = nil
        bot.steer.windowKey = nil
        bot.steer.windowInfo = nil
        bot.steer.backtrackTimer = 0.0
        bot.steer.backtrackTo = nil
        bot.steer.backtrackFrom = nil
        bot.steer.backtrackIsCrumb = false
        bot.steer.backtrackWater = false
        bot.steer.backtrackStartX = nil
        bot.steer.backtrackStartZ = nil
        bot.steer.lastBacktrackCrumb = nil
        bot.steer.lastBacktrackFrom = nil
        bot.steer.lastBacktrackEndAt = -1e9
        bot.steer.swimBacktrackUntil = nil
        bot.steer.dropVaultTimer = 0.0
        bot.steer.dropVaultFailPos = nil
        bot.steer.dropVaultFailUntil = 0.0
        bot.steer.snagCount = 0
        clearSteerDetour(bot.steer)
        if bot.steer.water then
            bot.steer.water.dryGoal = nil
        end
    end
end

-- Resets task-scoped path, in-flight request, and steering stuck counters on an explicit subsystem handoff.
function Navigator.ResetTask(bot, taskOwner)
    local nav = bot and bot.nav
    if not nav then
        return
    end
    resetTaskNav(nav, bot, taskOwner)
end

-- Moves the bot toward `goal` (a vector) for this tick. `transform` is the soldier's worldTransform. `moving`: the goal
-- is something that moves (an enemy, a vehicle, an ammo source) - unreachable, it isn't put on the bad-goal list.
-- Optional `taskOwner` isolates active paths and in-flight requests across unrelated tasks even when goals are nearby.
function Navigator.NavigateTo(bot, transform, goal, deltaTime, allowSprint, moving, taskOwner)
    local nav = bot.nav
    if nav.levelGen ~= levelGen then
        clearLevelState(nav)
    end
    local ownerChanged = (nav.goalOwner ~= taskOwner and (nav.goal ~= nil or nav.request ~= 0 or #nav.path > 0))
        or (nav.request ~= 0 and nav.requestOwner ~= taskOwner)
        or (#nav.path > 0 and nav.pathOwner ~= taskOwner)
    if ownerChanged then
        resetTaskNav(nav, bot, taskOwner)
    end
    local feet = transform.trans
    local nowNav = Clock.now
    if nav.lastLiftPos ~= nil
        and (nowNav < (nav.lastLiftAt or -1e9)
            or (nowNav - (nav.lastLiftAt or -1e9)) >= RECOVER_OPT.LIFT_COOLDOWN
            or flatDistance(feet, nav.lastLiftPos) >= RECOVER_OPT.LIFT_RADIUS
            or math.abs(feet.y - nav.lastLiftPos.y) > RECOVER_OPT.LIFT_MAX_DY) then
        nav.lastLiftPos = nil
        nav.lastLiftAt = -1e9
        nav.lastLiftPendingCheck = false
    end
    if nav.lastEmptyLiftPos ~= nil
        and (nowNav < (nav.lastEmptyLiftAt or -1e9)
            or (nowNav - (nav.lastEmptyLiftAt or -1e9)) >= RECOVER_OPT.LIFT_EMPTY_COOLDOWN
            or flatDistance(feet, nav.lastEmptyLiftPos) >= RECOVER_OPT.LIFT_RADIUS
            or math.abs(feet.y - nav.lastEmptyLiftPos.y) > RECOVER_OPT.LIFT_MAX_DY) then
        nav.lastEmptyLiftPos = nil
        nav.lastEmptyLiftAt = -1e9
    end
    local callerGoal = goal
    -- A goal in or by the game's water, or one bots couldn't reach, onto ground toward the bot (Water.DryGoal).
    goal = Water.DryGoal(bot, feet, goal, moving)
    local team = bot.player and bot.player.teamId
    local dryBackoffHold = false
    goal, dryBackoffHold = resolveDryApproach(bot, nav, feet, callerGoal, goal, team, moving)
    local realGoal = goal
    nav.retryTimer -= deltaTime
    nav.requestCooldown -= deltaTime
    nav.meshRecoverCooldown = math.max(0, (nav.meshRecoverCooldown or 0) - deltaTime)
    nav.areaCutTimer = math.max(0, (nav.areaCutTimer or 0) - deltaTime)

    -- Reset per-objective bypass retries whenever the bot switches to a different objective, even if no bypass is active.
    if nav.areaBypassGoal and flatDistance(realGoal, nav.areaBypassGoal) > AREA_BYPASS.GOAL_CHANGE then
        nav.areaBypassRetries = 0
        nav.areaBypassGoal = nil
        nav.areaBypassCooldown = 0
    end
    -- Internal route corrections can move the waypoint far from an unchanged objective.
    if nav.usedDoors then
        pruneUsedDoors(nav, callerGoal)
    end

    -- Manage active concave combat-area bypass waypoint (routes around OOB indentations instead of stalling at the edge).
    if nav.areaBypass then
        nav.areaBypassTimer = (nav.areaBypassTimer or 0) - deltaTime
        local goalChanged = not nav.areaBypassFor or flatDistance(realGoal, nav.areaBypassFor) > AREA_BYPASS.GOAL_CHANGE
        local bypassDist = flatDistance(feet, nav.areaBypass)
        local startDist = nav.areaBypassStartDist or bypassDist
        local madeProgress = (startDist - bypassDist) >= math.min(AREA_BYPASS.MIN_PROGRESS, startDist * AREA_BYPASS.MIN_PROGRESS_FRAC)
        local arrivedBypass = bypassDist < AREA_BYPASS.ARRIVE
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
                nav.requestGoal = nil
                nav.requestLogicalGoal = nil
                nav.requestRedirected = false
                nav.requestCallerGoal = nil
                nav.requestId = 0
                nav.requestIsProbe = false
                nav.requestOwner = nil
                nav.requestOwnerKey = nil
                nav.requestTarget = nil
            end
            nav.path = {}
            nav.pathGoal = nil
            nav.pathFrom = nil
            nav.pathCallerGoal = nil
            nav.pathRedirected = false
            nav.pathMoving = false
            nav.pathIsProbe = false
            nav.pathOwner = nil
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
                -- 18 s TTL expired without reaching or passing the bypass: flip side (retry was already counted on start).
                nav.areaBypassGoal = realGoal
                nav.areaBypassSide = -(nav.areaBypassSide or 1)
            end
        end
    end

    -- Escalate repeated Bounds ahead-blocks, OOB ping-pong, or reaching a cut stub into a lateral in-bounds bypass.
    if nav.areaBypassWanted then
        nav.areaBypassWanted = false
        local retries = nav.areaBypassRetries or 0
        if team ~= nil and retries < AREA_BYPASS.MAX_RETRIES
            and not Game:IsOutsideCombatArea(feet, team) and not Game:IsOutsideCombatArea(realGoal, team)
            and flatDistance(feet, realGoal) > AREA_BYPASS.MIN_GOAL_DIST and Clock.now >= (nav.areaBypassCooldown or 0) then
            nav.areaBypassCooldown = Clock.now + AREA_BYPASS.COOLDOWN
            nav.areaBypassSide = -(nav.areaBypassSide or 1)
            nav.areaBypassRetries = retries + 1
            nav.areaBypassGoal = realGoal
            local bypass, chosenSide = findAreaBypass(nav, feet, realGoal, nav.areaCutAt, team)
            if bypass then
                if nav.request ~= 0 then
                    NavMesh:CancelPath(nav.request)
                    nav.request = 0
                    nav.requestGoal = nil
                    nav.requestLogicalGoal = nil
                    nav.requestRedirected = false
                    nav.requestCallerGoal = nil
                    nav.requestId = 0
                    nav.requestIsProbe = false
                    nav.requestOwner = nil
                    nav.requestOwnerKey = nil
                    nav.requestTarget = nil
                end
                nav.areaBypass = bypass
                nav.areaBypassFor = realGoal
                nav.areaBypassGoal = realGoal
                nav.areaBypassStartDist = flatDistance(feet, bypass)
                nav.areaBypassTimer = AREA_BYPASS.TTL
                nav.areaBypassSide = chosenSide
                nav.areaBypassRetries = retries + 1
                nav.areaReplans = 0
                nav.areaCutAt = nil
                nav.areaCutTimer = 0.0
                nav.areaCutStub = false
                nav.path = {}
                nav.pathGoal = nil
                nav.pathFrom = nil
                nav.pathCallerGoal = nil
                nav.pathRedirected = false
                nav.pathMoving = false
                nav.pathIsProbe = false
                nav.pathOwner = nil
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

    local currentDeadEndTarget = deadEndTargetKey(bot, taskOwner, moving)
    trackMovingRequest(nav, goal, moving, taskOwner, currentDeadEndTarget)

    if nav.request ~= 0 then
        local state, waypoints = NavMesh:TakePath(nav.request)
        if state ~= "pending" then
            local finishedReq = nav.request
            local finishedCaller = nav.requestCallerGoal
            local finishedOwner = nav.requestOwner
            local finishedOwnerKey = nav.requestOwnerKey
            local finishedTarget = nav.requestTarget
            local finishedMoving = nav.requestMoving == true
            local finishedTrackX = (not nav.requestTrackJumped) and nav.requestTrackX or nil
            local finishedTrackZ = (not nav.requestTrackJumped) and nav.requestTrackZ or nil
            local matchedDispatch = finishedReq ~= 0 and finishedReq == nav.requestId
            local wasProbe = nav.requestIsProbe == true
            local logicalGoal = nav.requestLogicalGoal or nav.goal or goal
            local actualGoal = nav.requestGoal or logicalGoal
            local wasRedirected = nav.requestRedirected == true
            nav.requestGoal = nil
            nav.requestLogicalGoal = nil
            nav.requestRedirected = false
            nav.requestCallerGoal = nil
            nav.requestId = 0
            nav.requestIsProbe = false
            nav.requestOwner = nil
            nav.requestOwnerKey = nil
            nav.requestTarget = nil
            nav.requestTrackX = nil
            nav.requestTrackZ = nil
            nav.requestTrackJumped = false
            local peers = LocalNav.AlivePeers and bot.player and LocalNav.AlivePeers(bot.player.teamId) or nil
            local isProbe = matchedDispatch and wasProbe and not finishedMoving
            if isProbe then
                nav.unreachable = nil
                nav.unreachableOrig = nil
                nav.unreachableMoving = nil
            end
            local liftedNow = false
            if state == "failed" then
                liftedNow = tryLiftObstaclesOnFail(bot, nav, feet)
            end
            if not wasRedirected then
                if liftedNow then
                    nav.unreachable = nil
                    nav.unreachableOrig = nil
                    nav.unreachableMoving = nil
                    nav.unreachableFromX = nil
                    nav.unreachableFromY = nil
                    nav.unreachableFromZ = nil
                else
                    BadGoals.OnPathResult(bot, nav, feet, actualGoal, state, waypoints or {}, finishedMoving, peers, logicalGoal)
                end
            end
            local cutStub, internalReplan = takeFinished(bot, nav, feet, actualGoal, state, waypoints, finishedOwner, finishedOwnerKey, finishedMoving, finishedTarget, finishedTrackX, finishedTrackZ, wasRedirected, liftedNow)
            local fullProbeReady = isProbe and not wasRedirected and not cutStub and state == "ready" and #nav.path > 0
            if fullProbeReady and bot.steer then
                bot.steer.progressMark = nil
            end
            if isProbe then
                nav.unreachable = nil
                nav.unreachableOrig = nil
                nav.unreachableMoving = nil
            end
            if matchedDispatch and not wasRedirected and not internalReplan then
                nav.lastResultGoal = finishedCaller
                nav.lastResultEnd = (#nav.path > 0 and nav.path[#nav.path]) or actualGoal
                nav.lastResultFloorLock = false
                if #nav.path == 0 then
                    nav.lastResultState = "failed"
                elseif cutStub then
                    nav.lastResultState = "partial"
                else
                    nav.lastResultState = state
                end
            else
                nav.lastResultGoal = nil
                nav.lastResultState = nil
                nav.lastResultEnd = nil
                nav.lastResultFloorLock = false
            end
            if #nav.path > 0 then
                nav.pathGoal = actualGoal
                nav.pathCallerGoal = matchedDispatch and finishedCaller or nil
                nav.pathRedirected = wasRedirected
                nav.pathMoving = nav.requestMoving == true
                nav.pathIsProbe = isProbe and not fullProbeReady
                nav.pathOwner = finishedOwner
                if fullProbeReady then
                    nav.goalIsProbe = false
                end
            else
                nav.pathGoal = nil
                nav.pathFrom = nil
                nav.pathCallerGoal = nil
                nav.pathRedirected = false
                nav.pathMoving = false
                nav.pathIsProbe = false
                nav.pathOwner = nil
            end
            if wasRedirected and state ~= "ready" then
                nav.failedRedirectGoal = logicalGoal
                nav.failedRedirectUntil = Clock.now + REDIRECT_FAIL_COOLDOWN
                if state == "failed" then
                    nav.retryTimer = 0
                    nav.requestCooldown = 0
                end
            end
            if state == "failed" then
                local holdAnchor
                realGoal, holdAnchor = onDryApproachFailed(nav, feet, actualGoal, realGoal)
                if holdAnchor then
                    dryBackoffHold = true
                end
            end
            goal = nav.areaBypass or realGoal
        end
    end

    -- Clear repeated floor-lock state once the bot changes goal, moves away past memory TTL, or changes floor.
    -- For moving targets at the same lock spot and task owner, keep floorLockCount/RetryAt so target motion > 2.5 m
    -- cannot reset floorLockCount to 1 and bypass backoff/escape.
    local currentIsProbe = callerGoal ~= nil and not moving and nav.probeGoal == callerGoal
    if nav.floorLockAnchor then
        local lockIsProbe = (nav.pathGoal ~= nil and nav.pathIsProbe == true) or currentIsProbe
        local isMoving = moving == true
        local sameLockGoal = nav.floorLockGoal ~= nil
            and nav.floorLockMoving == isMoving
            and nav.floorLockIsProbe == lockIsProbe
            and ((isMoving and nav.floorLockOwner == taskOwner
                    and ((nav.floorLockTarget == nil and currentDeadEndTarget == nil)
                        or nav.floorLockTarget == currentDeadEndTarget))
                or (not isMoving
                    and flatDistance(nav.floorLockGoal, goal) <= FLOOR_LOCK.GOAL_MATCH
                    and math.abs(nav.floorLockGoal.y - goal.y) <= FLOOR_MISMATCH_DY))
        local sameLockFloor = math.abs(nav.floorLockAnchor.y - feet.y) <= FLOOR_MISMATCH_DY
        local sameLockSpot = (flatDistance(nav.floorLockAnchor, feet) < 3.0
            or (nav.floorLockPrevAnchor ~= nil and flatDistance(nav.floorLockPrevAnchor, feet) < 3.0)) and sameLockFloor
        local memoryAlive = (nav.floorLockEscaped == true or (nav.floorLockPocketEscapes or 0) > 0)
            and nav.floorLockAt ~= nil
            and (Clock.now - nav.floorLockAt) < FLOOR_LOCK.MEMORY_TTL
            and flatDistance(nav.floorLockAnchor, feet) < ESCAPE_RANDOM_RADIUS + 0.5
        if not sameLockGoal or not sameLockFloor or (not sameLockSpot and not memoryAlive) then
            nav.floorLockCount = 0
            nav.floorLockEscaped = false
            nav.floorLockPrevAnchor = nil
            nav.floorLockPocketEscapes = 0
            nav.floorLockSpotHops = 0
            nav.floorLockAnchor = nil
            nav.floorLockGoal = nil
            nav.floorLockMoving = nil
            nav.floorLockOwner = nil
            nav.floorLockTarget = nil
            nav.floorLockIsProbe = nil
            nav.floorLockRetryAt = nil
        elseif not sameLockSpot then
            nav.floorLockRetryAt = nil
        end
    end

    -- Re-plan when the goal moved by more than 6 m or a quarter of the way to it; with a path to walk at most every 1.5 s,
    -- with none (or stuck) at once (capped to ~1 Hz after repeated failures so an off-mesh bot never spams RequestPath).
    local goalDistance = flatDistance(goal, feet)
    local sameGoalCoord = nav.goal ~= nil
        and flatDistance(goal, nav.goal) <= 0.01
        and math.abs(goal.y - nav.goal.y) <= 0.01
    local goalMoved = not nav.goal or flatDistance(goal, nav.goal) > math.max(GOAL_MOVED_REPATH, goalDistance * 0.25)
        or math.abs(goal.y - nav.goal.y) > FLOOR_MISMATCH_DY
        or ((nav.goalIsProbe == true) ~= currentIsProbe and not sameGoalCoord)
    if dryBackoffHold and nav.request == 0 then
        if goalMoved or #nav.path > 0 or nav.stuck then
            nav.path = {}
            nav.index = 1
            nav.pathGoal = nil
            nav.pathFrom = nil
            nav.pathCallerGoal = nil
            nav.pathRedirected = false
            nav.pathMoving = false
            nav.pathIsProbe = false
            nav.pathOwner = nil
            nav.goalIsProbe = false
            nav.goalOwner = taskOwner
            nav.goal = goal
            nav.goalBefore = goal
            nav.stuck = false
        end
    end
    -- Clear dead-end backoff promptly when the caller picks a new target/floor or the bot leaves the dead-end pocket.
    updateDeadEndState(nav, feet, goal, moving, taskOwner, currentDeadEndTarget)
    local emptyRetry = #nav.path == 0 and nav.retryTimer <= 0
    local deadEndHoldGoal = #nav.path == 0 and nav.deadEndGoal ~= nil and nav.retryTimer > 0
    local floorLockThrottled = nav.floorLockRetryAt ~= nil and Clock.now < nav.floorLockRetryAt
    -- Gate repeated same-spot same-goal forced nav.stuck replans while physically wedged in backoff,
    -- while always collecting in-flight requests above and allowing goal changes, floor changes, bounds,
    -- urgent revives, and normal 3 s emptyRetry when #nav.path == 0.
    local phys = bot.steer and bot.steer.phys
    local isUrgentRevive = bot.revive ~= nil and taskOwner == bot.revive
    local physBackoffActive = phys ~= nil and (phys.stage or 0) >= 2
        and (phys.lastClock == nil or Clock.now >= phys.lastClock)
        and Clock.now < (phys.nextRetryAt or 0.0)
    if physBackoffActive and nav.stuck and not goalMoved and not isUrgentRevive and not nav.areaBypass
        and phys.anchorX ~= nil and phys.replanGoalX ~= nil then
        local adx, adz = feet.x - phys.anchorX, feet.z - phys.anchorZ
        local gdx, gdz = goal.x - phys.replanGoalX, goal.z - phys.replanGoalZ
        if (adx * adx + adz * adz) < RECOVER_OPT.REPLAN_ANCHOR_SQ
            and math.abs(feet.y - (phys.anchorY or feet.y)) <= FLOOR_MISMATCH_DY
            and (gdx * gdx + gdz * gdz) < RECOVER_OPT.REPLAN_GOAL_SQ
            and math.abs(goal.y - (phys.replanGoalY or goal.y)) <= FLOOR_MISMATCH_DY then
            nav.stuck = false
        end
    end
    local throttled = floorLockThrottled
        or (#nav.path > 0 and not nav.stuck and nav.requestCooldown > 0)
        or (#nav.path == 0 and nav.failed >= 2 and nav.requestCooldown > 0.5)
    if nav.request == 0 and not dryBackoffHold and not throttled and ((goalMoved and not deadEndHoldGoal) or nav.stuck or emptyRetry) then
        if phys ~= nil and (phys.stage or 0) >= 2 then
            phys.replanGoalX, phys.replanGoalY, phys.replanGoalZ = goal.x, goal.y, goal.z
        end
        -- Try reusing a fresh same-objective squad corridor before issuing a redundant NavMesh search.
        local reusedPath, reusedIdx = nil, nil
        local isProbeCall = currentIsProbe
        local wasProbe = nav.pathIsProbe == true or nav.goalIsProbe == true
        if ((isProbeCall and goalMoved) or (wasProbe and not isProbeCall)) and bot.steer then
            bot.steer.progressMark = nil
        end
        if not moving and not nav.stuck and not isProbeCall and goalDistance > 10 then
            local ownerKind, ownerKey = squadPathOwnerKind(bot, taskOwner)
            if ownerKind ~= "revive" then
                reusedPath, reusedIdx = LocalNav.TryReuseSquadPath(bot, feet, goal, ownerKind, ownerKey)
            end
        end
        if reusedPath then
            nav.path = reusedPath
            nav.index = reusedIdx
            nav.pathFrom = feet
            nav.shortcutLastIdx = nil
            nav.requestFrom = feet
            nav.requestGoal = goal
            nav.requestLogicalGoal = nil
            nav.requestRedirected = false
            nav.requestMoving = false
            nav.requestCallerGoal = nil
            nav.requestId = 0
            nav.requestIsProbe = false
            nav.requestOwner = nil
            nav.requestOwnerKey = nil
            nav.requestTarget = nil
            clearDeadEndState(nav, false)
            nav.lastResultGoal = not nav.areaBypass and callerGoal or nil
            nav.lastResultState = not nav.areaBypass and "ready" or nil
            nav.lastResultEnd = not nav.areaBypass and (#reusedPath > 0 and reusedPath[#reusedPath] or goal) or nil
            nav.lastResultFloorLock = false
            nav.pathGoal = goal
            nav.pathCallerGoal = not nav.areaBypass and callerGoal or nil
            nav.pathRedirected = false
            nav.pathMoving = false
            nav.pathIsProbe = false
            nav.pathOwner = taskOwner
            nav.goalIsProbe = false
            nav.goalOwner = taskOwner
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
            -- Pre-request connectivity check via Navigator.IsConfirmedUnreachable(from, goal): redirect only when
            -- both endpoints are on-mesh and disconnected, and only to a same-floor point near the goal.
            local requestGoal = goal
            local skipRequest = false
            local redirectBlocked = nav.failedRedirectGoal ~= nil and Clock.now < (nav.failedRedirectUntil or 0)
                and flatDistance(nav.failedRedirectGoal, goal) <= REDIRECT_BLOCK_MATCH_DIST
                and math.abs(nav.failedRedirectGoal.y - goal.y) <= FLOOR_MISMATCH_DY
            if not isProbeCall and not redirectBlocked and Navigator.IsConfirmedUnreachable(from, goal) then
                local closest = NavMesh.GetClosestReachable and NavMesh:GetClosestReachable(goal, from) or nil
                if closest and math.abs(closest.y - goal.y) <= FLOOR_MISMATCH_DY
                    and flatDistance(closest, goal) <= REACHABLE_MAX_GOAL_DIST
                    and not Water.IsDeep(closest)
                    and not (team and Game:IsOutsideCombatArea(closest, team))
                    and flatDistance(closest, feet) > REACHABLE_MIN_DIST then
                    requestGoal = closest
                    Stats.Add("navClosestReachableRedirects")
                elseif closest and flatDistance(closest, feet) <= REACHABLE_MIN_DIST
                    and flatDistance(feet, goal) > REACHABLE_MAX_GOAL_DIST then
                    -- Standing on a tiny disconnected navmesh pocket far from the goal: escape off the pocket.
                    if startEscapeMove(bot, feet) then
                        nav.retryTimer = 1.5
                        skipRequest = true
                    end
                end
            end
            if not skipRequest then
                nav.request = NavMesh:RequestPath(from, requestGoal, math.random(1, 1073741823))
                nav.requestFrom = from
                nav.requestGoal = requestGoal
                nav.requestLogicalGoal = goal
                nav.requestRedirected = (requestGoal ~= goal)
                nav.requestCallerGoal = not nav.areaBypass and callerGoal or nil
                nav.requestId = nav.request
                nav.requestIsProbe = nav.requestCallerGoal ~= nil and not moving and nav.probeGoal == nav.requestCallerGoal
                local _, reqOwnerKey = squadPathOwnerKind(bot, taskOwner)
                nav.requestOwner = taskOwner
                nav.requestOwnerKey = reqOwnerKey
                nav.requestTarget = currentDeadEndTarget
                nav.requestTrackX = goal.x
                nav.requestTrackZ = goal.z
                nav.requestTrackJumped = false
                nav.goalIsProbe = nav.requestIsProbe
                nav.goalOwner = taskOwner
                if nav.requestCallerGoal ~= nil and nav.lastResultGoal == nav.requestCallerGoal then
                    nav.lastResultGoal = nil
                    nav.lastResultState = nil
                    nav.lastResultEnd = nil
                    nav.lastResultFloorLock = false
                    if nav.requestIsProbe then
                        nav.unreachable = nil
                        nav.unreachableOrig = nil
                        nav.unreachableMoving = nil
                    end
                end
                nav.goal = goal
                nav.requestMoving = moving == true
                nav.stuck = false
                -- A goal that only shifted keeps the old path until the new one comes; one somewhere else drops it.
                if goalMoved and (not nav.goalBefore or flatDistance(goal, nav.goalBefore) > 20) then
                    nav.path = {}
                    nav.pathGoal = nil
                    nav.pathFrom = nil
                    nav.pathCallerGoal = nil
                    nav.pathRedirected = false
                    nav.pathMoving = false
                    nav.pathIsProbe = false
                    nav.pathOwner = nil
                end
                nav.goalBefore = goal
                if not nav.deadEndGoal and not nav.deadEndKeepWait then
                    nav.waitTimer = 0
                end
                nav.deadEndKeepWait = false
            else
                nav.path = {}
                nav.index = 1
                nav.requestGoal = nil
                nav.requestLogicalGoal = nil
                nav.requestRedirected = false
                nav.requestCallerGoal = nil
                nav.requestId = 0
                nav.requestIsProbe = false
                nav.requestOwner = nil
                nav.requestOwnerKey = nil
                nav.requestTarget = nil
                nav.pathGoal = nil
                nav.pathFrom = nil
                nav.pathCallerGoal = nil
                nav.pathRedirected = false
                nav.pathMoving = false
                nav.pathIsProbe = false
                nav.pathOwner = nil
                nav.goalIsProbe = false
                nav.goalOwner = taskOwner
                nav.stuck = false
                nav.goal = goal
                nav.goalBefore = goal
                if not nav.deadEndGoal and not nav.deadEndKeepWait then
                    nav.waitTimer = 0
                end
                nav.deadEndKeepWait = false
            end
        end
    end

    local steerGoal
    if #nav.path == 0 then
        nav.onStairs = false
        bot.steer.onStairs = false
        if nav.stairWpX ~= nil and LocalNav.UpdateStairOrigin ~= nil then
            LocalNav.UpdateStairOrigin(nav, feet)
        end
        -- The feet can enter deep water between swim samples. A pending path must still steer at the destination.
        local straightClear = checkStraightClear(nav, feet, goal, goalDistance)
        local waiting = nav.request ~= 0 and nav.waitTimer < PATH_WAIT_MAX and goalDistance > 8 and not straightClear
        local wetMove = bot.steer.water and (bot.steer.water.swimming or bot.steer.water.crossing
            or (waiting and Water.InWater(feet.x, feet.y, feet.z)))
        -- Walking straight at a near goal with no path yet: take a window on the straight line, once per goal.
        if (SHORTCUTS or bot.passive) and goalDistance < 14 and nav.windowCheckedGoal ~= nav.goal and bot.steer.windowTimer <= 0
            and not wetMove then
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
        -- Waiting for a path: hold for up to PATH_WAIT_MAX on dry land (walking straight at a far goal meanwhile sent
        -- bots into houses), then walk straight at the goal; swimmers/crossers keep swimming instead of treading water.
        if waiting and not wetMove then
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
            startDoorExit(bot, nav, feet, callerGoal, 6.0, true)
        end
        if not wetMove and not nav.doorExit and nav.doorExitCheck <= 0 and goalDistance > 10 then
            nav.doorExitCheck = 2.0
            local onMesh = NavMesh:Snap(feet)
            local offMesh = not onMesh or math.abs(onMesh.y - feet.y) > 1.5 or flatDistance(onMesh, feet) > 1.0
            if offMesh or nav.failed >= 1 then
                startDoorExit(bot, nav, feet, callerGoal, 8.0, false)
            end
        end
        if followDoorExit(bot, nav, transform, feet, callerGoal, deltaTime) then
            return
        end
        -- An empty path can aim straight back across the border, even after the swim crossing was cancelled.
        local cutAt = nav.areaCutTimer > 0 and nav.areaCutAt
        if not cutAt and wetMove and bot.bounds and Clock.now < (bot.steer.water.oobCrossingUntil or 0) then
            cutAt = bot.bounds.outsideAt
        end
        if cutAt and team ~= nil and not Game:IsOutsideCombatArea(feet, team) then
            local gdx, gdz = goal.x - feet.x, goal.z - feet.z
            local gd = math.sqrt(gdx * gdx + gdz * gdz)
            if gd > 0.5 then
                local stepAhead = vector.create(feet.x + gdx / gd * AREA_CUT_STEP_AHEAD, feet.y, feet.z + gdz / gd * AREA_CUT_STEP_AHEAD)
                if Game:IsOutsideCombatArea(stepAhead, team) then
                    Stats.Add("navAreaCutNoSprint")
                    nav.areaCutAt = cutAt
                    local ax, az = feet.x - cutAt.x, feet.z - cutAt.z
                    local ad = math.sqrt(ax * ax + az * az)
                    if ad > 0.2 then
                        local safeBack = vector.create(feet.x + ax / ad * AREA_CUT_BACK_STEP, feet.y, feet.z + az / ad * AREA_CUT_BACK_STEP)
                        if not Game:IsOutsideCombatArea(safeBack, team) then
                            bot.steer.steerGoalY = feet.y
                            Steering.Steer(bot, transform, safeBack, deltaTime, false, false, nil)
                            nav.areaBypassWanted = true
                            return
                        end
                    end
                    -- Both steps leave the area. Let swimmers still search for and follow an in-bounds bank exit;
                    -- only hold and suppress separation when no in-bounds exit or trail backtrack is available.
                    if wetMove or (not waiting and Water.InWater(feet.x, feet.y, feet.z)) then
                        bot.steer.steerGoalY = feet.y
                        Steering.Steer(bot, transform, feet, deltaTime, false, false, nil)
                        if not bot.steer.water.exit and bot.steer.backtrackTimer <= 0 then
                            bot.steer.moveDecision = "boundaryHold"
                            Steering.Hold(bot)
                        end
                        nav.areaBypassWanted = true
                        return
                    end
                    Steering.Hold(bot)
                    nav.areaBypassWanted = true
                    return
                end
            end
        end
        nav.floorLockTimer = 0
        steerToGoal(bot, transform, goal, goal, deltaTime, allowSprint, false, moving)
        return
    end
    nav.waitTimer = 0
    -- Long-stuck with a path: out through a door within 6 m with navmesh past it; that exit overrides the path.
    if nav.doorExitWanted and not nav.doorExit then
        nav.doorExitWanted = false
        startDoorExit(bot, nav, feet, callerGoal, 6.0, true)
    end
    if nav.doorExit and nav.doorExit.fromStuck then
        if followDoorExit(bot, nav, transform, feet, callerGoal, deltaTime) then
            return
        end
    else
        nav.doorExit = nil
    end

    -- Floor-locked monotonic waypoint advancement: never skip an upper/lower story waypoint just because flat 2D
    -- distance is small (Operation Underground, Rotterdam, Devastation).
    LocalNav.AdvanceFloorLockedCursor(nav, feet, WAYPOINT_REACH)
    if LocalNav.UpdateStairOrigin ~= nil then
        LocalNav.UpdateStairOrigin(nav, feet)
    end
    nav.onStairs = LocalNav.IsOnStairs(nav, feet)

    -- Unified wrong-floor / roof-over-waypoint deadlock escape (single floorLock counter/timer owned here):
    -- if the bot is horizontally over/under the active waypoint on a different floor (|dy| > 1.85 m flat within 2.2 m,
    -- or |dy| > 1.05 m on stairs within 0.5 m), drop the stale path after FLOOR_LOCK_WAIT (FLOOR_LOCK_STAIR_WAIT on stairs)
    -- and replan from the bot's real level.
    local activeWp = nav.path[nav.index]
    if activeWp then
        local wpFlat = flatDistance(activeWp, feet)
        local wpDy = math.abs(activeWp.y - feet.y)
        local stairWp = nav.onStairs or (LocalNav.IsStairWaypoint ~= nil and LocalNav.IsStairWaypoint(nav))
        local wrongFloor = (not nav.onStairs) and wpFlat < 2.2 and wpDy > FLOOR_MISMATCH_DY
        local stairLocked = stairWp and wpFlat < 0.5 and wpDy > 1.05
        local lockWait = wrongFloor and FLOOR_LOCK.WAIT or FLOOR_LOCK.STAIR_WAIT
        if wrongFloor or stairLocked then
            nav.floorLockTimer = (nav.floorLockTimer or 0) + deltaTime
            if nav.floorLockTimer >= lockWait then
                nav.floorLockTimer = 0
                local lockedGoal = nav.pathGoal or goal
                local lockedCaller = nav.pathCallerGoal
                local lockedRedirected = nav.pathRedirected == true
                local lockedIsProbe = (nav.pathGoal ~= nil and nav.pathIsProbe == true)
                    or currentIsProbe
                    or (nav.probeGoal ~= nil and lockedGoal == nav.probeGoal)
                local isMoving = moving == true
                local lockElapsed = Clock.now - (nav.floorLockAt or -1e9)
                local nearCurAnchor = nav.floorLockAnchor ~= nil and flatDistance(nav.floorLockAnchor, feet) < 3.0
                local nearPrevAnchor = nav.floorLockPrevAnchor ~= nil and lockElapsed < FLOOR_LOCK.MEMORY_TTL
                    and flatDistance(nav.floorLockPrevAnchor, feet) < 3.0
                    and math.abs(nav.floorLockPrevAnchor.y - feet.y) <= FLOOR_MISMATCH_DY
                local sameGoalLock = nav.floorLockAnchor ~= nil and lockElapsed < 15.0
                    and math.abs(nav.floorLockAnchor.y - feet.y) <= FLOOR_MISMATCH_DY
                    and nav.floorLockGoal ~= nil
                    and nav.floorLockMoving == isMoving
                    and nav.floorLockIsProbe == lockedIsProbe
                    and ((isMoving and nav.floorLockOwner == taskOwner
                            and ((nav.floorLockTarget == nil and currentDeadEndTarget == nil)
                                or nav.floorLockTarget == currentDeadEndTarget))
                        or (not isMoving
                            and flatDistance(nav.floorLockGoal, lockedGoal) <= FLOOR_LOCK.GOAL_MATCH
                            and math.abs(nav.floorLockGoal.y - lockedGoal.y) <= FLOOR_MISMATCH_DY))
                local pocketActive = sameGoalLock and lockElapsed < FLOOR_LOCK.MEMORY_TTL
                    and (nav.floorLockEscaped == true or (nav.floorLockPocketEscapes or 0) > 0)
                    and flatDistance(nav.floorLockAnchor, feet) < ESCAPE_RANDOM_RADIUS + 0.5
                if sameGoalLock and nearCurAnchor then
                    nav.floorLockPocketEscapes = math.min((nav.floorLockPocketEscapes or 0) + 1, FLOOR_LOCK.GIVEUP_COUNT - 1)
                    nav.floorLockCount = math.min(1 + nav.floorLockPocketEscapes, FLOOR_LOCK.GIVEUP_COUNT)
                elseif pocketActive then
                    nav.floorLockPrevAnchor = nav.floorLockAnchor
                    local hops = (nav.floorLockSpotHops or 0) + 1
                    nav.floorLockSpotHops = hops
                    if nearPrevAnchor or hops >= 2 then
                        nav.floorLockPocketEscapes = math.min((nav.floorLockPocketEscapes or 0) + 1, FLOOR_LOCK.GIVEUP_COUNT - 1)
                        nav.floorLockCount = math.min(1 + nav.floorLockPocketEscapes, FLOOR_LOCK.GIVEUP_COUNT)
                    else
                        nav.floorLockCount = 1
                    end
                else
                    nav.floorLockPrevAnchor = nil
                    nav.floorLockPocketEscapes = 0
                    nav.floorLockSpotHops = 0
                    nav.floorLockCount = 1
                end
                nav.floorLockAnchor = feet
                nav.floorLockAt = Clock.now
                nav.floorLockGoal = lockedGoal
                nav.floorLockMoving = isMoving
                nav.floorLockOwner = taskOwner
                nav.floorLockTarget = currentDeadEndTarget
                nav.floorLockIsProbe = lockedIsProbe
                if nav.request ~= 0 then
                    NavMesh:CancelPath(nav.request)
                    nav.request = 0
                    nav.requestGoal = nil
                    nav.requestLogicalGoal = nil
                    nav.requestRedirected = false
                    nav.requestCallerGoal = nil
                    nav.requestId = 0
                    nav.requestIsProbe = false
                    nav.requestOwner = nil
                    nav.requestOwnerKey = nil
                    nav.requestTarget = nil
                end
                nav.path = {}
                nav.index = 1
                nav.pathGoal = nil
                nav.pathFrom = nil
                nav.pathCallerGoal = nil
                nav.pathRedirected = false
                nav.pathMoving = false
                nav.pathIsProbe = false
                nav.onStairs = false
                bot.steer.onStairs = false
                -- If the floor-locked path was a GetClosestReachable redirect, drop the redirect immediately and let
                -- the full planner try the original logical goal instead of blaming the untested original goal.
                if lockedRedirected then
                    nav.failedRedirectGoal = goal
                    nav.failedRedirectUntil = Clock.now + REDIRECT_FAIL_COOLDOWN
                    nav.floorLockCount = 0
                    nav.floorLockEscaped = false
                    nav.floorLockPrevAnchor = nil
                    nav.floorLockPocketEscapes = 0
                    nav.floorLockSpotHops = 0
                    nav.floorLockAnchor = nil
                    nav.floorLockGoal = nil
                    nav.floorLockMoving = nil
                    nav.floorLockOwner = nil
                    nav.floorLockTarget = nil
                    nav.floorLockIsProbe = nil
                    nav.floorLockRetryAt = nil
                    nav.stuck = true
                    nav.requestCooldown = 0
                    nav.retryTimer = 0
                    Stats.Add("navFloorLockRepaths")
                    steerToGoal(bot, transform, goal, goal, deltaTime, allowSprint, false, moving)
                    return
                end
                if nav.floorLockCount <= 2 then
                    nav.failed += 1
                    nav.stuck = true
                    if nav.floorLockCount >= 2 then
                        nav.requestCooldown = FLOOR_LOCK.REPATH_COOLDOWN
                        nav.floorLockRetryAt = Clock.now + FLOOR_LOCK.REPATH_COOLDOWN
                        nav.retryTimer = math.max(nav.retryTimer, FLOOR_LOCK.REPATH_COOLDOWN)
                        nav.floorLockEscaped = startEscapeMove(bot, feet) == true
                    else
                        nav.floorLockEscaped = false
                        nav.requestCooldown = 0
                        nav.floorLockRetryAt = nil
                    end
                    Stats.Add("navFloorLockRepaths")
                    steerToGoal(bot, transform, goal, goal, deltaTime, allowSprint, false, moving)
                    return
                elseif Clock.now >= (nav.floorLockEscapeAt or 0) then
                    local reachedGiveUp = wrongFloor and nav.floorLockCount >= FLOOR_LOCK.GIVEUP_COUNT
                    local backoff = reachedGiveUp and FLOOR_LOCK.GIVEUP_COOLDOWN or FLOOR_LOCK.ESCAPE_COOLDOWN
                    nav.floorLockEscapeAt = Clock.now + backoff
                    nav.floorLockRetryAt = Clock.now + backoff
                    nav.requestCooldown = backoff
                    nav.retryTimer = math.max(nav.retryTimer, backoff)
                    if reachedGiveUp then
                        local unreachGoal = lockedCaller or ((not nav.areaBypass) and callerGoal) or lockedGoal
                        nav.failed = math.max(nav.failed, 2)
                        nav.unreachable = unreachGoal
                        nav.unreachableOrig = unreachGoal
                        nav.unreachableMoving = isMoving
                        if isMoving then
                            nav.unreachableOther = unreachGoal
                            nav.unreachableOtherAt = Clock.now
                        elseif lockedCaller ~= nil then
                            nav.lastResultGoal = lockedCaller
                            nav.lastResultState = "failed"
                            nav.lastResultEnd = nil
                            nav.lastResultFloorLock = true
                        end
                    end
                    if not moving and flatDistance(lockedGoal, feet) < 10.0 then
                        if lockedIsProbe then
                            if currentIsProbe and lockedCaller == nav.probeGoal then
                                nav.lastResultGoal = nav.probeGoal
                                nav.lastResultState = "failed"
                                nav.lastResultEnd = nil
                                nav.lastResultFloorLock = true
                            end
                        else
                            BadGoals.Note(lockedGoal)
                        end
                    end
                    nav.floorLockEscaped = startEscapeMove(bot, feet) == true
                    steerToGoal(bot, transform, goal, goal, deltaTime, allowSprint, false, moving)
                    return
                else
                    local backoff = (wrongFloor and nav.floorLockCount >= FLOOR_LOCK.GIVEUP_COUNT)
                        and FLOOR_LOCK.GIVEUP_COOLDOWN or FLOOR_LOCK.REPATH_COOLDOWN
                    nav.floorLockRetryAt = math.max(nav.floorLockRetryAt or 0, Clock.now + backoff)
                    nav.requestCooldown = backoff
                    nav.retryTimer = math.max(nav.retryTimer, backoff)
                    steerToGoal(bot, transform, goal, goal, deltaTime, allowSprint, false, moving)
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
    if nav.index == #nav.path and flatDistance(waypoint, feet) < WAYPOINT_REACH and math.abs(waypoint.y - feet.y) <= FLOOR_MISMATCH_DY then
        -- End of a (partial) path: straight for the goal, with a brief retry cooldown so bots already inside the
        -- goal's arrival radius do not spam A* every tick. If this path was truncated at a concave OOB line,
        -- request a lateral in-bounds bypass instead of walking straight into Bounds.
        if nav.areaCutStub then
            nav.areaCutStub = false
            nav.areaBypassWanted = true
        end
        nav.path = {}
        nav.pathGoal = nil
        nav.pathFrom = nil
        nav.pathCallerGoal = nil
        nav.pathRedirected = false
        nav.pathMoving = false
        nav.pathIsProbe = false
        nav.pathOwner = nil
        nav.retryTimer = math.max(nav.retryTimer, goalDistance < PATH_END_NEAR_DIST and PATH_END_NEAR_RETRY or PATH_END_RETRY)
        nav.onStairs = false
        bot.steer.onStairs = false
        nav.floorLockTimer = 0
        steerToGoal(bot, transform, goal, goal, deltaTime, allowSprint, false, moving)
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
    -- Fall back to the raw waypoint if a lane or corner substitute sits on another floor relative to feet;
    -- otherwise Steering can pause at < 0.5 m waiting for a floor-lock repath that Navigator never starts.
    if steerGoal ~= waypoint and math.abs(steerGoal.y - feet.y) > FLOOR_MISMATCH_DY then
        steerGoal = waypoint
    end
    steerToGoal(bot, transform, goal, steerGoal, deltaTime, allowSprint, NavMesh:IsAvailable(), moving)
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
