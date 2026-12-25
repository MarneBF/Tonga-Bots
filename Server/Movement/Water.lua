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
local EXIT_SEARCH_RADIUS = EXIT_FAR_DISTANCES[#EXIT_FAR_DISTANCES] -- m
-- Intentional water crossing (gentle beach/riverbank toward a dry far-side goal, e.g. island lagoons / rivers):
-- StepIntoWater keeps sheer canal quays blocked; gentle beaches wade into deep water with lastDryY near/under surface.
local CROSSING_MIN_GOAL_DIST = 12.0  -- m minimum flat distance to far-side dry destination
local CROSSING_MAX_ENTRY_DROP = 0.20 -- m max lastDryY above water surface for gentle beach/bank entry
local CROSSING_FORWARD_DOT = 0.35    -- min cos(angle) toward destination for forward-hemisphere exits (~70 deg)
local CROSSING_STALL_TIME = 10.0     -- s without CROSSING_MIN_PROGRESS before aborting crossing to climb out anywhere
local CROSSING_MIN_PROGRESS = 4.0    -- m required progress toward destination to keep crossing active
local CROSSING_COOLDOWN = 15.0       -- s before retrying an aborted crossing
local CROSSING_GOAL_CHANGE = 8.0     -- m destination shift that invalidates an active crossing and its exit
local CROSSING_ARRIVAL = 6.0 -- m from destination to switch back to a local climb
local CROSSING_HANDOFF = 1.0 -- s to retain the stall deadline across short interruptions
local SWIM_GRACE = 5.0 -- s to keep trying a ledge if the swim state drops out
local EXIT_SEARCH_INTERVAL = 1.0 -- s between exit sweeps, including after crossing cancellation
local EXIT_MIN_TIME = 8.0 -- s minimum total budget, separate from stalled approaches and failed climbs
local EXIT_CLIMB_TIME = 4.0 -- s allowed to climb after the swim
local EXIT_JUMP_RANGE = 2.0 -- m horizontally from the ledge
local EXIT_MIN_PROGRESS = 1.0 -- m closer to the selected ledge to renew the approach
local EXIT_STALL_TIME = 5.0 -- s of steering without progress before the first vault
local EXIT_PROBE_HEIGHTS = { 0.5, 1.2 } -- m above ledge
local EXIT_SWIM_SPEED = 1.4          -- m/s conservative swim speed for distance-scaled exit timeout
local EXIT_MESH_RADIUS = 4.5 -- m horizontal tolerance for a local bank (accepts quay steps off street mesh, rejects reefs)
local EXIT_STEEP_RISE = 1.35 -- m above the feet, prefer lower ramps in the same search
local EXIT_WET_TOLERANCE = 0.10 -- m below the ledge when the water still covers the feet
local EXIT_SETTLE_TIME = 0.60 -- s to confirm a wet landing or bridge a brief gap in depth readings
local EXIT_STEEP_JUMPS = 3 -- attempts against a high lip before trying another exit
local EXIT_JUMP_SETTLE = 0.75 -- s for the last vault to take effect before giving up
local EXIT_RETRY = 15.0 -- s before trying a failed ledge again
local EXIT_SPOT_RADIUS = 2.8 -- m around an unsuccessful approach
local EXIT_WALL_RADIUS = 5.0 -- m along a high bank to avoid retrying the same failed climb
local EXIT_LOWER_STEP = 0.25 -- m lower than a failed wall to count as a different bank
local LANDING_TOLERANCE = 2.5 -- m from the selected exit to count a landing on that bank
local REENTRY_RADIUS = 5.0 -- m around a recently climbed bank after slipping back into the channel
local EXIT_HEIGHT_BAND = 1.0 -- m vertical separation between distinct banks
local EXIT_HISTORY_SIZE = 4 -- per swimmer, for each of the failed climb and recent landing histories
local EXIT_TIER_STEEP = 1 -- tier penalty for steep bank rise (> EXIT_STEEP_RISE)
local EXIT_TIER_DISCONNECTED = 2 -- tier penalty for bank confirmed unreachable from aimGoal
local EXIT_TIER_NONE = 4 -- sentinel tier worse than disconnected steep (3)
local EXIT_SCANS_PER_TICK_CAP = 2 -- max full exit sweeps per tick to prevent 64-bot same-frame ray spikes

-- The ground under the water at (x, z): cell (0.5 m) -> ground y, per level. Water doesn't move.
local GROUND_CACHE_MAX = 20000
local groundCache = {}
local groundCacheCount = 0
-- Shared relocation cache for BadGoals entries, invalidated on BadGoals.version so all bots share one snap search.
local relocatedBad = {}
local relocatedBadVersion = -1
local blockedExitDirections = {} -- scratch space shared by the two rings of one synchronous sweep
local exitScanFrameAt = -1e9
local exitScansThisTick = 0
local exitScanPass = 1
local exitScanMoreInPass = false
local exitScanPrevMore = false

function Water.Reset()
    groundCache = {}
    groundCacheCount = 0
    relocatedBad = {}
    relocatedBadVersion = -1
    blockedExitDirections = {}
    exitScanFrameAt = -1e9
    exitScansThisTick = 0
    exitScanPass = 1
    exitScanMoreInPass = false
    exitScanPrevMore = false
end

-- Order-independent fair round-robin tick cap: every ready swimmer scans once per pass
-- (water.exitScanPass ~= exitScanPass) before the pass advances, capped at EXIT_SCANS_PER_TICK_CAP
-- per tick. Guarantees zero starvation under recycled slot IDs, reversed bot order, or id == 0,
-- while adding zero delay for uncontested swimmers.
local function claimExitSearchSlot(water)
    local now = Clock.now
    if now ~= exitScanFrameAt then
        exitScanFrameAt = now
        exitScanPrevMore = exitScanMoreInPass
        exitScanMoreInPass = false
        exitScansThisTick = 0
    end
    if water.exitScanPass == exitScanPass then
        if exitScansThisTick == 0 and not exitScanPrevMore then
            exitScanPass += 1
        else
            return false
        end
    end
    if exitScansThisTick >= EXIT_SCANS_PER_TICK_CAP then
        exitScanMoreInPass = true
        return false
    end
    exitScansThisTick += 1
    water.exitScanPass = exitScanPass
    water.exitSearch = EXIT_SEARCH_INTERVAL
    return true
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

local function landSnap(position)
    local snap = NavMesh:Snap(position)
    if snap and math.abs(snap.y - position.y) < 2.5 and not Water.IsDeep(snap) then
        return snap
    end
    return nil
end

-- Spawns and vehicles only require a matching ground height.
function Water.OnLand(position)
    return landSnap(position) ~= nil
end

-- A reef can snap to an island hundreds of metres away at the same elevation.
local function bankDistanceSq(position)
    local snap = landSnap(position)
    if not snap then
        return nil
    end
    return (snap.x - position.x) ^ 2 + (snap.z - position.z) ^ 2
end

-- Free space straight up from `at` to `height`.
local function headroom(at, height)
    return ray(at + vector.create(0, 0.3, 0), at + vector.create(0, height, 0)) == nil
end

local function confirmedUnreachable(from, to)
    if not NavMesh or NavMesh.IsReachable == nil then
        return false
    end
    local ok, onMesh = NavMesh:IsReachable(from, to)
    return onMesh == true and not ok
end

local function flatDistance(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

local function isBadExit(state, x, landY, z)
    local ring = state.badExits
    if ring then
        for i = 1, #ring do
            local bad = ring[i]
            if bad and Clock.now < bad.retryAt then
                local spot = bad.spot
                if (x - spot.x) ^ 2 + (z - spot.z) ^ 2 < bad.radius ^ 2 and math.abs(landY - spot.y) < EXIT_HEIGHT_BAND
                    and (not bad.steep or landY > spot.y - EXIT_LOWER_STEP) then
                    return true
                end
            end
        end
    end
    return false
end

local function recentLanding(landings, x, y, z)
    for i = 1, #landings do
        local entry = landings[i]
        local spot = entry.spot
        if Clock.now < entry.retryAt and math.abs(y - spot.y) < EXIT_HEIGHT_BAND
            and (x - spot.x) ^ 2 + (z - spot.z) ^ 2 < REENTRY_RADIUS ^ 2 then
            return true
        end
    end
    return false
end

local function scanExits(feet, state, gdx, gdz, distances, minForwardDot, team, aimGoal)
    local best, bestScore = nil, math.huge
    local bestTier = EXIT_TIER_NONE
    local landings = state.crossing and state.landings
    for k = 0, 15 do
        if distances == EXIT_DISTANCES then
            blockedExitDirections[k] = false
        end
        local angle = 0.3926991 * k
        local dx, dz = math.cos(angle), math.sin(angle)
        local forwardDot = dx * gdx + dz * gdz
        if not blockedExitDirections[k] and (not minForwardDot or forwardDot >= minForwardDot) then
            local skippedY
            for _, distance in ipairs(distances) do
                local x, z = feet.x + dx * distance, feet.z + dz * distance
                local hit = ray(vector.create(x, feet.y + 2.5, z), vector.create(x, feet.y - 0.3, z))
                local previousY = skippedY
                skippedY = nil
                if hit and hit.normal.y >= 0.65 then
                    local landY = hit.position.y
                    local rise = landY - feet.y
                    local ledge = rise >= 0.25 and rise <= 1.9 and not Water.InWater(x, landY, z)
                    if ledge and landings and ((previousY and math.abs(previousY - landY) < EXIT_HEIGHT_BAND)
                        or recentLanding(landings, x, landY, z)) then
                        -- Skip the continuous lip, but allow a separate bank after the next gap.
                        skippedY = landY
                        Stats.Add("swimRepeatExitSkips")
                    elseif ledge then
                        local steep = rise > EXIT_STEEP_RISE
                        if isBadExit(state, x, landY, z) then
                            -- The far ring must not pick the top of the same wall behind a failed lip.
                            blockedExitDirections[k] = true
                            break
                        end
                        -- Room for the body above the ledge all the way: rays run 1 m past the spot, and a hit short of it
                        -- counts (a wall just in front of the land blocks the climb).
                        local walled = false
                        for _, above in ipairs(EXIT_PROBE_HEIGHTS) do
                            local from = vector.create(feet.x, landY + above, feet.z)
                            local wall = ray(from, from + vector.create(dx * (distance + 1.0), 0, dz * (distance + 1.0)))
                            if wall and math.sqrt((wall.position.x - feet.x) ^ 2 + (wall.position.z - feet.z) ^ 2) < distance + 0.3 then
                                walled = true
                            end
                        end
                        local land = vector.create(x, landY, z)
                        if walled then
                            blockedExitDirections[k] = true
                            break -- a wall above the ledge this way: nothing further out either
                        end
                        -- Low ceiling beam/pipe over a flooded subway trench: skip this spot but keep scanning further
                        -- along the same ray for a dry ramp/staircase with full standing headroom.
                        local clear = headroom(land, 1.8)
                        local meshSq = clear and bankDistanceSq(land)
                        if not clear then
                            -- skip low-headroom spot and keep scanning along the trench
                        elseif meshSq and meshSq > (EXIT_SEARCH_RADIUS + EXIT_MESH_RADIUS) ^ 2 then
                            -- The nearest mesh is beyond the rest of this ray, including the far ring.
                            blockedExitDirections[k] = true
                            Stats.Add("swimExitRemoteSnaps")
                            break
                        elseif not meshSq or meshSq > EXIT_MESH_RADIUS ^ 2 or Water.Depth(x, landY, z) >= SWIM_EXIT_DEPTH
                            or Water.IsWaterAt(x + dx * 0.9, landY, z + dz * 0.9) then
                            Stats.Add("swimExitsOffMesh")
                        else
                            -- Priority: connected gentle (0) > connected steep (1) > disconnected gentle (2) > disconnected steep (3).
                            if not team or not Game:IsOutsideCombatArea(land, team) then
                                local disconnected = aimGoal ~= nil and confirmedUnreachable(land, aimGoal)
                                local climbPenalty = steep and (rise - EXIT_STEEP_RISE) * 20.0 or 0.0
                                local score = distance - 3.0 * forwardDot + climbPenalty
                                if disconnected then
                                    Stats.Add("swimExitDisconnectedPenalties")
                                end
                                local tier = (disconnected and EXIT_TIER_DISCONNECTED or 0) + (steep and EXIT_TIER_STEEP or 0)
                                local better = (tier < bestTier) or (tier == bestTier and score < bestScore)
                                if better then
                                    best, bestScore, bestTier = land, score, tier
                                end
                            end
                            blockedExitDirections[k] = true
                            break -- the nearest land this way (far ring must not leap over this bank)
                        end
                    end
                end
            end
        end
    end
    return best, bestTier
end

-- A spot to climb out: land 0.25-1.9 m above the swimmer's feet, flat, with no wall above the ledge on the way and room
-- to stand on it, within 20 m (falling back to 25-32 m for wide sheer-walled canals or when the only near bank is
-- disconnected from the bot's goal).
local function findExit(feet, state, gdx, gdz, minForwardDot, team, aimGoal)
    local nearExit, nearTier = scanExits(feet, state, gdx, gdz, EXIT_DISTANCES, minForwardDot, team, aimGoal)
    if nearExit and nearTier < EXIT_TIER_DISCONNECTED then
        return nearExit
    end
    local farExit, farTier = scanExits(feet, state, gdx, gdz, EXIT_FAR_DISTANCES, minForwardDot, team, aimGoal)
    if farExit and (not nearExit or farTier < nearTier) then
        return farExit
    end
    return nearExit
end

-- The game's water at a ground point or within 1.5 m of it: a spot a bot can't stand on, or whose last step on the way
-- reaches out over the water.
local WATER_NEAR_OFFSETS = { { 1.5, 0 }, { -1.5, 0 }, { 0, 1.5 }, { 0, -1.5 } }
local function waterNear(p)
    if Water.IsWaterAt(p.x, p.y, p.z) then
        return true
    end
    for i = 1, #WATER_NEAR_OFFSETS do
        local offset = WATER_NEAR_OFFSETS[i]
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
function Water.DryGoal(bot, feet, goal, moving)
    local water = bot.steer.water
    if (water.swimTime or 0) >= 1.0 then
        return goal
    end
    local isMoving = moving == true
    -- A bot on the goal's own floor near it keeps the goal: the bad-goal mark may have come from bots below it.
    if not isMoving and math.abs(feet.y - goal.y) <= 2.5 and math.sqrt((goal.x - feet.x) ^ 2 + (goal.z - feet.z) ^ 2) < 12
        and BadGoals.Near(goal) and not waterNear(goal) then
        return goal
    end
    local dx, dz = feet.x - goal.x, feet.z - goal.z
    local q = (dx >= 0 and 1 or 0) + (dz >= 0 and 2 or 0)
    local yBand = math.floor(feet.y * 0.25 + 0.5)
    local cache = water.dryGoal
    local isProbe = bot.nav ~= nil and bot.nav.probeGoal ~= nil and goal == bot.nav.probeGoal
    if cache and cache.version == BadGoals.version and (cache.isProbe == true) == isProbe
        and (cache.moving == true) == isMoving
        and ((cache.bad == true and cache.q == q and cache.yBand == yBand)
            or (cache.bad ~= true and cache.feetX ~= nil
                and ((feet.x - cache.feetX) ^ 2 + (feet.z - cache.feetZ) ^ 2) < 4.0
                and math.abs(feet.y - cache.feetY) < 1.5))
        and ((isProbe and cache.goal.x == goal.x and cache.goal.y == goal.y and cache.goal.z == goal.z)
            or (not isProbe and math.sqrt((goal.x - cache.goal.x) ^ 2 + (goal.z - cache.goal.z) ^ 2) < 0.5
                and math.abs(goal.y - cache.goal.y) < 1.0)) then
        return cache.dry
    end
    local bad = not isMoving and BadGoals.Near(goal)
    local nearWater = not bad and waterNear(goal)
    local length = math.sqrt(dx * dx + dz * dz)
    if (bad or nearWater) and length < 1 then
        return goal
    end
    if not cache then
        cache = {}
        water.dryGoal = cache
    end
    cache.goal = goal
    cache.dry = goal
    cache.version = BadGoals.version
    cache.isProbe = isProbe
    cache.q = q
    cache.yBand = yBand
    cache.moving = isMoving
    cache.bad = bad
    cache.feetX, cache.feetY, cache.feetZ = feet.x, feet.y, feet.z
    if not bad and not nearWater then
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
        if belowY then
            badKey = string.format("B:%d:%d:%d:%d", q, gx, gy, gz)
        elseif sameBand then
            badKey = string.format("S:%d:%d:%d:%d:%d", q, yBand, gx, gy, gz)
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
        -- Only cache a shared negative result when the full ray range was searched so a near-goal truncated search
        -- cannot poison distant same-quadrant teammates.
        if moved or length >= DRY_GOAL_BAD_STEPS then
            relocatedBad[badKey] = moved or false
        end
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
        exit = nil, exitSurfaceY = nil, exitTime = 0.0, exitStartDist = 0.0, exitJumps = 0, exitSearch = 0.0,
        exitBest = math.huge, exitProgressTime = 0.0, exitJumpAt = 0.0, exitWetAt = nil, badExits = nil, badExitIdx = 0,
        exitGoal = nil, exitFrom = nil, landings = nil, landingGoal = nil,
        interruptedGoal = nil, interruptedUntil = 0.0,
        crossing = false, crossingGoal = nil, missedShoreGoal = nil, crossingWetAt = nil, crossingSurfaceY = nil,
        crossingBest = math.huge, crossingProgressAt = 0.0, crossingCooldownUntil = 0.0, oobCrossingUntil = 0.0 }
end

local function clearExit(water)
    water.exit = nil
    water.exitFrom = nil
    water.exitGoal = nil
    water.exitSurfaceY = nil
    water.exitStartDist = 0.0
    water.exitBest = math.huge
    water.exitProgressTime = 0.0
    water.exitJumpAt = 0.0
    water.exitWetAt = nil
end

local function rememberLanding(water)
    local landings = water.landings or {}
    local entry = #landings == EXIT_HISTORY_SIZE and table.remove(landings, 1) or {}
    water.landingGoal = water.landingGoal or water.exitGoal
    entry.spot = water.exit
    entry.distance = flatDistance(water.exitFrom, water.landingGoal)
    entry.retryAt = Clock.now + EXIT_RETRY
    landings[#landings + 1] = entry
    water.landings = landings
end

-- Compare both entries against the same destination even if the current order drifted.
local function pruneLandings(water, feet)
    local distance = flatDistance(feet, water.landingGoal)
    for i = #water.landings, 1, -1 do
        local entry = water.landings[i]
        if Clock.now >= entry.retryAt or distance <= entry.distance - CROSSING_MIN_PROGRESS then
            table.remove(water.landings, i)
        end
    end
    if #water.landings == 0 then
        water.landings = nil
        water.landingGoal = nil
    end
end

local function clearCrossing(water, interrupted)
    if interrupted then
        water.interruptedGoal = water.crossingGoal
        water.interruptedUntil = Clock.now + CROSSING_HANDOFF
    else
        water.interruptedGoal = nil
        water.interruptedUntil = 0.0
        water.crossingBest = math.huge
        water.crossingProgressAt = 0.0
    end
    water.crossing = false
    water.crossingGoal = nil
    water.crossingWetAt = nil
    water.crossingSurfaceY = nil
end

-- Drops an active water crossing and any crossing-selected exit when the bot's navigation task is cancelled.
-- Explicit life/vehicle resets (`resetDryAnchor == true`) clear lastDryY unconditionally so elevated spawn/deck
-- elevations do not leak across boat or aircraft rides.
function Water.CancelCrossing(water, resetDryAnchor)
    if not water then
        return
    end
    if resetDryAnchor then
        water.lastDryY = nil
    end
    water.pathBlockDryTime = 0.0
    water.pathBlockHits = 0
    water.pathBlockHitAt = nil
    water.pathBlockX = nil
    water.pathBlockZ = nil
    water.pathBlockAt = nil
    water.missedShoreGoal = nil
    water.landings = nil
    water.landingGoal = nil
    water.exitGoal = nil
    water.exitFrom = nil
    if water.crossing then
        clearExit(water)
    end
    clearCrossing(water, false)
end

-- A basement can be a valid walking goal. It cannot be the far shore of a swim.
local function submergedGoal(goal)
    local surface = Water.Surface(goal)
    return surface and surface - goal.y >= SWIM_DEPTH
end

local function crossingGoalChanged(previous, goal)
    return not goal or not previous
        or (goal.x - previous.x) ^ 2 + (goal.z - previous.z) ^ 2 > CROSSING_GOAL_CHANGE ^ 2
end

local function clearBacktrack(steer)
    steer.backtrackTimer = 0
    steer.backtrackTo = nil
    steer.backtrackFrom = nil
    steer.backtrackIsCrumb = false
    steer.backtrackWater = false
    steer.swimBacktrackUntil = nil
    Stats.Add("swimBacktracksCleared")
end

local function startCrossing(bot, water, feet, dest, distance, surface)
    if bot.steer and bot.steer.swimBacktrackUntil then
        clearBacktrack(bot.steer)
    end
    if water.interruptedGoal then
        Stats.Add("waterCrossingsResumed")
    else
        water.crossingBest = distance
        water.crossingProgressAt = Clock.now
        Log.Limited("water crossing", string.format("%s swimming across water from [%.1f, %.1f, %.1f] toward [%.1f, %.1f, %.1f] (%.0f m)",
            bot.name, feet.x, feet.y, feet.z, dest.x, dest.y, dest.z, distance))
    end
    water.interruptedGoal = nil
    water.interruptedUntil = 0.0
    water.missedShoreGoal = nil
    water.crossing = true
    water.crossingGoal = dest
    water.crossingWetAt = Clock.now
    water.crossingSurfaceY = surface
    Stats.Add("waterCrossingsStarted")
end

-- A high step off a reef must not keep a swimmer searching locally once the shore is out of range.
-- Only consider this after two full sweeps for the same destination, with no nearby mesh to return to.
local function offshore(feet, dest)
    local snap = NavMesh:Snap(feet)
    if snap and (snap.x - feet.x) ^ 2 + (snap.z - feet.z) ^ 2 <= EXIT_SEARCH_RADIUS ^ 2 and not submergedGoal(snap) then
        return false
    end
    local meshSq = bankDistanceSq(dest)
    return meshSq and meshSq <= EXIT_MESH_RADIUS ^ 2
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
        if not wasSwimming and Clock.now - water.lastSwimAt > SWIM_GRACE then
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
    local depth, surface = Water.Depth(feet.x, feet.y, feet.z)
    local feetInWater = surface ~= nil and depth >= SWIM_DEPTH and surface - feet.y > SWIM_EXIT_DEPTH and surface - feet.y < 6.0
    local nav = bot.nav
    local dest = nav and nav.liveGoal
    local team = bot.player and bot.player.teamId
    local oob = bot.bounds and bot.bounds.outside == true
    local isSwimming = (water.swimTime or 0) >= 1.0
    -- Between samples, check both the first dry step and the return of the swim signal during a climb.
    if not feetInWater and (isSwimming or water.exit or water.crossing) then
        local soldier = bot.player and bot.player.soldier
        if soldier and soldier.isSwimming == false then
            water.swimming = false
            water.swimTime = 0.0
            isSwimming = false
        elseif soldier and soldier.isSwimming == true then
            isSwimming = true
        end
    end
    local wetNow = isSwimming or feetInWater
    -- A retreat planned on the old bank must not resume after landing. A fresh trail in a
    -- canal without an exit remains usable until the next shore or crossing takes over.
    local steer = bot.steer
    if steer and (steer.backtrackTimer or 0) > 0 then
        if steer.swimBacktrackUntil then
            if not wetNow or oob or water.exit or water.crossing
                or not steer.backtrackTo or (team and Game:IsOutsideCombatArea(steer.backtrackTo, team)) then
                clearBacktrack(steer)
            elseif Clock.now >= steer.swimBacktrackUntil then
                clearBacktrack(steer)
                if nav then
                    nav.stuck = true -- Match the replan on normal trail expiry in Steering.
                end
            end
        elseif wetNow and not oob and (isSwimming or steer.backtrackWater) then
            clearBacktrack(steer)
        end
    end
    if water.landings and (oob or Clock.now >= water.landings[#water.landings].retryAt
        or (dest and crossingGoalChanged(water.landingGoal, dest))) then
        water.landings = nil
        water.landingGoal = nil
    end
    -- A missed surface query can coincide with a missed swim sample. Only an unfinished climb can
    -- use the full grace period. Without an exit, pause steering but keep the original stall timer.
    if water.exit and not water.exitSurfaceY and surface and wetNow then
        water.exitSurfaceY = surface
    end
    local recentlyWet = water.exitWetAt and Clock.now - water.exitWetAt < EXIT_SETTLE_TIME
    local aboveDeepGround = recentlyWet and surface and depth >= SWIM_DEPTH and feet.y < surface
    local unfinished = water.exit and feet.y < water.exit.y and (not water.exitSurfaceY or feet.y < water.exitSurfaceY)
    if water.crossing and wetNow then
        water.crossingWetAt = Clock.now
        water.crossingSurfaceY = surface or water.crossingSurfaceY
    end
    local paused = water.crossing and not water.exit and water.crossingSurfaceY and feet.y < water.crossingSurfaceY
        and Clock.now - water.crossingWetAt < EXIT_SETTLE_TIME
    local inWater = wetNow or paused or aboveDeepGround
        or (unfinished and (Clock.now - water.lastSwimAt < SWIM_GRACE or recentlyWet))
    if water.interruptedGoal and (not inWater or Clock.now >= water.interruptedUntil
        or (dest and crossingGoalChanged(water.interruptedGoal, dest))) then
        clearCrossing(water, false)
    end
    if water.crossing and not inWater then
        clearCrossing(water, false)
        Stats.Add("waterCrossingsDone")
    end
    if not inWater and (not surface or depth < SWIM_DEPTH) then
        water.lastDryY = feet.y
    end
    if oob and inWater then
        water.crossingCooldownUntil = Clock.now + CROSSING_COOLDOWN
        water.oobCrossingUntil = Clock.now + CROSSING_COOLDOWN
        Water.CancelCrossing(water)
    elseif water.crossing or (water.interruptedGoal and dest) then
        -- Check progress on the handoff tick too, even if control alternates every frame.
        local cGoal = water.crossingGoal or water.interruptedGoal
        local changed = crossingGoalChanged(cGoal, dest)
        local cDist = cGoal and flatDistance(cGoal, feet) or 0
        if team and cGoal and Game:IsOutsideCombatArea(cGoal, team) then
            water.crossingCooldownUntil = Clock.now + CROSSING_COOLDOWN
            Water.CancelCrossing(water)
        elseif not dest then
            -- Direct control owns this tick. Keep an active climb-out exit so combat does not drop a ledge mid-climb.
            clearCrossing(water, true)
        elseif changed or cDist < CROSSING_ARRIVAL or submergedGoal(cGoal)
            or (dest ~= cGoal and (submergedGoal(dest) or (team and Game:IsOutsideCombatArea(dest, team)))) then
            Water.CancelCrossing(water)
        elseif cDist <= water.crossingBest - CROSSING_MIN_PROGRESS then
            water.crossingBest = cDist
            water.crossingProgressAt = Clock.now
        elseif Clock.now - water.crossingProgressAt > CROSSING_STALL_TIME then
            Water.CancelCrossing(water)
            water.crossingCooldownUntil = Clock.now + CROSSING_COOLDOWN
            Stats.Add("waterCrossingsAborted")
        end
    end
    -- Direct steering can pick a bank behind the swimmer. Recheck that choice when a fixed
    -- navigation goal takes over, without restarting the exit search or interrupting a useful climb.
    local reconsider = false
    if not water.crossing and wetNow and dest and water.landings then
        pruneLandings(water, feet)
    end
    if water.exit and not water.crossing and wetNow and (water.exitGoal or dest)
        and crossingGoalChanged(water.exitGoal, dest) then
        water.exitGoal = dest
        water.exitFrom = feet
        local bank = water.exit
        reconsider = dest and (flatDistance(bank, dest) >= flatDistance(feet, dest)
            or (water.landings and recentLanding(water.landings, bank.x, bank.y, bank.z)))
    end
    local offshoreDistance
    if not water.crossing and wetNow and dest and (not water.exit or reconsider) and not oob
        and Clock.now >= water.crossingCooldownUntil and not submergedGoal(dest)
        and (not team or not Game:IsOutsideCombatArea(dest, team)) then
        -- Gentle beaches allow wading in. A high last dry step indicates a sheer canal quay.
        local distToDest = flatDistance(feet, dest)
        local gentleEntry = water.lastDryY == nil or (surface and water.lastDryY - surface <= CROSSING_MAX_ENTRY_DROP)
        if distToDest >= CROSSING_MIN_GOAL_DIST and pathNeedsCrossing(nav, goal, dest, surface) then
            if gentleEntry then
                if reconsider then
                    clearExit(water)
                    Stats.Add("swimExitsRedirected")
                end
                startCrossing(bot, water, feet, dest, distToDest, surface)
            elseif not water.exit and feetInWater and distToDest > EXIT_SEARCH_RADIUS then
                offshoreDistance = distToDest
            end
        end
    end
    if water.missedShoreGoal and (not offshoreDistance or crossingGoalChanged(water.missedShoreGoal, dest)) then
        water.missedShoreGoal = nil
    end

    water.exitSearch -= deltaTime
    local exit = water.exit
    if exit and team and Game:IsOutsideCombatArea(exit, team) then
        clearExit(water)
        exit = nil
    end
    if exit then
        water.exitTime += deltaTime
        local flatToExit = flatDistance(exit, feet)
        -- A wave can lift the feet almost level with the bank while the soldier briefly stops swimming.
        local onExitLedge = not isSwimming and flatToExit <= 1.2 and feet.y >= exit.y - EXIT_WET_TOLERANCE
        if wetNow and not onExitLedge then
            water.exitWetAt = Clock.now
        end
        local climbedOut = not inWater or (onExitLedge and not recentlyWet)
        local exitLimit = math.max(EXIT_MIN_TIME, (water.exitStartDist or 0) / EXIT_SWIM_SPEED + EXIT_CLIMB_TIME)
        -- Use steering time so a pause in control does not expire an otherwise reachable bank.
        if flatToExit <= water.exitBest - EXIT_MIN_PROGRESS then
            water.exitBest = flatToExit
            water.exitProgressTime = water.exitTime
        end
        local inRange = flatToExit < EXIT_JUMP_RANGE
        local stalled = wetNow and not inRange and water.exitJumps == 0
            and water.exitTime - water.exitProgressTime >= EXIT_STALL_TIME
        local steep = exit.y - feet.y > EXIT_STEEP_RISE
        local failedClimb = steep and inRange and water.exitJumps >= EXIT_STEEP_JUMPS
            and Clock.now - water.exitJumpAt >= EXIT_JUMP_SETTLE
        if climbedOut then
            if not oob and flatToExit <= LANDING_TOLERANCE and water.exitFrom
                and not crossingGoalChanged(water.exitGoal, dest) then
                rememberLanding(water)
            end
            clearExit(water)
            if water.crossing then
                clearCrossing(water, false)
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
        elseif stalled or failedClimb or water.exitTime > exitLimit then
            clearExit(water)
            -- Never blacklist a valid swim exit if the bot reached the ledge and is no longer swimming.
            if not isSwimming and flatToExit <= 1.6 and feet.y >= exit.y - 0.30 then
                bot.nav.stuck = true
            else
                water.badExits = water.badExits or {}
                local bidx = ((water.badExitIdx or 0) % EXIT_HISTORY_SIZE) + 1
                local bad = water.badExits[bidx] or {}
                bad.spot = exit
                -- Reserve the wider exclusion for a wall reached by the swimmer. A lower step can still work.
                bad.steep = steep
                bad.radius = steep and (inRange or water.exitJumps > 0) and EXIT_WALL_RADIUS or EXIT_SPOT_RADIUS
                bad.retryAt = Clock.now + EXIT_RETRY
                water.badExits[bidx] = bad
                water.badExitIdx = bidx
                if failedClimb then
                    Stats.Add("swimSteepClimbsFailed")
                elseif stalled then
                    Stats.Add("swimExitStalls")
                end
                Stats.Add("swimExitsGivenUp")
                Log.Limited("swim give up", string.format("%s: no way out of the water at [%.1f, %.1f, %.1f] after %.0f s (%.1f m from it, %d jumps) - trying another",
                    bot.name, exit.x, exit.y, exit.z, water.exitTime, flatToExit, water.exitJumps))
            end
        else
            if not wetNow or onExitLedge then
                Stats.Add("swimExitGraceTicks")
            end
            return exit
        end
    end

    if not wetNow then
        return nil
    end
    if water.exitSearch > 0 then
        return water.crossing and water.crossingGoal or nil
    end
    if not claimExitSearchSlot(water) then
        return water.crossing and water.crossingGoal or nil
    end
    local aimGoal = (water.crossing and water.crossingGoal) or dest or goal
    local gdx, gdz = 0, 0
    if aimGoal then
        gdx, gdz = aimGoal.x - feet.x, aimGoal.z - feet.z
        local length = math.sqrt(gdx * gdx + gdz * gdz)
        if length > 1e-3 then
            gdx, gdz = gdx / length, gdz / length
        end
    end
    local minForwardDot = water.crossing and CROSSING_FORWARD_DOT or nil
    local reachGoal = (aimGoal ~= nil and not submergedGoal(aimGoal)) and aimGoal or nil
    exit = findExit(feet, water, gdx, gdz, minForwardDot, team, reachGoal)
    if not exit then
        if water.crossing then
            return water.crossingGoal
        end
        Stats.Add("swimExitNone")
        if offshoreDistance then
            if water.missedShoreGoal and isSwimming and offshore(feet, dest) then
                startCrossing(bot, water, feet, dest, offshoreDistance, surface)
                Stats.Add("waterOffshoreCrossings")
                return dest
            end
            water.missedShoreGoal = dest
        end
        return nil
    end
    water.missedShoreGoal = nil
    if steer and steer.swimBacktrackUntil then
        clearBacktrack(steer)
    end
    local exitDist = flatDistance(exit, feet)
    water.exit, water.exitTime, water.exitStartDist, water.exitJumps = exit, 0.0, exitDist, 0
    water.exitBest = exitDist
    water.exitProgressTime = 0.0
    water.exitGoal = dest
    water.exitFrom = feet
    water.exitSurfaceY = surface
    water.exitWetAt = Clock.now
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
    if toExit < EXIT_JUMP_RANGE and facing > 0.7 then
        water.exitJumps += 1
        water.exitJumpAt = Clock.now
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
