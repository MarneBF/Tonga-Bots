-- Water: swimming out of it and not walking into it. Uses the game's water surface (NavMesh:GetWaterSurface) and swim
-- state (soldier.isSwimming). Needed because rays pass through water and the navmesh covers canal beds.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local BadGoals = require('BadGoals')

local Water = {}

-- The game's swim rule (DefaultSoldierPhysics.xml): swim from feet EnterSwimStateDepth under the surface until less than
-- ExitSwimStateDepth under it. So water is too deep to stand in where the ground is 1.4 m+ under the surface.
local SWIM_DEPTH = 1.4      -- EnterSwimStateDepth
local SWIM_EXIT_DEPTH = 0.8 -- ExitSwimStateDepth

local GROUND_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)

-- Out to 20 m first (cheap); far fallback rings only searched when a wide sheer-walled canal has no exit within 20 m.
local EXIT_DISTANCES = { 1.2, 2.0, 3.0, 4.5, 6.0, 8.0, 10.0, 12.5, 15.0, 17.5, 20.0 }
local EXIT_FAR_DISTANCES = { 25.0, 32.0 }
-- Intentional water crossing (gentle beach/riverbank toward a dry far-side goal, e.g. island lagoons / rivers):
-- StepIntoWater keeps sheer canal quays blocked; gentle beaches wade into deep water with lastDryY near/under surface.
local CROSSING_MIN_GOAL_DIST = 12.0  -- m minimum flat distance to far-side dry destination
local CROSSING_MAX_ENTRY_DROP = 0.20 -- m max lastDryY above water surface for gentle beach/bank entry
local CROSSING_FORWARD_DOT = 0.35    -- min cos(angle) toward destination for forward-hemisphere exits (~70 deg)
local CROSSING_STALL_TIME = 10.0     -- s without CROSSING_MIN_PROGRESS before aborting crossing to climb out anywhere
local CROSSING_MIN_PROGRESS = 4.0    -- m required progress toward destination to keep crossing active
local CROSSING_COOLDOWN = 15.0       -- s before retrying an aborted crossing
local CROSSING_GOAL_CHANGE = 8.0     -- m destination shift that invalidates an active crossing and its exit
local EXIT_SWIM_SPEED = 1.4          -- m/s conservative swim speed for distance-scaled exit timeout

-- The ground under the water at (x, z): cell (0.5 m) -> ground y, per level. Water doesn't move.
local GROUND_CACHE_MAX = 20000
local groundCache = {}
local groundCacheCount = 0
-- Shared relocation cache for BadGoals entries, invalidated on BadGoals.version so all bots share one snap search.
local relocatedBad = {}
local relocatedBadVersion = -1

function Water.Reset()
    groundCache = {}
    groundCacheCount = 0
    relocatedBad = {}
    relocatedBadVersion = -1
end

local function ray(from, to)
    return RaycastManager:Raycast(from, to, GROUND_FLAGS, 0.98)
end

-- The game's water surface at a point, or nil (none).
function Water.Surface(position)
    return NavMesh:GetWaterSurface(position)
end

-- The first ground under the surface at (x, z), from 2.5 m above max(fromY, surface) (lower starts inside stairs);
-- surface - 3 m when there is none.
local function groundUnder(x, fromY, z, surface)
    local key = string.format("%d:%d:%d", math.floor(x * 2), math.floor(z * 2), math.floor(fromY * 2))
    local cached = groundCache[key]
    if cached then
        return cached
    end
    local top = math.max(fromY, surface)
    local bottom = vector.create(x, surface - 3.0, z)
    local hit = ray(vector.create(x, top + 2.5, z), bottom)
    local ground = hit and hit.position.y or surface - 3.0
    -- Something higher than a step over the feet (a bridge over the canal): look again from under it, 1 m up. A miss
    -- from there means the ray started inside it (stairs ahead): the first ground stands.
    if hit and ground > top + 1.6 then
        local under = ray(vector.create(x, top + 1.0, z), bottom)
        if under then
            ground = under.position.y
        end
    end
    if groundCacheCount >= GROUND_CACHE_MAX then
        groundCache = {}
        groundCacheCount = 0
    end
    groundCache[key] = ground
    groundCacheCount += 1
    return ground
end

