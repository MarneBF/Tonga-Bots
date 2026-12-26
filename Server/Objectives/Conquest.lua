-- Flags: which capture point a bot goes for, and what it does there - capture, hold, patrol the zone, defend facing
-- the threat, or wait at a support spot outside a full flag. Used for Conquest and the sector modes, whose sectors are
-- flags too.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Steering = require('../Movement/Steering')
local LocalNav = require('../Movement/LocalNav')
local Navigator = require('../Movement/Navigator')
local Water = require('../Movement/Water')
local BadGoals = require('../Movement/BadGoals')
local Vehicles = require('../Vehicles')
local Perception = require('../Combat/Perception')
local GameMode = require('GameMode')
local Points = require('Points')

local Conquest = {}

local OBSTACLE_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)
local TWO_PI = 2 * math.pi
local TEAMMATE_PENALTY = 60.0 -- metres of extra cost per teammate bot already going to the same flag
local RESCUE_LIMIT = 4 -- defenders or responders per threatened flag
local RESCUE_RANGE = 150.0 -- m for a flag short of assignments
local NEAR_RESCUE_RANGE = 60.0 -- m for local relief when assigned guards are far away
local RESCUE_TIME = 8.0 -- s before reconsidering an active rescue
local ROOF_DEMOTE_DY = 2.5 -- m tolerance to match an unreachable roof goal against cached topY
local ROOF_SKIP_DY = 2.0 -- m vertical clearance below an invalidated roof surface
local BAD_GOAL_REPICK_COOLDOWN = 4.0 -- s minimum interval between reactive bad-goal repicks in Move
local SPREAD_STEPS = {
    { 0.0, 0.50 },
    { 1.05, 0.48 },
    { -1.05, 0.48 },
    { 2.09, 0.45 },
    { -2.09, 0.45 },
}
local FLANK_RECHECK_PERIOD = 14.0 -- s interval between live corridor pressure flank rechecks
local FLANK_LIVE_MIN_DIST = 30.0 -- m minimum flag distance to trigger a live flank pivot
local FLANK_LIVE_PRESSURE = 2.1 -- combined corridor pressure threshold for live flank pivot
local FLANK_LIVE_CHOKE = 0.72 -- choke influence threshold for live flank pivot
local FLANK_LIVE_THREAT = 0.75 -- threat influence threshold for live flank pivot
local FLANK_SHORT_MIN_DIST = 26.0 -- m minimum flag distance for high-pressure / medium flank
local FLANK_BASE_MIN_DIST = 34.0 -- m minimum flag distance for baseline multi-route flank
local FLANK_HIGH_CROWD = 2.1 -- friendly crowd density threshold for elevated flank probability
local FLANK_HIGH_PRESSURE = 1.8 -- combined corridor pressure threshold for elevated flank probability
local FLANK_HIGH_CHOKE = 0.60 -- choke influence threshold for elevated flank probability
local FLANK_HIGH_THREAT = 0.65 -- threat influence threshold for elevated flank probability
local FLANK_HIGH_PROB = 0.88 -- flank probability under high corridor pressure (12% frontal pin)
local FLANK_BASE_PROB = 0.72 -- baseline flank probability (28% frontal assault, 72% left/right/wrap routes)
local FLANK_DEEP_WRAP_PROB = 0.30 -- share of flankers executing a 2-stage wide wrap to hit side/rear of objective
local FLANK_SNAP_MAX = 6.0 -- m a fallback lane point may move when snapped (further: a wall or another floor)
local NO_SURFACE_RETRY = 15.0 -- s shared negative-cache TTL when a flag has no dry navmesh
local APPROACH_RADII = { 1.0, 1.25 } -- multiples of the capture radius on the bot's side of the flag
local APPROACH_ARRIVAL = 2.5 -- m, stop requesting paths at the temporary approach
local APPROACH_PROBE_UP = 0.5 -- m above the flag offset or water surface
local SNAP_HEIGHT_TOLERANCE = 1.6 -- m from the requested level, also the ground probe depth under a flag
local SNAP_FLAT_TOLERANCE = 2.0 -- m from the sampled flag, patrol or support position
local APPROACH_MIN_NORMAL = 0.65 -- minimum upward component of walkable ground
local FLOOR_CACHE_TTL = 300.0 -- s cache lifetime for flag floor resolution and roof demotion
local OUTER_RING_MARGIN = 1.5 -- m inward inset from capture radius when probing an outer dry shore
local OUTER_RING_MAX = 13.5 -- m max outer-ring radius probed inside large water-centered flags

-- Spots bots picked lately on and around flags ({ x, y, z, at }, the newest 64): patrol and support picks keep apart.
local patrolSpots = {}
local patrolNext = 1
-- Online-learned multi-floor capture cache (flagKey -> { topY, lowerY, at }, zero map names):
-- populated ONLY when a bot actually triggers Points.IsInside on a lower level >= 3 m below topY.
local floorCache = {}
-- flagKey -> { x, z, covered }: is the flag under a real roof (a hangar), see flagCovered
local coveredCache = {}
local cachedFlagCount = -1
local cachedFirstKey = nil
local cachedFlagSpacing = 90.0

function Conquest.Reset()
    patrolSpots = {}
    patrolNext = 1
    floorCache = {}
    coveredCache = {}
    cachedFlagCount = -1
    cachedFirstKey = nil
    cachedFlagSpacing = 90.0
end

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

-- Online runtime map scale from live capture points (zero map names, zero pre-baked waypoints).
local function runtimeFlagSpacing()
    local points = Points.List()
    if not points or #points < 2 then
        return 90.0
    end
    local firstKey = points[1].key
    if #points == cachedFlagCount and firstKey == cachedFirstKey then
        return cachedFlagSpacing
    end
    local sum, n = 0.0, 0
    for i = 1, #points do
        local pi = points[i].position
        if pi then
            local best = math.huge
            for j = 1, #points do
                if i ~= j and points[j].position then
                    local d = flat(pi, points[j].position)
                    if d > 15.0 and d < best then
                        best = d
                    end
                end
            end
            if best < math.huge then
                sum += best
                n += 1
            end
        end
    end
    cachedFlagCount = #points
    cachedFirstKey = firstKey
    cachedFlagSpacing = n > 0 and (sum / n) or 90.0
    return cachedFlagSpacing
end

local function notePatrolSpot(spot)
    patrolSpots[patrolNext] = { x = spot.x, y = spot.y, z = spot.z, at = Clock.now }
    patrolNext = patrolNext % 64 + 1
end

local function rayHits(from, to)
    return RaycastManager:Raycast(from, to, OBSTACLE_FLAGS, 0.98) ~= nil
end

-- Is the flag inside a covered building (a hangar): a ceiling 2.5-14 m above the flag and 4 m out on every side.
-- A pole, tree, awning or bridge edge covers one or two of the five rays, not all of them. Cached per flag.
local COVER_OFFSETS = { { 0, 0 }, { 4, 0 }, { -4, 0 }, { 0, 4 }, { 0, -4 } }
local function flagCovered(p)
    local c = p.key and coveredCache[p.key]
    if c and flat(c, p.position) < 2.0 then
        return c.covered
    end
    local covered = true
    for _, o in ipairs(COVER_OFFSETS) do
        local base = p.position + vector.create(o[1], 0, o[2])
        if not rayHits(base + vector.create(0, 2.5, 0), base + vector.create(0, 14.0, 0)) then
            covered = false
            break
        end
    end
    if p.key then
        coveredCache[p.key] = { x = p.position.x, z = p.position.z, covered = covered }
    end
    return covered
end

local function nearSample(spot, x, z)
    return (spot.x - x) ^ 2 + (spot.z - z) ^ 2 <= SNAP_FLAT_TOLERANCE ^ 2
end

-- A matching floor height alone can put a flag spot across a gap on a distant part of the mesh.
local function snapNearby(x, y, z)
    local onMesh = NavMesh:Snap(vector.create(x, y, z))
    if onMesh and not nearSample(onMesh, x, z) then
        Stats.Add("flagDistantSnapsRejected")
        return nil
    end
    return onMesh
end

-- Check the returned height too. Spreading out from a safe floor can snap back up onto a rejected roof.
-- (team: also never a spot outside its combat area.)
local function snapAt(x, y, z, roofBadY, team)
    local onMesh = NavMesh:Snap(vector.create(x, y, z))
    if not onMesh or (roofBadY and onMesh.y >= roofBadY - ROOF_SKIP_DY)
        or math.abs(onMesh.y - y) > SNAP_HEIGHT_TOLERANCE or not nearSample(onMesh, x, z)
        or BadGoals.Near(onMesh) or Water.IsDeep(onMesh) or (team and Game:IsOutsideCombatArea(onMesh, team)) then
        return nil
    end
    return onMesh
end

local function isPlayableFlankPoint(pt, feet, team)
    return pt ~= nil and not BadGoals.Near(pt) and not Water.IsDeep(pt) and not Water.Near(pt)
        and math.abs(pt.y - feet.y) <= 14.0 and not Game:IsOutsideCombatArea(pt, team)
end

-- A 1-stage or 2-stage flank route: LocalNav.PickOnlineFlank first, else lanes probed on the navmesh (left / right,
-- several depths), so attackers split over several avenues instead of one straight line. A deep wrap adds a second
-- point abreast of the flag on the same side, to come in from the side or rear. Returns waypoints, lateral, side.
local function buildMultiRouteFlank(bot, feet, targetPos, team, spacing, highPressure, threatPos)
    local dist = flat(feet, targetPos)
    if dist < 24.0 then
        return nil, 0, 1
    end
    -- Under a roof (a tunnel or bunker), lateral points land behind walls: let the path lead out first.
    if rayHits(feet + vector.create(0, 1.8, 0), feet + vector.create(0, 10.0, 0)) then
        return nil, 0, 1
    end
    local dx = (targetPos.x - feet.x) / dist
    local dz = (targetPos.z - feet.z) / dist
    local rx, rz = -dz, dx
    -- Side: split by bot id, sometimes swapped, and away from a known threat.
    local preferredSide = ((bot.player and bot.player.id or 0) % 2 == 0) and -1 or 1
    if math.random() < 0.38 then
        preferredSide = -preferredSide
    end
    if threatPos then
        local threatSide = (threatPos.x - feet.x) * rx + (threatPos.z - feet.z) * rz
        if math.abs(threatSide) > 6.0 and math.random() < 0.65 then
            preferredSide = (threatSide > 0) and -1 or 1
        end
    end
    local deepWrap = dist > 54.0 and math.random() < FLANK_DEEP_WRAP_PROB
    local wp1, latOut, chosenSide = nil, 0.0, preferredSide

    local onMesh, out, side = LocalNav.PickOnlineFlank(bot, feet, targetPos, team, spacing, highPressure)
    if onMesh and isPlayableFlankPoint(onMesh, feet, team) then
        wp1, latOut, chosenSide = onMesh, out or 0.0, side or preferredSide
    end

    -- Fallback lanes, checked like PickOnlineFlank's: the snap stays close to the probe (not through a wall or onto
    -- another floor), and the point lies between the bot and the flag with a real sideways offset.
    if not wp1 and NavMesh:IsAvailable() then
        local maxSpread = math.min(math.max(46.0, spacing * 0.65), dist * 0.78)
        local minSpread = math.min(18.0, maxSpread * 0.55)
        local fwdFractions = deepWrap and { 0.52, 0.64, 0.44 } or { 0.58, 0.68, 0.48 }
        local latScales = { 0.85, 0.60, 1.0, 0.40 }
        for _, s in ipairs({ preferredSide, -preferredSide }) do
            for _, fwdF in ipairs(fwdFractions) do
                for _, latF in ipairs(latScales) do
                    local lateral = s * (minSpread + (maxSpread - minSpread) * latF)
                    local cx = feet.x + dx * (dist * fwdF) + rx * lateral
                    local cz = feet.z + dz * (dist * fwdF) + rz * lateral
                    local probeY = feet.y * (1.0 - fwdF) + targetPos.y * fwdF
                    local snapped = NavMesh:Snap(vector.create(cx, probeY + 1.0, cz))
                    if snapped and isPlayableFlankPoint(snapped, feet, team)
                        and math.sqrt((snapped.x - cx) ^ 2 + (snapped.z - cz) ^ 2) <= FLANK_SNAP_MAX
                        and math.abs(snapped.y - probeY) <= 4.0 then
                        local along = (snapped.x - feet.x) * dx + (snapped.z - feet.z) * dz
                        local lat = math.abs((snapped.x - feet.x) * rx + (snapped.z - feet.z) * rz)
                        if along > dist * 0.12 and along < dist * 0.88 and lat >= 8.0 then
                            wp1, latOut, chosenSide = snapped, lateral, s
                            break
                        end
                    end
                end
                if wp1 then
                    break
                end
            end
            if wp1 then
                break
            end
        end
        if wp1 then
            Stats.Add("flankLaneFallbacks")
        end
    end
    if not wp1 then
        return nil, 0, 1
    end

    local waypoints = { wp1 }
    if deepWrap and NavMesh:IsAvailable() then
        local absLat = math.max(22.0, math.min(math.abs(latOut) * 1.15, dist * 0.62))
        local hookFwd = 0.92 + math.random() * 0.16 -- abreast of the flag or slightly past it
        local hx = feet.x + dx * (dist * hookFwd) + rx * (chosenSide * absLat)
        local hz = feet.z + dz * (dist * hookFwd) + rz * (chosenSide * absLat)
        local wp2 = NavMesh:Snap(vector.create(hx, targetPos.y + 1.0, hz))
        if wp2 and isPlayableFlankPoint(wp2, feet, team)
            and math.sqrt((wp2.x - hx) ^ 2 + (wp2.z - hz) ^ 2) <= FLANK_SNAP_MAX and math.abs(wp2.y - targetPos.y) <= 4.0
            and flat(wp2, wp1) > 14.0 and flat(wp2, targetPos) > 12.0 then
            table.insert(waypoints, wp2)
        end
    end
    return waypoints, latOut, chosenSide
end

-- Unreachable flag spot: mark it (and, after a long stuck, the bot's feet) taken for 60 s so other picks avoid it.
local function markTaken(spot)
    patrolSpots[patrolNext] = { x = spot.x, y = spot.y, z = spot.z, at = Clock.now + 60 }
    patrolNext = patrolNext % 64 + 1
end

local function sameSpot(a, b)
    return a ~= nil and b ~= nil and math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2) < 4 and math.abs(a.y - b.y) < 3
end

-- A long stuck on the way (Steering): a flank route is dropped (on to the flag directly); otherwise when patrolling,
-- or within 12 m of the goal, the spot is picked again.
local function longStuck(bot, feet, distance)
    local o = bot.objective
    local flag = o and o.flag
    if flag and flag.flankActive then
        flag.flankActive = false
        flag.flankPoint = nil
        flag.flankWaypoints = nil
        flag.flankIndex = 1
        Stats.Add("flankBadDropped")
        return
    end
    if not flag or not flag.goal or not (flag.patrolling or distance < 12) then
        return
    end
    flag.patrolTimer, flag.timer = 0, 0
    markTaken(feet)
    markTaken(flag.goal)
    if flag.patrolling then
        flag.goal = feet
    end
    Stats.Add("spotRepicks")
end

-- A goal just went on the bad-goal list from this bot's own paths (BadGoals): its flag spot is picked again.
-- When paths ended below an unreachable roof/ledge (belowY), demote the flag's cached topY to that reachable floor so
-- other bots stop targeting the same roof.
local function goalUnreachable(bot, feet, goal, belowY)
    local o = bot.objective
    local flag = o and o.flag
    local dry = bot.steer.water.dryGoal
    if not flag then
        return
    end
    -- Abandon an unreachable upper-ledge/roof flank waypoint immediately so the bot routes straight to the flag
    -- instead of sliding horizontally by 4 m along the same unreachable roof.
    if flag.flankActive and flag.flankPoint
        and (sameSpot(goal, flag.flankPoint) or (dry and sameSpot(goal, dry.dry) and sameSpot(dry.goal, flag.flankPoint))) then
        flag.flankActive = false
        flag.flankPoint = nil
        flag.flankWaypoints = nil
        flag.flankIndex = 1
        Stats.Add("flankBadDropped")
        return
    end
    if not flag.goal or not (sameSpot(goal, flag.goal) or (dry and sameSpot(goal, dry.dry) and sameSpot(dry.goal, flag.goal))) then
        return
    end
    if belowY and flag.key then
        local fc = floorCache[flag.key]
        if fc and fc.topY and math.abs(goal.y - fc.topY) <= ROOF_DEMOTE_DY then
            fc.roofBadY = goal.y
            fc.roofBadUntil = Clock.now + FLOOR_CACHE_TTL
            fc.topY = belowY
            fc.lowerY = belowY
            fc.anchor = nil
            fc.at = Clock.now
            Stats.Add("flagRoofDemoted")
        end
    end
    flag.patrolTimer = 0
    flag.timer = 0
    markTaken(flag.goal)
    if flag.patrolling then
        flag.goal = feet
    else
        local angle = math.random() * TWO_PI
        local fraction = 0.4 * math.sqrt(math.random())
        flag.offsetX = math.cos(angle) * fraction
        flag.offsetZ = math.sin(angle) * fraction
        flag.goalFor = nil
        flag.badGoalRepickAt = 0.0
        flag.badGoalVersion = -1
    end
    Stats.Add("unreachableRepicks")
end
BadGoals.OnBadGoal = goalUnreachable
Steering.OnLongStuck = longStuck