-- How deep the water is at (x, z) (surface minus the ground under it) and its surface; 0 where there is no water.
function Water.Depth(x, fromY, z)
    local surface = Water.Surface(vector.create(x, fromY, z))
    if not surface then
        return 0, nil
    end
    return surface - groundUnder(x, fromY, z, surface), surface
end

-- Water to swim in at (x, z) whose surface lies from 3 m below the feet to 2 m above them: a quay or slipway next to it
-- (or a swimmer's own water), not a bridge over it.
function Water.IsWaterAt(x, feetY, z)
    local depth, surface = Water.Depth(x, feetY, z)
    return surface ~= nil and depth >= SWIM_DEPTH and feetY - surface > -2.0 and feetY - surface < 3.0
end

-- In water to swim in now: the feet ExitSwimStateDepth+ under its surface (not 6 m+: a cellar below the water level),
-- over water too deep to stand in.
function Water.InWater(x, feetY, z)
    local depth, surface = Water.Depth(x, feetY, z)
    return surface ~= nil and depth >= SWIM_DEPTH and surface - feetY > SWIM_EXIT_DEPTH and surface - feetY < 6.0
end

-- A point whose ground is too deep under the game's water to stand on (a goal or waypoint out in the canal).
function Water.IsDeep(position)
    local surface = Water.Surface(position)
    return surface ~= nil and surface - position.y >= SWIM_DEPTH and surface - position.y < 8.0
end

-- Soldier navmesh ground within 2.5 m of `position`, not under deep water (ashore).
function Water.OnLand(position)
    local snap = NavMesh:Snap(position)
    return snap ~= nil and math.abs(snap.y - position.y) < 2.5 and not Water.IsDeep(snap)
end

-- Free space straight up from `at` to `height`.
local function headroom(at, height)
    return ray(at + vector.create(0, 0.3, 0), at + vector.create(0, height, 0)) == nil
end

local function isBadExit(state, x, landY, z)
    local ring = state.badExits
    if ring then
        for i = 1, #ring do
            local bad = ring[i]
            if bad and math.sqrt((x - bad.x) ^ 2 + (z - bad.z) ^ 2) < 2.8 and math.abs(landY - bad.y) < 1.0 then
                return true
            end
        end
    end
    return false
end

local function scanExits(feet, state, gdx, gdz, distances, minForwardDot)
    local best, bestScore = nil, math.huge
    for k = 0, 15 do
        local angle = 0.3926991 * k
        local dx, dz = math.cos(angle), math.sin(angle)
        local forwardDot = dx * gdx + dz * gdz
        if not minForwardDot or forwardDot >= minForwardDot then
        for _, distance in ipairs(distances) do
            local x, z = feet.x + dx * distance, feet.z + dz * distance
            local hit = ray(vector.create(x, feet.y + 2.5, z), vector.create(x, feet.y - 0.3, z))
            if hit and hit.normal.y >= 0.65 then
                local landY = hit.position.y
                local rise = landY - feet.y
                if rise >= 0.25 and rise <= 1.9 and not Water.InWater(x, landY, z) then
                    if isBadExit(state, x, landY, z) then
                        break -- tried it and didn't get out there
                    end
                    -- Room for the body above the ledge all the way: rays run 1 m past the spot, and a hit short of it
                    -- counts (a wall just in front of the land blocks the climb).
                    local walled = false
                    for _, above in ipairs({ 0.5, 1.2 }) do
                        local from = vector.create(feet.x, landY + above, feet.z)
                        local wall = ray(from, from + vector.create(dx * (distance + 1.0), 0, dz * (distance + 1.0)))
                        if wall and math.sqrt((wall.position.x - feet.x) ^ 2 + (wall.position.z - feet.z) ^ 2) < distance + 0.3 then
                            walled = true
                        end
                    end
                    local land = vector.create(x, landY, z)
                    if walled then
                        break -- a wall above the ledge this way: nothing further out either
                    end
                    -- Low ceiling beam/pipe over a flooded subway trench: skip this spot but keep scanning further
                    -- along the same ray for a dry ramp/staircase with full standing headroom.
                    if not headroom(land, 1.8) then
                        -- skip low-headroom spot and keep scanning along the trench
                    elseif not Water.OnLand(land) or Water.Depth(x, landY, z) >= SWIM_EXIT_DEPTH
                        or Water.IsWaterAt(x + dx * 0.9, landY, z + dz * 0.9) then
                        Stats.Add("swimExitsOffMesh")
                    else
                        -- Strongly prefer low slipways/stairs (rise <= 1.35 m) over steep sheer canal walls (~1.85 m).
                        local climbPenalty = rise > 1.35 and (rise - 1.35) * 20.0 or 0.0
                        local score = distance - 3.0 * forwardDot + climbPenalty
                        if score < bestScore then
                            best, bestScore = land, score
                        end
                        break -- the nearest land this way
                    end
                end
            end
        end
        end
    end
    return best
end

-- A spot to climb out: land 0.25-1.9 m above the swimmer's feet, flat, with no wall above the ledge on the way and room
-- to stand on it, within 20 m (falling back to 25-32 m for wide sheer-walled canals).
local function findExit(feet, state, gdx, gdz, minForwardDot)
    return scanExits(feet, state, gdx, gdz, EXIT_DISTANCES, minForwardDot)
        or scanExits(feet, state, gdx, gdz, EXIT_FAR_DISTANCES, minForwardDot)
end

-- The game's water at a ground point or within 1.5 m of it: a spot a bot can't stand on, or whose last step on the way
-- reaches out over the water.
local function waterNear(p)
    if Water.IsWaterAt(p.x, p.y, p.z) then
        return true
    end
    for _, offset in ipairs({ { 1.5, 0 }, { -1.5, 0 }, { 0, 1.5 }, { 0, -1.5 } }) do
        if Water.IsWaterAt(p.x + offset[1], p.y, p.z + offset[2]) then
            return true
        end
    end
    return false
end
Water.Near = waterNear

local DRY_GOAL_MAX_SNAPS = 24 -- hard NavMesh:Snap cap per bad-goal relocation
local DRY_GOAL_SAME_BAND_DY = 6.0 -- m vertical band where pulling at feet.y is attempted
local DRY_GOAL_BAD_STEPS = 16 -- m max pull distance for bad goals
local DRY_GOAL_DROP_MAX_STEPS = 12 -- m max ray distance for lower-floor drop probes
local DRY_GOAL_WATER_STEPS = 8 -- m max pull distance for water-adjacent goals
local DRY_GOAL_BAD_STRIDE = 2 -- m ray stride for same-band bad-goal pull
local DRY_GOAL_PROBE_STRIDE = 4 -- m ray stride for lower-floor and horizontal fallback probes
local DRY_GOAL_BAD_DY = 3.0 -- m vertical snap tolerance for bad-goal relocation at feet.y
local DRY_GOAL_FALLBACK_DY = 2.5 -- m vertical snap tolerance for lower-floor fallback
local DRY_GOAL_WATER_DY = 1.6 -- m vertical snap tolerance for water-adjacent goals
local DRY_GOAL_SNAP_FLAT = 1.0 -- m max horizontal snap drift
local DRY_GOAL_DROP_OFFSETS = { 3.5, 6.5 } -- m downward floor probes when a bad roof goal has no recorded belowY
local DRY_GOAL_RING_RADIUS = 6.0 -- m cardinal fallback ring around a bad goal (outside 3 m BadGoals radius)
local DRY_GOAL_RING_ANGLES = { 0.0, 1.570796, 3.141593, 4.712389 }

local function dryMeshAt(x, levelY, z, maxDy, snapsLeft)
    if snapsLeft <= 0 then
        return nil, 0
    end
    local query = vector.create(x, levelY + 0.5, z)
    local onMesh = NavMesh:Snap(query)
    snapsLeft -= 1
    if onMesh and math.abs(onMesh.y - levelY) <= maxDy
        and math.sqrt((onMesh.x - query.x) ^ 2 + (onMesh.z - query.z) ^ 2) <= DRY_GOAL_SNAP_FLAT
        and not Water.IsDeep(onMesh) and not waterNear(onMesh) and not BadGoals.Near(onMesh) then
        return onMesh, snapsLeft
    end
    return nil, snapsLeft
end

local function findDryAlongRay(goal, ux, uz, startStep, maxSteps, stride, levelY, maxDy, snapsLeft)
    for step = startStep, maxSteps, stride do
        if snapsLeft <= 0 then
            break
        end
        local onMesh
        onMesh, snapsLeft = dryMeshAt(goal.x + ux * step, levelY, goal.z + uz * step, maxDy, snapsLeft)
        if onMesh then
            return onMesh, step, snapsLeft
        end
    end
    return nil, 0, snapsLeft
end

local function findDryInRing(goal, feet, levelY, maxDy, snapsLeft)
    local best, bestDist = nil, math.huge
    for aIdx = 1, #DRY_GOAL_RING_ANGLES do
        if snapsLeft <= 0 then
            break
        end
        local angle = DRY_GOAL_RING_ANGLES[aIdx]
        local onMesh
        onMesh, snapsLeft = dryMeshAt(
            goal.x + math.cos(angle) * DRY_GOAL_RING_RADIUS,
            levelY,
            goal.z + math.sin(angle) * DRY_GOAL_RING_RADIUS,
            maxDy,
            snapsLeft
        )
        if onMesh then
            local dist = math.sqrt((onMesh.x - feet.x) ^ 2 + (onMesh.z - feet.z) ^ 2)
            if dist < bestDist then
                best = onMesh
                bestDist = dist
            end
        end
    end
    if best then
        return best, DRY_GOAL_RING_RADIUS, snapsLeft
    end
    return nil, 0, snapsLeft
end

-- A goal bots can stand on: one by the water (up to 8 m, at the goal's height) or on the BadGoals list (up to 16 m,
-- falling back to a lower walkable floor when the bot is on a distant slope) is pulled onto dry navmesh. Cached per
-- bot and shared across bots per BadGoals.version; a swimmer's goal is left alone.
function Water.DryGoal(bot, feet, goal)
    local water = bot.steer.water
    if (water.swimTime or 0) >= 1.0 then
        return goal
    end
    -- A bot on the goal's own floor near it keeps the goal: the bad-goal mark may have come from bots below it.
    if math.abs(feet.y - goal.y) <= 2.5 and math.sqrt((goal.x - feet.x) ^ 2 + (goal.z - feet.z) ^ 2) < 12
        and BadGoals.Near(goal) and not waterNear(goal) then
        return goal
    end
    local cache = water.dryGoal
    if cache and cache.version == BadGoals.version and math.sqrt((goal.x - cache.goal.x) ^ 2 + (goal.z - cache.goal.z) ^ 2) < 0.5
        and math.abs(goal.y - cache.goal.y) < 1.0 then
        return cache.dry
    end
    cache = { goal = goal, dry = goal, version = BadGoals.version }
    water.dryGoal = cache
    local bad = BadGoals.Near(goal)
    if not bad and not waterNear(goal) then
        return goal
    end
    local dx, dz = feet.x - goal.x, feet.z - goal.z
    local length = math.sqrt(dx * dx + dz * dz)
    if length < 1 then
        return goal
    end
    local badKey = nil
    local belowY = nil
    local sameBand = false
    if bad then
        if relocatedBadVersion ~= BadGoals.version then
            relocatedBad = {}
            relocatedBadVersion = BadGoals.version
        end
        belowY = BadGoals.BelowY and BadGoals.BelowY(goal) or nil
        sameBand = math.abs(feet.y - goal.y) <= DRY_GOAL_SAME_BAND_DY
        local gx, gy, gz = math.floor(goal.x + 0.5), math.floor(goal.y + 0.5), math.floor(goal.z + 0.5)
        -- (The search runs from the goal toward this bot, so the spot found depends on the side it comes from: share it
        -- only with bots in the same quadrant around the goal, or one coming from the far side gets a spot behind a wall.)
        local q = (dx >= 0 and 1 or 0) + (dz >= 0 and 2 or 0)
        if belowY then
            badKey = string.format("B:%d:%d:%d:%d", q, gx, gy, gz)
        elseif sameBand then
            badKey = string.format("S:%d:%d:%d:%d:%d", q, math.floor(feet.y * 0.25 + 0.5), gx, gy, gz)
        else
            badKey = string.format("D:%d:%d:%d:%d", q, gx, gy, gz)
        end
        local shared = relocatedBad[badKey]
        if shared ~= nil then
            if shared then
                cache.dry = shared
                Stats.Add("goalsOffBad")
                return shared
            end
            Stats.Add("badGoalsNoMove")
            return goal
        end
    end
    local ux, uz = dx / length, dz / length
    local moved, step = nil, 0
    if not bad then
        moved, step = findDryAlongRay(goal, ux, uz, 1, math.min(DRY_GOAL_WATER_STEPS, length), 1, goal.y, DRY_GOAL_WATER_DY, DRY_GOAL_WATER_STEPS)
    else
        local snapsLeft = DRY_GOAL_MAX_SNAPS
        local maxSteps = math.min(DRY_GOAL_BAD_STEPS, length)
        -- Proven unreachable roof/ledge (BadGoals.BelowY when available): relocate onto the recorded floor beneath it first.
        if belowY then
            moved, step, snapsLeft = findDryAlongRay(goal, ux, uz, 0, maxSteps, DRY_GOAL_PROBE_STRIDE, belowY, DRY_GOAL_FALLBACK_DY, snapsLeft)
            if not moved then
                moved, step, snapsLeft = findDryInRing(goal, feet, belowY, DRY_GOAL_FALLBACK_DY, snapsLeft)
            end
        end
        -- Pull bad goals back to the bot's floor when within vertical band.
        if not moved and sameBand then
            moved, step, snapsLeft = findDryAlongRay(goal, ux, uz, DRY_GOAL_BAD_STRIDE, maxSteps, DRY_GOAL_BAD_STRIDE, feet.y, DRY_GOAL_BAD_DY, snapsLeft)
        end
        -- Probe lower floor bands near the goal so elevated bad goals without a recorded belowY drop to walkable ground
        -- instead of sliding onto another disconnected spot on the same roof.
        if not moved then
            local dropMax = math.min(DRY_GOAL_DROP_MAX_STEPS, length)
            for i = 1, #DRY_GOAL_DROP_OFFSETS do
                if snapsLeft <= 0 then
                    break
                end
                local probeY = goal.y - DRY_GOAL_DROP_OFFSETS[i]
                moved, step, snapsLeft = findDryAlongRay(goal, ux, uz, 0, dropMax, DRY_GOAL_PROBE_STRIDE, probeY, DRY_GOAL_FALLBACK_DY, snapsLeft)
                if not moved then
                    moved, step, snapsLeft = findDryInRing(goal, feet, probeY, DRY_GOAL_FALLBACK_DY, snapsLeft)
                end
                if moved then
                    break
                end
            end
        end
        -- Horizontal fallback around goal.y for non-roof bad goals on a distant slope.
        if not moved and snapsLeft > 0 then
            moved, step, snapsLeft = findDryAlongRay(goal, ux, uz, DRY_GOAL_PROBE_STRIDE, maxSteps, DRY_GOAL_PROBE_STRIDE, goal.y, DRY_GOAL_FALLBACK_DY, snapsLeft)
            if not moved then
                moved, step = findDryInRing(goal, feet, goal.y, DRY_GOAL_FALLBACK_DY, snapsLeft)
            end
        end
        relocatedBad[badKey] = moved or false
    end
    if moved then
        cache.dry = moved
        Stats.Add(bad and "goalsOffBad" or "goalsOffWater")
        Log.Limited(bad and "bad goal moved" or "dry goal", string.format("%s: goal [%.1f, %.1f, %.1f] is %s - moved %d m toward the bot, to [%.1f, %.1f, %.1f]",
            bot.name, goal.x, goal.y, goal.z, bad and "one bots couldn't reach" or "by the water", math.floor(step + 0.5), moved.x, moved.y, moved.z))
        return moved
    end
    Stats.Add(bad and "badGoalsNoMove" or "goalsInWater")
    return goal
end

-- Per-bot water state, kept in the steering state.
function Water.NewState()
    return { swimming = false, swimTime = 0.0, sampleTimer = 0.0, lastSwimAt = -1e9, lastDryY = nil,
        exit = nil, exitTime = 0.0, exitStartDist = 0.0, exitJumps = 0, exitSearch = 0.0, badExits = nil, badExitIdx = 0,
        crossing = false, crossingWet = false, crossingGoal = nil, crossingFromNav = false,
        crossingBest = math.huge, crossingProgressAt = 0.0, crossingCooldownUntil = 0.0 }
end

local function clearCrossing(water)
    water.crossing = false
    water.crossingWet = false
    water.crossingGoal = nil
    water.crossingFromNav = false
    water.crossingBest = math.huge
    water.crossingProgressAt = 0.0
end

-- Drops an active water crossing and any crossing-selected exit when the bot's navigation task is cancelled.
function Water.CancelCrossing(water)
    if not water or not water.crossing then
        return
    end
    clearCrossing(water)
    water.exit = nil
    water.exitStartDist = 0.0
    water.exitSearch = 0.0
end

-- True when the current nav state has no complete dry land path to `dest` (failed/empty path, seabed waypoints
-- dipping under deep water, or a partial path that stops at the near shoreline far short of `dest`).
local function pathNeedsCrossing(nav, goal, dest, surface)
    if not nav or not nav.path or #nav.path == 0 or (nav.failed or 0) >= 1 then
        return true
    end
    if surface and goal and (surface - goal.y) >= SWIM_DEPTH then
        return true
    end
    local idx = nav.index or 1
    local wp = nav.path[idx]
    if wp and Water.IsDeep(wp) then
        return true
    end
    local nextWp = nav.path[idx + 1]
    if nextWp and Water.IsDeep(nextWp) then
        return true
    end
    local lastWp = nav.path[#nav.path]
    if lastWp and dest then
        local remSq = (lastWp.x - dest.x) ^ 2 + (lastWp.z - dest.z) ^ 2
        if remSq >= CROSSING_MIN_GOAL_DIST * CROSSING_MIN_GOAL_DIST then
            return true
        end
    end
    return false
end

-- Every 0.25 s (not in a vehicle): the game's swim state. A swim counts at once (swimTime 1 s+); a dry sample ends it.
function Water.Sample(bot, water, feet, deltaTime)
    water.sampleTimer = (water.sampleTimer or 0) - deltaTime
    if water.sampleTimer > 0 then
        return
    end
    water.sampleTimer = 0.25
    local soldier = bot.player.soldier
    local swimming = soldier ~= nil and soldier.isSwimming == true
    local wasSwimming = (water.swimTime or 0) >= 1.0
    water.swimTime = swimming and math.max((water.swimTime or 0) + 0.25, 1.0) or 0
    if swimming then
        if not wasSwimming and Clock.now - water.lastSwimAt > 5 then
            -- A new swim only after 5 s out of the water (a swimmer by the wall drops in and out of the state).
            Stats.Add("swims")
            Log.Limited("swim", string.format("%s swimming at [%.1f, %.1f, %.1f]", bot.name, feet.x, feet.y, feet.z))
        end
        water.lastSwimAt = Clock.now
    end
    water.swimming = swimming
end

-- While in the water: the exit to steer at instead of `goal`, or nil.
function Water.Steer(bot, water, feet, goal, deltaTime)
    -- In the water until 5 s after the last swim state: against a quay wall the state drops out.
    local depth, surface = Water.Depth(feet.x, feet.y, feet.z)
    local feetInWater = surface ~= nil and depth >= SWIM_DEPTH and surface - feet.y > SWIM_EXIT_DEPTH and surface - feet.y < 6.0
    local inWater = (water.swimTime or 0) >= 1.0 or feetInWater or Clock.now - water.lastSwimAt < 5
    -- Record the last dry ground elevation (excluding mid-air drops over deep water) so sheer canal quays stay
    -- distinguishable from gentle sandy beaches even when a bot wades down a slope without triggering StepIntoWater.
    if not inWater and (not surface or depth < SWIM_DEPTH) then
        water.lastDryY = feet.y
    end
    local oob = bot and bot.bounds and bot.bounds.outside == true
    local team = bot and bot.player and bot.player.teamId
    local nav = bot and bot.nav
    local hasNavGoal = nav ~= nil and nav.goal ~= nil
    local liveDest = (nav and nav.liveGoal) or goal
    if water.crossing then
        local cGoal = water.crossingGoal
        local navCancelled = water.crossingFromNav and not hasNavGoal
        local goalChanged = not liveDest or (cGoal ~= nil
            and math.sqrt((liveDest.x - cGoal.x) ^ 2 + (liveDest.z - cGoal.z) ^ 2) > CROSSING_GOAL_CHANGE)
        local cDist = cGoal and math.sqrt((cGoal.x - feet.x) ^ 2 + (cGoal.z - feet.z) ^ 2) or 0
        if oob or not cGoal or navCancelled or goalChanged or Water.IsDeep(cGoal) or cDist < 6.0
            or (team ~= nil and Game:IsOutsideCombatArea(cGoal, team)) then
            clearCrossing(water)
            if navCancelled or goalChanged then
                water.exit = nil
                water.exitStartDist = 0.0
                water.exitSearch = 0.0
            end
        elseif inWater then
            water.crossingWet = true
            if cDist <= (water.crossingBest or math.huge) - CROSSING_MIN_PROGRESS then
                water.crossingBest = cDist
                water.crossingProgressAt = Clock.now
            elseif Clock.now - (water.crossingProgressAt or Clock.now) > CROSSING_STALL_TIME then
                clearCrossing(water)
                water.crossingCooldownUntil = Clock.now + CROSSING_COOLDOWN
                water.exit = nil
                water.exitSearch = 0
                Stats.Add("waterCrossingsAborted")
            end
        elseif water.crossingWet then
            clearCrossing(water)
            Stats.Add("waterCrossingsDone")
        elseif Clock.now - (water.crossingProgressAt or Clock.now) > CROSSING_STALL_TIME then
            clearCrossing(water)
        end
    end
    if not water.crossing and inWater and not water.exit and not oob and Clock.now >= (water.crossingCooldownUntil or 0) then
        -- Gentle beach waders descend smoothly below the 0.6 m StepIntoWater drop threshold: start crossing here
        -- instead of letting 360-deg findExit yank them back onto the beach they just left.
        local dest = liveDest
        if dest and not Water.IsDeep(dest)
            and (not team or not Game:IsOutsideCombatArea(dest, team)) then
            local distToDest = math.sqrt((dest.x - feet.x) ^ 2 + (dest.z - feet.z) ^ 2)
            local gentleEntry = water.lastDryY == nil or not surface
                or (water.lastDryY - surface) <= CROSSING_MAX_ENTRY_DROP
            if distToDest >= CROSSING_MIN_GOAL_DIST and gentleEntry
                and pathNeedsCrossing(nav, goal, dest, surface) then
                water.crossing = true
                water.crossingWet = true
                water.crossingGoal = dest
                water.crossingFromNav = hasNavGoal
                water.crossingBest = distToDest
                water.crossingProgressAt = Clock.now
                Stats.Add("waterCrossingsStarted")
                Log.Limited("water crossing", string.format("%s swimming across water from [%.1f, %.1f, %.1f] toward [%.1f, %.1f, %.1f] (%.0f m)",
                    bot.name, feet.x, feet.y, feet.z, dest.x, dest.y, dest.z, distToDest))
            end
        end
    end

    local exit = water.exit
    if exit then
        water.exitTime += deltaTime
        local flatToExit = math.sqrt((exit.x - feet.x) ^ 2 + (exit.z - feet.z) ^ 2)
        local isSwimming = (water.swimTime or 0) >= 1.0
        local onExitLedge = not isSwimming and flatToExit <= 1.2 and feet.y >= exit.y - 0.25
        local aboveExitLedge = not isSwimming and not feetInWater and feet.y > exit.y + 0.15
        -- Require actually stepping onto the exit ledge (not swimming, horizontally on it, at ledge height) so
        -- shallow flooded ramps don't clear on tick 1 far away, while holding on a shallow wet ledge where
        -- Water.InWater stays true still counts as climbed out instead of blacklisting the exit on timeout.
        local climbedOut = not inWater or onExitLedge or aboveExitLedge
        local exitLimit = math.max(8.0, (water.exitStartDist or 0) / EXIT_SWIM_SPEED + 4.0)
        if climbedOut then
            water.exit = nil
            water.exitStartDist = 0.0
            water.lastSwimAt = -1e9
            if water.crossing then
                clearCrossing(water)
                Stats.Add("waterCrossingsDone")
            end
            if not feetInWater then
                water.badExits = nil
                water.badExitIdx = 0
            end
            bot.nav.stuck = true -- re-plan from the land
            Stats.Add("swimExitsOut")
            Log.Limited("swim out", string.format("%s climbed out of the water at [%.1f, %.1f, %.1f] after %.1f s (%d jumps, %s)", bot.name,
                feet.x, feet.y, feet.z, water.exitTime, water.exitJumps, not inWater and "out elsewhere" or "up on the exit's height"))
            return nil
        elseif water.exitTime > exitLimit then
            water.exit = nil
            water.exitStartDist = 0.0
            water.exitSearch = 0
            -- Never blacklist a valid swim exit if the bot reached the ledge and is no longer swimming.
            if not isSwimming and flatToExit <= 1.6 and feet.y >= exit.y - 0.30 then
                bot.nav.stuck = true
            else
                water.badExits = water.badExits or {}
                local bidx = ((water.badExitIdx or 0) % 4) + 1
                water.badExits[bidx] = exit
                water.badExitIdx = bidx
                Stats.Add("swimExitsGivenUp")
                Log.Limited("swim give up", string.format("%s: no way out of the water at [%.1f, %.1f, %.1f] after %.0f s (%.1f m from it, %d jumps) - trying another",
                    bot.name, exit.x, exit.y, exit.z, exitLimit, flatToExit, water.exitJumps))
            end
        else
            return exit
        end
    end

    water.exitSearch -= deltaTime -- (counted down out of the water too)
    if not inWater then
        return nil
    end
    if water.exitSearch > 0 then
        return water.crossing and water.crossingGoal or nil
    end
    water.exitSearch = 1.0
    local aimGoal = (water.crossing and water.crossingGoal) or goal
    local gdx, gdz = 0, 0
    if aimGoal then
        gdx, gdz = aimGoal.x - feet.x, aimGoal.z - feet.z
        local length = math.sqrt(gdx * gdx + gdz * gdz)
        if length > 1e-3 then
            gdx, gdz = gdx / length, gdz / length
        end
    end
    local minForwardDot = water.crossing and CROSSING_FORWARD_DOT or nil
    exit = findExit(feet, water, gdx, gdz, minForwardDot)
    if not exit then
        if water.crossing then
            return water.crossingGoal
        end
        Stats.Add("swimExitNone")
        return nil
    end
    local exitDist = math.sqrt((exit.x - feet.x) ^ 2 + (exit.z - feet.z) ^ 2)
    water.exit, water.exitTime, water.exitStartDist, water.exitJumps = exit, 0.0, exitDist, 0
    Stats.Add("swimExitsFound")
    Log.Limited("swim exit", string.format("%s swimming at [%.1f, %.1f, %.1f] - climbing out at [%.1f, %.1f, %.1f] (%.1f m away, ledge %.2f m above the feet)",
        bot.name, feet.x, feet.y, feet.z, exit.x, exit.y, exit.z, exitDist, exit.y - feet.y))
    return exit
end

-- The vault at the ledge: within 2 m of the exit and facing it.
function Water.ExitJump(water, feet, facing)
    local exit = water.exit
    if not exit then
        return false
    end
    local toExit = math.sqrt((exit.x - feet.x) ^ 2 + (exit.z - feet.z) ^ 2)
    if toExit < 2.0 and facing > 0.7 then
        water.exitJumps += 1
        Stats.Add("swimExitVaults")
        return true
    end
    return false
end

-- On land: the next 1.5 m along (dx, dz) is deep water with the ground dropping 0.6 m+ below the feet. A navmesh path
-- whose next point is dry by the game's water is trusted (rays miss piers and walkways).
function Water.StepIntoWater(feet, dx, dz, goal, goalY, trustPath)
    if trustPath and goalY then
        local surface = Water.Surface(vector.create(goal.x, goalY, goal.z))
        if not surface or surface - goalY < SWIM_DEPTH then
            return false -- a dry path: the next point is not 1.4 m+ under the game's water
        end
    end
    local x, z = feet.x + dx * 1.5, feet.z + dz * 1.5
    if Water.InWater(feet.x, feet.y, feet.z) or not Water.IsWaterAt(x, feet.y, z) then
        return false
    end
    -- (From 1.5 m up: from 0.5 m, rising steps ahead were missed and read as a drop.)
    return ray(vector.create(x, feet.y + 1.5, z), vector.create(x, feet.y - 0.6, z)) == nil
end

return Water