-- Spreads a resolved flag surface so bots never stack onto 1 millimetre point on narrow viaducts/platforms.
local function spreadOnSurface(p, surface, offsetX, offsetZ, radius, roofBadY, team)
    local sx, sz = p.position.x + offsetX * radius, p.position.z + offsetZ * radius
    local hit = snapAt(sx, surface.y + 0.5, sz, roofBadY, team)
    if hit then
        return hit
    end
    -- Outer-shore surface (flag center is deep water): spread gently near the verified shore anchor instead of
    -- re-probing the watery center.
    if flat(surface, p.position) > 8.5 then
        local olen = math.sqrt(offsetX * offsetX + offsetZ * offsetZ)
        local ux = olen > 1e-3 and (offsetX / olen) or 1.0
        local uz = olen > 1e-3 and (offsetZ / olen) or 0.0
        local shore = snapAt(surface.x + ux * 2.0, surface.y + 0.5, surface.z + uz * 2.0, roofBadY, team)
        if shore and flat(shore, p.position) <= radius then
            return shore
        end
        return surface
    end
    -- Narrow deck/bridge: probe shortened offsets on the same elevation before falling back to `surface`.
    local baseAng = math.atan2(offsetZ, offsetX)
    local baseR = math.max(0.22, math.sqrt(offsetX * offsetX + offsetZ * offsetZ)) * radius
    for i = 1, #SPREAD_STEPS do
        local step = SPREAD_STEPS[i]
        local a = baseAng + step[1]
        local r = baseR * step[2]
        local alt = snapAt(p.position.x + math.cos(a) * r, surface.y + 0.5, p.position.z + math.sin(a) * r, roofBadY, team)
        if alt then
            return alt
        end
    end
    return surface
end

-- A demotion supplies a height, not a walkable spot. Share it only after a fresh snap on that floor.
local function cachedFloorSpot(fc, center, spot, y, roofBadY, team)
    local surface = snapAt(spot.x, y + 0.5, spot.z, roofBadY, team) or snapAt(center.x, y + 0.5, center.z, roofBadY, team)
    if surface and not fc.anchor and y == fc.topY and math.abs(surface.y - y) <= SNAP_HEIGHT_TOLERANCE then
        fc.anchor = surface
    end
    return surface
end

-- The walkable spot on a flag's own level. The flag's transform is its marker, 4-11 m up, so scan down in 1.5 m steps
-- and take the first navmesh found (a bridge deck before the ground below). When a lower floor has been online-verified
-- to capture (via Points.IsInside), ~35% of bots (or those arriving from below) split onto the lower floor to stop jams.
-- Returns nil when no dry grounded navmesh exists inside the capture radius (shared negative cache).
local function resolveGoal(p, offsetX, offsetZ, botId, feetY, team)
    local radius = Points.Radius(p)
    local spot = vector.create(p.position.x + offsetX * radius, p.position.y, p.position.z + offsetZ * radius)
    -- No navmesh (none on the level, or not streamed in yet): nothing to check against, so head for the flag as main did.
    if not NavMesh:IsAvailable() then
        return spot
    end
    local fc = p.key and floorCache[p.key] or nil
    local fcSame = fc ~= nil and flat(fc, p.position) < 2.0
    local roofExpired = fcSame and fc.roofBadY ~= nil and Clock.now >= (fc.roofBadUntil or 0)
    if roofExpired then
        fc.roofBadY = nil
        fc.roofBadUntil = nil
    end
    local roofBadY = (fcSame and fc.roofBadY ~= nil and Clock.now < (fc.roofBadUntil or 0)) and fc.roofBadY or nil
    local roofBadUntil = roofBadY and fc.roofBadUntil or nil
    if fcSame and fc.failed then
        if not roofExpired and fc.badVersion == BadGoals.version and (Clock.now - fc.at) < NO_SURFACE_RETRY then
            local personal = snapNearby(spot.x, p.position.y + 0.5, spot.z)
            if personal and not Water.IsDeep(personal) and not BadGoals.Near(personal)
                and math.abs(personal.y - p.position.y) <= 2.5
                and (not roofBadY or personal.y < roofBadY - ROOF_SKIP_DY) then
                floorCache[p.key] = { x = p.position.x, z = p.position.z, topY = personal.y, anchor = personal,
                    lowerY = nil, roofBadY = roofBadY, roofBadUntil = roofBadUntil, failed = false,
                    badVersion = BadGoals.version, at = Clock.now }
                return personal
            end
            return nil
        end
    elseif fcSame and (Clock.now - fc.at) < FLOOR_CACHE_TTL then
        if fc.lowerY and fc.lowerY ~= fc.topY then
            local wantLower = (botId and (botId % 3 == 0)) or (feetY ~= nil and feetY < fc.lowerY + 1.8)
            if wantLower then
                local lowSpot = cachedFloorSpot(fc, p.position, spot, fc.lowerY, roofBadY, team)
                if lowSpot then
                    return spreadOnSurface(p, lowSpot, offsetX, offsetZ, radius, roofBadY, team)
                end
            end
        end
        -- Fast path: reuse cached topY surface (or outer dry shore anchor) instead of rescanning every vertical level.
        if fc.topY then
            local topSpot = cachedFloorSpot(fc, p.position, spot, fc.topY, roofBadY, team)
            if not topSpot and fc.anchor and math.abs(fc.anchor.y - fc.topY) <= SNAP_HEIGHT_TOLERANCE
                and (not roofBadY or fc.anchor.y < roofBadY - ROOF_SKIP_DY)
                and not BadGoals.Near(fc.anchor) and not Water.IsDeep(fc.anchor) then
                topSpot = fc.anchor
            end
            if topSpot then
                return spreadOnSurface(p, topSpot, offsetX, offsetZ, radius, roofBadY, team)
            end
        end
    end
    local covered = flagCovered(p)
    local outerRing = radius > 9.0 and math.min(radius - OUTER_RING_MARGIN, OUTER_RING_MAX) or nil
    local drop = -0.5
    while drop <= 13.0 do
        local y = p.position.y - drop
        if not roofBadY or y < roofBadY - ROOF_SKIP_DY then
            local surface = snapAt(p.position.x, y, p.position.z, roofBadY, team)
            local ring = 3.0
            while not surface and ring <= 8.0 do
                for k = 0, 7 do
                    local angle = 0.785398 * k
                    surface = snapAt(p.position.x + math.cos(angle) * ring, y, p.position.z + math.sin(angle) * ring, roofBadY, team)
                    if surface then
                        break
                    end
                end
                ring += 2.5
            end
            if not surface and outerRing and outerRing > 8.5 then
                for k = 0, 7 do
                    local angle = 0.785398 * k
                    surface = snapAt(p.position.x + math.cos(angle) * outerRing, y, p.position.z + math.sin(angle) * outerRing, roofBadY, team)
                    if surface then
                        break
                    end
                end
            end
            -- A flag inside a covered building: an open-sky surface above it is the roof, not the floor. Keep scanning down.
            if surface and covered and not rayHits(surface + vector.create(0, 1.8, 0), surface + vector.create(0, 14.0, 0)) then
                surface = nil
                Stats.Add("coveredFlagRoofSkips")
            end
            if surface then
                if p.key then
                    local rec = floorCache[p.key]
                    if not rec or rec.failed or (Clock.now - rec.at) >= FLOOR_CACHE_TTL or flat(rec, p.position) > 2.0 then
                        floorCache[p.key] = { x = p.position.x, z = p.position.z, topY = surface.y, anchor = surface,
                            lowerY = nil, roofBadY = roofBadY, roofBadUntil = roofBadUntil, failed = false,
                            badVersion = BadGoals.version, at = Clock.now }
                    elseif not roofBadY and surface.y > rec.topY then
                        rec.topY = surface.y
                        rec.anchor = surface
                    elseif not rec.anchor or math.abs(rec.anchor.y - rec.topY) > SNAP_HEIGHT_TOLERANCE
                        or (roofBadY and rec.anchor.y >= roofBadY - ROOF_SKIP_DY)
                        or BadGoals.Near(rec.anchor) or Water.IsDeep(rec.anchor) then
                        if not rec.lowerY and not roofBadY then
                            rec.topY = surface.y
                        end
                        rec.anchor = math.abs(surface.y - rec.topY) <= SNAP_HEIGHT_TOLERANCE and surface or nil
                    end
                end
                return spreadOnSurface(p, surface, offsetX, offsetZ, radius, roofBadY, team)
            end
        end
        drop += 1.5
    end
    local snapped = snapNearby(spot.x, p.position.y + 0.5, spot.z)
    if snapped and BadGoals.Near(snapped) then
        local belowY = BadGoals.BelowY and BadGoals.BelowY(snapped) or nil
        if belowY then
            local lower = snapAt(spot.x, belowY + 0.5, spot.z, roofBadY, team)
                or snapAt(p.position.x, belowY + 0.5, p.position.z, roofBadY, team)
            if lower then
                return lower
            end
        end
    elseif snapped and not Water.IsDeep(snapped) and math.abs(snapped.y - p.position.y) <= 2.5
        and not (team and Game:IsOutsideCombatArea(snapped, team))
        and (not roofBadY or snapped.y < roofBadY - ROOF_SKIP_DY) then
        if p.key then
            floorCache[p.key] = { x = p.position.x, z = p.position.z, topY = snapped.y, anchor = snapped,
                lowerY = nil, roofBadY = roofBadY, roofBadUntil = roofBadUntil, failed = false,
                badVersion = BadGoals.version, at = Clock.now }
        end
        return snapped
    end
    if p.key then
        floorCache[p.key] = { x = p.position.x, z = p.position.z, roofBadY = roofBadY, roofBadUntil = roofBadUntil,
            failed = true, badVersion = BadGoals.version, at = Clock.now }
    end
    return nil
end

local function bankAtHeight(center, dx, dz, y, team, roofBadY, outerFirst)
    for i = 1, #APPROACH_RADII do
        local scale = APPROACH_RADII[outerFirst and #APPROACH_RADII + 1 - i or i]
        local spot = snapAt(center.x + dx * scale, y, center.z + dz * scale, roofBadY, team)
        if spot and not Game:IsOutsideCombatArea(spot, team) then
            return spot
        end
    end
    return nil
end

-- A missing navmesh sample need not mean missing ground. Try the bot's original spot, then the near bank.
-- Neither a ray hit nor a spot outside the zone proves a capture floor for other bots.
local function flagApproach(p, flag, feet, radius, team, roofBadY)
    local x = p.position.x + flag.offsetX * radius
    local z = p.position.z + flag.offsetZ * radius
    local from = vector.create(x, p.position.y + APPROACH_PROBE_UP, z)
    local to = vector.create(x, p.position.y - SNAP_HEIGHT_TOLERANCE, z)
    local hit = RaycastManager:Raycast(from, to, OBSTACLE_FLAGS, 0.98)
    if hit and hit.normal.y >= APPROACH_MIN_NORMAL and not Water.IsDeep(hit.position)
        and (not roofBadY or hit.position.y < roofBadY - ROOF_SKIP_DY)
        and not BadGoals.Near(hit.position) and not Game:IsOutsideCombatArea(hit.position, team) then
        return hit.position
    end
    if not NavMesh:IsAvailable() then
        return nil
    end
    local distance = flat(feet, p.position)
    local dx = distance > 0 and (feet.x - p.position.x) * radius / distance or radius
    local dz = distance > 0 and (feet.z - p.position.z) * radius / distance or 0
    local sameLevel = bankAtHeight(p.position, dx, dz, feet.y, team, roofBadY, false)
    if sameLevel then
        return sameLevel
    end
    -- A bot on a hill may be far above both banks. Try the waterline from the outside in, away from the wet edge.
    local surface = Water.Surface(p.position)
    if surface and math.abs(feet.y - (surface + APPROACH_PROBE_UP)) > SNAP_HEIGHT_TOLERANCE then
        return bankAtHeight(p.position, dx, dz, surface + APPROACH_PROBE_UP, team, roofBadY, true)
    end
    return nil
end

-- Per-bot flag state (bot.objective.flag), reset each life.
function Conquest.NewState()
    return {
        key = nil,                 -- the flag it goes for (Points key)
        timer = 0.0,               -- > 0: keep it
        rescuing = false,
        offsetX = 0.0, offsetZ = 0.0, -- its own spot in the zone (fractions of the radius)
        goal = nil, goalFor = nil, -- the resolved spot and the flag it belongs to
        approach = nil, -- temporary waypoint while waiting for a dry capture floor
        failedApproaches = {}, -- failed floor records for this bot, keyed by flag
        badGoalRepickAt = 0.0,
        badGoalVersion = -1,
        badFlankVersion = -1,
        patrolling = false,
        patrolTimer = 0.0,
        levelMismatchTimer = 0.0,
        supportFor = nil, supportTimer = 0.0, supportSpot = nil,
        flankFor = nil, flankActive = false, flankDone = false, flankPoint = nil,
        flankWaypoints = nil, flankIndex = 1,
        holdTimer = 0.0, lookAround = 0.0,
        defending = false, defenseCover = false,
        securedHoldFor = nil, securedHoldTime = 0.0, securedHoldLogged = false,
        attackTargets = 0,
        hasThreat = false, threat = nil, -- where attacks come from: the nearest enemy-owned point over 25 m away
    }
end

local function newObjective(flag)
    -- A new flag: its own spot between 20% and 60% of the capture radius, so attackers fan out inside the zone.
    local angle = math.random() * TWO_PI
    local fraction = 0.20 + 0.40 * math.sqrt(math.random())
    flag.offsetX, flag.offsetZ = math.cos(angle) * fraction, math.sin(angle) * fraction
    flag.goalFor = nil
    flag.patrolling = false
    flag.flankFor, flag.flankActive, flag.flankDone, flag.flankPoint = nil, false, false, nil
    flag.flankWaypoints, flag.flankIndex = nil, 1
end

local function available(bot)
    local o = bot.objective
    return o and not o.escort and not o.retreating and not bot.revive and not bot.drive and not bot.flight
        and not bot.player.inVehicle and not (bot.bounds and bot.bounds.outside)
        and (not bot.order or bot.order.kind == "objective")
end

-- An unsuccessful bank approach should not pull this bot back from its next assignment every other tick.
-- A teammate can still try another approach. Finding a floor replaces the shared record for both of them.
local function waitingForFloor(bot, point)
    local failed = bot.objective.flag.failedApproaches[point.key]
    return failed and failed == floorCache[point.key] and failed.badVersion == BadGoals.version
        and Clock.now - failed.at < NO_SURFACE_RETRY and flat(failed, point.position) < 2.0
        and (not failed.roofBadY or Clock.now < failed.roofBadUntil) and not Points.IsInside(point, bot.player)
end

local function responding(bot, point, feet)
    if not available(bot) or waitingForFloor(bot, point) then
        return false
    end
    local flag = bot.objective.flag
    -- Keep a committed slot through a brief fight, but release it for a revive or vehicle.
    return (flag.rescuing and flag.timer > 0)
        or (not (bot.combat and bot.combat.targetVisible) and flat(point.position, feet) <= NEAR_RESCUE_RANGE)
end

local function canDivert(bot, current, feet)
    if not available(bot) or bot.objective.squadLeadFlag or (bot.combat and bot.combat.targetVisible) then
        return false
    end
    if not current then
        return true
    end
    local team = bot.player.teamId
    if Points.Secured(current, team) then
        return not Points.Threatened(current, team)
    end
    return not Points.IsInside(current, bot.player) and flat(current.position, feet) >= Points.Radius(current) * 1.5
end

-- Revives are assigned after BeginTick. Count once per threatened flag on demand, using that same soldier snapshot.
local function reliefCount(point, tick)
    local key = point.key
    local count = tick.relief[key]
    if count then
        return count
    end
    count = 0
    for _, entry in ipairs(tick.alive) do
        local bot = tick.botsById[entry.id]
        local player = bot and bot.player or entry.player
        if player and player.teamId == point.team then
            if Points.IsInside(point, player) then
                count += 1
            elseif bot and bot.objective then
                local target = bot.objective.flag.key
                if target == key then
                    if responding(bot, point, entry.position) then
                        count += 1
                        tick.incoming[entry.id] = key
                    end
                elseif not tick.localHelp[key] and flat(point.position, entry.position) <= NEAR_RESCUE_RANGE
                    and canDivert(bot, Points.Get(target), entry.position) and not waitingForFloor(bot, point) then
                    -- Give local volunteers this snapshot to respond before a distant bot takes their slot.
                    tick.localHelp[key] = true
                end
            end
        end
    end
    tick.relief[key] = count
    return count
end

-- Keep the ordinary choice cost separate from the responders available to a threatened flag.
local function setFlag(bot, point, tick, rescuing)
    local flag = bot.objective.flag
    local key = point and point.key
    flag.rescuing = rescuing
    if flag.key == key then
        return
    end
    local counts = tick.assigned[bot.player.teamId]
    if counts then
        if flag.key and counts[flag.key] then
            counts[flag.key] -= 1
        end
        if key then
            counts[key] = (counts[key] or 0) + 1
        end
    end
    local id = bot.player.id
    local old = tick.incoming and tick.incoming[id]
    if old then
        tick.relief[old] -= 1
        tick.incoming[id] = nil
    end
    flag.key = key
    if key and point.team == bot.player.teamId and tick.relief and tick.relief[key]
        and not Points.IsInside(point, bot.player) then
        local entry = Perception.Find(tick.alive, id)
        if entry and responding(bot, point, entry.position) then
            tick.relief[key] += 1
            tick.incoming[id] = key
        end
    end
end

function Conquest.ClearFlag(bot, tick)
    if bot.objective.flag.rescuing then
        bot.objective.flag.timer = 0
    end
    setFlag(bot, nil, tick, false)
end

-- The flag this bot goes for this tick, or nil. tick.assigned[team][key] counts the team's bots per flag. Order:
-- rescue a threatened flag within 150 m, keep a flag being captured, then the director's flag, else the nearest one.
function Conquest.Choose(bot, feet, deltaTime, tick)
    local o = bot.objective
    local flag = o.flag
    local team = bot.player.teamId
    local points = Points.List()
    if #points == 0 then
        Conquest.ClearFlag(bot, tick)
        return nil
    end
    local current = Points.Get(flag.key)
    if not o.roleAssigned then
        o.roleAssigned = true
        o.defenderRole = math.random() < 0.2
    end
    local counts = tick.assigned[team]
    flag.timer -= deltaTime

    if flag.rescuing then
        if not current or not Points.Secured(current, team) or not available(bot) or o.squadLeadFlag then
            flag.timer = 0
        elseif Points.Threatened(current, team) and flag.timer > 0 then
            return current
        end
        flag.rescuing = false
    end

    if canDivert(bot, current, feet) then
        local rescue, rescueDistance = nil, RESCUE_RANGE
        for _, p in ipairs(points) do
            if Points.Threatened(p, team) then
                local d = flat(p.position, feet)
                local nearby = d <= NEAR_RESCUE_RANGE
                if d < rescueDistance and (nearby or ((counts and counts[p.key]) or 0) < RESCUE_LIMIT)
                    and not waitingForFloor(bot, p) and tick.alive and Perception.Find(tick.alive, bot.player.id)
                    and reliefCount(p, tick) < RESCUE_LIMIT
                    and (nearby or not tick.localHelp[p.key]) then
                    rescue, rescueDistance = p, d
                end
            end
        end
        if rescue then
            Stats.Add("flagRescues")
            if counts and (counts[rescue.key] or 0) >= RESCUE_LIMIT then
                Stats.Add("flagRescueReplacements")
            end
            Log.Limited("flag rescue", string.format("%s (team %d) -> RESCUE threatened flag %s %.0f m away", bot.name, team, rescue.name, rescueDistance))
            -- (Its own spot in the zone is kept; only the resolved goal is dropped.)
            flag.timer = RESCUE_TIME
            setFlag(bot, rescue, tick, true)
            flag.patrolling = false
            flag.goalFor = nil
            bot.steer.detourTimer = 0
            bot.steer.progressMark = nil
            o.why = string.format("rescue %s (contested, %.0f m)", rescue.name, rescueDistance)
            return rescue
        end
    end

    -- The game switched the current flag off (a sector fell or closed): choose again now.
    if current and not Points.IsCapturable(current) and not Points.IsStaging(current) then
        Log.Limited("flag off", string.format("%s: %s is no longer capturable (sector change) - choosing again", bot.name, current.name))
        current = nil
        flag.timer = 0
    end

    -- Proximity alone can lock a bot to the wrong side of a flooded flag, even after the approach failed.
    local missing = current and not flag.goal and not flag.approach and flag.goalFor == current.key and floorCache[current.key]
    local noApproach = missing and missing.failed and flat(missing, current.position) < 2.0
        and Clock.now < flag.badGoalRepickAt and not o.squadLeadFlag and not Points.IsInside(current, bot.player)
    if current then
        local onPoint = not noApproach and flat(current.position, feet) < Points.Radius(current) * 1.5
        if not Points.Secured(current, team) then
            -- Irregular zones can extend well past the estimated radius.
            local orderedAway = o.squadLeadFlag and current.key ~= o.squadLeadFlag
            if not onPoint and not orderedAway and Points.IsInside(current, bot.player) then
                Stats.Add("flagCaptureEdgeTicks")
                onPoint = true
            end
            -- Still capturing (or contested): stay on it until it is fully ours, whatever the timer says (unless a new squad order arrived).
            if not orderedAway and (onPoint or flag.timer > 0) then
                if onPoint then
                    flag.timer = math.max(flag.timer, 2.0)
                end
                return current
            end
        elseif flag.timer > 2.0 then
            flag.timer = 2.0 -- secured: linger briefly, then move on
            return current
        elseif flag.timer > 0 then
            return current
        end
    end

    flag.attackTargets = 0
    for _, p in ipairs(points) do
        if Points.IsCapturable(p) and not Points.Secured(p, team) and not Points.IsBase(p) then
            flag.attackTargets += 1
        end
    end
    local function assigned(p)
        local count = (counts and counts[p.key]) or 0
        return flag.key == p.key and count - 1 or count
    end

    -- Where attacks come from: the nearest enemy-owned point, HQ included. Over 25 m only: sector modes hide enemy
    -- points right under each flag.
    flag.hasThreat = false
    local bestThreat = math.huge
    for _, p in ipairs(points) do
        if p.team ~= 0 and p.team ~= team then
            local d = flat(p.position, feet)
            if d > 25 and d < bestThreat then
                bestThreat = d
                flag.threat = p.position
                flag.hasThreat = true
            end
        end
    end
    -- An enemy the team spotted in the last 10 s within 150 m is a better threat direction than the HQ.
    local seen = Perception.NearestSpotted(team, feet, 10, 150)
    if seen and flat(seen, feet) > 5 then
        flag.threat = seen
        flag.hasThreat = true
        Stats.Add("threatFromSpotted")
    end

    local function choose(attack, knownFloor)
        local best, bestCost = nil, math.huge
        for _, p in ipairs(points) do
            local fc = knownFloor and floorCache[p.key]
            local eligible = not knownFloor or (p.key ~= current.key and fc and fc.anchor and flat(fc, p.position) < 2.0
                and Clock.now - fc.at < FLOOR_CACHE_TTL and not BadGoals.Near(fc.anchor) and not Water.IsDeep(fc.anchor)
                and not Game:IsOutsideCombatArea(fc.anchor, team))
            if eligible and (not Points.Secured(p, team)) == attack and Points.IsCapturable(p) and not Points.IsBase(p) then
                local cost = flat(p.position, feet) + TEAMMATE_PENALTY * assigned(p) + math.random() * 15
                if Points.Threatened(p, team) then
                    cost *= 0.5 -- under attack: defenders go there first
                end
                if cost < bestCost then
                    best, bestCost = p, cost
                end
            end
        end
        return best
    end

    -- A tank driver attacks: a defend order parks it on a held flag with nobody near. Held flags only when there is
    -- nothing to attack, and a secured, unthreatened director flag is passed over.
    local drive = bot.drive
    local ride = drive and drive.seat == 0 and drive.phase == "driving" and Vehicles.Find(drive.vehicleId) or nil
    local tankDriver = ride ~= nil and ride.armour
    local defends = o.defenderRole and not tankDriver
    local chosen, why = nil, nil
    local directed = Points.Get(o.directorKey)
    if directed and (Points.IsCapturable(directed) or Points.IsStaging(directed))
        and not (tankDriver and Points.Secured(directed, team) and not Points.Threatened(directed, team)) then
        chosen = directed
        why = o.directorRole == 2 and "guard (director)" or o.directorRole == 3 and "patrol (director)" or "attack (director)"
        Stats.Add("directorChoices")
    end
    if not chosen and noApproach then
        -- Respect orders and keep the same role. Switch only to another flag with a known dry floor.
        chosen = choose(not Points.Secured(current, team), true) or current
        why = chosen == current and "waiting for a dry approach" or "dry approach to another flag"
    end
    if not chosen then
        chosen = choose(not defends, false)
        why = chosen and (defends and "defend (own pick, garrison role)" or "attack (own pick)")
    end
    if not chosen then
        chosen = choose(defends, false) -- nothing of that kind: the other
        why = chosen and (defends and "attack (nothing to defend)" or "defend (nothing to attack)")
    end
    if not chosen then
        -- Nothing capturable: the next sector, nearest first.
        local best = math.huge
        for _, p in ipairs(points) do
            if Points.IsStaging(p) then
                local d = flat(p.position, feet)
                if d < best then
                    best, chosen = d, p
                end
            end
        end
        if chosen then
            why = string.format("%s the next sector (%s, not capturable yet)", chosen.team == team and "fall back to" or "move up to", chosen.name)
            if chosen.key ~= flag.key then
                Stats.Add("sectorMoves")
                Log.Limited("sector move", string.format("%s (team %d) -> %s the next sector's flag %s %.0f m away (not capturable yet)",
                    bot.name, team, chosen.team == team and "FALL BACK to" or "MOVE UP to", chosen.name, best))
            end
        end
    end
    flag.timer = 4 + math.random() * 2
    if chosen and chosen.key ~= flag.key then
        newObjective(flag)
        Stats.Add(Points.Secured(chosen, team) and "defendChoices" or "attackChoices")
        Log.Limited("flag choice", string.format("%s (team %d) -> %s %s owner %d%s - %s", bot.name, team,
            Points.Secured(chosen, team) and "DEFEND" or "ATTACK", chosen.name, chosen.team, chosen.contested and " contested" or "", why))
    elseif not chosen and flag.key then
        Log.Limited("no flag", string.format("%s (team %d) has no flag objective (nothing capturable)", bot.name, team))
    end
    setFlag(bot, chosen, tick, false)
    o.why = why or "no flag objective"
    return chosen
end

-- Where the bot heads this tick, for Targeting's "gunfire toward the objective" (its spot, else the flag).
function Conquest.Hint(bot, p)
    local flag = bot.objective.flag
    local resolvedGoal = (flag.goalFor == p.key and flag.goal) or nil
    local center = resolvedGoal or p.position
    -- Spread bots across the capture zone instead of stacking on its centre (Breakthrough funnels every attacker onto
    -- one objective, so they pile up). A stable per-bot offset inside the radius, snapped to the navmesh and cached per
    -- objective; still well within the zone so they capture. Tiny zones keep the centre.
    local spread = math.min(Points.Radius(p) * 0.6, 7.0)
    if spread < 2.0 then
        return center
    end
    local o = bot.objective
    if o.captureKey ~= p.key or not o.captureSpot or (resolvedGoal ~= nil and o.captureGoal ~= resolvedGoal) then
        local id = bot.player.id
        local angle = (id * 2.39996) % (2 * math.pi)
        local dist = spread * (0.35 + (id * 0.618 % 1) * 0.65)
        local spot = vector.create(center.x + math.cos(angle) * dist, center.y, center.z + math.sin(angle) * dist)
        local snapped = NavMesh:Snap(spot)
        o.captureSpot = (snapped and not Water.IsDeep(snapped) and not Game:IsOutsideCombatArea(snapped, bot.player.teamId))
            and snapped or center
        o.captureKey = p.key
        o.captureGoal = resolvedGoal
    end
    return o.captureSpot
end

-- A support spot just outside a full flag, not one another bot took in the last 15 s.
local function pickSupportSpot(flag, p, feet, team)
    local radius = Points.Radius(p)
    flag.supportSpot = feet -- here, if no spot is found
    for _ = 1, 8 do
        local angle = math.random() * TWO_PI
        local fraction = 1.25 + 0.35 * math.random()
        local onMesh = snapNearby(p.position.x + math.cos(angle) * fraction * radius, feet.y + 1.0,
            p.position.z + math.sin(angle) * fraction * radius)
        if onMesh and math.abs(onMesh.y - feet.y) <= 4.0 and not Water.IsDeep(onMesh) and not Water.Near(onMesh)
            and not Game:IsOutsideCombatArea(onMesh, team) then
            local taken = false
            for _, other in ipairs(patrolSpots) do
                taken = taken or (other.at + 15 > Clock.now and math.sqrt((other.x - onMesh.x) ^ 2 + (other.z - onMesh.z) ^ 2) < 4.0)
            end
            if not taken then
                flag.supportSpot = onMesh
                break
            end
        end
    end
    notePatrolSpot(flag.supportSpot)
end

-- Scores a defense spot: waist-high cover and a clear view toward the threat; indoors, a window within 6 m wins.
-- Returns spot, score change, cover, window.
local function defenseScore(spot, threat, indoors)
    local tx, tz = threat.x - spot.x, threat.z - spot.z
    local tl = math.sqrt(tx * tx + tz * tz)
    tx = tl > 1e-3 and tx / tl or 0
    tz = tl > 1e-3 and tz / tl or 0
    local windowSpot = false
    if indoors then
        local sill = spot + vector.create(0, 0.9, 0)
        local d = 1.0
        while d <= 6.0 do
            if rayHits(sill, vector.create(spot.x + tx * d, spot.y + 0.9, spot.z + tz * d)) then
                local eyeFrom = vector.create(spot.x + tx * (d - 0.6), spot.y + 1.5, spot.z + tz * (d - 0.6))
                local eyeTo = vector.create(spot.x + tx * (d + 1.5), spot.y + 1.5, spot.z + tz * (d + 1.5))
                local walkTo = vector.create(spot.x + tx * (d - 0.6), spot.y + 0.5, spot.z + tz * (d - 0.6))
                if not rayHits(eyeFrom, eyeTo) and not rayHits(spot + vector.create(0, 0.5, 0), walkTo) then
                    spot = vector.create(spot.x + tx * (d - 0.6), spot.y, spot.z + tz * (d - 0.6))
                    windowSpot = true
                end
                break -- the first wall decides
            end
            d += 0.5
        end
    end
    local cover = rayHits(spot + vector.create(0, 0.8, 0), spot + vector.create(tx * 2.5, 0.8, tz * 2.5))
    local viewBlocked = rayHits(spot + vector.create(0, 1.5, 0), spot + vector.create(tx * 6, 1.5, tz * 6))
    local score = (cover and -4 or 0) + (viewBlocked and 6 or 0) - 5 -- (-5: the overhead term counts less)
    if windowSpot then
        cover = true
        score -= 8 -- a window toward the attackers: the best place in a house
    end
    return spot, score, cover, windowSpot
end

-- Cached 8 m overhead indoors check per bot (~1.0 s or 3 m movement) so bots on a flag don't raycast every think.
local function isBotIndoors(flag, feet)
    if not flag.indoorsAt or (Clock.now - flag.indoorsAt) >= 1.0
        or not flag.indoorsPos or flat(flag.indoorsPos, feet) > 3.0 then
        flag.indoorsCached = rayHits(feet + vector.create(0, 1.8, 0), feet + vector.create(0, 10.0, 0))
        flag.indoorsAt = Clock.now
        flag.indoorsPos = feet
    end
    return flag.indoorsCached
end

-- A new spot on the flag, best of 4 (defending 6): prefers the open, away from other bots' picks and from the bot's
-- own feet (so it actually moves round the flag); defenders also score cover and view. Spots lie between 38% and 92%
-- of the radius (the perimeter, not the centre); a defender's first samples face the threat side (+-105 degrees), the
-- last two stay all round so the rear isn't left open.
local function pickPatrolSpot(bot, flag, p, feet, inside, defensive)
    flag.patrolTimer = defensive and 6 + math.random() * 6 or 4 + math.random() * 4
    local team = bot.player.teamId
    local radius = Points.Radius(p)
    local bestScore, bestSpot, bestCover, bestWindow = math.huge, flag.goal, false, false
    local skips = 0
    -- Only treat elevation differences as "another floor" when under a ceiling/bridge OR when the vertical jump is
    -- steep (> 19 deg); never block bots from climbing open outdoor beaches/hills inside large sloped capture zones!
    local botIndoors = inside and isBotIndoors(flag, feet)
    local samples = defensive and 6 or 4
    local threatAngle = defensive and flag.threat and math.atan2(flag.threat.z - p.position.z, flag.threat.x - p.position.x) or nil
    for idx = 1, samples do
        local angle, fraction
        if threatAngle and idx <= samples - 2 then
            angle = threatAngle + (math.random() - 0.5) * 3.66
            fraction = 0.48 + 0.47 * math.sqrt(math.random())
        else
            angle = math.random() * TWO_PI
            fraction = 0.38 + 0.54 * math.sqrt(math.random())
        end
        local offsetX, offsetZ = math.cos(angle) * fraction, math.sin(angle) * fraction
        local spot = resolveGoal(p, offsetX, offsetZ, bot.player.id, feet.y, team)
        local usable = spot ~= nil and not Water.IsDeep(spot)
        if not spot then
            skips += 1
        else
            local dy = math.abs(spot.y - feet.y)
            local horiz = flat(spot, feet)
            local otherFloor = (botIndoors and dy > 2.0) or (not botIndoors and dy > math.max(2.2, horiz * 0.35))
            if inside and otherFloor then
                -- A spot on another floor: that spot on the bot's own level instead (or skip it).
                local onMesh = snapNearby(p.position.x + offsetX * radius, feet.y + 0.5, p.position.z + offsetZ * radius)
                if not onMesh or math.abs(onMesh.y - feet.y) > 1.6 or Water.IsDeep(onMesh) or Game:IsOutsideCombatArea(onMesh, team) then
                    skips += 1
                    usable = false
                else
                    spot = onMesh
                    usable = true
                end
            end
            if usable then
                local indoors = rayHits(spot + vector.create(0, 2, 0), spot + vector.create(0, 12, 0))
                local score = indoors and 10 or 0
                -- On the bad-goal list: practically excluded. Shoreline spots and the bot's own spot score worse.
                if BadGoals.Near(spot) then
                    score += 25
                end
                if Water.Near(spot) then
                    score += 12
                end
                if flat(spot, feet) < 4.5 then
                    score += 10
                end
                for _, other in ipairs(patrolSpots) do
                    -- A spot a bot got long-stuck reaching (marked into the future): practically excluded.
                    if other.at > Clock.now + 5 and math.sqrt((other.x - spot.x) ^ 2 + (other.z - spot.z) ^ 2) < 3 and math.abs(other.y - spot.y) < 3 then
                        score += 25
                    end
                    -- Keep picks apart (defenders further) so bots don't jam each other.
                    if other.at + (defensive and 18 or 8) > Clock.now and math.sqrt((other.x - spot.x) ^ 2 + (other.z - spot.z) ^ 2) < (defensive and 5 or 4)
                        and math.abs(other.y - spot.y) < 3 then
                        score += defensive and 6 or 3
                    end
                end
                local cover, windowSpot = false, false
                if defensive then
                    local change
                    spot, change, cover, windowSpot = defenseScore(spot, flag.threat, indoors)
                    score += change
                end
                score += math.random() * 0.5
                if score < bestScore then
                    bestScore, bestSpot, bestCover, bestWindow = score, spot, cover, windowSpot
                    flag.offsetX, flag.offsetZ = offsetX, offsetZ
                end
            end
        end
    end
    flag.defenseCover = defensive and bestCover
    if defensive and bestSpot then
        Stats.Add("defenseSpots")
        if bestCover then
            Stats.Add("defenseCover")
        end
        if bestWindow then
            Stats.Add("windowSpots")
        end
        Log.Limited("defense spot", string.format("%s defending %s (%s, %s): spot %.1f m from the flag toward the threat %.0f m away, %s, holding %.1f s",
            bot.name, p.name, GameMode.Current(), bot.objective.defenderRole and "garrison role" or "nothing to attack",
            flat(bestSpot, p.position), flat(flag.threat, p.position), bestWindow and "AT A WINDOW" or bestCover and "in cover" or "no cover",
            flag.patrolTimer))
    end
    flag.patrolSkips = skips
    if bestSpot then
        flag.goal = bestSpot
        flag.goalFor = p.key
        notePatrolSpot(bestSpot)
    end
end

-- Walk into the flag's zone, then hold it. Writes the bot's movement and view for this tick.
function Conquest.Move(bot, transform, p, deltaTime, tick)
    local flag = bot.objective.flag
    local team = bot.player.teamId
    local feet = transform.trans
    local move = bot.move
    -- The game's players-inside list decides whether the bot is capturing; our spot may be on a floor it doesn't need.
    local inside = Points.IsInside(p, bot.player)
    local radius = Points.Radius(p)
    local inWater = (bot.steer and bot.steer.water and bot.steer.water.swimming == true)
        or Water.InWater(feet.x, feet.y, feet.z)
    local fc = p.key and floorCache[p.key] or nil
    local sameFlag = fc ~= nil and flat(fc, p.position) < 2.0
    local roofBadActive = sameFlag and fc.roofBadY ~= nil and Clock.now < (fc.roofBadUntil or 0)
    local staleRoofGoal = roofBadActive and flag.goal and flag.goal.y >= fc.roofBadY - ROOF_SKIP_DY
    local goalBad = false
    if flag.goalFor == p.key and flag.goal and Clock.now >= (flag.badGoalRepickAt or 0)
        and flag.badGoalVersion ~= BadGoals.version then
        flag.badGoalVersion = BadGoals.version
        goalBad = BadGoals.Near(flag.goal)
    end
    local needRepick = flag.goalFor ~= p.key
        or (not flag.goal and ((sameFlag and not fc.failed and NavMesh:IsAvailable()) or Clock.now >= (flag.badGoalRepickAt or 0)))
        or ((staleRoofGoal or goalBad) and Clock.now >= (flag.badGoalRepickAt or 0))
    if needRepick then
        if flag.goalFor == p.key then
            local angle = math.random() * TWO_PI
            local fraction = 0.20 + 0.40 * math.sqrt(math.random())
            flag.offsetX = math.cos(angle) * fraction
            flag.offsetZ = math.sin(angle) * fraction
            flag.badGoalRepickAt = Clock.now + BAD_GOAL_REPICK_COOLDOWN
        else
            flag.badGoalRepickAt = 0
        end
        flag.goal = resolveGoal(p, flag.offsetX, flag.offsetZ, bot.player and bot.player.id or nil, feet.y, team)
        flag.failedApproaches[p.key] = nil
        flag.approach = nil
        flag.goalFor = p.key
        flag.badGoalVersion = BadGoals.version
        if flag.goal then
            Log.Limited("flag goal", string.format("%s flag %s at y %.1f -> goal [%.1f, %.1f, %.1f] (%.1f m below the flag marker)", bot.name,
                p.name, p.position.y, flag.goal.x, flag.goal.y, flag.goal.z, p.position.y - flag.goal.y))
        else
            flag.badGoalRepickAt = Clock.now + NO_SURFACE_RETRY
            Stats.Add("flagNoDrySurface")
            if not inside or inWater then
                flag.approach = flagApproach(p, flag, feet, radius, team, roofBadActive and fc.roofBadY or nil)
                if flag.approach then
                    Stats.Add("flagApproaches")
                else
                    flag.timer = 0
                end
            end
        end
    end
    -- Online two-floor learning: if a bot is verified INSIDE the capture zone on a dry lower level >= 3 m below topY,
    -- record that lower floor so subsequent squads can split across both floors without choking a single staircase.
    if inside and not inWater and not Water.IsDeep(feet) and p.key then
        local fc = floorCache[p.key]
        if fc and fc.topY and flat(fc, p.position) < 2.0 and feet.y <= fc.topY - 3.0 and feet.y >= fc.topY - 11.0 then
            if not fc.lowerY then
                Stats.Add("navMultiFloorLearned")
            end
            fc.lowerY = feet.y
            fc.at = Clock.now
        end
    end
    local goal = flag.goal
    if not goal then
        if flag.approach and (not inside or inWater) then
            local blocked = flag.badGoalVersion ~= BadGoals.version and BadGoals.Near(flag.approach)
            flag.badGoalVersion = BadGoals.version
            if not blocked and flat(flag.approach, feet) > APPROACH_ARRIVAL
                and not Game:IsOutsideCombatArea(flag.approach, team) then
                Navigator.NavigateTo(bot, transform, flag.approach, deltaTime, true, false)
                return
            end
            flag.approach = nil
            flag.timer = 0
        end
        if not inside and not flag.approach then
            local failed = floorCache[p.key]
            if failed and failed.failed and flag.failedApproaches[p.key] ~= failed then
                flag.failedApproaches[p.key] = failed
                if flag.rescuing then
                    Stats.Add("flagRescuesWithoutApproach")
                end
            end
        end
        if Steering.Hold then
            Steering.Hold(bot)
        end
        return
    end
    local distance = flat(goal, feet)
    local centreDistance = flat(p.position, feet)

    -- Enough teammates inside an unsecured flag (MaxCaptureMultiplier): only park close extra bots briefly on a wider
    -- perimeter (never trap bots in water, outside an already-owned flag, or 3 radii away).
    if not inWater and not inside and not Points.Secured(p, team) then
        local mates = tick.insideByTeam[p.key] and tick.insideByTeam[p.key][team] or 0
        if mates >= p.maxCapture and centreDistance < radius * 1.8 then
            flag.supportTimer -= deltaTime
            if flag.supportFor ~= p.key or flag.supportTimer <= 0 then
                flag.supportFor = p.key
                flag.supportTimer = 4 + math.random() * 3
                pickSupportSpot(flag, p, feet, team)
                Stats.Add("supportSpots")
                Log.Limited("support spot", string.format("%s (team %d): %d teammates already inside %s (MaxCaptureMultiplier %d) - support spot %.1f m from it, outside the area",
                    bot.name, team, mates, p.name, p.maxCapture, flat(flag.supportSpot, p.position)))
            end
            bot.objective.activity = "support outside " .. p.name
            if flat(flag.supportSpot, feet) > 2.5 then
                Navigator.NavigateTo(bot, transform, flag.supportSpot, deltaTime, centreDistance > radius * 1.4)
                return
            end
            -- There: watch the approach (the threat side), else the flag, with alert micro-patrol footwork.
            local look = flag.hasThreat and flag.threat or p.position
            Steering.Face(bot, transform, look.x - feet.x, look.z - feet.z, deltaTime)
            if LocalNav.ApplyHoldStrafe then
                LocalNav.ApplyHoldStrafe(bot, transform, deltaTime)
            elseif math.random() < deltaTime then
                move.strafe = math.random() < 0.5 and -0.6 or 0.6
            end
            return
        end
    end
    flag.supportFor = nil

    -- Under or over the goal on another level: flatten to feet.y only when actually capturing on dry ground (inside);
    -- when not inside (e.g. under a high bridge or in a river below a flag), never pretend the bot arrived below it —
    -- repick a fresh bridge/approach spot after 8 s on dry land, and keep swimming out when in water.
    local sameLevel = math.abs(feet.y - goal.y) < 3
    local mismatchRange = math.max(5.0, radius * 0.40)
    if not sameLevel and distance < mismatchRange and not inWater then
        local stuckBoost = (bot.nav and bot.nav.stuck) and 2.0 or 1.0
        flag.levelMismatchTimer += deltaTime * stuckBoost
        if inside and not Water.IsDeep(feet) and flag.levelMismatchTimer > 2.5 then
            flag.goal = vector.create(goal.x, feet.y, goal.z)
            goal = flag.goal
            flag.levelMismatchTimer = 0
            sameLevel = true
        elseif not inside and flag.levelMismatchTimer > 8.0 then
            local angle = math.random() * TWO_PI
            local fraction = 0.4 * math.sqrt(math.random())
            flag.offsetX = math.cos(angle) * fraction
            flag.offsetZ = math.sin(angle) * fraction
            flag.goalFor = nil
            flag.levelMismatchTimer = 0
            if bot.nav then
                bot.nav.stuck = true
            end
            Stats.Add("flagLevelRepicks")
        end
    else
        flag.levelMismatchTimer = 0
    end
    -- Before arriving the centre region counts too; while patrolling the bot walks to each spot.
    local arrived = distance <= 2.5 or (not flag.patrolling and centreDistance <= radius * 0.3)
    -- Inside the capture area on dry ground, a patrol spot on another floor isn't worth the stairs: stay on this level.
    if inside and not inWater and not flag.patrolling then
        flag.patrolling = true
        flag.patrolTimer = 0
        flag.goal = feet
        goal = feet
        Log.Limited("inside flag", string.format("%s inside %s (the game's list) at y %.1f, %.1f m from its spot - holding this level",
            bot.name, p.name, feet.y, distance))
    end
    -- Map-agnostic online multi-probe flanking (zero pre-baked waypoints): adapts lateral spread automatically to
    -- runtime flag spacing and splits crowded, high-threat, or stuck-choke corridors using the 2D tactical influence grid.
    local wantFlankCheck = flag.flankFor ~= p.key
    if not wantFlankCheck and not flag.flankActive and not flag.flankDone and centreDistance > FLANK_LIVE_MIN_DIST
        and Clock.now >= (flag.recheckFlankAt or 0) and LocalNav.CorridorPressure then
        flag.recheckFlankAt = Clock.now + FLANK_RECHECK_PERIOD
        local liveP, _, liveT, liveK = LocalNav.CorridorPressure(team, feet.x, feet.z, p.position.x, p.position.z, bot)
        if liveP >= FLANK_LIVE_PRESSURE or liveK >= FLANK_LIVE_CHOKE or liveT >= FLANK_LIVE_THREAT then
            wantFlankCheck = true
        end
    end
    if wantFlankCheck then
        local isLivePivot = flag.flankFor == p.key
        flag.flankFor = p.key
        flag.flankActive = false
        flag.flankPoint, flag.flankWaypoints, flag.flankIndex = nil, nil, 1
        if not isLivePivot then
            flag.flankDone = false
        end
        flag.recheckFlankAt = Clock.now + FLANK_RECHECK_PERIOD
        local straightCrowd = 0.0
        local corridorP, corridorK, corridorT = 0.0, 0.0, 0.0
        if centreDistance > FLANK_SHORT_MIN_DIST then
            if LocalNav.CorridorPressure then
                local cP, cC, cT, cK = LocalNav.CorridorPressure(team, feet.x, feet.z, p.position.x, p.position.z, bot)
                corridorP, straightCrowd, corridorT, corridorK = cP, cC, cT, cK
            elseif centreDistance > 60 and LocalNav.CrowdHeat then
                local mx = (feet.x + p.position.x) * 0.5
                local mz = (feet.z + p.position.z) * 0.5
                straightCrowd = LocalNav.CrowdHeat(team, mx, mz, 18.0, bot.player and bot.player.id or nil)
            end
        end
        local highPressure = straightCrowd >= FLANK_HIGH_CROWD or corridorP >= FLANK_HIGH_PRESSURE
            or corridorK >= FLANK_HIGH_CHOKE or corridorT >= FLANK_HIGH_THREAT
        local flankProb = highPressure and FLANK_HIGH_PROB or FLANK_BASE_PROB
        if (centreDistance > FLANK_BASE_MIN_DIST or (highPressure and centreDistance > FLANK_SHORT_MIN_DIST))
            and math.random() < flankProb then
            local waypoints, out, side = buildMultiRouteFlank(bot, feet, p.position, team, runtimeFlagSpacing(), highPressure,
                flag.hasThreat and flag.threat or nil)
            if waypoints then
                flag.flankWaypoints, flag.flankIndex = waypoints, 1
                flag.flankPoint = waypoints[1]
                flag.flankActive = true
                flag.flankDone = true
                flag.badFlankVersion = -1
                Stats.Add("flankRoutes")
                Stats.Add("navUrbanFlanks")
                if isLivePivot then
                    Stats.Add("navLiveFlankPivots")
                end
                if #waypoints > 1 then
                    Stats.Add("flankDeepWraps")
                end
                Log.Limited("flank", string.format("%s flanking (%d-stage): %.0f m to the %s of the straight line to %s %.0f m away",
                    bot.name, #waypoints, math.abs(out), side < 0 and "left" or "right", p.name, centreDistance))
            end
        end
    end
    if flag.flankActive and flag.flankPoint then
        local toFlank = flat(flag.flankPoint, feet)
        local flankToFlag = flat(flag.flankPoint, p.position)
        local badFlank = false
        if flag.badFlankVersion ~= BadGoals.version then
            flag.badFlankVersion = BadGoals.version
            badFlank = BadGoals.Near(flag.flankPoint) or Water.IsDeep(flag.flankPoint)
        end
        -- A point is done once the bot is there or nearer the flag than the point (never walked back to); then the
        -- next point of the route, else on to the flag. Marked unreachable: the route is dropped.
        while not badFlank and flag.flankPoint and (toFlank < 8 or centreDistance < flankToFlag)
            and flag.flankWaypoints and (flag.flankIndex or 1) < #flag.flankWaypoints do
            flag.flankIndex += 1
            flag.flankPoint = flag.flankWaypoints[flag.flankIndex]
            flag.badFlankVersion = -1
            toFlank = flat(flag.flankPoint, feet)
            flankToFlag = flat(flag.flankPoint, p.position)
        end
        if toFlank < 8 or centreDistance < flankToFlag or centreDistance < radius * 2 or badFlank then
            flag.flankActive = false -- there, past it, or marked unreachable: on to the flag
            flag.flankWaypoints, flag.flankIndex = nil, 1
            if badFlank then
                flag.flankPoint = nil
                Stats.Add("flankBadDropped")
            end
        else
            flag.holdTimer = 0
            local stages = flag.flankWaypoints and #flag.flankWaypoints or 1
            bot.objective.activity = string.format("flanking (%d/%d) to %s", flag.flankIndex or 1, stages, p.name)
            Navigator.NavigateTo(bot, transform, flag.flankPoint, deltaTime, true)
            return
        end
    end
    if inWater or (not sameLevel and not inside) or (sameLevel and not arrived) then
        flag.holdTimer = 0
        bot.objective.activity = string.format("%s %s (%.0f m)", Points.Secured(p, team) and "to defend" or "to capture", p.name, centreDistance)
        -- Sprint on the way in; walk while moving round inside the zone.
        Navigator.NavigateTo(bot, transform, goal, deltaTime, centreDistance > radius)
        return
    end

    -- On the flag.
    flag.patrolling = true
    -- Defending a held flag (garrison role, or nothing to attack): spots in cover, held longer, facing the threat.
    local heldByUs = Points.Secured(p, team)
    local defensive = heldByUs and flag.hasThreat and (bot.objective.defenderRole or flag.attackTargets == 0)
        and flat(flag.threat, p.position) > 25
    flag.defending = defensive
    flag.patrolTimer -= deltaTime
    if flag.patrolTimer <= 0 then
        pickPatrolSpot(bot, flag, p, feet, inside, defensive)
    end

    -- Standing on a flag its team already holds for 15 s: why (once per visit).
    if heldByUs then
        if flag.securedHoldFor ~= p.key then
            flag.securedHoldFor = p.key
            flag.securedHoldTime = 0
            flag.securedHoldLogged = false
        end
        flag.securedHoldTime += deltaTime
        if flag.securedHoldTime > 15 and not flag.securedHoldLogged then
            flag.securedHoldLogged = true
            Stats.Add("securedHolds")
            Log.Limited("secured hold", string.format("%s (team %d) has held its own captured flag %s for 15 s - %s role, %d flag(s) to attack, %s the area (game's list), last patrol pick skipped %d spots (other floor)",
                bot.name, team, p.name, bot.objective.defenderRole and "defender" or "attacker", flag.attackTargets,
                inside and "inside" or "NOT inside", flag.patrolSkips or 0))
        end
    else
        flag.securedHoldFor = nil
    end

    -- (A new patrol spot is walked to from the next tick on: arrived is then its 2.5 m.)
    flag.holdTimer -= deltaTime
    if flag.holdTimer <= 0 then
        flag.holdTimer = 1 + math.random() * 2
        flag.lookAround = (math.random() - 0.5) * 1.2
    end
    if flag.defending then
        -- Watch the threat with a slow +-0.4 rad sweep; the phase is fixed per bot so the aim doesn't shake.
        bot.objective.activity = "holding a defense spot on " .. p.name
        if not bot.objective.sweepPhase then
            bot.objective.sweepPhase = 0.01 + math.random() * TWO_PI
        end
        local sweep = math.sin(Clock.now * 0.6 + bot.objective.sweepPhase) * 0.4
        local wx, wz = flag.threat.x - feet.x, flag.threat.z - feet.z
        local c, s = math.cos(sweep), math.sin(sweep)
        Steering.Face(bot, transform, wx * c - wz * s, wx * s + wz * c, deltaTime)
        -- Crouch behind cover only under fire: a crouched eye (1.0 m) is below waist-high cover and sees nothing.
        bot.wantCrouch = flag.defenseCover and bot.combat ~= nil and (bot.combat.suppression or 0) > 0.3
        if not flag.defenseCover then
            if LocalNav.ApplyHoldStrafe then
                LocalNav.ApplyHoldStrafe(bot, transform, deltaTime)
            elseif math.random() < deltaTime then
                move.strafe = math.random() < 0.5 and -0.6 or 0.6 -- in the open: shift a step now and then
            end
        end
        Stats.Add("defendTicks")
        return
    end
    bot.objective.activity = (heldByUs and "holding " or "capturing ") .. p.name
    Steering.LookAround(bot, transform, flag.lookAround, deltaTime)
    if LocalNav.ApplyHoldStrafe then
        LocalNav.ApplyHoldStrafe(bot, transform, deltaTime)
    elseif math.random() < 0.9 * deltaTime then
        move.strafe = math.random() < 0.5 and -0.6 or 0.6
    end
    Stats.Add(heldByUs and "holdTicks" or "captureTicks")
end

return Conquest
