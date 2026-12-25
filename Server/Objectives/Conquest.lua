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
local REINF_FAST_PIVOT_DIST = 135.0 -- m max distance for combined-arms fast pivot to a supported director flag
local ROOF_DEMOTE_DY = 2.5 -- m tolerance to match an unreachable roof goal against cached topY
local ROOF_SKIP_DY = 2.0 -- m vertical clearance below an invalidated roof surface
local ROOF_WITNESS_MIN_DIST = 3.5 -- m flat separation from a bad spot for a verified inside spot to prove the floor is real
local FLOOR_SCAN_MAX_DROP = 13.0 -- m default downward scan depth below a flag marker
local FLOOR_SCAN_STEP = 1.5 -- m default downward step between floor scan levels
local DEEP_FLOOR_SCAN_STEP = 2.5 -- m coarser downward step below FLOOR_SCAN_MAX_DROP (within SNAP_HEIGHT_TOLERANCE overlap)
local ROOF_DEMOTE_SCAN_MAX_DROP = 26.0 -- m extended downward scan depth after a roof demotion confirms a deeper floor
local ROOF_DEMOTE_SCAN_PAD = 3.0 -- m extra depth below a demoted floor height so full scans reach it
local OOB_RECHECK_INTERVAL = 1.0 -- s throttle between zero-snap combat-area rechecks on a team-OOB flag cache
local OOB_PROBE_SLOTS = 10 -- octant OOB probe slots (center + 8 ring directions + inside-spot slot)
local NO_DRY_LOG_INTERVAL = 15.0 -- s aggregation window per (flag, team) for no-dry-surface diagnostics
local BAD_GOAL_REPICK_COOLDOWN = 4.0 -- s minimum interval between reactive bad-goal repicks in Move
local SPREAD_STEPS = {
    { 0.0, 0.50 },
    { 1.05, 0.48 },
    { -1.05, 0.48 },
    { 2.09, 0.45 },
    { -2.09, 0.45 },
}
local FLANK_RECHECK_PERIOD = 10.0 -- s interval between live corridor pressure flank rechecks
local FLANK_LIVE_MIN_DIST = 30.0 -- m minimum flag distance to trigger a live flank pivot
local FLANK_LIVE_PRESSURE = 2.0 -- combined corridor pressure threshold for live flank pivot
local FLANK_LIVE_CHOKE = 0.85 -- choke influence threshold for live flank pivot
local FLANK_LIVE_THREAT = 0.90 -- threat influence threshold for live flank pivot
local FLANK_SHORT_MIN_DIST = 30.0 -- m minimum flag distance for high-pressure flank
local FLANK_BASE_MIN_DIST = 68.0 -- m minimum flag distance for baseline flank
local FLANK_HIGH_CROWD = 1.6 -- friendly crowd density threshold for elevated flank probability
local FLANK_HIGH_PRESSURE = 1.6 -- combined corridor pressure threshold for elevated flank probability
local FLANK_HIGH_CHOKE = 0.70 -- choke influence threshold for elevated flank probability
local FLANK_HIGH_THREAT = 0.75 -- threat influence threshold for elevated flank probability
local FLANK_HIGH_PROB = 0.78 -- flank probability under high corridor pressure
local FLANK_BASE_PROB = 0.50 -- baseline flank probability
local FLANK_MERGE_RADIUS_MULT = 1.25 -- capture-radius multiple where an active flank cuts into the flag
local APPROACH_SPREAD_FRAC = 0.65 -- fraction of capture radius used for initial approach spread
local INITIAL_GOAL_SAMPLES = 3 -- candidate offsets checked on initial flag pick to avoid teammate clumps
local INITIAL_CROWD_RADIUS = 9.0 -- m radius for live teammate crowd check when picking initial flag goal
local INITIAL_CROWD_FAST_EXIT = 1.1 -- skip extra initial samples when candidate crowd heat is below this
local INITIAL_SPOT_PENALTY = 0.75 -- crowd-equivalent penalty per recent teammate pick near initial goal
local INITIAL_STUCK_PENALTY = 5.0 -- crowd-equivalent penalty near a recent long-stuck spot
local SHORE_SPREAD_MIN_OFFSET = 3.5 -- m from flag center before spreading around the verified surface anchor
local CENTER_WATER_MIN_DEPTH = 1.0 -- m water depth at flag center required to treat an outer anchor as water-centered
local SLOPE_SPREAD_MAX_DY = 4.5 -- m max vertical offset for verified open-sky sloped flag spread
local SLOPE_SPREAD_PROBE_DY = 2.0 -- m vertical probe offset around surface.y on sloped terrain
local PATROL_MATE_RADIUS = 6.5 -- m repulsion radius from recent patrol picks
local PATROL_DEFEND_MATE_RADIUS = 8.0 -- m repulsion radius from recent defense picks
local PATROL_CROWD_RADIUS = 10.0 -- m radius for live teammate crowd avoidance in pickPatrolSpot
local PATROL_CROWD_WEIGHT = 7.0 -- score penalty per unit of live teammate crowd heat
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
local OUTDOOR_PATROL_MIN_DY = 2.6 -- m vertical delta allowed for verified open-sky crater/hill patrol spots
local OUTDOOR_PATROL_SLOPE = 0.65 -- max outdoor rise/run (~33 deg) allowed when both ends are open-sky and reachable
local BASE_OUTDOOR_PATROL_MIN_DY = 2.2 -- m baseline vertical delta allowed outdoors without NavMesh:IsReachable verification
local BASE_OUTDOOR_PATROL_SLOPE = 0.35 -- baseline outdoor rise/run (~19 deg) without NavMesh:IsReachable verification
local INSIDE_SPOT = {
    MAX = 24, -- max online-verified Points.IsInside positions cached per flag
    MIN_SEP = 5.0, -- m minimum horizontal spacing between cached inside spots
    SAMPLES = 2, -- verified inside-zone spots mixed into patrol and initial spread candidates
    FAIL_COOLDOWN = 3.0, -- s backoff before retrying failed inside-spot snap at the same position
    SKIP_COOLDOWN = 1.0, -- s backoff before re-scanning unchanged insideSpots at the same position
    FAIL_MOVE = 1.5, -- m flat move that clears a cached inside-spot snap failure
    SKIP_DY = 0.5, -- m vertical move that clears a cached inside-spot skip
    SKIP_JITTER = 0.02, -- m tolerance for stationary engine foot jitter on no-ref insideSkip
    RECOVERY_PAD = 4.0, -- m extra margin beyond capture radius for witness recovery on a failed flag
    RECOVERY_MIN_DIST = 20.0, -- m minimum flat recovery radius for failed-flag witnesses
    RECOVERY_SNAP_SLACK = 1.5, -- m pre-snap feet slack matching max inside-spot snap drift
}
local APPROACH_CLOSEST = {
    PER_TICK = 12, -- max NavMesh:GetClosestReachable approach fallback queries per tick across bots
    RADIUS_MULT = 1.25, -- capture-radius multiple allowed for closest-reachable approach fallback
    MIN_RADIUS = 16.0, -- m minimum horizontal distance cap when a flag uses default radius
    MAX_DY = 6.0, -- m max vertical delta from feet for closest-reachable approach fallback
    FLOOR_DY = 3.0, -- m max vertical delta from a trusted floor height for approach fallback
    MOVE_RESET = 4.0, -- m flat feet movement that invalidates a per-bot closest-approach miss
}
local SIDE_RIM_ANGLES = { -0.5235988, 0.0, 0.5235988 } -- -30, 0, +30 deg around the bot-to-flag axis for rim fallback
local SIDE_RIM_FRAC = 0.95 -- fraction of capture radius probed on the bot's approach rim
local OUTSIDE_PROBE = {
    INITIAL_WAIT = 4.0, -- s outside-zone patrol wait under a roof ban before first personal probe
    COOLDOWN = 15.0, -- s cooldown between personal probes across a disconnected capture seam
    TIMEOUT = 10.0, -- s cap on an unresolved outside-patrol personal probe before resuming patrol
    CROSS_TIMEOUT = 15.0, -- s base cap on crossing a verified link before normal arrival resumes
    CROSS_TIMEOUT_MAX = 45.0, -- s upper cap on crossing a distant verified link (up to LINK_ENTRY_MAX away and back)
    CROSS_MIN_SPEED = 1.8, -- m/s conservative travel speed used to scale cross timeout for long link paths
    LINK_CACHE_TTL = 5.0, -- s cache TTL for NavMesh:GetLinks() during outside-patrol link probes
    LINK_ENTRY_MAX = 60.0, -- m max flat distance from bot feet to a candidate link entrance
    LINK_DEST_MARGIN = 40.0, -- m max flat margin beyond flag radius for a candidate link exit
    LINK_STEP_MIN = 1.5, -- m min forward offset past link exit when snapping a destination capture spot
    LINK_STEP_MID = 2.5, -- m intermediate fallback offset past link exit when the primary ahead probe fails
    LINK_STEP_SHORT = 1.5, -- m short fallback offset past link exit for narrow dry landings
    LINK_STEP_MAX = 4.0, -- m max forward offset past link exit when snapping a destination capture spot
    LINK_STEP_LONG = 7.5, -- m extended forward offset past a backup link exit when comparing cost advantage
    LINK_AHEAD_MIN_ADVANCE = 0.75, -- m min forward advance past link exit to reject snap-back onto the seam
    WITNESS_CLEAR_DIST = 2.5, -- m min flat separation from link entrance before preferring a witness over exit-ahead
    ANCHOR_FLOOR_DY = 3.0, -- m vertical separation before probing a demoted-floor anchor on another level
    TIER_DRY_CLEAR = 1, -- dry target clear of the link seam
    TIER_DRY_SEAM = 2, -- dry target near the link seam
    TIER_WET_CLEAR = 3, -- water-adjacent target clear of the link seam
    TIER_WET_SEAM = 4, -- water-adjacent target near the link seam
    SRC_WITNESS = 1, -- verified inside-zone witness candidate for backup link ranking
    SRC_AHEAD = 2, -- forward landing strictly past a backup link exit
    SRC_CENTER = 3, -- snapped capture-zone center on a backup link's side
    SRC_DEST = 4, -- backup link exit itself when no deeper winning landing exists
    FAILED_TARGET_PENALTY = 4, -- tier penalty for recently failed pre-path probe targets so untried links run first
    TIER_NONE = 9, -- sentinel worse than any valid link target (including deprioritized failed targets)
    PER_TICK_BUDGET = 4, -- max outside-patrol probe scans per tick across bots
    MAX_LINKS_CHECK = 6, -- max in-range nav links evaluated per outside-patrol probe scan
    SIDE_CHECK_INTERVAL = 0.25, -- s throttle between stationary target-side checks during link crossing
    SIDE_CHECK_MOVE = 0.5, -- m flat feet movement that bypasses SIDE_CHECK_INTERVAL during link crossing
    FAILED_LINK_TTL = 45.0, -- s per-bot cooldown on a link direction after probe failure, timeout, or same-side relocation
    FAILED_TARGET_TTL = 45.0, -- s per-bot deprioritization TTL for a pre-path probe target after failure or timeout
    FAILED_TARGET_TOL = 2.0, -- m flat and vertical tolerance to match a recently failed pre-path probe target
    FAILED_TARGET_MAX = 8, -- max bounded pre-path failed target entries stored per bot per flag
    TRIED_ROUND_MAX = 32, -- max per-round failed candidate keys remembered per bot per flag
    LINK_WP_TOL = 2.0, -- m max flat tolerance to match a returned path waypoint to a nav link endpoint
    LINK_WP_DY = 2.0, -- m max vertical tolerance to match a returned path waypoint to a nav link endpoint
    LINK_GRID_CELL = 32.0, -- m spatial bucket size for cached nav-link pre-filtering
    STAGE_ARRIVE = 1.65, -- m flat arrival radius at a backup link entrance before dispatching a cross-seam probe
    STAGE_TIMEOUT = 12.0, -- s base timeout when staging to a backup link entrance
    DRY_PREVIEW_STEPS = 8, -- m max pull distance mirrored from Water.DryGoal when evaluating near-water backup spots
    DRY_PREVIEW_SNAP_FLAT = 1.0, -- m max horizontal snap drift mirrored from Water.DryGoal
    PREVIEW_SNAP_BUDGET = 48, -- max uncached dry-preview NavMesh:Snap queries per tick across bots
    PREVIEW_CACHE_TTL = 10.0, -- s cache TTL for shared dry-preview pullback results
    PREVIEW_CACHE_MAX = 256, -- max cached dry-preview entries per generation before rotating
    BANNED_REPLY_COOLDOWN = 0.5, -- s short retry cooldown after fast-rejecting a witness reply via a banned link
    BANNED_REPLY_MAX = 24, -- max fast-rejected banned-link witness replies per probe round
    SUPPORT_ENTER_HOLD = 0.65, -- s sustained full-flag eligibility before entering support outside the zone
    HANDOFF_GRACE = 4.5, -- s recent same-flag advance grace across brief foreign-owner handoffs
    CROSS_PAUSE_GAP = 0.5, -- s gap between active Move ticks treated as a pause in another subsystem
    LINK_BAN_ENTRY_DIST = 6.5, -- m flat radius from a tracked link entrance to count it as attempted
    LINK_BAN_ENTRY_DY = 3.0, -- m vertical radius from a tracked link entrance to count it as attempted
}
local POST_LANDING_FLANK_WINDOW = 15.0 -- s after boat/swim landing to force high-pressure beachhead flanking

-- Spots bots picked lately on and around flags ({ x, y, z, at }, the newest 64): patrol and support picks keep apart.
local patrolSpots = {}
local patrolNext = 1
-- Online-learned multi-floor capture cache (flagKey -> { topY, lowerY, at }, zero map names):
-- populated ONLY when a bot actually triggers Points.IsInside on a lower level >= 3 m below topY.
local floorCache = {}
local noDryDiag = { mode = "miss", localOnly = false, oob = 0, bad = 0, far = 0, roof = 0, water = 0 }
local noDryLogState = {}
local evictScratch = { in1 = {}, in2 = {}, spots = nil, ready = false }
local closestApproachBudget = { tickAt = -1.0, used = 0 }
local cachedFlagCount = -1
local cachedFirstKey = nil
local cachedFlagSpacing = 90.0
local navLinkCache = { links = nil, entries = nil, grid = nil, at = -1e9 }
local outsideProbeBudget = {
    tickAt = -1.0,
    used = 0,
    wave = 1,
    blockedCur = false,
    previewTickAt = -1.0,
    previewSnaps = 0,
    previewCache = {},
    previewCachePrev = {},
    previewCount = 0,
}

function Conquest.Reset()
    patrolSpots = {}
    patrolNext = 1
    floorCache = {}
    noDryDiag.mode = "miss"
    noDryDiag.localOnly = false
    noDryDiag.oob, noDryDiag.bad, noDryDiag.far, noDryDiag.roof, noDryDiag.water = 0, 0, 0, 0, 0
    noDryLogState = {}
    evictScratch.in1 = {}
    evictScratch.in2 = {}
    evictScratch.spots = nil
    evictScratch.ready = false
    closestApproachBudget.tickAt = -1.0
    closestApproachBudget.used = 0
    cachedFlagCount = -1
    cachedFirstKey = nil
    cachedFlagSpacing = 90.0
    navLinkCache.links = nil
    navLinkCache.entries = nil
    navLinkCache.grid = nil
    navLinkCache.at = -1e9
    outsideProbeBudget.tickAt = -1.0
    outsideProbeBudget.used = 0
    outsideProbeBudget.wave = 1
    outsideProbeBudget.blockedCur = false
    outsideProbeBudget.previewTickAt = -1.0
    outsideProbeBudget.previewSnaps = 0
    outsideProbeBudget.previewCache = {}
    outsideProbeBudget.previewCachePrev = {}
    outsideProbeBudget.previewCount = 0
end

-- Returns a verified walkable anchor for `flag` (preferring learned lower-floor anchor or online insideSpots over the
-- raw CapturePointEntity marker), plus `true` when raw flag.position is a known unreachable roof with no lower anchor.
function Conquest.ReachableAnchor(flag)
    if not flag or flag.key == nil then
        return nil, false
    end
    local fc = floorCache[flag.key]
    if fc then
        if fc.anchor then
            return fc.anchor, false
        end
        local spots = fc.insideSpots
        if spots and #spots > 0 then
            return spots[1], false
        end
        if fc.roofBadY and Clock.now < (fc.roofBadUntil or 0) then
            return nil, true
        end
    end
    return flag.position, false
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
local function snapAt(x, y, z, roofBadY, diag)
    local onMesh = NavMesh:Snap(vector.create(x, y, z))
    if not onMesh then
        return nil
    end
    if roofBadY and onMesh.y > roofBadY - ROOF_SKIP_DY then
        if diag then
            diag.roof += 1
        end
        return nil
    end
    if math.abs(onMesh.y - y) > SNAP_HEIGHT_TOLERANCE then
        return nil
    end
    if not nearSample(onMesh, x, z) then
        if diag then
            diag.far += 1
        end
        return nil
    end
    if BadGoals.Near(onMesh) then
        if diag then
            diag.bad += 1
        end
        return nil
    end
    if Water.IsDeep(onMesh) then
        if diag then
            diag.water += 1
        end
        return nil
    end
    return onMesh
end

-- Unreachable flag spot: mark it (and, after a long stuck, the bot's feet) taken for 60 s so other picks avoid it.
local function markTaken(spot)
    patrolSpots[patrolNext] = { x = spot.x, y = spot.y, z = spot.z, at = Clock.now + 60 }
    patrolNext = patrolNext % 64 + 1
end

local function sameSpot(a, b)
    return a ~= nil and b ~= nil and math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2) < 4 and math.abs(a.y - b.y) < ROOF_SKIP_DY
end

local function cancelProbeNav(bot, probeGoal, forceStuck)
    local nav = bot and bot.nav
    if not nav then
        return
    end
    local matchReq = nav.requestIsProbe or (probeGoal ~= nil and nav.requestCallerGoal == probeGoal)
    if nav.request and nav.request ~= 0 and matchReq and NavMesh.CancelPath then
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
    end
    local matchPath = nav.pathIsProbe or (probeGoal ~= nil and nav.pathCallerGoal == probeGoal)
    if matchPath then
        nav.path = {}
        nav.index = 1
        nav.pathGoal = nil
        nav.pathCallerGoal = nil
        nav.pathRedirected = false
        nav.pathMoving = false
        nav.pathIsProbe = false
        nav.pathOwner = nil
    end
    if probeGoal ~= nil and nav.lastResultGoal == probeGoal then
        nav.lastResultGoal = nil
        nav.lastResultState = nil
        nav.lastResultEnd = nil
        nav.lastResultFloorLock = false
    end
    if matchReq or matchPath or probeGoal ~= nil then
        nav.goalIsProbe = false
        nav.probeCrossing = false
    end
    if forceStuck then
        nav.stuck = true
    end
end

local function hasCrossedTrackedLink(feet, entryPos, exitPos)
    if not feet or not exitPos or not NavMesh or not NavMesh.IsReachable then
        return true
    end
    local okExit, onMeshExit = NavMesh:IsReachable(feet, exitPos)
    if onMeshExit ~= true or okExit ~= true then
        return false
    end
    if entryPos ~= nil then
        local okEntry, onMeshEntry = NavMesh:IsReachable(feet, entryPos)
        if onMeshEntry == true and okEntry == false then
            return true
        end
        local ex = feet.x - exitPos.x
        local ey = feet.y - exitPos.y
        local ez = feet.z - exitPos.z
        local nx = feet.x - entryPos.x
        local ny = feet.y - entryPos.y
        local nz = feet.z - entryPos.z
        return (ex * ex + ey * ey + ez * ez) < (nx * nx + ny * ny + nz * nz)
    end
    return true
end

local function nearLinkEntry(feet, entryPos)
    return feet ~= nil and entryPos ~= nil
        and flat(feet, entryPos) <= OUTSIDE_PROBE.LINK_BAN_ENTRY_DIST
        and math.abs(feet.y - entryPos.y) <= OUTSIDE_PROBE.LINK_BAN_ENTRY_DY
end

local function noteFailedOutsideTarget(flag, spot, sourceKey, witnessEntry)
    if not spot then
        return
    end
    local list = flag.outsideProbeFailedTargets
    if not list then
        list = {}
        flag.outsideProbeFailedTargets = list
    end
    local now = Clock.now
    local untilAt = now + OUTSIDE_PROBE.FAILED_TARGET_TTL
    local curRound = flag.outsideProbeRound or 1
    flag.outsideProbeRoundUntil = untilAt
    if sourceKey ~= nil and sourceKey ~= "witness" then
        local tried = flag.outsideProbeTriedRound
        if not tried then
            tried = {}
            flag.outsideProbeTriedRound = tried
            flag.outsideProbeTriedCount = 0
        end
        if not tried[sourceKey] and (flag.outsideProbeTriedCount or 0) < OUTSIDE_PROBE.TRIED_ROUND_MAX then
            tried[sourceKey] = true
            flag.outsideProbeTriedCount = (flag.outsideProbeTriedCount or 0) + 1
        end
    end
    if witnessEntry ~= nil then
        local triedW = flag.outsideProbeTriedWitnesses
        if not triedW then
            triedW = {}
            flag.outsideProbeTriedWitnesses = triedW
            flag.outsideProbeTriedWitnessCount = 0
        end
        if not triedW[witnessEntry] and (flag.outsideProbeTriedWitnessCount or 0) < INSIDE_SPOT.MAX then
            triedW[witnessEntry] = true
            flag.outsideProbeTriedWitnessCount = (flag.outsideProbeTriedWitnessCount or 0) + 1
        end
    end
    local tol = OUTSIDE_PROBE.FAILED_TARGET_TOL
    local tolSq = tol * tol
    local staleRoundIdx = nil
    local expiredIdx = nil
    local oldestIdx = 1
    local oldestUntil = math.huge
    for i = 1, #list do
        local rec = list[i]
        if rec.sourceKey == sourceKey then
            local dx = rec.x - spot.x
            local dz = rec.z - spot.z
            if dx * dx + dz * dz < tolSq and math.abs(rec.y - spot.y) < tol then
                rec.x = spot.x
                rec.y = spot.y
                rec.z = spot.z
                rec.pos = spot
                rec.round = curRound
                rec.untilAt = untilAt
                return
            end
        end
        if staleRoundIdx == nil and rec.round ~= curRound then
            staleRoundIdx = i
        end
        if expiredIdx == nil and now >= rec.untilAt then
            expiredIdx = i
        end
        if rec.untilAt < oldestUntil then
            oldestUntil = rec.untilAt
            oldestIdx = i
        end
    end
    if #list < OUTSIDE_PROBE.FAILED_TARGET_MAX then
        list[#list + 1] = {
            x = spot.x,
            y = spot.y,
            z = spot.z,
            pos = spot,
            sourceKey = sourceKey,
            round = curRound,
            untilAt = untilAt,
        }
    else
        local rec = list[staleRoundIdx or expiredIdx or oldestIdx]
        rec.x = spot.x
        rec.y = spot.y
        rec.z = spot.z
        rec.pos = spot
        rec.sourceKey = sourceKey
        rec.round = curRound
        rec.untilAt = untilAt
    end
end

local function noteFailedOutsideLink(flag, bot, failedSpot, feet, failedSourceKey)
    if failedSpot ~= nil then
        noteFailedOutsideTarget(flag, failedSpot, failedSourceKey)
        return
    end
    local nav = bot and bot.nav
    local crossed = false
    if feet ~= nil and flag.outsideProbeLinkExit ~= nil and NavMesh and NavMesh.IsReachable then
        crossed = hasCrossedTrackedLink(feet, flag.outsideProbeLinkEntry, flag.outsideProbeLinkExit)
    elseif nav ~= nil and flag.outsideProbeLinkExitIdx ~= nil
        and nav.path == flag.outsideProbeLinkPath
        and (nav.index or 1) > flag.outsideProbeLinkExitIdx then
        crossed = true
    end
    if crossed then
        flag.outsideProbeLinkKey = nil
        flag.outsideProbeLinkExitIdx = nil
        flag.outsideProbeLinkPath = nil
        flag.outsideProbeLinkEntry = nil
        flag.outsideProbeLinkExit = nil
        flag.outsideProbeLinkEntered = false
        flag.outsideProbeLinkCheckAt = 0.0
        flag.outsideProbeLinkCheckX = nil
        flag.outsideProbeLinkCheckZ = nil
        flag.outsideProbeCrossSourceKey = nil
        flag.outsideProbeCrossWitness = nil
        return
    end
    local failedKey = flag.outsideProbeLinkKey
    if failedKey == nil then
        if flag.outsideProbeCrossGoal ~= nil and flag.outsideProbeCrossSourceKey ~= nil then
            noteFailedOutsideTarget(flag, flag.outsideProbeCrossGoal,
                flag.outsideProbeCrossSourceKey, flag.outsideProbeCrossWitness)
        end
        flag.outsideProbeLinkExitIdx = nil
        flag.outsideProbeLinkPath = nil
        flag.outsideProbeLinkEntry = nil
        flag.outsideProbeLinkExit = nil
        flag.outsideProbeLinkEntered = false
        flag.outsideProbeLinkCheckAt = 0.0
        flag.outsideProbeLinkCheckX = nil
        flag.outsideProbeLinkCheckZ = nil
        flag.outsideProbeCrossSourceKey = nil
        flag.outsideProbeCrossWitness = nil
        return
    end
    -- Do not ban a future bridge when the bot stalled far before reaching its entrance,
    -- but record the initial approach target and actual blocked link for this round so a backup link or witness runs next.
    if flag.outsideProbeLinkEntry ~= nil and feet ~= nil
        and not flag.outsideProbeLinkEntered
        and not nearLinkEntry(feet, flag.outsideProbeLinkEntry) then
        if flag.outsideProbeCrossGoal ~= nil and flag.outsideProbeCrossSourceKey ~= nil then
            noteFailedOutsideTarget(flag, flag.outsideProbeCrossGoal,
                failedKey or flag.outsideProbeCrossSourceKey, flag.outsideProbeCrossWitness)
        end
        flag.outsideProbeLinkKey = nil
        flag.outsideProbeLinkExitIdx = nil
        flag.outsideProbeLinkPath = nil
        flag.outsideProbeLinkEntry = nil
        flag.outsideProbeLinkExit = nil
        flag.outsideProbeLinkEntered = false
        flag.outsideProbeLinkCheckAt = 0.0
        flag.outsideProbeLinkCheckX = nil
        flag.outsideProbeLinkCheckZ = nil
        flag.outsideProbeCrossSourceKey = nil
        flag.outsideProbeCrossWitness = nil
        return
    end
    local now = Clock.now
    local failedLinks = flag.outsideProbeFailedLinks
    if not failedLinks then
        failedLinks = {}
        flag.outsideProbeFailedLinks = failedLinks
    end
    failedLinks[failedKey] = now + OUTSIDE_PROBE.FAILED_LINK_TTL
    flag.outsideProbeRoundUntil = now + OUTSIDE_PROBE.FAILED_TARGET_TTL
    local tried = flag.outsideProbeTriedRound
    if not tried then
        tried = {}
        flag.outsideProbeTriedRound = tried
        flag.outsideProbeTriedCount = 0
    end
    if not tried[failedKey] and (flag.outsideProbeTriedCount or 0) < OUTSIDE_PROBE.TRIED_ROUND_MAX then
        tried[failedKey] = true
        flag.outsideProbeTriedCount = (flag.outsideProbeTriedCount or 0) + 1
    end
    if flag.outsideProbeCrossGoal ~= nil and flag.outsideProbeCrossSourceKey ~= nil then
        noteFailedOutsideTarget(flag, flag.outsideProbeCrossGoal,
            failedKey or flag.outsideProbeCrossSourceKey, flag.outsideProbeCrossWitness)
    end
    flag.outsideProbeLinkKey = nil
    flag.outsideProbeLinkExitIdx = nil
    flag.outsideProbeLinkPath = nil
    flag.outsideProbeLinkEntry = nil
    flag.outsideProbeLinkExit = nil
    flag.outsideProbeLinkEntered = false
    flag.outsideProbeLinkCheckAt = 0.0
    flag.outsideProbeLinkCheckX = nil
    flag.outsideProbeLinkCheckZ = nil
    flag.outsideProbeCrossSourceKey = nil
    flag.outsideProbeCrossWitness = nil
end

-- A long stuck on the way (Steering): when patrolling, or within 12 m of the goal.
local function longStuck(bot, feet, distance)
    local o = bot.objective
    local flag = o and o.flag
    if not flag or not flag.goal or not (flag.patrolling or distance < 12) then
        return
    end
    -- Another subsystem (e.g. Combat, Revive) owns navigation: do not alter flag state or ban flag links.
    if bot.nav and bot.nav.goalOwner ~= nil and bot.nav.goalOwner ~= flag then
        return
    end
    -- Keep an active personal probe target intact so its failure/timeout path restores fallback and cooldown cleanly.
    if flag.disconnectedGoal ~= nil and flag.goal == flag.disconnectedGoal then
        if flag.outsideProbeStartedAt ~= nil then
            return
        end
        flag.patrolTimer, flag.timer = 0, 0
        markTaken(feet)
        markTaken(flag.goal)
        Stats.Add("spotRepicks")
        return
    end
    -- Retire backup-link entrance staging cleanly on long stuck without banning an uncrossed link.
    if flag.outsideProbeStageEntry ~= nil and flag.goal == flag.outsideProbeStageEntry then
        noteFailedOutsideTarget(flag, flag.outsideProbeStageTarget, flag.outsideProbeStageSourceKey)
        cancelProbeNav(bot, flag.outsideProbeStageEntry, true)
        flag.outsideProbeStageEntry = nil
        flag.outsideProbeStageTarget = nil
        flag.outsideProbeStageSourceKey = nil
        flag.outsideProbeStageFallback = nil
        flag.outsideProbeStageUntil = 0.0
        flag.outsideProbeStageTickAt = 0.0
        if flag.outsideProbeFor ~= nil then
            flag.outsideProbeAt = Clock.now + OUTSIDE_PROBE.COOLDOWN
        end
        flag.slopePatrolGoal = nil
        flag.patrolTimer, flag.timer = 0, 0
        markTaken(feet)
        if flag.patrolling then
            flag.goal = feet
        else
            flag.goalFor = nil
        end
        Stats.Add("spotRepicks")
        return
    end
    -- Retire a confirmed link crossing cleanly on long stuck so the old cross-seam path does not persist into patrol.
    if flag.outsideProbeCrossGoal ~= nil and flag.goal == flag.outsideProbeCrossGoal then
        noteFailedOutsideLink(flag, bot, nil, feet)
        cancelProbeNav(bot, flag.outsideProbeCrossGoal, true)
        flag.outsideProbeCrossGoal = nil
        flag.outsideProbeCrossUntil = 0.0
        flag.outsideProbeCrossTickAt = 0.0
        flag.outsideProbeCrossSourceKey = nil
        flag.outsideProbeCrossWitness = nil
        flag.outsideProbeSideCheckAt = 0.0
        flag.outsideProbeSideCheckX = nil
        flag.outsideProbeSideCheckZ = nil
        if flag.outsideProbeFor ~= nil then
            flag.outsideProbeAt = Clock.now + OUTSIDE_PROBE.COOLDOWN
        end
        flag.slopePatrolGoal = nil
        flag.patrolTimer, flag.timer = 0, 0
        markTaken(feet)
        if flag.patrolling then
            flag.goal = feet
        else
            flag.goalFor = nil
        end
        Stats.Add("spotRepicks")
        return
    end
    if flag.patrolling then
        flag.patrolTimer, flag.timer = 0, 0
        markTaken(feet)
        if math.abs(feet.y - flag.goal.y) <= 2.5
            and (feet.x - flag.goal.x) ^ 2 + (feet.z - flag.goal.z) ^ 2 < 144.0 then
            markTaken(flag.goal)
        end
        flag.goal = feet
        Stats.Add("spotRepicks")
        return
    end
    -- Stuck far from the flag while following an optional flank waypoint: drop own flank once without penalizing the flag.
    if flag.flankActive and flag.flankPoint then
        flag.flankActive = false
        flag.flankPoint = nil
        Stats.Add("flankStuckDropped")
        return
    end
    -- Normal non-patrol longStuck: only penalize and repick flag.goal when it belongs to the active flag,
    -- matches the active navigation goal, is on the same floor, and is actually within 12 m of feet.
    if flag.goalFor ~= flag.key then
        return
    end
    local nav = bot.nav
    local activeGoal = nav and (nav.liveGoal or nav.goal) or nil
    if activeGoal ~= nil then
        local dry = bot.steer and bot.steer.water and bot.steer.water.dryGoal or nil
        local matchesFlag = sameSpot(activeGoal, flag.goal)
            or (dry ~= nil and sameSpot(activeGoal, dry.dry) and sameSpot(dry.goal, flag.goal))
        if not matchesFlag then
            return
        end
    end
    if math.abs(feet.y - flag.goal.y) > 2.5
        or (feet.x - flag.goal.x) ^ 2 + (feet.z - flag.goal.z) ^ 2 >= 144.0 then
        return
    end
    flag.patrolTimer, flag.timer = 0, 0
    markTaken(feet)
    markTaken(flag.goal)
    Stats.Add("spotRepicks")
end

local function outsideArea(spot, team)
    return team ~= nil and Game ~= nil and Game.IsOutsideCombatArea ~= nil and Game:IsOutsideCombatArea(spot, team)
end

-- True when another verified dry inside-zone spot already exists on the same deck away from `goal`
-- and inside `team`'s combat area (so an enemy-only OOB spot cannot block `team` from confirming a roof).
-- Uses ROOF_SKIP_DY strictly so lower-floor spots 2.0..2.5 m below cannot protect an unreachable roof.
local function hasUpperInsideWitness(fc, goal, team)
    local spots = fc and fc.insideSpots
    if not spots or #spots == 0 then
        return false
    end
    local minDistSq = ROOF_WITNESS_MIN_DIST * ROOF_WITNESS_MIN_DIST
    for i = 1, #spots do
        local entry = spots[i]
        if entry and entry.pos and math.abs(entry.y - goal.y) < ROOF_SKIP_DY then
            local dx, dz = entry.x - goal.x, entry.z - goal.z
            if dx * dx + dz * dz > minDistSq and not Water.IsDeep(entry.pos) and not BadGoals.Near(entry.pos)
                and not outsideArea(entry.pos, team) then
                return true
            end
        end
    end
    return false
end

-- Effective roof exclusion height for `team`, allowing a team whose lower floor is entirely OOB to recheck the upper
-- deck after NO_SURFACE_RETRY without disturbing another team's verified lower floor or full 300 s roof ban.
local function activeRoofBadY(fc, team)
    if not fc or not fc.roofBadY then
        return nil, nil
    end
    local untilAt = (team and fc.teamRoofUntil and fc.teamRoofUntil[team]) or fc.roofBadUntil or 0
    if Clock.now < untilAt then
        return fc.roofBadY, untilAt
    end
    return nil, nil
end

-- Aggregates no-dry-surface diagnostics per (flag, team) so early sectors cannot starve later sectors' log limits
-- and formatting runs only when an aggregated summary is actually emitted.
local function noteNoDryDiag(p, team, curFc, curRoofBad, hasApproach)
    local flagKey = p.key or p.name
    local bucketKey = tostring(flagKey) .. ":" .. tostring(team or 0)
    local st = noDryLogState[bucketKey]
    if not st then
        st = { count = 0, cached = 0, miss = 0, noApproach = 0, oob = 0, bad = 0, far = 0, roof = 0, water = 0, nextLogAt = 0.0 }
        noDryLogState[bucketKey] = st
    end
    st.count += 1
    if noDryDiag.mode == "cached" then
        st.cached += 1
    elseif noDryDiag.mode == "miss" then
        st.miss += 1
    else
        st.oob += noDryDiag.oob
        st.bad += noDryDiag.bad
        st.far += noDryDiag.far
        st.roof += noDryDiag.roof
        st.water += noDryDiag.water
    end
    if not hasApproach then
        st.noApproach += 1
    end
    if Clock.now < st.nextLogAt then
        return
    end
    st.nextLogAt = Clock.now + NO_DRY_LOG_INTERVAL
    local anchorStr = curFc and curFc.anchor and string.format("%.1f", curFc.anchor.y) or "nil"
    local roofStr = curRoofBad and string.format("%.1f", curRoofBad) or "nil"
    local insideCount = curFc and curFc.insideSpots and #curFc.insideSpots or 0
    local rejTail = ""
    if st.oob + st.bad + st.far + st.roof + st.water > 0 then
        rejTail = string.format("; rej oob=%d bad=%d far=%d roof=%d water=%d",
            st.oob, st.bad, st.far, st.roof, st.water)
    end
    Log.Limited("flag no surface " .. bucketKey, string.format(
        "team %d flag %s (%s): no dry surface x%d (cached=%d miss=%d noApproach=%d; anchor=%s inside=%d roofBad=%s%s)",
        team or 0, p.name, tostring(flagKey), st.count, st.cached, st.miss, st.noApproach, anchorStr, insideCount, roofStr, rejTail))
    st.count, st.cached, st.miss, st.noApproach = 0, 0, 0, 0
    st.oob, st.bad, st.far, st.roof, st.water = 0, 0, 0, 0, 0
end

-- A goal just went on the bad-goal list from this bot's own paths (BadGoals): its flag spot is picked again.
-- When paths ended below an unreachable roof/ledge (belowY), skip shared demotion if a distant verified inside-zone
-- witness already proves the upper floor is capturable; otherwise demote topY to belowY while leaving anchor nil until
-- a fresh snap verifies a walkable lower floor. When `localOnly` is true (isolated bot), only this bot repicks.
local function goalUnreachable(bot, feet, goal, belowY, localOnly)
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
        Stats.Add("flankBadDropped")
        return
    end
    if not flag.goal or not (sameSpot(goal, flag.goal) or (dry and sameSpot(goal, dry.dry) and sameSpot(dry.goal, flag.goal))) then
        return
    end
    if not localOnly and belowY and flag.key then
        local fc = floorCache[flag.key]
        local team = bot.player and bot.player.teamId or nil
        local sharedRoofMatch = fc and fc.roofBadY and Clock.now < (fc.roofBadUntil or 0)
            and math.abs(goal.y - fc.roofBadY) <= ROOF_DEMOTE_DY
        local topMatch = fc and fc.topY and math.abs(goal.y - fc.topY) <= ROOF_DEMOTE_DY
        if fc and (topMatch or sharedRoofMatch) then
            local insideCount = fc.insideSpots and #fc.insideSpots or 0
            local p = Points.Get and Points.Get(flag.key) or nil
            local flagName = p and p.name or tostring(flag.key)
            if hasUpperInsideWitness(fc, goal, team) then
                Log.Limited("flag roof", string.format("%s (team %d) flag %s: kept upper floor y=%.1f (below=%.1f, inside=%d witness)",
                    bot.name, team or 0, flagName, goal.y, belowY, insideCount))
            elseif sharedRoofMatch and team and goal.y > fc.roofBadY - ROOF_SKIP_DY then
                local preDemoteGoal = flag.goalAt ~= nil and fc.roofDemotedAt ~= nil and flag.goalAt <= fc.roofDemotedAt
                if activeRoofBadY(fc, team) ~= nil or preDemoteGoal then
                    -- Duplicate report from an in-flight goal chosen before or on the same tick as demotion:
                    -- keep the local BadGoal and repick without confirming the whole team or rebuilding fc.
                else
                    -- A team that rechecked the upper deck after its lower floor was OOB also proved the roof unreachable:
                    -- restore its full roof ban without disturbing the other team's verified lower floor or confirmation.
                    fc.teamRoofUntil = fc.teamRoofUntil or {}
                    fc.teamRoofUntil[team] = fc.roofBadUntil
                    fc.teamRoofConfirmed = fc.teamRoofConfirmed or {}
                    fc.teamRoofConfirmed[team] = true
                    if fc.teamAnchors then
                        fc.teamAnchors[team] = nil
                    end
                    Stats.Add("flagRoofDemoted")
                    Log.Limited("flag roof", string.format("%s (team %d) flag %s: restored team roof ban y=%.1f (below=%.1f)",
                        bot.name, team, flagName, goal.y, belowY))
                end
            else
                fc.roofBadY = goal.y
                fc.roofBadUntil = Clock.now + FLOOR_CACHE_TTL
                fc.roofDemotedAt = Clock.now
                fc.teamRoofUntil = nil
                fc.teamRoofConfirmed = nil
                fc.demotedY = belowY
                fc.topY = belowY
                fc.lowerY = belowY
                fc.anchor = nil
                fc.teamAnchors = nil
                fc.teamOobUntil = nil
                fc.teamOobSpot = nil
                fc.teamOobProbes = nil
                fc.teamOobStaging = nil
                fc.teamOobCheckAt = nil
                fc.teamScanMiss = nil
                fc.teamFloorVer = nil
                fc.failed = false
                if fc.insideSpots then
                    local minDistSq = ROOF_WITNESS_MIN_DIST * ROOF_WITNESS_MIN_DIST
                    for i = #fc.insideSpots, 1, -1 do
                        local entry = fc.insideSpots[i]
                        if entry.y > goal.y - ROOF_SKIP_DY then
                            if not outsideArea(entry.pos, team) then
                                table.remove(fc.insideSpots, i)
                            else
                                -- Preserve an already-verified upper witness for its own team when it was only OOB
                                -- for the demoting team, so that team keeps immediate access to the upper floor.
                                local otherTeam = entry.team or (team == 1 and 2 or (team == 2 and 1 or nil))
                                local dx, dz = entry.x - goal.x, entry.z - goal.z
                                if otherTeam and otherTeam ~= team
                                    and math.abs(entry.y - goal.y) < ROOF_SKIP_DY
                                    and dx * dx + dz * dz > minDistSq
                                    and not Water.IsDeep(entry.pos) and not BadGoals.Near(entry.pos)
                                    and not outsideArea(entry.pos, otherTeam) then
                                    fc.teamRoofUntil = fc.teamRoofUntil or {}
                                    fc.teamRoofUntil[otherTeam] = Clock.now
                                    fc.teamAnchors = fc.teamAnchors or {}
                                    fc.teamAnchors[otherTeam] = entry.pos
                                    fc.teamFloorVer = fc.teamFloorVer or {}
                                    fc.teamFloorVer[otherTeam] = (fc.teamFloorVer[otherTeam] or 0) + 1
                                end
                            end
                        end
                    end
                    if #fc.insideSpots == 0 then
                        fc.insideSpots = nil
                    end
                    fc.insideSpotsVer = (fc.insideSpotsVer or 0) + 1
                end
                fc.surfaceIndoors = nil
                fc.surfaceIndoorsY = nil
                fc.centerWater = nil
                fc.at = Clock.now
                Stats.Add("flagRoofDemoted")
                Log.Limited("flag roof", string.format("%s (team %d) flag %s: demoted roof y=%.1f -> below y=%.1f (inside=%d)",
                    bot.name, team or 0, flagName, goal.y, belowY, insideCount))
            end
        end
    end
    flag.patrolTimer = 0
    flag.timer = 0
    flag.slopePatrolGoal = nil
    if not localOnly then
        markTaken(flag.goal)
    end
    if flag.patrolling then
        flag.goal = feet
    else
        local angle = math.random() * TWO_PI
        local fraction = APPROACH_SPREAD_FRAC * math.sqrt(math.random())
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

-- Scores how crowded an initial approach spot is using live teammate density plus recent teammate picks.
local function initialSpotCrowd(spot, team, botId)
    local crowd = LocalNav.CrowdHeat and LocalNav.CrowdHeat(team, spot.x, spot.z, INITIAL_CROWD_RADIUS, botId) or 0.0
    for _, other in ipairs(patrolSpots) do
        local dx = other.x - spot.x
        local dz = other.z - spot.z
        if math.abs(other.y - spot.y) < 3.0 then
            if other.at > Clock.now + 5 and dx * dx + dz * dz < 9.0 then
                crowd += INITIAL_STUCK_PENALTY
            elseif other.at + 10 > Clock.now and dx * dx + dz * dz < PATROL_MATE_RADIUS * PATROL_MATE_RADIUS then
                crowd += INITIAL_SPOT_PENALTY
            end
        end
    end
    return crowd
end

-- True when the flag center is actually over deep water (not dry terrain above global sea level).
-- Cached once per floorCache entry so sloped coastal/island flags avoid repeating depth rays.
local function isCenterOverWater(p, surface, fc)
    local waterY = Water.Surface(p.position)
    if not waterY then
        return false
    end
    if not NavMesh or NavMesh.IsReachable == nil then
        return true
    end
    if fc and fc.centerWater ~= nil and flat(fc, p.position) < 2.0 then
        return fc.centerWater
    end
    local depth = Water.Depth(p.position.x, math.max(surface.y, waterY), p.position.z)
    local overWater = depth >= CENTER_WATER_MIN_DEPTH
    if fc and flat(fc, p.position) < 2.0 then
        fc.centerWater = overWater
    end
    return overWater
end

-- Spreads a resolved flag surface so bots never stack onto 1 millimetre point on narrow viaducts, platforms, or sloped craters.
local function spreadOnSurface(p, surface, offsetX, offsetZ, radius, roofBadY, fc, team, allowSlopeSpread)
    local sx, sz = p.position.x + offsetX * radius, p.position.z + offsetZ * radius
    local hit = snapAt(sx, surface.y + 0.5, sz, roofBadY)
    if hit and not outsideArea(hit, team) then
        return hit
    end
    -- Outer-shore surface (flag center is deep water): spread gently near the verified shore anchor instead of
    -- re-probing the watery center. On dry hillside/crater flags, continue to sloped/radial spreading.
    local surfDist = flat(surface, p.position)
    if surfDist > 8.5 and isCenterOverWater(p, surface, fc) then
        local olen = math.sqrt(offsetX * offsetX + offsetZ * offsetZ)
        local ux = olen > 1e-3 and (offsetX / olen) or 1.0
        local uz = olen > 1e-3 and (offsetZ / olen) or 0.0
        local shore = snapAt(surface.x + ux * 2.0, surface.y + 0.5, surface.z + uz * 2.0, roofBadY)
        if shore and flat(shore, p.position) <= radius and not outsideArea(shore, team) then
            return shore
        end
        return surface
    end
    -- Narrow deck/bridge: probe shortened offsets on the same elevation before falling back to sloped/surface checks.
    local baseAng = math.atan2(offsetZ, offsetX)
    local baseR = math.max(0.22, math.sqrt(offsetX * offsetX + offsetZ * offsetZ)) * radius
    for i = 1, #SPREAD_STEPS do
        local step = SPREAD_STEPS[i]
        local a = baseAng + step[1]
        local r = baseR * step[2]
        local alt = snapAt(p.position.x + math.cos(a) * r, surface.y + 0.5, p.position.z + math.sin(a) * r, roofBadY)
        if alt and not outsideArea(alt, team) then
            return alt
        end
    end
    -- Open-sky sloped/crater flag: when the ground rises or drops > SNAP_HEIGHT_TOLERANCE across the capture zone,
    -- allow a NavMesh:IsReachable-verified open-sky spot at the bot's requested (sx, sz) before collapsing near `surface`.
    if allowSlopeSpread and not roofBadY and NavMesh and NavMesh.IsReachable ~= nil then
        local surfaceIndoors
        if fc and fc.surfaceIndoors ~= nil and fc.surfaceIndoorsY ~= nil
            and flat(fc, p.position) < 2.0
            and math.abs(fc.surfaceIndoorsY - surface.y) <= SNAP_HEIGHT_TOLERANCE then
            surfaceIndoors = fc.surfaceIndoors
        else
            surfaceIndoors = rayHits(surface + vector.create(0, 2, 0), surface + vector.create(0, 12, 0))
            if fc and flat(fc, p.position) < 2.0 then
                fc.surfaceIndoors = surfaceIndoors
                fc.surfaceIndoorsY = surface.y
            end
        end
        if not surfaceIndoors then
            for pass = 1, 2 do
                local probeY = surface.y + (pass == 1 and -SLOPE_SPREAD_PROBE_DY or SLOPE_SPREAD_PROBE_DY)
                local alt = snapNearby(sx, probeY, sz)
                if alt and not Water.IsDeep(alt) and not BadGoals.Near(alt)
                    and flat(alt, p.position) <= radius
                    and not outsideArea(alt, team) then
                    local horiz = flat(alt, surface)
                    local dy = math.abs(alt.y - surface.y)
                    if dy <= SLOPE_SPREAD_MAX_DY
                        and dy <= math.max(OUTDOOR_PATROL_MIN_DY, horiz * OUTDOOR_PATROL_SLOPE)
                        and not rayHits(alt + vector.create(0, 2, 0), alt + vector.create(0, 12, 0)) then
                        local reachable, onMesh = NavMesh:IsReachable(surface, alt)
                        if onMesh == true and reachable == true then
                            return alt
                        end
                    end
                end
            end
        end
    end
    -- Off-center anchor on a crater rim or bunker edge (3.5..8.5 m from flag center): spread around the anchor on its
    -- own level as a last resort before falling back to the single `surface` point.
    if surfDist > SHORE_SPREAD_MIN_OFFSET then
        local olen = math.sqrt(offsetX * offsetX + offsetZ * offsetZ)
        local ux = olen > 1e-3 and (offsetX / olen) or 1.0
        local uz = olen > 1e-3 and (offsetZ / olen) or 0.0
        local ringAlt = snapAt(surface.x + ux * 3.0, surface.y + 0.5, surface.z + uz * 3.0, roofBadY)
        if ringAlt and flat(ringAlt, p.position) <= radius and not outsideArea(ringAlt, team) then
            return ringAlt
        end
    end
    return surface
end

-- A demotion supplies a height, not a walkable spot. Share it only after a fresh snap on that floor.
-- When no verified team anchor exists yet (requireCenter), require the deterministic flag center to snap
-- before accepting a random personal offset so a narrow ramp between ring angles is never promoted to a shared anchor.
local function cachedFloorSpot(fc, center, spot, y, roofBadY, team, requireCenter)
    local cHit = nil
    if requireCenter then
        cHit = snapAt(center.x, y + 0.5, center.z, roofBadY)
        if cHit and outsideArea(cHit, team) then
            cHit = nil
        end
        if not cHit then
            return nil
        end
    end
    local hit = snapAt(spot.x, y + 0.5, spot.z, roofBadY)
    if hit and outsideArea(hit, team) then
        hit = nil
    end
    local surface = hit or cHit
    if not surface and not requireCenter then
        local centerHit = snapAt(center.x, y + 0.5, center.z, roofBadY)
        if centerHit and not outsideArea(centerHit, team) then
            surface = centerHit
        end
    end
    if surface and y == fc.topY and math.abs(surface.y - y) <= SNAP_HEIGHT_TOLERANCE then
        local anchorSpot = cHit or surface
        if not fc.anchor then
            fc.anchor = anchorSpot
        end
        if team and (not fc.teamAnchors or not fc.teamAnchors[team]) then
            fc.teamAnchors = fc.teamAnchors or {}
            fc.teamAnchors[team] = anchorSpot
            fc.teamFloorVer = fc.teamFloorVer or {}
            fc.teamFloorVer[team] = (fc.teamFloorVer[team] or 0) + 1
        end
    end
    return surface
end

local function validTeamAnchor(fc, team, roofBadY)
    local teamAnchor = team and fc.teamAnchors and fc.teamAnchors[team] or nil
    if teamAnchor then
        if (not roofBadY or teamAnchor.y <= roofBadY - ROOF_SKIP_DY)
            and not BadGoals.Near(teamAnchor) and not Water.IsDeep(teamAnchor)
            and not outsideArea(teamAnchor, team) then
            return teamAnchor
        end
        return nil
    end
    local anchor = fc.anchor
    if anchor and fc.topY ~= nil and math.abs(anchor.y - fc.topY) <= SNAP_HEIGHT_TOLERANCE
        and (not roofBadY or anchor.y <= roofBadY - ROOF_SKIP_DY)
        and not BadGoals.Near(anchor) and not Water.IsDeep(anchor)
        and not outsideArea(anchor, team) then
        return anchor
    end
    return nil
end

local function clearTeamOob(fc, team)
    if not fc or not team then
        return
    end
    if fc.teamOobUntil then
        fc.teamOobUntil[team] = nil
    end
    if fc.teamOobSpot then
        fc.teamOobSpot[team] = nil
    end
    if fc.teamOobProbes then
        fc.teamOobProbes[team] = nil
    end
    if fc.teamOobStaging then
        fc.teamOobStaging[team] = nil
    end
    if fc.teamOobCheckAt then
        fc.teamOobCheckAt[team] = nil
    end
    if fc.teamScanMiss then
        fc.teamScanMiss[team] = nil
    end
end

local function teamOobBlocked(fc, team, p)
    if not fc or not team or not fc.teamOobUntil then
        return false
    end
    local untilAt = fc.teamOobUntil[team] or 0
    if Clock.now >= untilAt then
        return false
    end
    local probes = fc.teamOobProbes and fc.teamOobProbes[team] or nil
    local fallbackProbe = (fc.teamOobSpot and fc.teamOobSpot[team]) or fc.anchor
    local openedStaging = p ~= nil and fc.teamOobStaging ~= nil and fc.teamOobStaging[team] == true
        and Points.IsCapturable ~= nil and Points.IsCapturable(p)
    local dueRecheck = fc.teamOobCheckAt ~= nil and Clock.now >= (fc.teamOobCheckAt[team] or math.huge)
    if (probes or fallbackProbe) and (openedStaging or dueRecheck) then
        local opened = false
        if probes then
            for i = 1, #probes do
                if not outsideArea(probes[i], team) then
                    opened = true
                    break
                end
            end
        elseif fallbackProbe and not outsideArea(fallbackProbe, team) then
            opened = true
        end
        if opened then
            clearTeamOob(fc, team)
            return false
        end
        if openedStaging and fc.teamOobStaging then
            fc.teamOobStaging[team] = false
        end
        fc.teamOobCheckAt = fc.teamOobCheckAt or {}
        fc.teamOobCheckAt[team] = Clock.now + OOB_RECHECK_INTERVAL
    end
    return true
end

local function teamScanNoSurface(fc, team)
    local miss = fc and team and fc.teamScanMiss and fc.teamScanMiss[team] or nil
    if not miss or not miss.noSurface then
        return false
    end
    local roofBadY = activeRoofBadY(fc, team)
    return miss.badVer == BadGoals.version and miss.roofBadY == roofBadY and Clock.now < miss.untilAt
end

local function floorMissingForTeam(fc, team, p)
    return fc ~= nil and (fc.failed == true or teamOobBlocked(fc, team, p) or teamScanNoSurface(fc, team))
end

local function hasNewInsideWitness(fc, flag, key)
    if not fc or not fc.insideSpots or #fc.insideSpots == 0 or not key then
        return false
    end
    local seenVer = (flag.failedInsideVer and flag.failedInsideVer[key]) or 0
    return (fc.insideSpotsVer or 0) > seenVer
end

-- Verifies a cached inside-zone witness on a failed flag for the calling consumer: requires in-bounds, dry ground,
-- clear of BadGoals and active roof exclusion, within witness radius, and explicit IsReachable == true, true.
local function recoverVerifiedWitness(fc, p, roofBadY, team, feet, botId, maxDistOverride)
    local spots = fc and fc.insideSpots
    if not spots or #spots == 0 or not feet or not NavMesh or not NavMesh.IsReachable then
        return nil, false
    end
    local maxDist = maxDistOverride or math.max(Points.Radius(p) + INSIDE_SPOT.RECOVERY_PAD, INSIDE_SPOT.RECOVERY_MIN_DIST)
    local count = #spots
    local startIdx = (botId and (botId % count) or 0) + 1
    local unreachableValid = false
    for step = 0, count - 1 do
        local idx = ((startIdx - 1 + step) % count) + 1
        local entry = spots[idx]
        if entry and entry.pos and (not roofBadY or entry.y <= roofBadY - ROOF_SKIP_DY)
            and not Water.IsDeep(entry.pos) and not BadGoals.Near(entry.pos)
            and not outsideArea(entry.pos, team) and flat(entry.pos, p.position) <= maxDist then
            local ok, onMesh = NavMesh:IsReachable(feet, entry.pos)
            if ok == true and onMesh == true then
                return entry.pos, false
            end
            unreachableValid = true
        end
    end
    return nil, unreachableValid
end

-- Returns true when a team's mixed-terrain scan miss has a newly opened OOB probe or a newly verified shared
-- floor anchor (tracked via monotonic teamFloorVer to avoid same-tick timestamp ties), waking locally disconnected
-- bots without disturbing permanently disconnected narrow-ramp cooldowns.
local function mixedFloorReopened(fc, team, p, sinceVer)
    if not fc or not team then
        return false
    end
    local miss = fc.teamScanMiss and fc.teamScanMiss[team] or nil
    if miss and miss.probes then
        local openedStaging = p ~= nil and miss.staging == true and Points.IsCapturable ~= nil and Points.IsCapturable(p)
        local dueRecheck = miss.checkAt ~= nil and Clock.now >= miss.checkAt
        if openedStaging or dueRecheck then
            for i = 1, #miss.probes do
                if not outsideArea(miss.probes[i], team) then
                    fc.teamScanMiss[team] = nil
                    fc.teamFloorVer = fc.teamFloorVer or {}
                    fc.teamFloorVer[team] = (fc.teamFloorVer[team] or 0) + 1
                    return true
                end
            end
            if openedStaging then
                miss.staging = false
            end
            miss.checkAt = Clock.now + OOB_RECHECK_INTERVAL
        end
    end
    return sinceVer ~= nil and fc.teamFloorVer ~= nil and (fc.teamFloorVer[team] or 0) > sinceVer
end

-- Probes the calling bot's own offset at the known cached floor height when existing insideSpots are all
-- disconnected from this bot or when a roof-demoted flag has no inside witness yet. Returns (spot, foundInBounds),
-- returning spot for this bot alone (never promoting it to shared anchors) only when NavMesh:IsReachable confirms
-- both onMesh and reachable.
local function personalReachableSpot(fc, spot, roofBadY, team, feet, overrideY)
    if not fc or not feet or not NavMesh or not NavMesh.IsReachable then
        return nil, false
    end
    local probeY = overrideY or fc.topY
    if roofBadY and (not probeY or probeY > roofBadY - ROOF_SKIP_DY) then
        probeY = fc.demotedY or fc.lowerY
    end
    if not probeY then
        return nil, false
    end
    local own = snapAt(spot.x, probeY + 0.5, spot.z, roofBadY)
    if own and not outsideArea(own, team) then
        local ok, onMesh = NavMesh:IsReachable(feet, own)
        if ok == true and onMesh == true then
            return own, true
        end
        return nil, true
    end
    return nil, false
end

local function storeTeamScanMiss(fc, team, p, roofBadY, oobOctants, personalY, noSurface, personalCenter)
    if not fc or not team then
        return
    end
    local probes = nil
    if oobOctants then
        probes = {}
        for slot = 1, OOB_PROBE_SLOTS do
            if oobOctants[slot] then
                probes[#probes + 1] = oobOctants[slot]
            end
        end
    end
    fc.teamScanMiss = fc.teamScanMiss or {}
    fc.teamScanMiss[team] = {
        untilAt = Clock.now + NO_SURFACE_RETRY,
        badVer = BadGoals.version,
        roofBadY = roofBadY,
        personalY = personalY,
        personalCenter = personalCenter == true,
        noSurface = noSurface == true,
        probes = probes,
        checkAt = probes and (Clock.now + OOB_RECHECK_INTERVAL) or nil,
        staging = probes and (Points.IsStaging ~= nil and Points.IsStaging(p)) or false,
    }
end

local function hasOtherTeamFloorData(fc, team)
    if not fc or fc.failed or not team then
        return false
    end
    if fc.teamAnchors then
        for t, anchor in pairs(fc.teamAnchors) do
            if t ~= team and anchor ~= nil and validTeamAnchor(fc, t, activeRoofBadY(fc, t)) ~= nil then
                return true
            end
        end
    end
    local otherTeam = team == 1 and 2 or (team == 2 and 1 or nil)
    if fc.insideSpots and #fc.insideSpots > 0 then
        for i = 1, #fc.insideSpots do
            local s = fc.insideSpots[i]
            if s and s.pos and not BadGoals.Near(s.pos) and not Water.IsDeep(s.pos) then
                local t = (s.team ~= nil and s.team ~= team) and s.team or otherTeam
                if t and t ~= team and not outsideArea(s.pos, t) then
                    local otherRoofBadY = activeRoofBadY(fc, t)
                    if not otherRoofBadY or s.y <= otherRoofBadY - ROOF_SKIP_DY then
                        return true
                    end
                end
            end
        end
    end
    if fc.teamRoofUntil and fc.roofBadY ~= nil and Clock.now < (fc.roofBadUntil or 0) then
        for t, untilAt in pairs(fc.teamRoofUntil) do
            if t ~= team and untilAt ~= nil and validTeamAnchor(fc, t, activeRoofBadY(fc, t)) ~= nil then
                return true
            end
        end
    end
    return false
end

local function noteOobProbe(oobOctants, team, center, cand, slot)
    noDryDiag.oob += 1
    if not team then
        return oobOctants
    end
    oobOctants = oobOctants or {}
    local prev = oobOctants[slot]
    if not prev or slot == 1 or slot == OOB_PROBE_SLOTS then
        oobOctants[slot] = cand
    else
        local pdx, pdz = prev.x - center.x, prev.z - center.z
        local cdx, cdz = cand.x - center.x, cand.z - center.z
        if cdx * cdx + cdz * cdz >= pdx * pdx + pdz * pdz then
            oobOctants[slot] = cand
        end
    end
    return oobOctants
end

local function hasFastResolveCache(p, team)
    if not NavMesh or not NavMesh:IsAvailable() then
        return true
    end
    local fc = p.key and floorCache[p.key] or nil
    if not fc or fc.failed or flat(fc, p.position) >= 2.0 or (Clock.now - fc.at) >= FLOOR_CACHE_TTL then
        return false
    end
    local roofBadY = activeRoofBadY(fc, team)
    if validTeamAnchor(fc, team, roofBadY) then
        return true
    end
    local miss = team and fc.teamScanMiss and fc.teamScanMiss[team] or nil
    return miss ~= nil and miss.badVer == BadGoals.version and miss.roofBadY == roofBadY and Clock.now < miss.untilAt
end

-- Checks previously verified inside-zone spots when the fixed-direction scan missed a narrow walkable floor (e.g. a
-- narrow lower ramp under a demoted roof). Returns (usableSpot, oobSpot, unreachableValid) without running extra snaps.
local function recoverInsideSpot(fc, roofBadY, team, feet)
    local spots = fc and fc.insideSpots
    if not spots or #spots == 0 then
        return nil, nil, false
    end
    local oobSpot = nil
    local unreachableValid = false
    for i = 1, #spots do
        local entry = spots[i]
        if entry and entry.pos and (not roofBadY or entry.y <= roofBadY - ROOF_SKIP_DY)
            and not Water.IsDeep(entry.pos) and not BadGoals.Near(entry.pos) then
            if outsideArea(entry.pos, team) then
                if not oobSpot then
                    oobSpot = entry.pos
                end
            else
                local reachOk = true
                if feet and NavMesh and NavMesh.IsReachable then
                    local ok, onMesh = NavMesh:IsReachable(feet, entry.pos)
                    if onMesh == true and not ok then
                        reachOk = false
                    end
                end
                if reachOk then
                    return entry.pos, oobSpot, unreachableValid
                end
                unreachableValid = true
            end
        end
    end
    return nil, oobSpot, unreachableValid
end

local function scanSliceAt(p, y, outerRing, roofBadY, team, anySurface, oobOctants)
    local surface = snapAt(p.position.x, y, p.position.z, roofBadY, noDryDiag)
    if surface then
        if not anySurface then
            anySurface = surface
        end
        if outsideArea(surface, team) then
            oobOctants = noteOobProbe(oobOctants, team, p.position, surface, 1)
            surface = nil
        end
    end
    local ring = 3.0
    while not surface and ring <= 8.0 do
        for k = 0, 7 do
            local angle = 0.785398 * k
            local cand = snapAt(p.position.x + math.cos(angle) * ring, y, p.position.z + math.sin(angle) * ring, roofBadY, noDryDiag)
            if cand then
                if not anySurface then
                    anySurface = cand
                end
                if not outsideArea(cand, team) then
                    surface = cand
                    break
                end
                oobOctants = noteOobProbe(oobOctants, team, p.position, cand, k + 2)
            end
        end
        ring += 2.5
    end
    if not surface and outerRing and outerRing > 8.5 then
        for k = 0, 7 do
            local angle = 0.785398 * k
            local cand = snapAt(p.position.x + math.cos(angle) * outerRing, y, p.position.z + math.sin(angle) * outerRing, roofBadY, noDryDiag)
            if cand then
                if not anySurface then
                    anySurface = cand
                end
                if not outsideArea(cand, team) then
                    surface = cand
                    break
                end
                oobOctants = noteOobProbe(oobOctants, team, p.position, cand, k + 2)
            end
        end
    end
    return surface, anySurface, oobOctants
end

-- Strictly personal fallback check when shared scanning failed and an existing insideSpots witness is unusable
-- for this bot (e.g. disconnected western witness while this bot has a narrow eastern lane). Never writes to
-- shared floorCache so other bots only learn the new side after this bot actually enters Points.IsInside.
local function verifyPersonalFailedSpot(own, p, radius, roofBadY, team, feet)
    if not own or not feet or not NavMesh or not NavMesh.IsReachable then
        return nil
    end
    if math.abs(own.y - p.position.y) <= 2.5 and flat(own, p.position) <= radius
        and not Water.IsDeep(own) and not BadGoals.Near(own) and not outsideArea(own, team)
        and (not roofBadY or own.y <= roofBadY - ROOF_SKIP_DY) then
        local ok, onMesh = NavMesh:IsReachable(feet, own)
        if ok == true and onMesh == true then
            return own
        end
    end
    return nil
end

-- The walkable spot on a flag's own level. The flag's transform is its marker, 4-11 m up, so scan down in 1.5 m steps
-- and take the first navmesh found (a bridge deck before the ground below). When a lower floor has been online-verified
-- to capture (via Points.IsInside), ~35% of bots (or those arriving from below) split onto the lower floor to stop jams.
-- Returns nil when no dry grounded navmesh exists inside the capture radius (shared negative cache).
local function resolveGoal(p, offsetX, offsetZ, botId, feet, team, allowSlopeSpread)
    local radius = Points.Radius(p)
    local feetY = feet and feet.y or nil
    local spot = vector.create(p.position.x + offsetX * radius, p.position.y, p.position.z + offsetZ * radius)
    -- No navmesh (none on the level, or not streamed in yet): nothing to check against, so head for the flag as main did.
    if not NavMesh:IsAvailable() then
        return spot
    end
    noDryDiag.mode = "miss"
    noDryDiag.localOnly = false
    noDryDiag.oob, noDryDiag.bad, noDryDiag.far, noDryDiag.roof, noDryDiag.water = 0, 0, 0, 0, 0
    local fc = p.key and floorCache[p.key] or nil
    local fcSame = fc ~= nil and flat(fc, p.position) < 2.0
    local fcFresh = fcSame and (Clock.now - fc.at) < FLOOR_CACHE_TTL
    local sharedRoofExpired = fcSame and fc.roofBadY ~= nil and Clock.now >= (fc.roofBadUntil or 0)
    if sharedRoofExpired then
        fc.roofBadY = nil
        fc.roofBadUntil = nil
        fc.teamRoofUntil = nil
        fc.teamRoofConfirmed = nil
        fc.demotedY = nil
    end
    local sharedRoofActive = fcSame and fc.roofBadY ~= nil and Clock.now < (fc.roofBadUntil or 0)
    local roofBadY, roofBadUntil = activeRoofBadY(fcSame and fc or nil, team)
    local demotedY = roofBadY and fc.demotedY or nil
    if fcSame and fc.failed then
        if not sharedRoofExpired and fc.badVersion == BadGoals.version and (Clock.now - fc.at) < NO_SURFACE_RETRY then
            if fc.insideSpots and #fc.insideSpots > 0 then
                local witnessSpot, unreachableValid = recoverVerifiedWitness(fc, p, roofBadY, team, feet, botId)
                if witnessSpot then
                    return witnessSpot
                end
                local own = verifyPersonalFailedSpot(snapNearby(spot.x, p.position.y + 0.5, spot.z), p, radius, roofBadY, team, feet)
                if own then
                    return own
                end
                noDryDiag.mode = "cached"
                noDryDiag.localOnly = unreachableValid
                return nil
            end
            local personal = snapNearby(spot.x, p.position.y + 0.5, spot.z)
            if personal and not Water.IsDeep(personal) and not BadGoals.Near(personal)
                and math.abs(personal.y - p.position.y) <= 2.5
                and (not roofBadY or personal.y <= roofBadY - ROOF_SKIP_DY)
                and not outsideArea(personal, team) then
                local teamAnchors = team and { [team] = personal } or nil
                local teamFloorVer = team and { [team] = 1 } or nil
                floorCache[p.key] = { x = p.position.x, z = p.position.z, topY = personal.y,
                    anchor = personal, teamAnchors = teamAnchors, teamFloorVer = teamFloorVer,
                    lowerY = nil, roofBadY = roofBadY,
                    roofBadUntil = roofBadUntil, demotedY = demotedY, failed = false,
                    badVersion = BadGoals.version, at = Clock.now }
                return personal
            end
            noDryDiag.mode = "cached"
            return nil
        end
    elseif fcFresh then
        if teamOobBlocked(fc, team, p) then
            noDryDiag.mode = "cached"
            noDryDiag.oob += 1
            return nil
        end
        local teamAnchor = validTeamAnchor(fc, team, roofBadY)
        local missRec = team and fc.teamScanMiss and fc.teamScanMiss[team] or nil
        if missRec and not teamAnchor then
            if not mixedFloorReopened(fc, team, p, nil)
                and missRec.badVer == BadGoals.version and missRec.roofBadY == roofBadY
                and Clock.now < missRec.untilAt then
                local unreachableValid = false
                if fc.insideSpots then
                    local rescued, _
                    rescued, _, unreachableValid = recoverInsideSpot(fc, roofBadY, team, feet)
                    if rescued then
                        return rescued
                    end
                end
                if unreachableValid then
                    local own = personalReachableSpot(fc, spot, roofBadY, team, feet)
                    if own then
                        return own
                    end
                    noDryDiag.mode = "cached"
                    noDryDiag.localOnly = true
                    return nil
                elseif missRec.personalY and feet and NavMesh and NavMesh.IsReachable then
                    local own = personalReachableSpot(fc, spot, roofBadY, team, feet, missRec.personalY)
                    if not own and missRec.personalCenter then
                        own = personalReachableSpot(fc, p.position, roofBadY, team, feet, missRec.personalY)
                    end
                    if not own and fc.demotedY and missRec.personalY ~= fc.demotedY then
                        own = personalReachableSpot(fc, spot, roofBadY, team, feet, fc.demotedY)
                    end
                    if own then
                        return own
                    end
                    noDryDiag.mode = "cached"
                    noDryDiag.localOnly = true
                    return nil
                elseif missRec.noSurface then
                    noDryDiag.mode = "cached"
                    return nil
                end
            end
        else
            if fc.lowerY and fc.lowerY ~= fc.topY then
                local wantLower = (botId and (botId % 3 == 0)) or (feetY ~= nil and feetY < fc.lowerY + 1.8)
                if wantLower then
                    local lowSpot = cachedFloorSpot(fc, p.position, spot, fc.lowerY, roofBadY, team, false)
                    if lowSpot then
                        return spreadOnSurface(p, lowSpot, offsetX, offsetZ, radius, roofBadY, fc, team, allowSlopeSpread)
                    end
                end
            end
            -- Fast path: reuse cached topY surface (or per-team anchor at its own verified height) instead of rescanning.
            if fc.topY then
                local topY = teamAnchor and teamAnchor.y or fc.topY
                local topSpot = cachedFloorSpot(fc, p.position, spot, topY, roofBadY, team, teamAnchor == nil)
                if not topSpot then
                    topSpot = teamAnchor
                end
                if topSpot then
                    return spreadOnSurface(p, topSpot, offsetX, offsetZ, radius, roofBadY, fc, team, allowSlopeSpread)
                end
            end
        end
    end
    local outerRing = radius > 9.0 and math.min(radius - OUTER_RING_MARGIN, OUTER_RING_MAX) or nil
    local maxDrop = FLOOR_SCAN_MAX_DROP
    local quickFloorY = nil
    if roofBadY then
        local targetFloor = demotedY or (fcSame and fc.lowerY) or (fcSame and fc.topY) or (roofBadY - ROOF_SKIP_DY)
        maxDrop = math.min(ROOF_DEMOTE_SCAN_MAX_DROP,
            math.max(FLOOR_SCAN_MAX_DROP, p.position.y - targetFloor + ROOF_DEMOTE_SCAN_PAD))
        local hintY = demotedY or (fcSame and fc.lowerY)
        if hintY and hintY <= roofBadY - ROOF_SKIP_DY and (p.position.y - hintY) <= maxDrop then
            quickFloorY = math.min(hintY + 0.5, roofBadY - ROOF_SKIP_DY)
        end
    end
    local anySurface = nil
    local oobOctants = nil
    local surface = nil
    -- Probe the known demoted/lower floor slice first before sweeping top-down across all height slices.
    if quickFloorY then
        surface, anySurface, oobOctants = scanSliceAt(p, quickFloorY, outerRing, roofBadY, team, anySurface, oobOctants)
    end
    if not surface then
        local drop = -0.5
        while drop <= maxDrop do
            local y = p.position.y - drop
            if (not roofBadY or y <= roofBadY - ROOF_SKIP_DY)
                and (not quickFloorY or math.abs(y - quickFloorY) > 0.4) then
                surface, anySurface, oobOctants = scanSliceAt(p, y, outerRing, roofBadY, team, anySurface, oobOctants)
                if surface then
                    break
                end
            end
            drop += (drop >= FLOOR_SCAN_MAX_DROP and DEEP_FLOOR_SCAN_STEP or FLOOR_SCAN_STEP)
        end
    end
    if surface then
        if p.key then
            local rec = floorCache[p.key]
            if not rec or rec.failed or (Clock.now - rec.at) >= FLOOR_CACHE_TTL or flat(rec, p.position) > 2.0 then
                rec = { x = p.position.x, z = p.position.z, topY = surface.y, anchor = surface,
                    lowerY = nil, roofBadY = roofBadY, roofBadUntil = roofBadUntil, demotedY = demotedY,
                    failed = false, badVersion = BadGoals.version, at = Clock.now }
                floorCache[p.key] = rec
            elseif not sharedRoofActive and surface.y > rec.topY then
                rec.topY = surface.y
                rec.anchor = surface
            elseif not sharedRoofActive and (not rec.anchor or math.abs(rec.anchor.y - rec.topY) > SNAP_HEIGHT_TOLERANCE
                or (roofBadY and rec.anchor.y > roofBadY - ROOF_SKIP_DY)
                or BadGoals.Near(rec.anchor) or Water.IsDeep(rec.anchor)) then
                if not rec.lowerY and not roofBadY then
                    rec.topY = surface.y
                end
                rec.anchor = math.abs(surface.y - rec.topY) <= SNAP_HEIGHT_TOLERANCE and surface or nil
            elseif sharedRoofActive and roofBadY and (not rec.anchor or rec.anchor.y > roofBadY - ROOF_SKIP_DY
                or BadGoals.Near(rec.anchor) or Water.IsDeep(rec.anchor)) then
                rec.anchor = math.abs(surface.y - rec.topY) <= SNAP_HEIGHT_TOLERANCE and surface or nil
            end
            if team then
                rec.teamAnchors = rec.teamAnchors or {}
                rec.teamAnchors[team] = surface
                rec.teamFloorVer = rec.teamFloorVer or {}
                rec.teamFloorVer[team] = (rec.teamFloorVer[team] or 0) + 1
                clearTeamOob(rec, team)
            end
        end
        return spreadOnSurface(p, surface, offsetX, offsetZ, radius, roofBadY, p.key and floorCache[p.key] or nil, team, allowSlopeSpread)
    end
    local snapped = snapNearby(spot.x, p.position.y + 0.5, spot.z)
    local snappedBad = snapped ~= nil and BadGoals.Near(snapped)
    local belowYUnreachable = nil
    local belowYFromSpot = false
    if snappedBad then
        noDryDiag.bad += 1
        local belowY = BadGoals.BelowY and BadGoals.BelowY(snapped) or nil
        if belowY then
            local lower = snapAt(spot.x, belowY + 0.5, spot.z, roofBadY, noDryDiag)
            if lower and outsideArea(lower, team) then
                oobOctants = noteOobProbe(oobOctants, team, p.position, lower, 1)
                lower = nil
            end
            local lowerFromSpot = lower ~= nil
            if not lower then
                local cLower = snapAt(p.position.x, belowY + 0.5, p.position.z, roofBadY, noDryDiag)
                if cLower and not outsideArea(cLower, team) then
                    lower = cLower
                elseif cLower then
                    oobOctants = noteOobProbe(oobOctants, team, p.position, cLower, 1)
                end
            end
            if lower and feet and NavMesh and NavMesh.IsReachable then
                local reachable, onMesh = NavMesh:IsReachable(feet, lower)
                if reachable ~= true or onMesh ~= true then
                    belowYUnreachable = lower.y
                    belowYFromSpot = lowerFromSpot
                    lower = nil
                elseif fcFresh and not fc.failed then
                    storeTeamScanMiss(fc, team, p, roofBadY, oobOctants, lower.y, false, not lowerFromSpot)
                end
            end
            if lower then
                return lower
            end
        end
    end
    -- Before writing a failure record or promoting a personal-offset fallback snap to shared anchors, rescue any
    -- previously verified inside-zone spot (e.g. a narrow lower ramp between fixed ring angles). Because reachability
    -- here is per-bot, do not promote a rescued spot to shared anchors and do not wipe insideSpots when this bot alone
    -- is disconnected from an otherwise valid in-bounds spot.
    local hasUnreachableInside = false
    local keepFailedWitness = false
    if fcFresh and fc.insideSpots then
        if fc.failed then
            keepFailedWitness = #fc.insideSpots > 0
            local witnessSpot, unreachableValid = recoverVerifiedWitness(fc, p, roofBadY, team, feet, botId)
            fc.at = Clock.now
            fc.badVersion = BadGoals.version
            if witnessSpot then
                return witnessSpot
            end
            hasUnreachableInside = unreachableValid
        else
            local rescued, insideOob, unreachableValid = recoverInsideSpot(fc, roofBadY, team, feet)
            if insideOob then
                if not anySurface then
                    anySurface = insideOob
                end
                oobOctants = noteOobProbe(oobOctants, team, p.position, insideOob, OOB_PROBE_SLOTS)
            end
            if rescued then
                storeTeamScanMiss(fc, team, p, roofBadY, oobOctants)
                return rescued
            end
            hasUnreachableInside = unreachableValid
        end
    end
    if not hasUnreachableInside and not keepFailedWitness and belowYUnreachable then
        if fcFresh and not fc.failed then
            storeTeamScanMiss(fc, team, p, roofBadY, oobOctants, belowYUnreachable, false, not belowYFromSpot)
        end
        noDryDiag.localOnly = true
        return nil
    end
    if fcFresh and not hasUnreachableInside and not keepFailedWitness and not fc.failed and feet and roofBadY and fc.demotedY
        and NavMesh and NavMesh.IsReachable then
        local own, foundInBounds = personalReachableSpot(fc, spot, roofBadY, team, feet, fc.demotedY)
        if foundInBounds then
            storeTeamScanMiss(fc, team, p, roofBadY, oobOctants, own and own.y or fc.demotedY)
            if own then
                return own
            end
            noDryDiag.localOnly = true
            return nil
        end
    end
    if not hasUnreachableInside and not keepFailedWitness and snapped and not snappedBad and not Water.IsDeep(snapped)
        and math.abs(snapped.y - p.position.y) <= 2.5
        and (not roofBadY or snapped.y <= roofBadY - ROOF_SKIP_DY) then
        if not anySurface then
            anySurface = snapped
        end
        if not outsideArea(snapped, team) then
            if p.key then
                local rec = floorCache[p.key]
                if rec and not rec.failed and (Clock.now - rec.at) < FLOOR_CACHE_TTL and flat(rec, p.position) < 2.0 then
                    if not sharedRoofActive then
                        if snapped.y > rec.topY then
                            rec.topY = snapped.y
                            rec.anchor = snapped
                        elseif not rec.anchor or math.abs(rec.anchor.y - rec.topY) > SNAP_HEIGHT_TOLERANCE
                            or (roofBadY and rec.anchor.y > roofBadY - ROOF_SKIP_DY)
                            or BadGoals.Near(rec.anchor) or Water.IsDeep(rec.anchor) then
                            if not rec.lowerY and not roofBadY then
                                rec.topY = snapped.y
                            end
                            rec.anchor = math.abs(snapped.y - rec.topY) <= SNAP_HEIGHT_TOLERANCE and snapped or nil
                        end
                    end
                    if team then
                        rec.teamAnchors = rec.teamAnchors or {}
                        rec.teamAnchors[team] = snapped
                        rec.teamFloorVer = rec.teamFloorVer or {}
                        rec.teamFloorVer[team] = (rec.teamFloorVer[team] or 0) + 1
                        clearTeamOob(rec, team)
                    end
                else
                    local teamAnchors = team and { [team] = snapped } or nil
                    local teamFloorVer = team and { [team] = 1 } or nil
                    floorCache[p.key] = { x = p.position.x, z = p.position.z, topY = snapped.y,
                        anchor = snapped, teamAnchors = teamAnchors, teamFloorVer = teamFloorVer,
                        lowerY = nil, roofBadY = roofBadY,
                        roofBadUntil = roofBadUntil, demotedY = demotedY, failed = false,
                        badVersion = BadGoals.version, at = Clock.now }
                end
            end
            return snapped
        end
        oobOctants = noteOobProbe(oobOctants, team, p.position, snapped, 1)
    end
    if noDryDiag.oob + noDryDiag.bad + noDryDiag.far + noDryDiag.roof + noDryDiag.water > 0 then
        noDryDiag.mode = "rejected"
    else
        noDryDiag.mode = "miss"
    end
    if p.key then
        if hasUnreachableInside or keepFailedWitness then
            if fcFresh and not fc.failed then
                storeTeamScanMiss(fc, team, p, roofBadY, oobOctants)
            end
            local own
            if fcFresh and fc.failed then
                own = verifyPersonalFailedSpot(snapped, p, radius, roofBadY, team, feet)
            else
                own = personalReachableSpot(fcFresh and fc or nil, spot, roofBadY, team, feet)
            end
            if own then
                return own
            end
            noDryDiag.localOnly = hasUnreachableInside
        elseif anySurface and team then
            local rec = floorCache[p.key]
            if not rec or rec.failed or (Clock.now - rec.at) >= FLOOR_CACHE_TTL or flat(rec, p.position) > 2.0 then
                rec = { x = p.position.x, z = p.position.z, topY = anySurface.y, anchor = anySurface,
                    lowerY = nil, roofBadY = roofBadY, roofBadUntil = roofBadUntil, demotedY = demotedY,
                    failed = false, badVersion = BadGoals.version, at = Clock.now }
                floorCache[p.key] = rec
            elseif not rec.anchor then
                rec.anchor = anySurface
            end
            rec.teamOobUntil = rec.teamOobUntil or {}
            rec.teamOobUntil[team] = Clock.now + NO_SURFACE_RETRY
            rec.teamOobSpot = rec.teamOobSpot or {}
            rec.teamOobSpot[team] = anySurface
            if oobOctants then
                local probes = {}
                for slot = 1, OOB_PROBE_SLOTS do
                    if oobOctants[slot] then
                        probes[#probes + 1] = oobOctants[slot]
                    end
                end
                rec.teamOobProbes = rec.teamOobProbes or {}
                rec.teamOobProbes[team] = probes
            end
            rec.teamOobStaging = rec.teamOobStaging or {}
            rec.teamOobStaging[team] = Points.IsStaging ~= nil and Points.IsStaging(p)
            rec.teamOobCheckAt = rec.teamOobCheckAt or {}
            rec.teamOobCheckAt[team] = Clock.now + OOB_RECHECK_INTERVAL
            -- If a roof ban hid the upper deck while the entire lower floor is OOB for this team, allow this team alone
            -- one recheck of the upper deck after NO_SURFACE_RETRY (unless this team already confirmed the roof bad).
            if roofBadY and roofBadUntil and not (rec.teamRoofConfirmed and rec.teamRoofConfirmed[team]) then
                rec.teamRoofUntil = rec.teamRoofUntil or {}
                rec.teamRoofUntil[team] = math.min(roofBadUntil, Clock.now + NO_SURFACE_RETRY)
            end
        elseif fcFresh and hasOtherTeamFloorData(fc, team) then
            storeTeamScanMiss(fc, team, p, roofBadY, oobOctants, nil, true)
            if roofBadY and roofBadUntil and not (fc.teamRoofConfirmed and fc.teamRoofConfirmed[team]) then
                fc.teamRoofUntil = fc.teamRoofUntil or {}
                fc.teamRoofUntil[team] = math.min(roofBadUntil, Clock.now + NO_SURFACE_RETRY)
            end
        else
            local failRoofUntil = roofBadUntil and math.min(roofBadUntil, Clock.now + NO_SURFACE_RETRY) or nil
            if fcFresh and fc.failed and fc.insideSpots then
                fc.roofBadY = roofBadY
                fc.roofBadUntil = failRoofUntil
                fc.demotedY = demotedY
                fc.badVersion = BadGoals.version
                fc.at = Clock.now
            else
                floorCache[p.key] = { x = p.position.x, z = p.position.z, roofBadY = roofBadY,
                    roofBadUntil = failRoofUntil, demotedY = demotedY, failed = true,
                    badVersion = BadGoals.version, at = Clock.now }
            end
        end
    end
    return nil
end

local function bankAtHeight(center, dx, dz, y, team, roofBadY, outerFirst)
    for i = 1, #APPROACH_RADII do
        local scale = APPROACH_RADII[outerFirst and #APPROACH_RADII + 1 - i or i]
        local spot = snapAt(center.x + dx * scale, y, center.z + dz * scale, roofBadY)
        if spot and not outsideArea(spot, team) then
            return spot
        end
    end
    return nil
end

local function takeClosestApproachSlot()
    if closestApproachBudget.tickAt ~= Clock.now then
        closestApproachBudget.tickAt = Clock.now
        closestApproachBudget.used = 0
    end
    if closestApproachBudget.used >= APPROACH_CLOSEST.PER_TICK then
        return false
    end
    closestApproachBudget.used += 1
    return true
end

-- Rate-limited, per-tick-budgeted NavMesh:GetClosestReachable fallback for temporary per-bot flag approaches.
-- Returns (candidate, fromClosest, deferred). Never writes to shared floorCache.
local function tryClosestApproach(p, flag, feet, radius, team, roofBadY, demotedY, curFc)
    if not NavMesh or not NavMesh:IsAvailable() or not NavMesh.GetClosestReachable or not NavMesh.IsReachable
        or Water.IsDeep(feet) then
        return nil, false, false
    end
    local distance = flat(feet, p.position)
    if distance <= APPROACH_ARRIVAL then
        return nil, false, false
    end
    if flag.lastApproachPos and flat(feet, flag.lastApproachPos) > APPROACH_CLOSEST.MOVE_RESET then
        flag.lastApproachPos = nil
    end
    local insideVer = curFc and (curFc.insideSpotsVer or 0) or 0
    if flag.closestFailAt and Clock.now < flag.closestFailAt
        and flag.closestFailKey == p.key and flag.closestFailTeam == team
        and flag.closestFailBadVer == BadGoals.version and flag.closestFailInsideVer == insideVer
        and flag.closestFailX ~= nil then
        local fdx = feet.x - flag.closestFailX
        local fdz = feet.z - flag.closestFailZ
        if fdx * fdx + fdz * fdz < APPROACH_CLOSEST.MOVE_RESET * APPROACH_CLOSEST.MOVE_RESET then
            return nil, false, false
        end
    end
    if not takeClosestApproachSlot() then
        return nil, false, true
    end
    local cand = NavMesh:GetClosestReachable(p.position, feet)
    if cand then
        local maxFlagDist = math.max(radius * APPROACH_CLOSEST.RADIUS_MULT, APPROACH_CLOSEST.MIN_RADIUS)
        local candToFlag = flat(cand, p.position)
        local candToFeet = flat(cand, feet)
        local floorRefY = demotedY or (curFc and curFc.lowerY) or nil
        local heightOk = math.abs(cand.y - feet.y) <= APPROACH_CLOSEST.MAX_DY
        if floorRefY then
            heightOk = math.abs(cand.y - floorRefY) <= APPROACH_CLOSEST.FLOOR_DY
                or math.abs(cand.y - feet.y) <= SNAP_HEIGHT_TOLERANCE
        end
        if candToFlag <= maxFlagDist and candToFeet > APPROACH_ARRIVAL
            and candToFlag < distance - APPROACH_ARRIVAL and heightOk
            and (not roofBadY or cand.y <= roofBadY - ROOF_SKIP_DY)
            and not outsideArea(cand, team) and not Water.IsDeep(cand) and not BadGoals.Near(cand)
            and not (flag.lastApproachPos and sameSpot(cand, flag.lastApproachPos)) then
            local ok, onMesh = NavMesh:IsReachable(feet, cand)
            if ok == true and onMesh == true then
                flag.closestFailAt = 0.0
                return cand, true, false
            end
        end
    end
    flag.closestFailAt = (flag.badGoalRepickAt and flag.badGoalRepickAt > Clock.now)
        and flag.badGoalRepickAt or (Clock.now + NO_SURFACE_RETRY)
    flag.closestFailKey = p.key
    flag.closestFailX = feet.x
    flag.closestFailZ = feet.z
    flag.closestFailTeam = team
    flag.closestFailBadVer = BadGoals.version
    flag.closestFailInsideVer = insideVer
    return nil, false, false
end

-- A missing navmesh sample need not mean missing ground. Try the bot's original spot, then the near bank.
-- Neither a ray hit nor a spot outside the zone proves a capture floor for other bots.
local function flagApproach(p, flag, feet, radius, team, roofBadY, demotedY, curFc)
    local x = p.position.x + flag.offsetX * radius
    local z = p.position.z + flag.offsetZ * radius
    local from = vector.create(x, p.position.y + APPROACH_PROBE_UP, z)
    local to = vector.create(x, p.position.y - SNAP_HEIGHT_TOLERANCE, z)
    local hit = RaycastManager:Raycast(from, to, OBSTACLE_FLAGS, 0.98)
    if hit and hit.normal.y >= APPROACH_MIN_NORMAL and not Water.IsDeep(hit.position)
        and (not roofBadY or hit.position.y <= roofBadY - ROOF_SKIP_DY)
        and not BadGoals.Near(hit.position) and not outsideArea(hit.position, team) then
        return hit.position, false, false
    end
    if not NavMesh:IsAvailable() then
        return nil, false, false
    end
    local distance = flat(feet, p.position)
    local dx = distance > 0 and (feet.x - p.position.x) * radius / distance or radius
    local dz = distance > 0 and (feet.z - p.position.z) * radius / distance or 0
    local sameLevel = bankAtHeight(p.position, dx, dz, feet.y, team, roofBadY, false)
    if sameLevel then
        return sameLevel, false, false
    end
    if demotedY and math.abs(feet.y - (demotedY + APPROACH_PROBE_UP)) > SNAP_HEIGHT_TOLERANCE then
        local lowerBank = bankAtHeight(p.position, dx, dz, demotedY + APPROACH_PROBE_UP, team, roofBadY, false)
        if lowerBank then
            return lowerBank, false, false
        end
    end
    -- A bot on a hill may be far above both banks. Try the waterline from the outside in, away from the wet edge.
    local surface = Water.Surface(p.position)
    if surface and math.abs(feet.y - (surface + APPROACH_PROBE_UP)) > SNAP_HEIGHT_TOLERANCE then
        local waterBank = bankAtHeight(p.position, dx, dz, surface + APPROACH_PROBE_UP, team, roofBadY, true)
        if waterBank then
            return waterBank, false, false
        end
    end
    return tryClosestApproach(p, flag, feet, radius, team, roofBadY, demotedY, curFc)
end

-- Per-bot flag state (bot.objective.flag), reset each life.
function Conquest.NewState()
    return {
        key = nil,                 -- the flag it goes for (Points key)
        timer = 0.0,               -- > 0: keep it
        rescuing = false,
        offsetX = 0.0, offsetZ = 0.0, -- its own spot in the zone (fractions of the radius)
        goal = nil, goalFor = nil, goalAt = nil, -- the resolved spot, flag key, and assignment timestamp
        approach = nil, -- temporary waypoint while waiting for a dry capture floor
        approachFromClosest = false,
        approachProbe = false,
        closestApproachPending = nil,
        lastApproachPos = nil,
        closestFailAt = 0.0,
        closestFailKey = nil,
        closestFailX = nil,
        closestFailZ = nil,
        closestFailTeam = nil,
        closestFailBadVer = -1,
        closestFailInsideVer = -1,
        failedApproaches = {}, -- failed floor records for this bot, keyed by flag
        failedInsideVer = {}, -- per-flag last-checked insideSpotsVer when goal resolution failed
        failedLocal = {}, -- per-flag local unreachable cooldown records ({ fc, untilAt, ver }) for this bot
        localNoFloor = false,
        localNoFloorVer = nil,
        badGoalRepickAt = 0.0,
        badGoalVersion = -1,
        badFlankVersion = -1,
        patrolling = false,
        patrolTimer = 0.0,
        slopePatrolGoal = nil,
        slopeMismatchTimer = 0.0,
        outsideProbeFor = nil,
        outsideProbeAt = 0.0,
        outsideProbeFallback = nil,
        outsideProbeStartedAt = nil,
        outsideProbeTickAt = 0.0,
        outsideProbeDispatched = false,
        outsideProbeCrossGoal = nil,
        outsideProbeCrossUntil = 0.0,
        outsideProbeCrossTickAt = 0.0,
        outsideProbeCrossSourceKey = nil,
        outsideProbeCrossWitness = nil,
        outsideProbeIdx = 0,
        outsideProbeWave = 0,
        outsideProbeBannedRejects = 0,
        outsideProbeLinkCursor = 0,
        outsideProbeScanDone = 0,
        outsideProbeScanTotal = 0,
        outsideProbeScanBadVer = -1,
        outsideProbeScanSkippedLinks = nil,
        outsideProbeBestTarget = nil,
        outsideProbeBestEval = nil,
        outsideProbeBestTier = OUTSIDE_PROBE.TIER_NONE,
        outsideProbeBestEntry = nil,
        outsideProbeBestIdx = nil,
        outsideProbeBestSourceKey = nil,
        outsideProbeBestNeedStage = false,
        outsideProbeBestContested = false,
        outsideProbeBackupKey = nil,
        outsideProbeBackupSpotsVer = -1,
        outsideProbeBackupBadVer = -1,
        outsideProbeBackupStageMode = false,
        outsideProbeBackupStage = 0,
        outsideProbeBackupSubIdx = 1,
        outsideProbeBackupSpot = nil,
        outsideProbeBackupEval = nil,
        outsideProbeBackupTier = OUTSIDE_PROBE.TIER_NONE,
        outsideProbeBackupSrc = OUTSIDE_PROBE.SRC_DEST,
        outsideProbeBackupWin = false,
        outsideProbeBackupSame = true,
        outsideProbeBackupAdv = -math.huge,
        outsideProbeBackupDir = nil,
        outsideProbeBackupShared = false,
        outsideProbeRound = 1,
        outsideProbeRoundUntil = 0.0,
        outsideProbeTriedRound = nil,
        outsideProbeTriedCount = 0,
        outsideProbeWitnessSpots = nil,
        outsideProbeWitnessVer = -1,
        outsideProbeTriedWitnesses = nil,
        outsideProbeTriedWitnessCount = 0,
        outsideProbeSourceKey = nil,
        outsideProbeWitness = nil,
        outsideProbeStageEntry = nil,
        outsideProbeStageTarget = nil,
        outsideProbeStageSourceKey = nil,
        outsideProbeStageFallback = nil,
        outsideProbeStageUntil = 0.0,
        outsideProbeStageTickAt = 0.0,
        outsideProbeLinkKey = nil,
        outsideProbeLinkExitIdx = nil,
        outsideProbeLinkPath = nil,
        outsideProbeLinkEntry = nil,
        outsideProbeLinkExit = nil,
        outsideProbeLinkEntered = false,
        outsideProbeLinkCheckAt = 0.0,
        outsideProbeLinkCheckX = nil,
        outsideProbeLinkCheckZ = nil,
        outsideProbeFailedLinks = nil,
        outsideProbeFailedTargets = nil,
        outsideProbeBanExhausted = nil,
        outsideProbeBanExhaustSpots = nil,
        outsideProbeBanExhaustVer = -1,
        outsideProbeBanExhaustSkipped = nil,
        outsideProbeBanExhaustLinks = nil,
        outsideProbeSideCheckAt = 0.0,
        outsideProbeSideCheckX = nil,
        outsideProbeSideCheckZ = nil,
        levelMismatchTimer = 0.0,
        supportFor = nil, supportTimer = 0.0, supportSpot = nil, supportOwner = {},
        supportReadySince = nil, supportReadyTickAt = 0.0,
        captureProgressFor = nil, captureProgressAt = 0.0,
        flankFor = nil, flankActive = false, flankDone = false, flankPoint = nil, flankBoatLandedAt = nil,
        flankLastWetAt = nil, flankDryUntil = 0.0,
        reinfStaging = nil, reinfRetreating = nil, reinfRetreatSpot = nil,
        reinfRetreatOwner = {},
        reinfRetreatTargetX = nil, reinfRetreatTargetZ = nil,
        reinfRetreatPickAt = 0.0, reinfRetreatCursor = 0,
        reinfRetreatStartDist = 0.0,
        reinfRetreatFailBase = 0, reinfRetreatNeedsRepick = false,
        insideFailAt = 0.0, insideFailX = nil, insideFailZ = nil,
        insideSkipAt = 0.0, insideSkipFc = nil, insideSkipX = nil, insideSkipY = nil, insideSkipZ = nil,
        insideSkipVer = -1, insideSkipBadVer = -1, insideSkipDup = nil, insideSkipMinY = nil, insideSkipMaxY = nil,
        holdTimer = 0.0, lookAround = 0.0,
        defending = false, defenseCover = false,
        securedHoldFor = nil, securedHoldTime = 0.0, securedHoldLogged = false,
        attackTargets = 0,
        hasThreat = false, threat = nil, -- where attacks come from: the nearest enemy-owned point over 25 m away
    }
end

local function newObjective(flag)
    -- A new flag: its own spot within APPROACH_SPREAD_FRAC of the capture radius.
    local angle = math.random() * TWO_PI
    local fraction = APPROACH_SPREAD_FRAC * math.sqrt(math.random())
    flag.offsetX, flag.offsetZ = math.cos(angle) * fraction, math.sin(angle) * fraction
    flag.goalFor = nil
    flag.closestApproachPending = nil
    flag.patrolling = false
    flag.slopePatrolGoal = nil
    flag.disconnectedGoal = nil
    flag.outsideProbeFor = nil
    flag.outsideProbeAt = 0.0
    flag.outsideProbeFallback = nil
    flag.outsideProbeStartedAt = nil
    flag.outsideProbeTickAt = 0.0
    flag.outsideProbeDispatched = false
    flag.outsideProbeCrossGoal = nil
    flag.outsideProbeCrossUntil = 0.0
    flag.outsideProbeCrossTickAt = 0.0
    flag.outsideProbeCrossSourceKey = nil
    flag.outsideProbeCrossWitness = nil
    flag.outsideProbeIdx = 0
    flag.outsideProbeWave = 0
    flag.outsideProbeBannedRejects = 0
    flag.outsideProbeLinkCursor = 0
    flag.outsideProbeScanDone = 0
    flag.outsideProbeScanTotal = 0
    flag.outsideProbeScanBadVer = -1
    flag.outsideProbeScanSkippedLinks = nil
    flag.outsideProbeBestTarget = nil
    flag.outsideProbeBestEval = nil
    flag.outsideProbeBestTier = OUTSIDE_PROBE.TIER_NONE
    flag.outsideProbeBestEntry = nil
    flag.outsideProbeBestIdx = nil
    flag.outsideProbeBestSourceKey = nil
    flag.outsideProbeBestNeedStage = false
    flag.outsideProbeBestContested = false
    flag.outsideProbeBackupKey = nil
    flag.outsideProbeBackupSpotsVer = -1
    flag.outsideProbeBackupBadVer = -1
    flag.outsideProbeBackupStageMode = false
    flag.outsideProbeBackupStage = 0
    flag.outsideProbeBackupSubIdx = 1
    flag.outsideProbeBackupSpot = nil
    flag.outsideProbeBackupEval = nil
    flag.outsideProbeBackupTier = OUTSIDE_PROBE.TIER_NONE
    flag.outsideProbeBackupSrc = OUTSIDE_PROBE.SRC_DEST
    flag.outsideProbeBackupWin = false
    flag.outsideProbeBackupSame = true
    flag.outsideProbeBackupAdv = -math.huge
    flag.outsideProbeBackupDir = nil
    flag.outsideProbeBackupShared = false
    flag.outsideProbeRound = 1
    flag.outsideProbeRoundUntil = 0.0
    flag.outsideProbeTriedRound = nil
    flag.outsideProbeTriedCount = 0
    flag.outsideProbeWitnessSpots = nil
    flag.outsideProbeWitnessVer = -1
    flag.outsideProbeTriedWitnesses = nil
    flag.outsideProbeTriedWitnessCount = 0
    flag.outsideProbeSourceKey = nil
    flag.outsideProbeWitness = nil
    flag.outsideProbeStageEntry = nil
    flag.outsideProbeStageTarget = nil
    flag.outsideProbeStageSourceKey = nil
    flag.outsideProbeStageFallback = nil
    flag.outsideProbeStageUntil = 0.0
    flag.outsideProbeStageTickAt = 0.0
    flag.outsideProbeLinkKey = nil
    flag.outsideProbeLinkExitIdx = nil
    flag.outsideProbeLinkPath = nil
    flag.outsideProbeLinkEntry = nil
    flag.outsideProbeLinkExit = nil
    flag.outsideProbeLinkEntered = false
    flag.outsideProbeLinkCheckAt = 0.0
    flag.outsideProbeLinkCheckX = nil
    flag.outsideProbeLinkCheckZ = nil
    flag.outsideProbeFailedLinks = nil
    flag.outsideProbeFailedTargets = nil
    flag.outsideProbeBanExhausted = nil
    flag.outsideProbeBanExhaustSpots = nil
    flag.outsideProbeBanExhaustVer = -1
    flag.outsideProbeBanExhaustSkipped = nil
    flag.outsideProbeBanExhaustLinks = nil
    flag.outsideProbeSideCheckAt = 0.0
    flag.outsideProbeSideCheckX = nil
    flag.outsideProbeSideCheckZ = nil
    flag.supportFor = nil
    flag.supportReadySince = nil
    flag.supportReadyTickAt = 0.0
    flag.captureProgressFor = nil
    flag.captureProgressAt = 0.0
    flag.flankFor = nil
    flag.flankActive = false
    flag.flankDone = false
    flag.flankPoint = nil
    flag.reinfStaging = nil
    flag.reinfRetreating = nil
    flag.reinfRetreatSpot = nil
    flag.reinfRetreatTargetX = nil
    flag.reinfRetreatTargetZ = nil
    flag.reinfRetreatPickAt = 0.0
    flag.reinfRetreatCursor = 0
    flag.reinfRetreatStartDist = 0.0
    flag.reinfRetreatFailBase = 0
    flag.reinfRetreatNeedsRepick = false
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
    local flag = bot.objective.flag
    local curFc = floorCache[point.key]
    if not curFc or flat(curFc, point.position) >= 2.0 or Points.IsInside(point, bot.player) then
        return false
    end
    local team = bot.player and bot.player.teamId
    local localFail = flag.failedLocal and flag.failedLocal[point.key]
    if localFail and localFail.fc == curFc and Clock.now < localFail.untilAt then
        if mixedFloorReopened(curFc, team, point, localFail.ver)
            or (curFc.failed and hasNewInsideWitness(curFc, flag, point.key)) then
            flag.failedLocal[point.key] = nil
            return false
        end
        return true
    end
    local failed = flag.failedApproaches[point.key]
    if not failed or failed ~= curFc then
        return false
    end
    if failed.failed then
        if hasNewInsideWitness(curFc, flag, point.key) then
            return false
        end
        return failed.badVersion == BadGoals.version and Clock.now - failed.at < NO_SURFACE_RETRY
            and (not failed.roofBadY or Clock.now < failed.roofBadUntil)
    end
    return teamOobBlocked(failed, team, point) or teamScanNoSurface(failed, team)
end

local function responding(bot, point, feet)
    if not available(bot) or waitingForFloor(bot, point) then
        return false
    end
    local flag = bot.objective.flag
    -- Keep a committed slot through a brief fight, but release it for a revive or vehicle.
    return (flag.rescuing and (flag.timer > 0 or flag.closestApproachPending == point.key))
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
    if flag.key ~= nil and bot.nav
        and (bot.nav.goalOwner == flag
            or (flag.supportOwner ~= nil and bot.nav.goalOwner == flag.supportOwner)
            or (flag.reinfRetreatOwner ~= nil and bot.nav.goalOwner == flag.reinfRetreatOwner))
        and Navigator.ResetTask then
        Navigator.ResetTask(bot, nil)
    end
    local oldProbe = flag.disconnectedGoal or flag.outsideProbeCrossGoal or flag.outsideProbeStageEntry
    flag.closestApproachPending = nil
    if oldProbe ~= nil then
        cancelProbeNav(bot, oldProbe, false)
        flag.disconnectedGoal = nil
        flag.outsideProbeFallback = nil
        flag.outsideProbeStartedAt = nil
        flag.outsideProbeCrossGoal = nil
        flag.outsideProbeCrossUntil = 0.0
        flag.outsideProbeCrossTickAt = 0.0
        flag.outsideProbeStageEntry = nil
        flag.outsideProbeStageTarget = nil
        flag.outsideProbeStageFallback = nil
        flag.outsideProbeStageUntil = 0.0
        flag.outsideProbeStageTickAt = 0.0
    end
    flag.outsideProbeWave = 0
    flag.outsideProbeBannedRejects = 0
    flag.outsideProbeLinkCursor = 0
    flag.outsideProbeScanDone = 0
    flag.outsideProbeScanTotal = 0
    flag.outsideProbeScanBadVer = -1
    flag.outsideProbeScanSkippedLinks = nil
    flag.outsideProbeBestTarget = nil
    flag.outsideProbeBestEval = nil
    flag.outsideProbeBestTier = OUTSIDE_PROBE.TIER_NONE
    flag.outsideProbeBestEntry = nil
    flag.outsideProbeBestIdx = nil
    flag.outsideProbeBestSourceKey = nil
    flag.outsideProbeBestNeedStage = false
    flag.outsideProbeBestContested = false
    flag.outsideProbeBackupKey = nil
    flag.outsideProbeBackupSpotsVer = -1
    flag.outsideProbeBackupBadVer = -1
    flag.outsideProbeBackupStageMode = false
    flag.outsideProbeBackupStage = 0
    flag.outsideProbeBackupSubIdx = 1
    flag.outsideProbeBackupSpot = nil
    flag.outsideProbeBackupEval = nil
    flag.outsideProbeBackupTier = OUTSIDE_PROBE.TIER_NONE
    flag.outsideProbeBackupSrc = OUTSIDE_PROBE.SRC_DEST
    flag.outsideProbeBackupWin = false
    flag.outsideProbeBackupSame = true
    flag.outsideProbeBackupAdv = -math.huge
    flag.outsideProbeBackupDir = nil
    flag.outsideProbeBackupShared = false
    flag.outsideProbeRound = 1
    flag.outsideProbeRoundUntil = 0.0
    flag.outsideProbeTriedRound = nil
    flag.outsideProbeTriedCount = 0
    flag.outsideProbeWitnessSpots = nil
    flag.outsideProbeWitnessVer = -1
    flag.outsideProbeTriedWitnesses = nil
    flag.outsideProbeTriedWitnessCount = 0
    flag.outsideProbeSourceKey = nil
    flag.outsideProbeWitness = nil
    flag.outsideProbeCrossSourceKey = nil
    flag.outsideProbeCrossWitness = nil
    flag.outsideProbeStageEntry = nil
    flag.outsideProbeStageTarget = nil
    flag.outsideProbeStageSourceKey = nil
    flag.outsideProbeStageFallback = nil
    flag.outsideProbeStageUntil = 0.0
    flag.outsideProbeStageTickAt = 0.0
    flag.outsideProbeLinkKey = nil
    flag.outsideProbeLinkExitIdx = nil
    flag.outsideProbeLinkPath = nil
    flag.outsideProbeLinkEntry = nil
    flag.outsideProbeLinkExit = nil
    flag.outsideProbeLinkEntered = false
    flag.outsideProbeLinkCheckAt = 0.0
    flag.outsideProbeLinkCheckX = nil
    flag.outsideProbeLinkCheckZ = nil
    flag.outsideProbeFailedLinks = nil
    flag.outsideProbeFailedTargets = nil
    flag.outsideProbeBanExhausted = nil
    flag.outsideProbeBanExhaustSpots = nil
    flag.outsideProbeBanExhaustVer = -1
    flag.outsideProbeBanExhaustSkipped = nil
    flag.outsideProbeBanExhaustLinks = nil
    flag.outsideProbeSideCheckAt = 0.0
    flag.outsideProbeSideCheckX = nil
    flag.outsideProbeSideCheckZ = nil
    flag.supportFor = nil
    flag.supportReadySince = nil
    flag.supportReadyTickAt = 0.0
    flag.captureProgressFor = nil
    flag.captureProgressAt = 0.0
    flag.flankFor = nil
    flag.flankActive = false
    flag.flankDone = false
    flag.flankPoint = nil
    flag.reinfStaging = nil
    flag.reinfRetreating = nil
    flag.reinfRetreatSpot = nil
    flag.reinfRetreatTargetX = nil
    flag.reinfRetreatTargetZ = nil
    flag.reinfRetreatPickAt = 0.0
    flag.reinfRetreatCursor = 0
    flag.reinfRetreatStartDist = 0.0
    flag.reinfRetreatFailBase = 0
    flag.reinfRetreatNeedsRepick = false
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
    bot.objective.flag.closestApproachPending = nil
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

    local keepPoint = nil
    if flag.rescuing then
        if not current or not Points.Secured(current, team) or not available(bot) or o.squadLeadFlag then
            flag.timer = 0
        elseif Points.Threatened(current, team) and (flag.timer > 0 or flag.closestApproachPending == current.key) then
            keepPoint = current
        end
        if not keepPoint then
            flag.rescuing = false
        end
    end

    if not keepPoint and canDivert(bot, current, feet) then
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
            keepPoint = rescue
        end
    end

    -- The game switched the current flag off (a sector fell or closed): choose again now.
    if not keepPoint and current and not Points.IsCapturable(current) and not Points.IsStaging(current) then
        Log.Limited("flag off", string.format("%s: %s is no longer capturable (sector change) - choosing again", bot.name, current.name))
        current = nil
        flag.timer = 0
    end

    -- Proximity alone can lock a bot to the wrong side of a flooded or team-OOB flag, even after the approach failed.
    local pendingApproach = not keepPoint and current ~= nil and flag.closestApproachPending == current.key
    local missing = not keepPoint and current and not flag.goal and not flag.approach and not pendingApproach
        and flag.goalFor == current.key and floorCache[current.key]
    local noApproach = missing and (flag.localNoFloor or floorMissingForTeam(missing, team, current)) and flat(missing, current.position) < 2.0
        and Clock.now < flag.badGoalRepickAt and o.squadLeadFlag ~= current.key and not Points.IsInside(current, bot.player)
    -- A tank driver attacks: a defend order parks it on a held flag with nobody near. Held flags only when there is
    -- nothing to attack, and a secured, unthreatened director/squad flag is passed over.
    local drive = bot.drive
    local ride = drive and drive.seat == 0 and drive.phase == "driving" and Vehicles.Find(drive.vehicleId) or nil
    local tankDriver = ride ~= nil and ride.armour
    if not keepPoint and current then
        local onPoint = not noApproach and flat(current.position, feet) < Points.Radius(current) * 1.5
        local orderedPoint = (o.squadLeadFlag and current.key ~= o.squadLeadFlag) and Points.Get(o.squadLeadFlag) or nil
        local orderedAway = orderedPoint ~= nil
            and (Points.IsCapturable(orderedPoint) or Points.IsStaging(orderedPoint))
            and not (tankDriver and Points.Secured(orderedPoint, team) and not Points.Threatened(orderedPoint, team))
        if not Points.Secured(current, team) or current.contested then
            -- Irregular zones can extend well past the estimated radius; check IsInside before fast-pivoting away.
            if not onPoint and not orderedAway and Points.IsInside(current, bot.player) then
                if not Points.Secured(current, team) then
                    Stats.Add("flagCaptureEdgeTicks")
                end
                onPoint = true
            end
        end
        -- Combined-arms fast pivot: if the director shifted this bot to a nearby hostile flag with active friendly
        -- smoke/artillery/V-1 support (or this bot's own squad called it) and it is not actively capturing/defending
        -- an unsecured or contested old flag, pivot immediately without lingering on a quiet secured flag.
        local holdOnPoint = onPoint and (not Points.Secured(current, team) or current.contested)
        if not orderedAway and not holdOnPoint and o.directorKey ~= nil and o.directorKey ~= current.key
            and tick and tick.reinf and tick.reinf.HasFlagSupport then
            local dirSupPoint = Points.Get(o.directorKey)
            if dirSupPoint and Points.IsCapturable(dirSupPoint) and not Points.IsBase(dirSupPoint)
                and (not Points.Secured(dirSupPoint, team) or dirSupPoint.contested) then
                local hasSup, isCallerSq = tick.reinf.HasFlagSupport(team, o.directorKey, bot.player.squadId)
                if hasSup and (isCallerSq or flat(dirSupPoint.position, feet) <= REINF_FAST_PIVOT_DIST) then
                    orderedAway = true
                    flag.timer = 0
                end
            end
        end
        if not Points.Secured(current, team) then
            -- Still capturing (or contested): stay on it until it is fully ours, whatever the timer says (unless a new squad order arrived).
            if not orderedAway and (onPoint or pendingApproach or flag.timer > 0) then
                if onPoint then
                    flag.timer = math.max(flag.timer, 2.0)
                end
                keepPoint = current
            end
        elseif not orderedAway and flag.timer > 2.0 then
            flag.timer = 2.0 -- secured: linger briefly, then move on
            keepPoint = current
        elseif not orderedAway and (pendingApproach or flag.timer > 0) then
            keepPoint = current
        end
    end

    local result = keepPoint
    if not result then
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
                local fc = knownFloor and floorCache[p.key] or nil
                local anchor = fc and not fc.failed and flat(fc, p.position) < 2.0
                    and Clock.now - fc.at < FLOOR_CACHE_TTL
                    and validTeamAnchor(fc, team, activeRoofBadY(fc, team)) or nil
                local eligible = not knownFloor or (p.key ~= current.key and anchor ~= nil)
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
            local oldProbe = flag.disconnectedGoal or flag.outsideProbeCrossGoal or flag.outsideProbeStageEntry
            if oldProbe ~= nil then
                cancelProbeNav(bot, oldProbe, false)
            end
            newObjective(flag)
            Stats.Add(Points.Secured(chosen, team) and "defendChoices" or "attackChoices")
            Log.Limited("flag choice", string.format("%s (team %d) -> %s %s owner %d%s - %s", bot.name, team,
                Points.Secured(chosen, team) and "DEFEND" or "ATTACK", chosen.name, chosen.team, chosen.contested and " contested" or "", why))
        elseif not chosen and flag.key then
            Log.Limited("no flag", string.format("%s (team %d) has no flag objective (nothing capturable)", bot.name, team))
        end
        setFlag(bot, chosen, tick, false)
        o.why = why or "no flag objective"
        result = chosen
    end
    -- Keep an active support-entry hold alive across brief combat handoffs while Choose observes continuous full-flag
    -- eligibility on the same flag; clear immediately on any open slot, zone entry, water, flag swap, or unobserved gap.
    if result and flag.supportReadySince ~= nil and flag.supportFor ~= result.key and tick and tick.insideByTeam then
        local lastReadyTick = flag.supportReadyTickAt or 0.0
        if lastReadyTick <= 0.0 or Clock.now < lastReadyTick
            or (Clock.now - lastReadyTick) > OUTSIDE_PROBE.CROSS_PAUSE_GAP then
            flag.supportReadySince = nil
            flag.supportReadyTickAt = 0.0
        else
            local inWater = (bot.steer and bot.steer.water and bot.steer.water.swimming == true)
                or Water.InWater(feet.x, feet.y, feet.z)
            local inside = Points.IsInside(result, bot.player)
            local stillEligible = false
            if not inWater and not inside and flag.goalFor == result.key and flag.goal ~= nil
                and not Points.Secured(result, team) and result.maxCapture ~= nil then
                local mates = tick.insideByTeam[result.key] and tick.insideByTeam[result.key][team] or 0
                stillEligible = mates >= result.maxCapture
                    and flat(result.position, feet) < Points.Radius(result) * 1.8
            end
            if stillEligible then
                flag.supportReadyTickAt = Clock.now
            else
                flag.supportReadySince = nil
                flag.supportReadyTickAt = 0.0
            end
        end
    end
    return result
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
        o.captureSpot = (snapped and not Water.IsDeep(snapped)) and snapped or center
        o.captureKey = p.key
        o.captureGoal = resolvedGoal
    end
    return o.captureSpot
end

-- A support spot just outside a full flag, not one another bot took in the last 15 s.
local function pickSupportSpot(flag, p, feet)
    local radius = Points.Radius(p)
    flag.supportSpot = feet -- here, if no spot is found
    for _ = 1, 8 do
        local angle = math.random() * TWO_PI
        local fraction = 1.25 + 0.35 * math.random()
        local onMesh = snapNearby(p.position.x + math.cos(angle) * fraction * radius, feet.y + 1.0,
            p.position.z + math.sin(angle) * fraction * radius)
        if onMesh and math.abs(onMesh.y - feet.y) <= 4.0 and not Water.IsDeep(onMesh) then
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
        or not flag.indoorsPos or flat(flag.indoorsPos, feet) > 3.0
        or math.abs(flag.indoorsPos.y - feet.y) > 1.5 then
        flag.indoorsCached = rayHits(feet + vector.create(0, 1.8, 0), feet + vector.create(0, 10.0, 0))
        flag.indoorsAt = Clock.now
        flag.indoorsPos = feet
    end
    return flag.indoorsCached
end

local function cachedInBounds(spots, idx, team, cache)
    local v = cache[idx]
    if v == nil then
        v = not outsideArea(spots[idx].pos, team)
        cache[idx] = v
    end
    return v
end

-- Selects a replaceable slot when insideSpots is at MAX_INSIDE_SPOTS so an underrepresented (floor, team)
-- can still store verified evidence. Reclaims stale entries first, then own-team entries now outside this team's
-- combat area, then same-floor cross-team near-duplicates from any (floor, team) with at least incomingCount + 2
-- entries while never evicting the last valid entry on a floor for either consumer team (1 or 2).
local function findInsideEvictIdx(spots, team, incomingCount, incomingPos, reuseCache)
    local n = #spots
    local in1 = evictScratch.in1
    local in2 = evictScratch.in2
    if not (reuseCache and evictScratch.ready and evictScratch.spots == spots) then
        evictScratch.ready = false
        evictScratch.spots = nil
        for i = 1, n do
            local s = spots[i]
            if not s or not s.pos or Water.IsDeep(s.pos) or BadGoals.Near(s.pos) then
                return i
            end
            in1[i] = nil
            in2[i] = nil
        end
        evictScratch.spots = spots
        evictScratch.ready = true
    end
    local minCount = incomingCount + 2
    local incIn1, incIn2 = nil, nil
    local ownOobIdx = nil
    local bestIdx, bestCross, bestCount, bestSameTeam = nil, false, 0, false
    for i = 1, n do
        local s = spots[i]
        local isOwnOob = false
        if not ownOobIdx and team ~= nil and s.team == team then
            if team == 1 then
                isOwnOob = not cachedInBounds(spots, i, 1, in1)
            elseif team == 2 then
                isOwnOob = not cachedInBounds(spots, i, 2, in2)
            else
                isOwnOob = outsideArea(s.pos, team)
            end
        end
        local sameFloorTeam = 0
        local hasCrossDup = false
        for j = 1, n do
            local other = spots[j]
            if math.abs(other.y - s.y) < ROOF_SKIP_DY then
                if other.team == s.team then
                    sameFloorTeam += 1
                elseif flat(other, s) < INSIDE_SPOT.MIN_SEP then
                    hasCrossDup = true
                end
            end
        end
        local isRedundant = sameFloorTeam >= minCount
        if isOwnOob or isRedundant then
            local sIn1 = cachedInBounds(spots, i, 1, in1)
            local sIn2 = cachedInBounds(spots, i, 2, in2)
            local isLast = false
            if sIn1 or sIn2 then
                local incSameFloor = incomingPos ~= nil and math.abs(incomingPos.y - s.y) < ROOF_SKIP_DY
                local need1 = sIn1
                if need1 and incSameFloor then
                    if incIn1 == nil then
                        incIn1 = not outsideArea(incomingPos, 1)
                    end
                    need1 = not incIn1
                end
                local need2 = sIn2
                if need2 and incSameFloor then
                    if incIn2 == nil then
                        incIn2 = not outsideArea(incomingPos, 2)
                    end
                    need2 = not incIn2
                end
                if need1 or need2 then
                    local usable1 = need1 and 1 or 2
                    local usable2 = need2 and 1 or 2
                    for j = 1, n do
                        if j ~= i and math.abs(spots[j].y - s.y) < ROOF_SKIP_DY then
                            if usable1 < 2 and cachedInBounds(spots, j, 1, in1) then
                                usable1 += 1
                            end
                            if usable2 < 2 and cachedInBounds(spots, j, 2, in2) then
                                usable2 += 1
                            end
                            if usable1 >= 2 and usable2 >= 2 then
                                break
                            end
                        end
                    end
                    isLast = usable1 < 2 or usable2 < 2
                end
            end
            if not isLast then
                if isOwnOob then
                    ownOobIdx = i
                end
                if isRedundant then
                    local sameTeam = team ~= nil and s.team == team
                    if not bestIdx
                        or (hasCrossDup and not bestCross)
                        or (hasCrossDup == bestCross and (sameFloorTeam > bestCount
                            or (sameFloorTeam == bestCount and sameTeam and not bestSameTeam))) then
                        bestIdx, bestCross, bestCount, bestSameTeam = i, hasCrossDup, sameFloorTeam, sameTeam
                    end
                end
            end
        end
    end
    return ownOobIdx or bestIdx
end

local function cacheInsideSkip(flag, fc, feet, spotsVer, cooldown, duplicate, minY, maxY, onBlockedBand)
    flag.insideSkipAt = Clock.now + cooldown
    flag.insideSkipFc = fc
    flag.insideSkipX = feet.x
    flag.insideSkipY = feet.y
    flag.insideSkipZ = feet.z
    flag.insideSkipVer = spotsVer
    flag.insideSkipBadVer = BadGoals.version
    flag.insideSkipDup = duplicate
    flag.insideSkipMinY = minY
    flag.insideSkipMaxY = maxY
    flag.insideSkipBlockedBand = onBlockedBand == true
end

-- Records a live dry, on-mesh position where the game engine confirmed Points.IsInside(p, player) so bots learn
-- the true capture polygon shape (even when p.radius is nil and falls back to 8 m) without guessing outside bounds.
-- When a team's upper deck was demoted, a dry in-bounds witness away from BadGoals lifts that team's roof ban.
local function recordInsideSpot(fc, flag, p, feet, roofBadY, team)
    if not fc or flat(fc, p.position) >= 2.0 then
        return
    end
    local onBlockedUpper = roofBadY ~= nil and feet.y > roofBadY - ROOF_SKIP_DY
    local recoveringFromFail = fc.failed == true and not onBlockedUpper
    if (recoveringFromFail or onBlockedUpper) and not team then
        return
    end
    local maxWitnessDist = nil
    if recoveringFromFail then
        maxWitnessDist = math.max(Points.Radius(p) + INSIDE_SPOT.RECOVERY_PAD, INSIDE_SPOT.RECOVERY_MIN_DIST)
        if flat(feet, p.position) > maxWitnessDist + INSIDE_SPOT.RECOVERY_SNAP_SLACK then
            return
        end
    end
    local spots = fc.insideSpots
    local full = spots ~= nil and #spots >= INSIDE_SPOT.MAX
    local spotsVer = fc.insideSpotsVer or 0
    local teamOobActive = team ~= nil and fc.teamOobUntil ~= nil and Clock.now < (fc.teamOobUntil[team] or 0)
    local teamNoSurface = teamScanNoSurface(fc, team)
    local teamBlocked = teamOobActive or teamNoSurface
    if (not onBlockedUpper or flag.insideSkipBlockedBand) and flag.insideSkipAt and Clock.now < flag.insideSkipAt
        and flag.insideSkipFc == fc and flag.insideSkipVer == spotsVer
        and flag.insideSkipBadVer == BadGoals.version and flag.insideSkipX ~= nil
        and not teamBlocked then
        local dx, dz = feet.x - flag.insideSkipX, feet.z - flag.insideSkipZ
        local dup = flag.insideSkipDup
        local minY, maxY = flag.insideSkipMinY, flag.insideSkipMaxY
        local nearSkip = dx * dx + dz * dz <= INSIDE_SPOT.SKIP_JITTER * INSIDE_SPOT.SKIP_JITTER
            and math.abs(feet.y - flag.insideSkipY) <= INSIDE_SPOT.SKIP_JITTER
        if (dup or minY or nearSkip)
            and (not dup or (math.abs(dup.y - feet.y) < ROOF_SKIP_DY and flat(dup, feet) < INSIDE_SPOT.MIN_SEP))
            and (not minY or (math.abs(feet.y - minY) < ROOF_SKIP_DY and math.abs(feet.y - maxY) < ROOF_SKIP_DY))
            and dx * dx + dz * dz < INSIDE_SPOT.FAIL_MOVE * INSIDE_SPOT.FAIL_MOVE
            and math.abs(feet.y - flag.insideSkipY) < INSIDE_SPOT.SKIP_DY then
            return
        end
    end
    if flag.insideFailAt and Clock.now < flag.insideFailAt and flag.insideFailX ~= nil then
        local dx, dz = feet.x - flag.insideFailX, feet.z - flag.insideFailZ
        if dx * dx + dz * dz < INSIDE_SPOT.FAIL_MOVE * INSIDE_SPOT.FAIL_MOVE then
            return
        end
    end
    local dupSpot = false
    if spots then
        for i = 1, #spots do
            local s = spots[i]
            if s and s.pos and math.abs(s.y - feet.y) < ROOF_SKIP_DY and (not team or s.team == team)
                and flat(s, feet) < INSIDE_SPOT.MIN_SEP
                and not Water.IsDeep(s.pos) and not BadGoals.Near(s.pos) and not outsideArea(s.pos, team) then
                if not onBlockedUpper then
                    if teamBlocked then
                        if teamOobActive then
                            clearTeamOob(fc, team)
                        elseif fc.teamScanMiss then
                            fc.teamScanMiss[team] = nil
                        end
                        fc.teamFloorVer = fc.teamFloorVer or {}
                        fc.teamFloorVer[team] = (fc.teamFloorVer[team] or 0) + 1
                    end
                    cacheInsideSkip(flag, fc, feet, spotsVer, INSIDE_SPOT.SKIP_COOLDOWN, s, nil, nil)
                    return
                end
                dupSpot = true
                break
            end
        end
    end
    local precheckedEvict = false
    if full and not onBlockedUpper and not teamBlocked then
        local sameFloorTeamCount = 0
        local floorMinY, floorMaxY = nil, nil
        for i = 1, #spots do
            local s = spots[i]
            if s and s.pos and math.abs(s.y - feet.y) < ROOF_SKIP_DY and (not team or s.team == team)
                and not Water.IsDeep(s.pos) and not BadGoals.Near(s.pos) and not outsideArea(s.pos, team) then
                sameFloorTeamCount += 1
                if not floorMinY or s.y < floorMinY then
                    floorMinY = s.y
                end
                if not floorMaxY or s.y > floorMaxY then
                    floorMaxY = s.y
                end
            end
        end
        if not findInsideEvictIdx(spots, team, sameFloorTeamCount, feet, false) then
            cacheInsideSkip(flag, fc, feet, spotsVer, INSIDE_SPOT.SKIP_COOLDOWN, nil, floorMinY, floorMaxY)
            return
        end
        precheckedEvict = true
    end
    local snapped = snapNearby(feet.x, feet.y + 0.5, feet.z)
    if not snapped or flat(snapped, feet) > 1.5 or math.abs(snapped.y - feet.y) > 1.5
        or Water.IsDeep(snapped) or BadGoals.Near(snapped) then
        flag.insideFailAt = Clock.now + INSIDE_SPOT.FAIL_COOLDOWN
        flag.insideFailX = feet.x
        flag.insideFailZ = feet.z
        return
    end
    local snappedOnBlockedUpper = roofBadY ~= nil and snapped.y > roofBadY - ROOF_SKIP_DY
    local reachOk = true
    if (snappedOnBlockedUpper or flat(snapped, feet) > 0.25 or math.abs(snapped.y - feet.y) > 0.25)
        and NavMesh and NavMesh.IsReachable then
        local ok, onMesh = NavMesh:IsReachable(feet, snapped)
        if onMesh == true and not ok then
            reachOk = false
        end
    end
    if (team and outsideArea(snapped, team)) or not reachOk then
        flag.insideFailAt = Clock.now + INSIDE_SPOT.FAIL_COOLDOWN
        flag.insideFailX = feet.x
        flag.insideFailZ = feet.z
        return
    end
    if recoveringFromFail and (flat(snapped, p.position) > maxWitnessDist
        or outsideArea(feet, team) or BadGoals.Near(feet)) then
        flag.insideFailAt = Clock.now + INSIDE_SPOT.FAIL_COOLDOWN
        flag.insideFailX = feet.x
        flag.insideFailZ = feet.z
        return
    end
    if snappedOnBlockedUpper then
        if not team then
            flag.insideFailAt = Clock.now + INSIDE_SPOT.FAIL_COOLDOWN
            flag.insideFailX = feet.x
            flag.insideFailZ = feet.z
            return
        end
        fc.teamRoofUntil = fc.teamRoofUntil or {}
        fc.teamRoofUntil[team] = Clock.now
        if fc.teamRoofConfirmed then
            fc.teamRoofConfirmed[team] = nil
        end
        fc.teamAnchors = fc.teamAnchors or {}
        fc.teamAnchors[team] = snapped
        fc.teamFloorVer = fc.teamFloorVer or {}
        fc.teamFloorVer[team] = (fc.teamFloorVer[team] or 0) + 1
        clearTeamOob(fc, team)
        if fc.failed then
            fc.failed = false
            fc.topY = snapped.y
            fc.anchor = snapped
            fc.at = Clock.now
        end
    end
    flag.insideFailAt = 0.0
    if not dupSpot then
        local writeIdx = nil
        if not spots or #spots < INSIDE_SPOT.MAX then
            if not spots then
                spots = {}
                fc.insideSpots = spots
            end
            writeIdx = #spots + 1
        else
            local snappedDup = false
            local snappedCount = 0
            for i = 1, #spots do
                local s = spots[i]
                if s and s.pos and math.abs(s.y - snapped.y) < ROOF_SKIP_DY and (not team or s.team == team)
                    and not Water.IsDeep(s.pos) and not BadGoals.Near(s.pos)
                    and not outsideArea(s.pos, team) then
                    snappedCount += 1
                    if flat(s, snapped) < INSIDE_SPOT.MIN_SEP then
                        snappedDup = true
                        break
                    end
                end
            end
            if not snappedDup then
                writeIdx = findInsideEvictIdx(spots, team, snappedCount, snapped, precheckedEvict)
            end
        end
        if writeIdx then
            local indoors = rayHits(snapped + vector.create(0, 2, 0), snapped + vector.create(0, 12, 0))
            local entry = { pos = snapped, x = snapped.x, y = snapped.y, z = snapped.z, indoors = indoors, team = team }
            spots[writeIdx] = entry
            evictScratch.ready = false
            fc.insideSpotsVer = (fc.insideSpotsVer or 0) + 1
            local blockedBand = onBlockedUpper and not snappedOnBlockedUpper
            cacheInsideSkip(flag, fc, feet, fc.insideSpotsVer, INSIDE_SPOT.SKIP_COOLDOWN,
                not blockedBand and entry or nil, nil, nil, blockedBand)
            if team and not snappedOnBlockedUpper then
                if recoveringFromFail then
                    clearTeamOob(fc, team)
                elseif teamOobActive then
                    clearTeamOob(fc, team)
                elseif teamNoSurface and fc.teamScanMiss then
                    fc.teamScanMiss[team] = nil
                end
                fc.teamFloorVer = fc.teamFloorVer or {}
                fc.teamFloorVer[team] = (fc.teamFloorVer[team] or 0) + 1
            end
        elseif not snappedOnBlockedUpper then
            if team and teamBlocked then
                if teamOobActive then
                    clearTeamOob(fc, team)
                elseif fc.teamScanMiss then
                    fc.teamScanMiss[team] = nil
                end
                fc.teamFloorVer = fc.teamFloorVer or {}
                fc.teamFloorVer[team] = (fc.teamFloorVer[team] or 0) + 1
            end
            cacheInsideSkip(flag, fc, feet, spotsVer, INSIDE_SPOT.SKIP_COOLDOWN, nil, nil, nil, onBlockedUpper)
        end
    elseif not snappedOnBlockedUpper then
        if team and teamBlocked then
            if teamOobActive then
                clearTeamOob(fc, team)
            elseif fc.teamScanMiss then
                fc.teamScanMiss[team] = nil
            end
            fc.teamFloorVer = fc.teamFloorVer or {}
            fc.teamFloorVer[team] = (fc.teamFloorVer[team] or 0) + 1
        end
        cacheInsideSkip(flag, fc, feet, spotsVer, INSIDE_SPOT.SKIP_COOLDOWN, nil, nil, nil, onBlockedUpper)
    end
end

-- A new spot on the flag within 70% of the radius, best of 4 (defending 6), plus up to INSIDE_SPOT.SAMPLES
-- (defending INSIDE_SPOT.SAMPLES + 1) online-verified inside positions: prefers the open, away from other bots' picks;
-- defenders also score cover and view.
local function pickPatrolSpot(bot, flag, p, feet, inside, defensive)
    flag.patrolTimer = defensive and 6 + math.random() * 6 or 4 + math.random() * 4
    local radius = Points.Radius(p)
    local bestScore, bestSpot, bestCover, bestWindow, bestSlopeGoal = math.huge, flag.goal, false, false, false
    local skips = 0
    -- Preserve baseline floor rules under roofs/bridges (dy > 2.0) and when NavMesh:IsReachable is unavailable.
    -- Only relax open-sky crater/hillside slopes up to OUTDOOR_PATROL_SLOPE when both endpoints are open-sky outdoors,
    -- on-mesh, and confirmed reachable by IsReachable (never treating global links as local reachability proof).
    local botIndoors = inside and isBotIndoors(flag, feet)
    local team = bot.player and bot.player.teamId or nil
    local botId = bot.player and bot.player.id or nil
    local canCheckReach = NavMesh ~= nil and NavMesh.IsReachable ~= nil
    local fc = p.key and floorCache[p.key] or nil
    local sameFc = fc ~= nil and flat(fc, p.position) < 2.0
    local roofBadY = sameFc and activeRoofBadY(fc, team) or nil
    local insideSpots = sameFc and fc.insideSpots or nil
    local insideCount = insideSpots and #insideSpots or 0
    local baseSamples = defensive and 6 or 4
    local extraSamples = insideCount > 0 and math.min(insideCount, defensive and (INSIDE_SPOT.SAMPLES + 1) or INSIDE_SPOT.SAMPLES) or 0
    local prevInsideIdx = 0
    local uncachedBaseDone = false
    for sampleIdx = 1, baseSamples + extraSamples do
        local offsetX, offsetZ, spot, preIndoors
        if sampleIdx <= baseSamples then
            if not uncachedBaseDone then
                local angle = math.random() * TWO_PI
                local fraction = 0.7 * math.sqrt(math.random())
                offsetX, offsetZ = math.cos(angle) * fraction, math.sin(angle) * fraction
                spot = resolveGoal(p, offsetX, offsetZ, nil, feet, team, false)
                if not hasFastResolveCache(p, team) then
                    uncachedBaseDone = true
                end
            end
        else
            local pickIdx = math.random(1, insideCount)
            if pickIdx == prevInsideIdx and insideCount > 1 then
                pickIdx = (pickIdx % insideCount) + 1
            end
            prevInsideIdx = pickIdx
            local entry = insideSpots[pickIdx]
            if entry and flat(entry.pos, feet) >= 3.0 and not Water.IsDeep(entry.pos) and not BadGoals.Near(entry.pos)
                and (not roofBadY or entry.y <= roofBadY - ROOF_SKIP_DY)
                and not outsideArea(entry.pos, team) then
                spot = entry.pos
                preIndoors = entry.indoors
                offsetX = (entry.x - p.position.x) / radius
                offsetZ = (entry.z - p.position.z) / radius
            end
        end
        local usable = spot ~= nil and not Water.IsDeep(spot)
        if not spot then
            if sampleIdx <= baseSamples then
                skips += 1
            end
        else
            local dy = math.abs(spot.y - feet.y)
            local horiz = flat(spot, feet)
            local baseOtherFloor = (botIndoors and dy > 2.0)
                or (not botIndoors and dy > math.max(BASE_OUTDOOR_PATROL_MIN_DY, horiz * BASE_OUTDOOR_PATROL_SLOPE))
            local needsSlopeVerify = baseOtherFloor or (not botIndoors and dy >= 3.0)
            local otherFloor = needsSlopeVerify
            local indoors = preIndoors
            local verifiedSlope = false
            if inside and needsSlopeVerify and not botIndoors and canCheckReach
                and dy <= math.max(OUTDOOR_PATROL_MIN_DY, horiz * OUTDOOR_PATROL_SLOPE) then
                if indoors == nil then
                    indoors = rayHits(spot + vector.create(0, 2, 0), spot + vector.create(0, 12, 0))
                end
                if not indoors then
                    local reachable, onMesh = NavMesh:IsReachable(feet, spot)
                    if onMesh == true and reachable == true then
                        otherFloor = false
                        verifiedSlope = true
                    end
                end
            end
            local verifyReach = inside or sampleIdx > baseSamples or roofBadY ~= nil
            if otherFloor and verifyReach then
                if sampleIdx > baseSamples then
                    usable = false
                else
                    -- A spot on another floor: that spot on the bot's own level instead (or skip it).
                    local onMesh = snapNearby(p.position.x + offsetX * radius, feet.y + 0.5, p.position.z + offsetZ * radius)
                    if not onMesh or math.abs(onMesh.y - feet.y) > 1.6 or Water.IsDeep(onMesh)
                        or (roofBadY ~= nil and onMesh.y > roofBadY - ROOF_SKIP_DY)
                        or outsideArea(onMesh, team) then
                        skips += 1
                        usable = false
                    else
                        spot = onMesh
                        indoors = nil
                        verifiedSlope = false
                        usable = true
                    end
                end
            end
            if usable and (verifyReach or dy >= 3.0) and not verifiedSlope and canCheckReach then
                local reachable, onMesh = NavMesh:IsReachable(feet, spot)
                if (onMesh == true and not reachable)
                    or (roofBadY ~= nil and not inside and not (onMesh == true and reachable == true)) then
                    usable = false
                end
            end
            if usable then
                if indoors == nil then
                    indoors = rayHits(spot + vector.create(0, 2, 0), spot + vector.create(0, 12, 0))
                end
                local score = indoors and 10 or 0
                -- On the bad-goal list: practically excluded.
                if BadGoals.Near(spot) then
                    score += 25
                end
                for _, other in ipairs(patrolSpots) do
                    -- A spot a bot got long-stuck reaching (marked into the future): practically excluded.
                    if other.at > Clock.now + 5 and math.sqrt((other.x - spot.x) ^ 2 + (other.z - spot.z) ^ 2) < 3 and math.abs(other.y - spot.y) < 3 then
                        score += 25
                    end
                    -- Keep picks apart (defenders further) so bots don't jam each other.
                    local mateRadius = defensive and PATROL_DEFEND_MATE_RADIUS or PATROL_MATE_RADIUS
                    if other.at + (defensive and 18 or 8) > Clock.now and math.sqrt((other.x - spot.x) ^ 2 + (other.z - spot.z) ^ 2) < mateRadius
                        and math.abs(other.y - spot.y) < 3 then
                        score += defensive and 10 or 6
                    end
                end
                if LocalNav.CrowdHeat and team then
                    score += LocalNav.CrowdHeat(team, spot.x, spot.z, PATROL_CROWD_RADIUS, botId) * PATROL_CROWD_WEIGHT
                end
                local cover, windowSpot = false, false
                local finalUsable = true
                if defensive then
                    local change
                    spot, change, cover, windowSpot = defenseScore(spot, flag.threat, indoors)
                    score += change
                    if windowSpot and (outsideArea(spot, team) or Water.IsDeep(spot) or BadGoals.Near(spot)
                        or (roofBadY and spot.y > roofBadY - ROOF_SKIP_DY)) then
                        finalUsable = false
                    elseif windowSpot and verifyReach and canCheckReach then
                        local wReach, wOnMesh = NavMesh:IsReachable(feet, spot)
                        if (wOnMesh == true and not wReach)
                            or (roofBadY ~= nil and not inside and not (wOnMesh == true and wReach == true)) then
                            finalUsable = false
                        end
                    end
                end
                if finalUsable then
                    score += math.random() * 0.5
                    if score < bestScore then
                        bestScore, bestSpot, bestCover, bestWindow, bestSlopeGoal = score, spot, cover, windowSpot, verifiedSlope
                        flag.offsetX, flag.offsetZ = offsetX, offsetZ
                    end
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
        if bestSpot ~= flag.goal then
            flag.disconnectedGoal = nil
            flag.approachProbe = false
            flag.outsideProbeFallback = nil
            flag.outsideProbeStartedAt = nil
            flag.outsideProbeSourceKey = nil
            flag.outsideProbeCrossGoal = nil
            flag.outsideProbeCrossUntil = 0.0
            flag.outsideProbeCrossTickAt = 0.0
            flag.outsideProbeStageEntry = nil
            flag.outsideProbeStageTarget = nil
            flag.outsideProbeStageSourceKey = nil
            flag.outsideProbeStageFallback = nil
            flag.outsideProbeStageUntil = 0.0
            flag.outsideProbeStageTickAt = 0.0
            flag.outsideProbeLinkKey = nil
            flag.outsideProbeLinkExitIdx = nil
            flag.outsideProbeLinkPath = nil
            flag.outsideProbeLinkEntry = nil
            flag.outsideProbeLinkExit = nil
            flag.outsideProbeLinkEntered = false
            flag.outsideProbeLinkCheckAt = 0.0
            flag.outsideProbeLinkCheckX = nil
            flag.outsideProbeLinkCheckZ = nil
            flag.outsideProbeSideCheckAt = 0.0
            flag.outsideProbeSideCheckX = nil
            flag.outsideProbeSideCheckZ = nil
        end
        flag.goal = bestSpot
        flag.slopePatrolGoal = bestSlopeGoal and bestSpot or nil
        flag.goalFor = p.key
        flag.goalAt = Clock.now
        notePatrolSpot(bestSpot)
    end
end

local function shouldRepickFlagGoal(flag, fc, sameFlag, team, p, staleRoofGoal, goalBad)
    if flag.goalFor ~= p.key then
        return true
    end
    if not flag.goal then
        if sameFlag and NavMesh:IsAvailable() then
            if hasNewInsideWitness(fc, flag, p.key) then
                return true
            end
            if (not flag.localNoFloor or mixedFloorReopened(fc, team, p, flag.localNoFloorVer))
                and not floorMissingForTeam(fc, team, p) then
                return true
            end
        end
        if Clock.now >= (flag.badGoalRepickAt or 0) then
            return true
        end
    end
    return (staleRoofGoal or goalBad) and Clock.now >= (flag.badGoalRepickAt or 0)
end

-- Finds a per-bot reachable legal floor below an active roof ban without overwriting shared floorCache.
local function findPersonalRoofFloor(fc, p, flag, feet, radius, team, roofBadY, botId)
    if not feet or not NavMesh or not NavMesh.IsReachable then
        return nil
    end
    if NavMesh.GetClosestReachable then
        local alt = NavMesh:GetClosestReachable(p.position, feet)
        local floorRefY = fc and (fc.demotedY or fc.lowerY) or nil
        local inRoofBand = alt ~= nil and alt.y <= roofBadY - ROOF_SKIP_DY
            and math.abs(alt.y - feet.y) <= FLOOR_SCAN_MAX_DROP
            and ((floorRefY ~= nil and alt.y >= floorRefY - APPROACH_CLOSEST.FLOOR_DY)
                or (floorRefY == nil and alt.y >= p.position.y - FLOOR_SCAN_MAX_DROP))
        local heightOk = alt ~= nil and (math.abs(alt.y - feet.y) <= APPROACH_CLOSEST.MAX_DY or inRoofBand)
        if alt and heightOk and flat(alt, p.position) <= radius
            and alt.y <= roofBadY - ROOF_SKIP_DY
            and not Water.IsDeep(alt) and not outsideArea(alt, team)
            and not BadGoals.Near(alt) then
            local ok, onMesh = NavMesh:IsReachable(feet, alt)
            if ok == true and onMesh == true then
                return alt
            end
        end
    end
    if fc and fc.insideSpots then
        local spot = recoverVerifiedWitness(fc, p, roofBadY, team, feet, botId, radius)
        if spot then
            return spot
        end
    end
    if fc and feet.y <= roofBadY - ROOF_SKIP_DY then
        local offsetSpot = vector.create(p.position.x + flag.offsetX * radius, p.position.y, p.position.z + flag.offsetZ * radius)
        local own = personalReachableSpot(fc, offsetSpot, roofBadY, team, feet, feet.y)
        if own and flat(own, p.position) <= radius then
            return own
        end
    end
    return nil
end

local function runPendingClosestApproach(p, flag, feet, radius, team, inside, inWater)
    if not flag.approach and flag.closestApproachPending == p.key and (not inside or inWater) then
        local curFc = p.key and floorCache[p.key] or nil
        local curRoofBad = curFc and flat(curFc, p.position) < 2.0 and activeRoofBadY(curFc, team) or nil
        local curDemoted = curRoofBad and curFc.demotedY or nil
        local cand, fromClosest, deferred = tryClosestApproach(p, flag, feet, radius, team, curRoofBad, curDemoted, curFc)
        if not deferred then
            flag.closestApproachPending = nil
        end
        if cand then
            flag.approach = cand
            flag.approachFromClosest = fromClosest == true
            flag.approachProbe = false
            if flag.timer <= 0 then
                flag.timer = flag.rescuing and RESCUE_TIME or (4 + math.random() * 2)
            end
            Stats.Add("flagApproaches")
        end
    elseif inside and not inWater then
        flag.closestApproachPending = nil
    end
end

-- Per-bot throttled recheck of a roof-banned upper floor after a failed disconnected lower-floor probe.
-- Keeps the shared team roof ban intact while letting a bot on an eligible upper deck recover personally.
local function recheckPersonalRoof(p, flag, feet, radius, team, effRoofBadY)
    if not feet or not effRoofBadY or not NavMesh or not NavMesh.IsReachable then
        return nil
    end
    local top = snapAt(p.position.x, effRoofBadY + 0.5, p.position.z, nil)
    if top and flat(top, p.position) <= radius and not outsideArea(top, team) then
        local ok, onMesh = NavMesh:IsReachable(feet, top)
        if ok == true and onMesh == true then
            return top
        end
    end
    local ox = p.position.x + flag.offsetX * radius
    local oz = p.position.z + flag.offsetZ * radius
    local offTop = snapAt(ox, effRoofBadY + 0.5, oz, nil)
    if offTop and flat(offTop, p.position) <= radius and not outsideArea(offTop, team) then
        local ok, onMesh = NavMesh:IsReachable(feet, offTop)
        if ok == true and onMesh == true then
            return offTop
        end
    end
    return nil
end

local function trySideRimAt(p, feet, radius, team, effRoofBadY, x, y, z)
    local near = snapAt(x, y, z, effRoofBadY)
    if near and flat(near, p.position) <= radius and not Water.IsDeep(near) and not outsideArea(near, team)
        and math.abs(near.y - feet.y) <= APPROACH_CLOSEST.MAX_DY then
        local ok, onMesh = NavMesh:IsReachable(feet, near)
        if ok == true and onMesh == true then
            return near
        end
    end
    return nil
end

-- Probing the same-side rim angles per personal recheck catches walkable outer-rim ramps when
-- GetClosestReachable is OOB, bad, or nil without expanding shared scans. Check the upper below-roof
-- band first so stacked lower tunnels cannot shadow an upper ramp, then fall back one tolerance band.
local function probePersonalSideRim(p, flag, feet, radius, team, effRoofBadY, botId)
    if not feet or not effRoofBadY or not NavMesh or not NavMesh.IsReachable then
        return nil
    end
    local d = flat(feet, p.position)
    if d <= radius then
        return nil
    end
    local count = #SIDE_RIM_ANGLES
    local startSlot = ((flag.sideRimTurn or (botId or 0)) % count) + 1
    local scale = radius * SIDE_RIM_FRAC / d
    local dx = (feet.x - p.position.x) * scale
    local dz = (feet.z - p.position.z) * scale
    local highY = effRoofBadY - ROOF_SKIP_DY
    for offset = 0, count - 1 do
        local slot = ((startSlot - 1 + offset) % count) + 1
        local angle = SIDE_RIM_ANGLES[slot]
        local cosA, sinA = math.cos(angle), math.sin(angle)
        local x = p.position.x + dx * cosA - dz * sinA
        local z = p.position.z + dx * sinA + dz * cosA
        local hit = trySideRimAt(p, feet, radius, team, effRoofBadY, x, highY, z)
            or trySideRimAt(p, feet, radius, team, effRoofBadY, x, highY - SNAP_HEIGHT_TOLERANCE, z)
        if hit then
            flag.sideRimTurn = slot
            return hit
        end
    end
    flag.sideRimTurn = startSlot
    return nil
end

local function makeOutsideProbeLinkKey(link, dir, fromPos, toPos)
    if link.id ~= nil then
        return tostring(link.id) .. ":" .. tostring(dir)
    end
    local lf = fromPos or link.from
    local lt = toPos or link.to
    local a = dir == 1 and lf or lt
    local b = dir == 1 and lt or lf
    return string.format("%.1f,%.1f,%.1f>%.1f,%.1f,%.1f", a.x, a.y, a.z, b.x, b.y, b.z)
end

local function getCachedNavLinks()
    if not NavMesh or NavMesh.GetLinks == nil then
        return nil, nil, nil
    end
    if navLinkCache.links == nil or (Clock.now - navLinkCache.at) >= OUTSIDE_PROBE.LINK_CACHE_TTL then
        local links = NavMesh:GetLinks()
        local list = type(links) == "table" and links or {}
        local entries = {}
        local grid = {}
        local invCell = 1.0 / OUTSIDE_PROBE.LINK_GRID_CELL
        for i = 1, #list do
            local link = list[i]
            local lf = link and link.from
            local lt = link and link.to
            if lf and lt then
                local bidi = link.bidirectional == true
                local entry = {
                    link = link,
                    from = lf,
                    to = lt,
                    fx = lf.x,
                    fy = lf.y,
                    fz = lf.z,
                    tx = lt.x,
                    ty = lt.y,
                    tz = lt.z,
                    bidi = bidi,
                    key1 = makeOutsideProbeLinkKey(link, 1, lf, lt),
                    key2 = bidi and makeOutsideProbeLinkKey(link, 2, lf, lt) or nil,
                }
                entries[i] = entry
                local fcx = math.floor(lf.x * invCell)
                local fcz = math.floor(lf.z * invCell)
                local row = grid[fcx]
                if not row then
                    row = {}
                    grid[fcx] = row
                end
                local cell = row[fcz]
                if not cell then
                    cell = {}
                    row[fcz] = cell
                end
                cell[#cell + 1] = entry
                if bidi then
                    local tcx = math.floor(lt.x * invCell)
                    local tcz = math.floor(lt.z * invCell)
                    if tcx ~= fcx or tcz ~= fcz then
                        local trow = grid[tcx]
                        if not trow then
                            trow = {}
                            grid[tcx] = trow
                        end
                        local tcell = trow[tcz]
                        if not tcell then
                            tcell = {}
                            trow[tcz] = tcell
                        end
                        tcell[#tcell + 1] = entry
                    end
                end
            else
                entries[i] = false
            end
        end
        navLinkCache.links = list
        navLinkCache.entries = entries
        navLinkCache.grid = grid
        navLinkCache.at = Clock.now
    end
    return navLinkCache.links, navLinkCache.entries, navLinkCache.grid
end

local function isValidOutsideProbeTarget(spot, p, feet, radius, team, roofBadY)
    if not spot or flat(spot, p.position) > radius or spot.y > roofBadY - ROOF_SKIP_DY
        or Water.IsDeep(spot) or outsideArea(spot, team) or BadGoals.Near(spot) then
        return false
    end
    local ok, onMesh = NavMesh:IsReachable(feet, spot)
    return onMesh == true and ok == false
end

local function isDryProbeSpot(spot)
    return not (Water.Near and Water.Near(spot))
end

local function tryLinkAhead(dest, entry, ux, uz, step, p, feet, radius, team, roofBadY)
    local ahead = snapAt(dest.x + ux * step, dest.y + 0.5, dest.z + uz * step, roofBadY)
    if not ahead then
        return nil
    end
    local advance = (ahead.x - dest.x) * ux + (ahead.z - dest.z) * uz
    if advance < OUTSIDE_PROBE.LINK_AHEAD_MIN_ADVANCE or flat(ahead, entry) < OUTSIDE_PROBE.LINK_STEP_SHORT then
        return nil
    end
    if isValidOutsideProbeTarget(ahead, p, feet, radius, team, roofBadY) then
        local okOut, onMeshOut = NavMesh:IsReachable(dest, ahead)
        if onMeshOut == true and okOut == true then
            return ahead
        end
    end
    return nil
end

local function hasActiveFailedLink(failedLinks)
    if not failedLinks then
        return false
    end
    local now = Clock.now
    for _, untilAt in pairs(failedLinks) do
        if now < untilAt then
            return true
        end
    end
    return false
end

local function isFailedOutsideProbeTarget(flag, spot, sourceKey)
    if not spot then
        return false
    end
    local tried = flag.outsideProbeTriedRound
    if sourceKey ~= nil and sourceKey ~= "witness" and tried ~= nil and tried[sourceKey] == true then
        return true
    end
    local list = flag.outsideProbeFailedTargets
    if not list then
        return false
    end
    local curRound = flag.outsideProbeRound or 1
    local tol = OUTSIDE_PROBE.FAILED_TARGET_TOL
    local tolSq = tol * tol
    for i = 1, #list do
        local rec = list[i]
        if rec.round == curRound and rec.sourceKey == sourceKey then
            local dx = rec.x - spot.x
            local dz = rec.z - spot.z
            if dx * dx + dz * dz < tolSq and math.abs(rec.y - spot.y) < tol then
                return true
            end
        end
    end
    return false
end

local function hasFailedTargetCoord(flag, spot)
    local list = flag.outsideProbeFailedTargets
    if not list or not spot then
        return false, false
    end
    local curRound = flag.outsideProbeRound or 1
    local failedLinks = flag.outsideProbeFailedLinks
    local now = Clock.now
    local tol = OUTSIDE_PROBE.FAILED_TARGET_TOL
    local tolSq = tol * tol
    local exactFailed = false
    local onBannedIsland = false
    for i = 1, #list do
        local rec = list[i]
        if rec.round == curRound then
            local dx = rec.x - spot.x
            local dz = rec.z - spot.z
            local nearCoord = (not exactFailed) and dx * dx + dz * dz < tolSq and math.abs(rec.y - spot.y) < tol
            local bannedIsland = (not onBannedIsland) and failedLinks ~= nil and rec.sourceKey ~= nil
                and failedLinks[rec.sourceKey] ~= nil and now < failedLinks[rec.sourceKey]
            if (nearCoord or bannedIsland) and rec.pos ~= nil and NavMesh and NavMesh.IsReachable then
                local ok, onMesh = NavMesh:IsReachable(rec.pos, spot)
                if nearCoord and not (onMesh == true and ok == false) then
                    exactFailed = true
                end
                if bannedIsland and onMesh == true and ok == true then
                    onBannedIsland = true
                end
            elseif nearCoord then
                exactFailed = true
            end
            if exactFailed and onBannedIsland then
                return true, true
            end
        end
    end
    return exactFailed, onBannedIsland
end

local function matchesOtherFailedTarget(flag, spot, sourceKey, dest)
    local list = flag.outsideProbeFailedTargets
    if not list or not spot then
        return false
    end
    local curRound = flag.outsideProbeRound or 1
    local tol = OUTSIDE_PROBE.FAILED_TARGET_TOL
    local tolSq = tol * tol
    for i = 1, #list do
        local rec = list[i]
        if rec.round == curRound and rec.sourceKey ~= sourceKey then
            if dest ~= nil and rec.pos ~= nil and NavMesh and NavMesh.IsReachable then
                local ok, onMesh = NavMesh:IsReachable(dest, rec.pos)
                if onMesh == true and ok == true then
                    return true
                end
            else
                local dx = rec.x - spot.x
                local dz = rec.z - spot.z
                if dx * dx + dz * dz < tolSq and math.abs(rec.y - spot.y) < tol then
                    return true
                end
            end
        end
    end
    return false
end

local function findWitnessProbeTarget(flag, fc, p, feet, radius, team, roofBadY, untriedOnly)
    local spots = fc and fc.insideSpots or nil
    if not spots or #spots == 0 then
        return nil, false, nil
    end
    local spotsVer = fc.insideSpotsVer or 0
    if flag.outsideProbeWitnessSpots ~= spots then
        flag.outsideProbeWitnessSpots = spots
        flag.outsideProbeWitnessVer = spotsVer
        flag.outsideProbeTriedWitnesses = nil
        flag.outsideProbeTriedWitnessCount = 0
    elseif flag.outsideProbeWitnessVer ~= spotsVer then
        flag.outsideProbeWitnessVer = spotsVer
        local triedW = flag.outsideProbeTriedWitnesses
        if triedW ~= nil then
            -- Prune evicted or removed entries in place so MAX_INSIDE_SPOTS cap cannot saturate on dead references.
            local liveCount = 0
            for entry in pairs(triedW) do
                local alive = false
                for i = 1, #spots do
                    if spots[i] == entry then
                        alive = true
                        break
                    end
                end
                if alive then
                    liveCount += 1
                else
                    triedW[entry] = nil
                end
            end
            if liveCount == 0 then
                flag.outsideProbeTriedWitnesses = nil
            end
            flag.outsideProbeTriedWitnessCount = liveCount
        end
    end
    local triedW = flag.outsideProbeTriedWitnesses
    local count = #spots
    local startIdx = ((flag.outsideProbeIdx or 0) % count) + 1
    local untriedWet, untriedWetIdx, untriedWetEntry = nil, nil, nil
    local bannedDry, bannedDryIdx, bannedDryEntry = nil, nil, nil
    local bannedWet, bannedWetIdx, bannedWetEntry = nil, nil, nil
    local triedDry, triedDryIdx, triedDryEntry, triedDryBanned = nil, nil, nil, true
    local triedWet, triedWetIdx, triedWetEntry, triedWetBanned = nil, nil, nil, true
    for offset = 0, count - 1 do
        local idx = ((startIdx - 1 + offset) % count) + 1
        local w = spots[idx]
        if w and w.pos and isValidOutsideProbeTarget(w.pos, p, feet, radius, team, roofBadY) then
            local exactFailed, onBannedIsland = hasFailedTargetCoord(flag, w.pos)
            local tried = (triedW ~= nil and triedW[w] == true) or exactFailed
            local dry = isDryProbeSpot(w.pos)
            if not tried then
                if not onBannedIsland then
                    if dry then
                        flag.outsideProbeIdx = idx
                        return w.pos, false, w
                    elseif not untriedWet then
                        untriedWet, untriedWetIdx, untriedWetEntry = w.pos, idx, w
                    end
                elseif dry then
                    if not bannedDry then
                        bannedDry, bannedDryIdx, bannedDryEntry = w.pos, idx, w
                    end
                elseif not bannedWet then
                    bannedWet, bannedWetIdx, bannedWetEntry = w.pos, idx, w
                end
            elseif not untriedOnly then
                if dry then
                    if not triedDry or (triedDryBanned and not onBannedIsland) then
                        triedDry, triedDryIdx, triedDryEntry, triedDryBanned = w.pos, idx, w, onBannedIsland
                    end
                elseif not triedWet or (triedWetBanned and not onBannedIsland) then
                    triedWet, triedWetIdx, triedWetEntry, triedWetBanned = w.pos, idx, w, onBannedIsland
                end
            end
        end
    end
    if untriedWet then
        flag.outsideProbeIdx = untriedWetIdx
        return untriedWet, false, untriedWetEntry
    end
    if bannedDry then
        flag.outsideProbeIdx = bannedDryIdx
        return bannedDry, false, bannedDryEntry
    end
    if bannedWet then
        flag.outsideProbeIdx = bannedWetIdx
        return bannedWet, false, bannedWetEntry
    end
    if triedDry and (not triedDryBanned or not triedWet or triedWetBanned) then
        flag.outsideProbeIdx = triedDryIdx
        return triedDry, true, triedDryEntry
    end
    if triedWet then
        flag.outsideProbeIdx = triedWetIdx
        return triedWet, true, triedWetEntry
    end
    if triedDry then
        flag.outsideProbeIdx = triedDryIdx
        return triedDry, true, triedDryEntry
    end
    return nil, false, nil
end

local function clearOutsideProbeScan(flag, resetCursor, backupOnly)
    flag.outsideProbeBackupKey = nil
    flag.outsideProbeBackupSpotsVer = -1
    flag.outsideProbeBackupBadVer = -1
    flag.outsideProbeBackupStageMode = false
    flag.outsideProbeBackupStage = 0
    flag.outsideProbeBackupSubIdx = 1
    flag.outsideProbeBackupSpot = nil
    flag.outsideProbeBackupEval = nil
    flag.outsideProbeBackupTier = OUTSIDE_PROBE.TIER_NONE
    flag.outsideProbeBackupSrc = OUTSIDE_PROBE.SRC_DEST
    flag.outsideProbeBackupWin = false
    flag.outsideProbeBackupSame = true
    flag.outsideProbeBackupAdv = -math.huge
    flag.outsideProbeBackupDir = nil
    flag.outsideProbeBackupShared = false
    if backupOnly then
        return
    end
    if resetCursor then
        flag.outsideProbeLinkCursor = 0
    end
    flag.outsideProbeScanDone = 0
    flag.outsideProbeScanTotal = 0
    flag.outsideProbeScanBadVer = -1
    flag.outsideProbeScanSkippedLinks = nil
    flag.outsideProbeBestTarget = nil
    flag.outsideProbeBestEval = nil
    flag.outsideProbeBestTier = OUTSIDE_PROBE.TIER_NONE
    flag.outsideProbeBestEntry = nil
    flag.outsideProbeBestIdx = nil
    flag.outsideProbeBestSourceKey = nil
    flag.outsideProbeBestNeedStage = false
    flag.outsideProbeBestContested = false
end

local function matchLinkSegmentInGrid(grid, a, b, tol, dyTol, invCell, bestKey, bestErr, bestEntry, bestExit)
    local tolSq = tol * tol
    local minCx = math.floor((a.x - tol) * invCell)
    local maxCx = math.floor((a.x + tol) * invCell)
    local minCz = math.floor((a.z - tol) * invCell)
    local maxCz = math.floor((a.z + tol) * invCell)
    for cx = minCx, maxCx do
        local row = grid[cx]
        if row then
            for cz = minCz, maxCz do
                local cell = row[cz]
                if cell then
                    for j = 1, #cell do
                        local entry = cell[j]
                        local dirs = entry.bidi and 2 or 1
                        for dir = 1, dirs do
                            local ex = dir == 1 and entry.fx or entry.tx
                            local ey = dir == 1 and entry.fy or entry.ty
                            local ez = dir == 1 and entry.fz or entry.tz
                            local dax = a.x - ex
                            local daz = a.z - ez
                            local daSq = dax * dax + daz * daz
                            if daSq <= tolSq and math.abs(a.y - ey) <= dyTol then
                                local dx = dir == 1 and entry.tx or entry.fx
                                local dy = dir == 1 and entry.ty or entry.fy
                                local dz = dir == 1 and entry.tz or entry.fz
                                local dbx = b.x - dx
                                local dbz = b.z - dz
                                local dbSq = dbx * dbx + dbz * dbz
                                if dbSq <= tolSq and math.abs(b.y - dy) <= dyTol then
                                    local err = math.sqrt(daSq) + math.sqrt(dbSq)
                                    if err < bestErr then
                                        bestErr = err
                                        bestKey = dir == 1 and entry.key1 or entry.key2
                                        bestEntry = dir == 1 and entry.from or entry.to
                                        bestExit = dir == 1 and entry.to or entry.from
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return bestKey, bestErr, bestEntry, bestExit
end

local function identifyPathLink(navPath, startPos, feet, fromIdx)
    local links, _, grid = getCachedNavLinks()
    if not navPath or #navPath == 0 or not links or #links == 0 or not grid then
        return nil, nil, nil, nil
    end
    local startIdx = (fromIdx ~= nil and fromIdx > 1) and fromIdx or 1
    if startIdx > #navPath then
        return nil, nil, nil, nil
    end
    local tol = OUTSIDE_PROBE.LINK_WP_TOL
    local dyTol = OUTSIDE_PROBE.LINK_WP_DY
    local invCell = 1.0 / OUTSIDE_PROBE.LINK_GRID_CELL
    for bIdx = startIdx, #navPath do
        local b = navPath[bIdx]
        if b then
            local bestKey, bestErr, bestEntry, bestExit = nil, math.huge, nil, nil
            local a1 = bIdx == 1 and startPos or navPath[bIdx - 1]
            if a1 then
                bestKey, bestErr, bestEntry, bestExit = matchLinkSegmentInGrid(
                    grid, a1, b, tol, dyTol, invCell, bestKey, bestErr, bestEntry, bestExit)
            end
            if bestKey ~= nil and (not feet or not hasCrossedTrackedLink(feet, bestEntry, bestExit)) then
                return bestKey, bIdx, bestEntry, bestExit
            end
        end
    end
    return nil, nil, nil, nil
end

local function syncTrackedOutsideLink(flag, nav, feet, isReady)
    if not nav then
        return
    end
    if isReady then
        local prevKey = flag.outsideProbeLinkKey
        local prevEntered = flag.outsideProbeLinkEntered == true
        local prevEntry = flag.outsideProbeLinkEntry
        local prevExit = flag.outsideProbeLinkExit
        local linkKey, exitIdx, entryPos, exitPos = identifyPathLink(nav.path, nav.requestFrom or feet, feet, 1)
        if prevKey ~= nil and linkKey ~= prevKey and prevExit ~= nil
            and hasCrossedTrackedLink(feet, prevEntry, prevExit) then
            flag.outsideProbeCrossSourceKey = nil
            flag.outsideProbeCrossWitness = nil
        end
        flag.outsideProbeLinkKey = linkKey
        flag.outsideProbeLinkExitIdx = exitIdx
        flag.outsideProbeLinkPath = linkKey ~= nil and nav.path or nil
        flag.outsideProbeLinkEntry = entryPos
        flag.outsideProbeLinkExit = exitPos
        flag.outsideProbeLinkEntered = linkKey ~= nil
            and ((linkKey == prevKey and prevEntered) or nearLinkEntry(feet, entryPos))
        flag.outsideProbeLinkCheckAt = 0.0
        flag.outsideProbeLinkCheckX = nil
        flag.outsideProbeLinkCheckZ = nil
        return
    end
    if flag.outsideProbeLinkKey ~= nil and not flag.outsideProbeLinkEntered
        and nearLinkEntry(feet, flag.outsideProbeLinkEntry) then
        flag.outsideProbeLinkEntered = true
    end
    if flag.outsideProbeLinkExitIdx ~= nil and nav.path == flag.outsideProbeLinkPath
        and (nav.index or 1) > flag.outsideProbeLinkExitIdx then
        local checkX, checkZ = flag.outsideProbeLinkCheckX, flag.outsideProbeLinkCheckZ
        local movedSq = (feet ~= nil and checkX ~= nil and checkZ ~= nil)
            and ((feet.x - checkX) ^ 2 + (feet.z - checkZ) ^ 2) or math.huge
        local moveThresh = OUTSIDE_PROBE.SIDE_CHECK_MOVE
        if checkX ~= nil and Clock.now < (flag.outsideProbeLinkCheckAt or 0)
            and movedSq < moveThresh * moveThresh then
            return
        end
        flag.outsideProbeLinkCheckAt = Clock.now + OUTSIDE_PROBE.SIDE_CHECK_INTERVAL
        flag.outsideProbeLinkCheckX = feet and feet.x or nil
        flag.outsideProbeLinkCheckZ = feet and feet.z or nil
        if hasCrossedTrackedLink(feet, flag.outsideProbeLinkEntry, flag.outsideProbeLinkExit) then
            flag.outsideProbeCrossSourceKey = nil
            flag.outsideProbeCrossWitness = nil
            local nextKey, nextExit, nextEntry, nextExitPos = identifyPathLink(
                nav.path, feet, feet, flag.outsideProbeLinkExitIdx + 1)
            flag.outsideProbeLinkKey = nextKey
            flag.outsideProbeLinkExitIdx = nextExit
            flag.outsideProbeLinkPath = nextKey ~= nil and nav.path or nil
            flag.outsideProbeLinkEntry = nextEntry
            flag.outsideProbeLinkExit = nextExitPos
            flag.outsideProbeLinkEntered = nextKey ~= nil and nearLinkEntry(feet, nextEntry)
            flag.outsideProbeLinkCheckAt = 0.0
            flag.outsideProbeLinkCheckX = nil
            flag.outsideProbeLinkCheckZ = nil
        end
    end
end

-- Mirrors Water.DryGoal's water-adjacent pull toward `startPos` without mutating per-bot caches or stats,
-- so backup link cost advantage is evaluated on the point Navigator will actually request.
-- Memoizes the pullback result by quantized (spot, startPos) in outsideProbeBudget while always verifying
-- each link exit's own IsReachable, and pauses cleanly when the per-tick shared preview snap budget is reached.
-- Returns (evalSpot, sameSide, paused).
local function previewDryProbeSpot(spot, startPos, dest)
    if not spot or not startPos then
        return spot, false, false
    end
    local dx, dz = startPos.x - spot.x, startPos.z - spot.z
    local length = math.sqrt(dx * dx + dz * dz)
    if length < 1.0 then
        return spot, false, false
    end
    local cache = outsideProbeBudget.previewCache
    if not cache then
        cache = {}
        outsideProbeBudget.previewCache = cache
        outsideProbeBudget.previewCount = 0
    end
    local prevCache = outsideProbeBudget.previewCachePrev
    local key = string.format("%d,%d,%d>%d,%d",
        math.floor(spot.x * 4.0 + 0.5),
        math.floor(spot.y * 4.0 + 0.5),
        math.floor(spot.z * 4.0 + 0.5),
        math.floor(startPos.x * 4.0 + 0.5),
        math.floor(startPos.z * 4.0 + 0.5))
    local entry = cache[key]
    local fromPrev = false
    if entry == nil and prevCache ~= nil then
        entry = prevCache[key]
        if entry ~= nil then
            fromPrev = true
        end
    end
    local moved = nil
    local needRecompute = entry == nil
    if entry ~= nil then
        local expired = Clock.now < entry.at
            or (Clock.now - entry.at) >= OUTSIDE_PROBE.PREVIEW_CACHE_TTL
        if expired then
            needRecompute = true
        elseif entry.badVer ~= BadGoals.version then
            if entry.blockedByBad then
                needRecompute = true
            elseif entry.moved ~= false and BadGoals.Near(entry.moved) then
                needRecompute = true
            else
                entry.badVer = BadGoals.version
            end
        end
    end
    if not needRecompute then
        moved = entry.moved or nil
    else
        if outsideProbeBudget.previewTickAt ~= Clock.now then
            outsideProbeBudget.previewTickAt = Clock.now
            outsideProbeBudget.previewSnaps = 0
        end
        local maxStep = math.floor(math.min(OUTSIDE_PROBE.DRY_PREVIEW_STEPS, length))
        if outsideProbeBudget.previewSnaps > 0
            and (outsideProbeBudget.previewSnaps + maxStep) > OUTSIDE_PROBE.PREVIEW_SNAP_BUDGET then
            return nil, false, true
        end
        local ux, uz = dx / length, dz / length
        local blockedByBad = false
        for step = 1, maxStep do
            outsideProbeBudget.previewSnaps += 1
            local qx = spot.x + ux * step
            local qz = spot.z + uz * step
            local onMesh = NavMesh:Snap(vector.create(qx, spot.y + 0.5, qz))
            if onMesh and math.abs(onMesh.y - spot.y) <= SNAP_HEIGHT_TOLERANCE
                and math.sqrt((onMesh.x - qx) ^ 2 + (onMesh.z - qz) ^ 2) <= OUTSIDE_PROBE.DRY_PREVIEW_SNAP_FLAT
                and not Water.IsDeep(onMesh) and isDryProbeSpot(onMesh) then
                if not BadGoals.Near(onMesh) then
                    moved = onMesh
                    break
                end
                blockedByBad = true
            end
        end
        if entry ~= nil and not fromPrev then
            entry.moved = moved or false
            entry.blockedByBad = blockedByBad
            entry.badVer = BadGoals.version
            entry.at = Clock.now
        else
            if outsideProbeBudget.previewCount >= OUTSIDE_PROBE.PREVIEW_CACHE_MAX then
                outsideProbeBudget.previewCachePrev = cache
                cache = {}
                outsideProbeBudget.previewCache = cache
                outsideProbeBudget.previewCount = 0
            end
            if entry ~= nil then
                if prevCache ~= nil and prevCache ~= cache then
                    prevCache[key] = nil
                end
                entry.moved = moved or false
                entry.blockedByBad = blockedByBad
                entry.badVer = BadGoals.version
                entry.at = Clock.now
                cache[key] = entry
            else
                cache[key] = {
                    moved = moved or false,
                    blockedByBad = blockedByBad,
                    badVer = BadGoals.version,
                    at = Clock.now,
                }
            end
            outsideProbeBudget.previewCount += 1
        end
    end
    if not moved then
        return spot, false, false
    end
    if dest ~= nil and NavMesh and NavMesh.IsReachable then
        local ok, onMesh = NavMesh:IsReachable(dest, moved)
        if onMesh == true and ok == false then
            return moved, true, false
        end
    end
    return moved, false, false
end

-- Computes the worst-case planar route-cost advantage (minCompetingFailedCost - thisLinkCost) for `spot`
-- via backup link (`entry` -> `dest`), accounting for staging arrival slack when `willStage` is true.
-- Returns nil when no competing failed or tried link exists.
local function backupCostAdvantage(flag, linkEntries, linkKey, entry, dest, spot, feet, willStage)
    if not flag or not linkEntries or not spot then
        return nil
    end
    local failedLinks = flag.outsideProbeFailedLinks
    local tried = flag.outsideProbeTriedRound
    if not failedLinks and not tried then
        return nil
    end
    local now = Clock.now
    local bLead = willStage and OUTSIDE_PROBE.STAGE_ARRIVE or flat(feet, entry)
    local bCost = bLead + flat(entry, dest) + flat(dest, spot)
    local startPos = willStage and entry or feet
    local stageSlack = willStage and OUTSIDE_PROBE.STAGE_ARRIVE or 0.0
    local minAdv = math.huge
    for i = 1, #linkEntries do
        local cached = linkEntries[i]
        if cached then
            local dirs = cached.bidi and 2 or 1
            for dir = 1, dirs do
                local otherKey = dir == 1 and cached.key1 or cached.key2
                if otherKey ~= nil and otherKey ~= linkKey then
                    local failUntil = failedLinks and failedLinks[otherKey] or nil
                    local isFailedOther = (failUntil ~= nil and now < failUntil)
                        or (tried ~= nil and tried[otherKey] == true)
                    if isFailedOther then
                        local oEntry = dir == 1 and cached.from or cached.to
                        local oDest = dir == 1 and cached.to or cached.from
                        local lead = math.max(0.0, flat(startPos, oEntry) - stageSlack)
                        local aCost = lead + flat(oEntry, oDest) + flat(oDest, spot)
                        local adv = aCost - bCost
                        if adv < minAdv then
                            minAdv = adv
                        end
                    end
                end
            end
        end
    end
    if minAdv == math.huge then
        return nil
    end
    return minAdv
end

local function isBetterBackupCandidate(tier, src, winning, sameSide, adv, bestSpot, bestTier, bestSrc, bestWinning, bestSameSide, bestAdv)
    if bestSpot == nil then
        return true
    end
    if winning ~= bestWinning then
        return winning
    end
    if winning then
        if tier ~= bestTier then
            return tier < bestTier
        end
        if src ~= bestSrc then
            return src < bestSrc
        end
        return adv > bestAdv
    end
    if sameSide ~= bestSameSide then
        return not sameSide
    end
    if adv ~= bestAdv then
        return adv > bestAdv
    end
    if tier ~= bestTier then
        return tier < bestTier
    end
    return src < bestSrc
end

local function scoreBackupCandidate(cand, clear, src, flag, linkEntries, linkKey, entry, dest, feet, willStage, maxWantedTier, bestSpot, bestTier, bestSrc, bestWinning)
    local dry = isDryProbeSpot(cand)
    local tier
    if dry then
        tier = clear and OUTSIDE_PROBE.TIER_DRY_CLEAR or OUTSIDE_PROBE.TIER_DRY_SEAM
    else
        tier = clear and OUTSIDE_PROBE.TIER_WET_CLEAR or OUTSIDE_PROBE.TIER_WET_SEAM
    end
    if (maxWantedTier ~= nil and tier > maxWantedTier)
        or (bestSpot ~= nil and bestWinning and (tier > bestTier or (tier == bestTier and src > bestSrc))) then
        return nil, false, false, -math.huge, false, nil
    end
    local evalSpot = cand
    local sameSide = false
    if not dry then
        local startPos = willStage and entry or feet
        local paused
        evalSpot, sameSide, paused = previewDryProbeSpot(cand, startPos, dest)
        if paused then
            return nil, false, false, -math.huge, true, nil
        end
    end
    local adv = backupCostAdvantage(flag, linkEntries, linkKey, entry, dest, evalSpot, feet, willStage)
    local winning
    if adv == nil then
        adv = -flat(dest, evalSpot)
        winning = not sameSide
    else
        winning = (not sameSide) and adv > 0.0
    end
    return tier, winning, sameSide, adv, false, evalSpot
end

local function findBackupLinkTarget(dest, entry, fc, p, feet, radius, team, roofBadY, flag, linkEntries, linkKey, willStage, maxWantedTier)
    local spots = fc and fc.insideSpots or nil
    local spotsVer = fc and (fc.insideSpotsVer or 0) or 0
    local stage = 1
    local subIdx = 1
    local bestSpot = nil
    local bestEval = nil
    local bestTier = OUTSIDE_PROBE.TIER_NONE
    local bestSrc = OUTSIDE_PROBE.SRC_DEST
    local bestWinning = false
    local bestSameSide = true
    local bestAdv = -math.huge
    local pausedStage = nil
    local pausedSubIdx = nil
    if flag.outsideProbeBackupKey ~= nil and flag.outsideProbeBackupKey == linkKey
        and flag.outsideProbeBackupSpotsVer == spotsVer
        and flag.outsideProbeBackupStageMode == (willStage == true) then
        local savedBad = false
        if flag.outsideProbeBackupBadVer ~= BadGoals.version then
            local savedSpot = flag.outsideProbeBackupSpot
            local savedEval = flag.outsideProbeBackupEval
            if savedSpot ~= nil and (BadGoals.Near(savedSpot)
                or (savedEval ~= nil and savedEval ~= savedSpot and BadGoals.Near(savedEval))) then
                savedBad = true
            else
                flag.outsideProbeBackupBadVer = BadGoals.version
            end
        end
        if not savedBad then
            stage = flag.outsideProbeBackupStage or 1
            subIdx = flag.outsideProbeBackupSubIdx or 1
            bestSpot = flag.outsideProbeBackupSpot
            bestEval = flag.outsideProbeBackupEval
            bestTier = flag.outsideProbeBackupTier or OUTSIDE_PROBE.TIER_NONE
            bestSrc = flag.outsideProbeBackupSrc or OUTSIDE_PROBE.SRC_DEST
            bestWinning = flag.outsideProbeBackupWin == true
            bestSameSide = flag.outsideProbeBackupSame ~= false
            bestAdv = flag.outsideProbeBackupAdv or -math.huge
        end
    end
    if stage == 1 then
        if spots and #spots > 0 then
            for i = subIdx, #spots do
                local w = spots[i]
                if w and w.pos and isValidOutsideProbeTarget(w.pos, p, feet, radius, team, roofBadY) then
                    local okOut, onMeshOut = NavMesh:IsReachable(dest, w.pos)
                    if onMeshOut == true and okOut == true then
                        local clear = flat(w.pos, entry) >= OUTSIDE_PROBE.WITNESS_CLEAR_DIST
                        local tier, winning, sameSide, adv, paused, evalSpot = scoreBackupCandidate(
                            w.pos, clear, OUTSIDE_PROBE.SRC_WITNESS, flag, linkEntries, linkKey, entry, dest, feet, willStage,
                            maxWantedTier, bestSpot, bestTier, bestSrc, bestWinning)
                        if paused then
                            pausedStage, pausedSubIdx = 1, i
                            break
                        end
                        if tier ~= nil and isBetterBackupCandidate(tier, OUTSIDE_PROBE.SRC_WITNESS, winning, sameSide, adv,
                            bestSpot, bestTier, bestSrc, bestWinning, bestSameSide, bestAdv) then
                            bestSpot, bestEval, bestTier, bestSrc = w.pos, evalSpot, tier, OUTSIDE_PROBE.SRC_WITNESS
                            bestWinning, bestSameSide, bestAdv = winning, sameSide, adv
                        end
                    end
                end
            end
        end
        if not pausedStage then
            stage = 2
            subIdx = 1
        end
    end
    if not pausedStage and bestSpot ~= nil and bestWinning and bestTier == OUTSIDE_PROBE.TIER_DRY_CLEAR
        and bestSrc < OUTSIDE_PROBE.SRC_AHEAD then
        stage = 5
    end
    if not pausedStage and stage == 2 then
        local dx, dz = dest.x - entry.x, dest.z - entry.z
        local dl = math.sqrt(dx * dx + dz * dz)
        if dl > 1e-3 then
            local ux, uz = dx / dl, dz / dl
            local step = math.min(OUTSIDE_PROBE.LINK_STEP_MAX, math.max(OUTSIDE_PROBE.LINK_STEP_MIN, radius * 0.25))
            for sIdx = subIdx, 4 do
                local aheadStep = nil
                if sIdx == 1 then
                    aheadStep = step
                elseif sIdx == 2 and math.abs(step - OUTSIDE_PROBE.LINK_STEP_MID) > 1e-3 then
                    aheadStep = OUTSIDE_PROBE.LINK_STEP_MID
                elseif sIdx == 3 and math.abs(step - OUTSIDE_PROBE.LINK_STEP_SHORT) > 1e-3 then
                    aheadStep = OUTSIDE_PROBE.LINK_STEP_SHORT
                elseif sIdx == 4 and OUTSIDE_PROBE.LINK_STEP_LONG <= radius
                    and math.abs(step - OUTSIDE_PROBE.LINK_STEP_LONG) > 1e-3 then
                    aheadStep = OUTSIDE_PROBE.LINK_STEP_LONG
                end
                if aheadStep ~= nil then
                    local ahead = tryLinkAhead(dest, entry, ux, uz, aheadStep, p, feet, radius, team, roofBadY)
                    if ahead then
                        local tier, winning, sameSide, adv, paused, evalSpot = scoreBackupCandidate(
                            ahead, true, OUTSIDE_PROBE.SRC_AHEAD, flag, linkEntries, linkKey, entry, dest, feet, willStage,
                            maxWantedTier, bestSpot, bestTier, bestSrc, bestWinning)
                        if paused then
                            pausedStage, pausedSubIdx = 2, sIdx
                            break
                        end
                        if tier ~= nil and isBetterBackupCandidate(tier, OUTSIDE_PROBE.SRC_AHEAD, winning, sameSide, adv,
                            bestSpot, bestTier, bestSrc, bestWinning, bestSameSide, bestAdv) then
                            bestSpot, bestEval, bestTier, bestSrc = ahead, evalSpot, tier, OUTSIDE_PROBE.SRC_AHEAD
                            bestWinning, bestSameSide, bestAdv = winning, sameSide, adv
                        end
                    end
                end
            end
        end
        if not pausedStage then
            stage = 3
            subIdx = 1
        end
    end
    if not pausedStage and bestSpot ~= nil and bestWinning and bestTier == OUTSIDE_PROBE.TIER_DRY_CLEAR
        and bestSrc < OUTSIDE_PROBE.SRC_CENTER then
        stage = 5
    end
    if not pausedStage and stage == 3 then
        local centerCand = snapAt(p.position.x, dest.y + 0.5, p.position.z, roofBadY)
        if centerCand and isValidOutsideProbeTarget(centerCand, p, feet, radius, team, roofBadY) then
            local okOut, onMeshOut = NavMesh:IsReachable(dest, centerCand)
            if onMeshOut == true and okOut == true then
                local centerClear = flat(centerCand, entry) >= OUTSIDE_PROBE.WITNESS_CLEAR_DIST
                local tier, winning, sameSide, adv, paused, evalSpot = scoreBackupCandidate(
                    centerCand, centerClear, OUTSIDE_PROBE.SRC_CENTER, flag, linkEntries, linkKey, entry, dest, feet, willStage,
                    maxWantedTier, bestSpot, bestTier, bestSrc, bestWinning)
                if paused then
                    pausedStage, pausedSubIdx = 3, 1
                elseif tier ~= nil and isBetterBackupCandidate(tier, OUTSIDE_PROBE.SRC_CENTER, winning, sameSide, adv,
                    bestSpot, bestTier, bestSrc, bestWinning, bestSameSide, bestAdv) then
                    bestSpot, bestEval, bestTier, bestSrc = centerCand, evalSpot, tier, OUTSIDE_PROBE.SRC_CENTER
                    bestWinning, bestSameSide, bestAdv = winning, sameSide, adv
                end
            end
        end
        if not pausedStage then
            stage = 4
            subIdx = 1
        end
    end
    if not pausedStage and bestSpot ~= nil and bestWinning and bestTier == OUTSIDE_PROBE.TIER_DRY_CLEAR
        and bestSrc < OUTSIDE_PROBE.SRC_DEST then
        stage = 5
    end
    if not pausedStage and stage == 4 then
        if isValidOutsideProbeTarget(dest, p, feet, radius, team, roofBadY) then
            local destClear = flat(dest, entry) >= OUTSIDE_PROBE.WITNESS_CLEAR_DIST
            local tier, winning, sameSide, adv, paused, evalSpot = scoreBackupCandidate(
                dest, destClear, OUTSIDE_PROBE.SRC_DEST, flag, linkEntries, linkKey, entry, dest, feet, willStage,
                maxWantedTier, bestSpot, bestTier, bestSrc, bestWinning)
            if paused then
                pausedStage, pausedSubIdx = 4, 1
            elseif tier ~= nil and isBetterBackupCandidate(tier, OUTSIDE_PROBE.SRC_DEST, winning, sameSide, adv,
                bestSpot, bestTier, bestSrc, bestWinning, bestSameSide, bestAdv) then
                bestSpot, bestEval, bestTier, bestSrc = dest, evalSpot, tier, OUTSIDE_PROBE.SRC_DEST
                bestWinning, bestSameSide, bestAdv = winning, sameSide, adv
            end
        end
    end
    if pausedStage ~= nil then
        flag.outsideProbeBackupKey = linkKey
        flag.outsideProbeBackupSpotsVer = spotsVer
        flag.outsideProbeBackupBadVer = BadGoals.version
        flag.outsideProbeBackupStageMode = willStage == true
        flag.outsideProbeBackupStage = pausedStage
        flag.outsideProbeBackupSubIdx = pausedSubIdx
        flag.outsideProbeBackupSpot = bestSpot
        flag.outsideProbeBackupEval = bestEval
        flag.outsideProbeBackupTier = bestTier
        flag.outsideProbeBackupSrc = bestSrc
        flag.outsideProbeBackupWin = bestWinning == true
        flag.outsideProbeBackupSame = bestSameSide == true
        flag.outsideProbeBackupAdv = bestAdv
        return nil, OUTSIDE_PROBE.TIER_NONE, true, true, nil
    end
    clearOutsideProbeScan(flag, false, true)
    if bestSpot ~= nil then
        return bestSpot, bestTier, not bestWinning, false, bestEval
    end
    return nil, OUTSIDE_PROBE.TIER_NONE, true, false, nil
end

local function findLinkSideTarget(dest, entry, fc, p, feet, radius, team, roofBadY, preferLocalExit, flag, linkEntries, linkKey, willStage, maxWantedTier)
    if preferLocalExit then
        return findBackupLinkTarget(dest, entry, fc, p, feet, radius, team, roofBadY, flag, linkEntries, linkKey, willStage, maxWantedTier)
    end
    local spots = fc and fc.insideSpots or nil
    local bestDryClear, bestDryClearDist = nil, math.huge
    local bestDrySeam, bestDrySeamDist = nil, math.huge
    local bestWetClear, bestWetClearDist = nil, math.huge
    local bestWetSeam, bestWetSeamDist = nil, math.huge
    if spots and #spots > 0 then
        for i = 1, #spots do
            local w = spots[i]
            if w and w.pos then
                local d = flat(dest, w.pos)
                local clear = flat(w.pos, entry) >= OUTSIDE_PROBE.WITNESS_CLEAR_DIST
                local canImprove = (bestDryClear == nil) or (clear and d < bestDryClearDist)
                if canImprove and isValidOutsideProbeTarget(w.pos, p, feet, radius, team, roofBadY) then
                    local okOut, onMeshOut = NavMesh:IsReachable(dest, w.pos)
                    if onMeshOut == true and okOut == true then
                        if isDryProbeSpot(w.pos) then
                            if clear then
                                if d < bestDryClearDist then
                                    bestDryClearDist, bestDryClear = d, w.pos
                                end
                            elseif d < bestDrySeamDist then
                                bestDrySeamDist, bestDrySeam = d, w.pos
                            end
                        elseif clear then
                            if d < bestWetClearDist then
                                bestWetClearDist, bestWetClear = d, w.pos
                            end
                        elseif d < bestWetSeamDist then
                            bestWetSeamDist, bestWetSeam = d, w.pos
                        end
                    end
                end
            end
        end
        if bestDryClear then
            return bestDryClear, OUTSIDE_PROBE.TIER_DRY_CLEAR, false, false
        end
    end
    local wetAhead = nil
    local dx, dz = dest.x - entry.x, dest.z - entry.z
    local dl = math.sqrt(dx * dx + dz * dz)
    if dl > 1e-3 then
        local ux, uz = dx / dl, dz / dl
        local step = math.min(OUTSIDE_PROBE.LINK_STEP_MAX, math.max(OUTSIDE_PROBE.LINK_STEP_MIN, radius * 0.25))
        local ahead = tryLinkAhead(dest, entry, ux, uz, step, p, feet, radius, team, roofBadY)
        if ahead then
            if isDryProbeSpot(ahead) then
                return ahead, OUTSIDE_PROBE.TIER_DRY_CLEAR, false, false
            end
            wetAhead = ahead
        end
        if step > OUTSIDE_PROBE.LINK_STEP_MID + 1e-3 then
            local midAhead = tryLinkAhead(dest, entry, ux, uz, OUTSIDE_PROBE.LINK_STEP_MID, p, feet, radius, team, roofBadY)
            if midAhead then
                if isDryProbeSpot(midAhead) then
                    return midAhead, OUTSIDE_PROBE.TIER_DRY_CLEAR, false, false
                end
                wetAhead = wetAhead or midAhead
            end
        end
        if step > OUTSIDE_PROBE.LINK_STEP_SHORT + 1e-3 then
            local shortAhead = tryLinkAhead(dest, entry, ux, uz, OUTSIDE_PROBE.LINK_STEP_SHORT, p, feet, radius, team, roofBadY)
            if shortAhead then
                if isDryProbeSpot(shortAhead) then
                    return shortAhead, OUTSIDE_PROBE.TIER_DRY_CLEAR, false, false
                end
                wetAhead = wetAhead or shortAhead
            end
        end
    end
    local validDest = isValidOutsideProbeTarget(dest, p, feet, radius, team, roofBadY)
    local destDry = validDest and isDryProbeSpot(dest)
    local destClear = validDest and flat(dest, entry) >= OUTSIDE_PROBE.WITNESS_CLEAR_DIST
    local centerCand = snapAt(p.position.x, dest.y + 0.5, p.position.z, roofBadY)
    local validCenter = nil
    if centerCand and isValidOutsideProbeTarget(centerCand, p, feet, radius, team, roofBadY) then
        local okOut, onMeshOut = NavMesh:IsReachable(dest, centerCand)
        if onMeshOut == true and okOut == true then
            validCenter = centerCand
        end
    end
    local centerDry = validCenter ~= nil and isDryProbeSpot(validCenter)
    local centerClear = validCenter ~= nil and flat(validCenter, entry) >= OUTSIDE_PROBE.WITNESS_CLEAR_DIST
    if centerDry and centerClear then
        return validCenter, OUTSIDE_PROBE.TIER_DRY_CLEAR, false, false
    end
    if destDry and destClear then
        return dest, OUTSIDE_PROBE.TIER_DRY_CLEAR, false, false
    end
    if maxWantedTier ~= nil and maxWantedTier < OUTSIDE_PROBE.TIER_DRY_SEAM then
        return nil, OUTSIDE_PROBE.TIER_NONE, false, false
    end
    if bestDrySeam then
        return bestDrySeam, OUTSIDE_PROBE.TIER_DRY_SEAM, false, false
    end
    if centerDry then
        return validCenter, OUTSIDE_PROBE.TIER_DRY_SEAM, false, false
    end
    if destDry then
        return dest, OUTSIDE_PROBE.TIER_DRY_SEAM, false, false
    end
    if maxWantedTier ~= nil and maxWantedTier < OUTSIDE_PROBE.TIER_WET_CLEAR then
        return nil, OUTSIDE_PROBE.TIER_NONE, false, false
    end
    if bestWetClear then
        return bestWetClear, OUTSIDE_PROBE.TIER_WET_CLEAR, false, false
    end
    if wetAhead then
        return wetAhead, OUTSIDE_PROBE.TIER_WET_CLEAR, false, false
    end
    if validCenter and centerClear then
        return validCenter, OUTSIDE_PROBE.TIER_WET_CLEAR, false, false
    end
    if destClear then
        return dest, OUTSIDE_PROBE.TIER_WET_CLEAR, false, false
    end
    if maxWantedTier ~= nil and maxWantedTier < OUTSIDE_PROBE.TIER_WET_SEAM then
        return nil, OUTSIDE_PROBE.TIER_NONE, false, false
    end
    if bestWetSeam then
        return bestWetSeam, OUTSIDE_PROBE.TIER_WET_SEAM, false, false
    end
    if validCenter then
        return validCenter, OUTSIDE_PROBE.TIER_WET_SEAM, false, false
    end
    if validDest then
        return dest, OUTSIDE_PROBE.TIER_WET_SEAM, false, false
    end
    return nil, OUTSIDE_PROBE.TIER_NONE, false, false
end

-- Finds a cooled-down personal probe target for a bot patrolling outside the capture list under an active roof ban:
-- scans cached off-mesh nav links using per-bot, per-flag cursor progress (yielding without cooldown between partial
-- sweeps until a full pass completes), else checks a verified disconnected capture witness.
-- Returns (target, deferred, stageEntry, sourceKey, witnessEntry).
local function findOutsideRoofProbe(flag, fc, p, feet, radius, team, roofBadY)
    if not feet or not roofBadY or not NavMesh or not NavMesh.IsReachable then
        return nil, false, nil, nil, nil
    end
    if outsideProbeBudget.tickAt ~= Clock.now then
        if not outsideProbeBudget.blockedCur then
            outsideProbeBudget.wave += 1
        end
        outsideProbeBudget.tickAt = Clock.now
        outsideProbeBudget.used = 0
        outsideProbeBudget.blockedCur = false
    end
    local curWave = outsideProbeBudget.wave
    if flag.outsideProbeWave == curWave then
        return nil, true, nil, nil, nil
    end
    if outsideProbeBudget.used >= OUTSIDE_PROBE.PER_TICK_BUDGET then
        outsideProbeBudget.blockedCur = true
        return nil, true, nil, nil, nil
    end
    outsideProbeBudget.used += 1
    if (flag.outsideProbeScanDone or 0) == 0
        and flag.outsideProbeBackupKey == nil
        and (flag.outsideProbeRoundUntil or 0) > 0
        and Clock.now >= flag.outsideProbeRoundUntil then
        flag.outsideProbeRound = (flag.outsideProbeRound or 1) + 1
        flag.outsideProbeRoundUntil = 0.0
        flag.outsideProbeTriedRound = nil
        flag.outsideProbeTriedCount = 0
        flag.outsideProbeTriedWitnesses = nil
        flag.outsideProbeTriedWitnessCount = 0
        flag.outsideProbeBannedRejects = 0
    end
    local links, linkEntries = getCachedNavLinks()
    local scanSkippedLinks = nil
    local exhaustTarget, exhaustStage, exhaustSourceKey, exhaustWitness = nil, nil, nil, nil
    if links and #links > 0 then
        local linkCount = #links
        local failedLinks = flag.outsideProbeFailedLinks
        local avoidFailed = hasActiveFailedLink(failedLinks)
        local prevBackupKey = flag.outsideProbeBackupKey
        local prevBackupStage = flag.outsideProbeBackupStage or 0
        local prevBackupSubIdx = flag.outsideProbeBackupSubIdx or 1
        local prevSnaps = (outsideProbeBudget.previewTickAt == Clock.now)
            and (outsideProbeBudget.previewSnaps or 0) or 0
        if (flag.outsideProbeScanTotal or 0) ~= linkCount
            or (flag.outsideProbeScanDone or 0) >= linkCount then
            clearOutsideProbeScan(flag, false)
            flag.outsideProbeScanTotal = linkCount
            flag.outsideProbeScanBadVer = BadGoals.version
            flag.outsideProbeLinkCursor = (flag.outsideProbeLinkCursor or 0) % linkCount
        elseif flag.outsideProbeScanBadVer ~= BadGoals.version then
            local savedTarget = flag.outsideProbeBestTarget
            local savedEval = flag.outsideProbeBestEval
            local savedEntry = flag.outsideProbeBestEntry
            local savedInvalid = (savedTarget ~= nil
                and (not isValidOutsideProbeTarget(savedTarget, p, feet, radius, team, roofBadY)
                    or (savedEval ~= nil and savedEval ~= savedTarget and BadGoals.Near(savedEval))))
                or (flag.outsideProbeBestNeedStage == true and savedEntry ~= nil and BadGoals.Near(savedEntry))
            if savedInvalid then
                clearOutsideProbeScan(flag, false)
                flag.outsideProbeScanTotal = linkCount
                flag.outsideProbeScanBadVer = BadGoals.version
                flag.outsideProbeLinkCursor = (flag.outsideProbeLinkCursor or 0) % linkCount
            else
                flag.outsideProbeScanBadVer = BadGoals.version
            end
        end
        local remaining = linkCount - (flag.outsideProbeScanDone or 0)
        local startIdx = ((flag.outsideProbeLinkCursor or 0) % linkCount) + 1
        local linksChecked = 0
        local visited = 0
        local bestLinkTarget = flag.outsideProbeBestTarget
        local bestLinkEval = flag.outsideProbeBestEval
        local bestLinkTier = flag.outsideProbeBestTier or OUTSIDE_PROBE.TIER_NONE
        local bestLinkEntry = flag.outsideProbeBestEntry
        local bestLinkIdx = flag.outsideProbeBestIdx
        local bestLinkSourceKey = flag.outsideProbeBestSourceKey
        local bestLinkNeedStage = flag.outsideProbeBestNeedStage == true
        local bestLinkContested = flag.outsideProbeBestContested == true
        if bestLinkTarget ~= nil and not isValidOutsideProbeTarget(bestLinkTarget, p, feet, radius, team, roofBadY) then
            bestLinkTarget = nil
            bestLinkEval = nil
            bestLinkTier = OUTSIDE_PROBE.TIER_NONE
            bestLinkEntry = nil
            bestLinkIdx = nil
            bestLinkSourceKey = nil
            bestLinkNeedStage = false
            bestLinkContested = false
        end
        local scanPaused = false
        for offset = 0, remaining - 1 do
            if linksChecked >= OUTSIDE_PROBE.MAX_LINKS_CHECK then
                break
            end
            local idx = ((startIdx - 1 + offset) % linkCount) + 1
            local cached = linkEntries and linkEntries[idx] or nil
            if cached then
                local dirs = cached.bidi and 2 or 1
                local resumeDir = (offset == 0 and flag.outsideProbeBackupKey ~= nil
                    and flag.outsideProbeBackupDir ~= nil) and flag.outsideProbeBackupDir or 1
                local evaluated = false
                for dir = resumeDir, dirs do
                    local entry = dir == 1 and cached.from or cached.to
                    local dest = dir == 1 and cached.to or cached.from
                    if flat(entry, feet) <= OUTSIDE_PROBE.LINK_ENTRY_MAX
                        and flat(dest, p.position) <= radius + OUTSIDE_PROBE.LINK_DEST_MARGIN then
                        local linkKey = dir == 1 and cached.key1 or cached.key2
                        local failUntil = failedLinks ~= nil and linkKey ~= nil and failedLinks[linkKey] or nil
                        if not failUntil or Clock.now >= failUntil then
                            evaluated = true
                            local okIn, onMeshIn = NavMesh:IsReachable(feet, entry)
                            if onMeshIn == true and okIn == true then
                                local willStage = flat(feet, entry) > OUTSIDE_PROBE.STAGE_ARRIVE
                                    and not Water.IsDeep(entry) and not outsideArea(entry, team)
                                    and not BadGoals.Near(entry)
                                local maxWantedTier = nil
                                if bestLinkTarget ~= nil and not bestLinkContested
                                    and bestLinkTier <= OUTSIDE_PROBE.TIER_WET_SEAM then
                                    maxWantedTier = bestLinkTier - 1
                                end
                                local resumeShared = offset == 0 and flag.outsideProbeBackupKey ~= nil
                                    and dir == flag.outsideProbeBackupDir
                                    and flag.outsideProbeBackupShared == true
                                local sharedFailed = resumeShared
                                local target, tier, contested, paused, evalSpot = findLinkSideTarget(
                                    dest, entry, fc, p, feet, radius, team, roofBadY,
                                    avoidFailed or resumeShared, flag, linkEntries, linkKey, willStage, maxWantedTier)
                                if paused then
                                    flag.outsideProbeBackupDir = dir
                                    flag.outsideProbeBackupShared = resumeShared
                                    scanPaused = true
                                    break
                                end
                                if not target and maxWantedTier == nil
                                    and not (flag.outsideProbeTriedRound ~= nil and flag.outsideProbeTriedRound[linkKey] == true) then
                                    local skippedLinks = flag.outsideProbeScanSkippedLinks
                                    if not skippedLinks then
                                        skippedLinks = {}
                                        flag.outsideProbeScanSkippedLinks = skippedLinks
                                    end
                                    skippedLinks[#skippedLinks + 1] = entry
                                    skippedLinks[#skippedLinks + 1] = dest
                                    skippedLinks[#skippedLinks + 1] = linkKey
                                end
                                if target then
                                    local alreadyFailed = isFailedOutsideProbeTarget(flag, target, linkKey)
                                    if not alreadyFailed and not avoidFailed and not resumeShared
                                        and matchesOtherFailedTarget(flag, target, linkKey, dest) then
                                        sharedFailed = true
                                        local altTarget, altTier, altContested, altPaused, altEval = findLinkSideTarget(
                                            dest, entry, fc, p, feet, radius, team, roofBadY,
                                            true, flag, linkEntries, linkKey, willStage, maxWantedTier)
                                        if altPaused then
                                            flag.outsideProbeBackupDir = dir
                                            flag.outsideProbeBackupShared = true
                                            scanPaused = true
                                            break
                                        end
                                        if altTarget then
                                            target, tier, contested, evalSpot = altTarget, altTier, altContested, altEval
                                            alreadyFailed = isFailedOutsideProbeTarget(flag, target, linkKey)
                                        end
                                    end
                                    local effTier = alreadyFailed
                                        and (tier + OUTSIDE_PROBE.FAILED_TARGET_PENALTY) or tier
                                    local betterLink = false
                                    if bestLinkTarget == nil then
                                        betterLink = true
                                    elseif effTier <= OUTSIDE_PROBE.TIER_WET_SEAM and bestLinkTier <= OUTSIDE_PROBE.TIER_WET_SEAM then
                                        if contested ~= bestLinkContested then
                                            betterLink = not contested
                                        else
                                            betterLink = effTier < bestLinkTier
                                        end
                                    else
                                        betterLink = effTier < bestLinkTier
                                    end
                                    if betterLink then
                                        if not contested and effTier == OUTSIDE_PROBE.TIER_DRY_CLEAR then
                                            clearOutsideProbeScan(flag, false)
                                            flag.outsideProbeLinkCursor = idx % linkCount
                                            flag.outsideProbeWave = curWave
                                            local stageEntry = nil
                                            if (avoidFailed or sharedFailed) and willStage then
                                                stageEntry = entry
                                            end
                                            return target, false, stageEntry, linkKey, nil
                                        end
                                        bestLinkTarget, bestLinkEval, bestLinkTier, bestLinkEntry = target, evalSpot, effTier, entry
                                        bestLinkIdx, bestLinkSourceKey = idx, linkKey
                                        bestLinkNeedStage = avoidFailed or sharedFailed
                                        bestLinkContested = contested == true
                                    end
                                end
                            end
                        end
                    end
                end
                if scanPaused then
                    break
                end
                if offset == 0 and flag.outsideProbeBackupKey ~= nil then
                    clearOutsideProbeScan(flag, false, true)
                end
                visited += 1
                if evaluated then
                    linksChecked += 1
                end
            else
                if offset == 0 and flag.outsideProbeBackupKey ~= nil then
                    clearOutsideProbeScan(flag, false, true)
                end
                visited += 1
            end
        end
        flag.outsideProbeLinkCursor = (startIdx - 1 + visited) % linkCount
        flag.outsideProbeScanDone = (flag.outsideProbeScanDone or 0) + visited
        if scanPaused or flag.outsideProbeScanDone < linkCount then
            flag.outsideProbeBestTarget = bestLinkTarget
            flag.outsideProbeBestEval = bestLinkEval
            flag.outsideProbeBestTier = bestLinkTier
            flag.outsideProbeBestEntry = bestLinkEntry
            flag.outsideProbeBestIdx = bestLinkIdx
            flag.outsideProbeBestSourceKey = bestLinkSourceKey
            flag.outsideProbeBestNeedStage = bestLinkNeedStage
            flag.outsideProbeBestContested = bestLinkContested
            local curSnaps = (outsideProbeBudget.previewTickAt == Clock.now)
                and (outsideProbeBudget.previewSnaps or 0) or 0
            local madeProgress = (not scanPaused)
                or visited > 0
                or curSnaps > prevSnaps
                or flag.outsideProbeBackupKey ~= prevBackupKey
                or (flag.outsideProbeBackupStage or 0) ~= prevBackupStage
                or (flag.outsideProbeBackupSubIdx or 1) ~= prevBackupSubIdx
            if madeProgress then
                flag.outsideProbeWave = curWave
            else
                outsideProbeBudget.blockedCur = true
            end
            return nil, true, nil, nil, nil
        end
        scanSkippedLinks = flag.outsideProbeScanSkippedLinks
        flag.outsideProbeScanSkippedLinks = nil
        clearOutsideProbeScan(flag, false)
        flag.outsideProbeWave = curWave
        if bestLinkTarget and isValidOutsideProbeTarget(bestLinkTarget, p, feet, radius, team, roofBadY) then
            if bestLinkTier > OUTSIDE_PROBE.TIER_WET_SEAM then
                local witnessSpot, _, witnessEntry = findWitnessProbeTarget(flag, fc, p, feet, radius, team, roofBadY, true)
                if witnessSpot then
                    return witnessSpot, false, nil, "witness", witnessEntry
                end
                bestLinkNeedStage = false
            end
            if bestLinkIdx ~= nil then
                flag.outsideProbeLinkCursor = bestLinkIdx % linkCount
            end
            local stageEntry = nil
            if (avoidFailed or bestLinkNeedStage) and bestLinkEntry
                and flat(feet, bestLinkEntry) > OUTSIDE_PROBE.STAGE_ARRIVE
                and not Water.IsDeep(bestLinkEntry) and not outsideArea(bestLinkEntry, team)
                and not BadGoals.Near(bestLinkEntry) then
                stageEntry = bestLinkEntry
            end
            if bestLinkTier <= OUTSIDE_PROBE.TIER_WET_SEAM then
                return bestLinkTarget, false, stageEntry, bestLinkSourceKey, nil
            end
            exhaustTarget = bestLinkTarget
            exhaustStage = stageEntry
            exhaustSourceKey = bestLinkSourceKey
        end
    else
        clearOutsideProbeScan(flag, true)
        flag.outsideProbeWave = curWave
    end
    if exhaustTarget == nil then
        local witnessSpot, witnessAllTried, witnessEntry = findWitnessProbeTarget(flag, fc, p, feet, radius, team, roofBadY, false)
        if witnessSpot then
            if not witnessAllTried then
                return witnessSpot, false, nil, "witness", witnessEntry
            end
            exhaustTarget = witnessSpot
            exhaustSourceKey = "witness"
            exhaustWitness = witnessEntry
        end
    end
    if exhaustTarget ~= nil then
        local failedLinks = flag.outsideProbeFailedLinks
        if failedLinks ~= nil then
            local now = Clock.now
            local spots = fc and fc.insideSpots or nil
            local spotsVer = fc and (fc.insideSpotsVer or 0) or 0
            local exhausted = flag.outsideProbeBanExhausted
            local anyExpired = false
            for k, untilAt in pairs(failedLinks) do
                if now >= untilAt then
                    failedLinks[k] = nil
                    if exhausted ~= nil then
                        exhausted[k] = nil
                    end
                    anyExpired = true
                end
            end
            if anyExpired then
                if exhausted ~= nil then
                    for k in pairs(exhausted) do
                        exhausted[k] = nil
                    end
                end
                flag.outsideProbeBanExhaustSkipped = nil
                flag.outsideProbeBanExhaustLinks = nil
            else
                if exhausted ~= nil
                    and (flag.outsideProbeBanExhaustSpots ~= spots or flag.outsideProbeBanExhaustVer ~= spotsVer) then
                    for k in pairs(exhausted) do
                        exhausted[k] = nil
                    end
                end
                for k, untilAt in pairs(failedLinks) do
                    if now < untilAt then
                        if not exhausted then
                            exhausted = {}
                            flag.outsideProbeBanExhausted = exhausted
                        end
                        exhausted[k] = untilAt
                    end
                end
                if exhausted ~= nil then
                    flag.outsideProbeBanExhaustSpots = spots
                    flag.outsideProbeBanExhaustVer = spotsVer
                    -- Record witnesses and unbanned links that were only skipped as invalid (not tried and failed)
                    -- so a pending banned-link reply rechecks only those if BadGoals expire or play area opens.
                    local skippedW = flag.outsideProbeBanExhaustSkipped
                    if skippedW ~= nil then
                        for i = #skippedW, 1, -1 do
                            skippedW[i] = nil
                        end
                    end
                    if spots ~= nil and #spots > 0 then
                        local triedW = flag.outsideProbeTriedWitnesses
                        for i = 1, #spots do
                            local w = spots[i]
                            if w and w.pos and w ~= exhaustWitness
                                and not (triedW ~= nil and triedW[w] == true)
                                and flat(w.pos, p.position) <= radius
                                and w.pos.y <= roofBadY - ROOF_SKIP_DY
                                and not hasFailedTargetCoord(flag, w.pos) then
                                if not skippedW then
                                    skippedW = {}
                                    flag.outsideProbeBanExhaustSkipped = skippedW
                                end
                                skippedW[#skippedW + 1] = w
                            end
                        end
                    end
                    if skippedW ~= nil and #skippedW == 0 then
                        flag.outsideProbeBanExhaustSkipped = nil
                    end
                    flag.outsideProbeBanExhaustLinks = scanSkippedLinks
                end
            end
        end
        flag.outsideProbeRound = (flag.outsideProbeRound or 1) + 1
        flag.outsideProbeRoundUntil = 0.0
        flag.outsideProbeTriedRound = nil
        flag.outsideProbeTriedCount = 0
        flag.outsideProbeTriedWitnesses = nil
        flag.outsideProbeTriedWitnessCount = 0
        flag.outsideProbeBannedRejects = 0
        return exhaustTarget, false, exhaustStage, exhaustSourceKey, exhaustWitness
    end
    if fc and fc.demotedY and fc.anchor and math.abs(fc.anchor.y - feet.y) >= OUTSIDE_PROBE.ANCHOR_FLOOR_DY
        and isValidOutsideProbeTarget(fc.anchor, p, feet, radius, team, roofBadY) then
        return fc.anchor, false, nil, "anchor", nil
    end
    if links == nil and fc and fc.demotedY then
        local cand = snapAt(p.position.x, fc.demotedY + 0.5, p.position.z, roofBadY)
        if cand and isValidOutsideProbeTarget(cand, p, feet, radius, team, roofBadY) then
            return cand, false, nil, "demoted", nil
        end
    end
    return nil, false, nil, nil, nil
end

local function restoreOutsideRoofProbe(bot, flag, team, teamRoofBadY, timedOut, feet, bannedFc, bannedPoint, bannedRadius)
    local fallback = flag.outsideProbeFallback
    local prevProbe = flag.disconnectedGoal
    local prevSourceKey = flag.outsideProbeSourceKey
    local prevWitness = flag.outsideProbeWitness
    local fastRejectBanned = false
    if bannedFc ~= nil then
        local linkKey = flag.outsideProbeLinkKey
        local bannedLinks = flag.outsideProbeFailedLinks
        local banUntil = linkKey ~= nil and bannedLinks ~= nil and bannedLinks[linkKey] or nil
        local exhausted = flag.outsideProbeBanExhausted
        local banExhausted = exhausted ~= nil
            and flag.outsideProbeBanExhaustSpots == bannedFc.insideSpots
            and flag.outsideProbeBanExhaustVer == (bannedFc.insideSpotsVer or 0)
            and banUntil ~= nil and exhausted[linkKey] == banUntil
        local reopenedLink = false
        if banExhausted then
            local now = Clock.now
            for k, u in pairs(bannedLinks) do
                if now >= u then
                    bannedLinks[k] = nil
                    banExhausted = false
                end
            end
            if banExhausted and bannedPoint ~= nil then
                local skippedW = flag.outsideProbeBanExhaustSkipped
                if skippedW ~= nil then
                    for i = 1, #skippedW do
                        local w = skippedW[i]
                        if w and w.pos and w ~= prevWitness
                            and isValidOutsideProbeTarget(w.pos, bannedPoint, feet, bannedRadius, team, teamRoofBadY)
                            and not hasFailedTargetCoord(flag, w.pos) then
                            banExhausted = false
                            break
                        end
                    end
                end
            end
            if banExhausted and bannedPoint ~= nil then
                local skippedL = flag.outsideProbeBanExhaustLinks
                if skippedL ~= nil then
                    for i = 1, #skippedL, 3 do
                        local lEntry = skippedL[i]
                        local lDest = skippedL[i + 1]
                        local lKey = skippedL[i + 2]
                        if lEntry ~= nil and lDest ~= nil
                            and not (lKey ~= nil and bannedLinks[lKey] ~= nil and now < bannedLinks[lKey]) then
                            local okIn, onMeshIn = NavMesh:IsReachable(feet, lEntry)
                            if onMeshIn == true and okIn == true then
                                if isValidOutsideProbeTarget(lDest, bannedPoint, feet, bannedRadius, team, teamRoofBadY)
                                    and not hasFailedTargetCoord(flag, lDest) then
                                    banExhausted = false
                                    reopenedLink = true
                                    break
                                end
                                local dx, dz = lDest.x - lEntry.x, lDest.z - lEntry.z
                                local dl = math.sqrt(dx * dx + dz * dz)
                                if dl > 1e-3 then
                                    local ux, uz = dx / dl, dz / dl
                                    local step = math.min(OUTSIDE_PROBE.LINK_STEP_MAX,
                                        math.max(OUTSIDE_PROBE.LINK_STEP_MIN, bannedRadius * 0.25))
                                    for sIdx = 1, 4 do
                                        local aheadStep = nil
                                        if sIdx == 1 then
                                            aheadStep = step
                                        elseif sIdx == 2 and math.abs(step - OUTSIDE_PROBE.LINK_STEP_MID) > 1e-3 then
                                            aheadStep = OUTSIDE_PROBE.LINK_STEP_MID
                                        elseif sIdx == 3 and math.abs(step - OUTSIDE_PROBE.LINK_STEP_SHORT) > 1e-3 then
                                            aheadStep = OUTSIDE_PROBE.LINK_STEP_SHORT
                                        elseif sIdx == 4 and OUTSIDE_PROBE.LINK_STEP_LONG <= bannedRadius
                                            and math.abs(step - OUTSIDE_PROBE.LINK_STEP_LONG) > 1e-3 then
                                            aheadStep = OUTSIDE_PROBE.LINK_STEP_LONG
                                        end
                                        if aheadStep ~= nil then
                                            local ahead = tryLinkAhead(lDest, lEntry, ux, uz, aheadStep, bannedPoint, feet, bannedRadius, team, teamRoofBadY)
                                            if ahead ~= nil and not hasFailedTargetCoord(flag, ahead) then
                                                banExhausted = false
                                                reopenedLink = true
                                                break
                                            end
                                        end
                                    end
                                    if reopenedLink then
                                        break
                                    end
                                end
                                local centerCand = snapAt(bannedPoint.position.x, lDest.y + 0.5, bannedPoint.position.z, teamRoofBadY)
                                if centerCand and isValidOutsideProbeTarget(centerCand, bannedPoint, feet, bannedRadius, team, teamRoofBadY)
                                    and not hasFailedTargetCoord(flag, centerCand) then
                                    local okOut, onMeshOut = NavMesh:IsReachable(lDest, centerCand)
                                    if onMeshOut == true and okOut == true then
                                        banExhausted = false
                                        reopenedLink = true
                                        break
                                    end
                                end
                            end
                        end
                    end
                end
            end
            if not banExhausted then
                for k in pairs(exhausted) do
                    exhausted[k] = nil
                end
                flag.outsideProbeBanExhaustSkipped = nil
                flag.outsideProbeBanExhaustLinks = nil
            else
                return nil
            end
        end
        local spots = bannedFc.insideSpots
        local hasOther = reopenedLink
        if not hasOther and spots and #spots > 0 and bannedPoint ~= nil then
            local triedW = flag.outsideProbeTriedWitnesses
            local tol = OUTSIDE_PROBE.FAILED_TARGET_TOL
            local tolSq = tol * tol
            for i = 1, #spots do
                local w = spots[i]
                if w and w.pos and w ~= prevWitness and not (triedW ~= nil and triedW[w] == true) then
                    local sameAsPrev = false
                    if prevProbe ~= nil then
                        local dx = w.pos.x - prevProbe.x
                        local dz = w.pos.z - prevProbe.z
                        sameAsPrev = dx * dx + dz * dz < tolSq and math.abs(w.pos.y - prevProbe.y) < tol
                    end
                    if not sameAsPrev and isValidOutsideProbeTarget(w.pos, bannedPoint, feet, bannedRadius, team, teamRoofBadY) then
                        local exactFailed = hasFailedTargetCoord(flag, w.pos)
                        if not exactFailed then
                            hasOther = true
                            break
                        end
                    end
                end
            end
        end
        if not hasOther then
            return nil
        end
        fastRejectBanned = true
        noteFailedOutsideTarget(flag, prevProbe, flag.outsideProbeLinkKey or prevSourceKey, prevWitness)
        flag.outsideProbeBannedRejects = (flag.outsideProbeBannedRejects or 0) + 1
    elseif flag.outsideProbeLinkKey ~= nil then
        noteFailedOutsideLink(flag, bot, nil, feet)
    elseif prevProbe ~= nil then
        noteFailedOutsideTarget(flag, prevProbe, prevSourceKey, prevWitness)
    end
    flag.outsideProbeLinkKey = nil
    flag.outsideProbeLinkExitIdx = nil
    flag.outsideProbeLinkPath = nil
    flag.outsideProbeLinkEntry = nil
    flag.outsideProbeLinkExit = nil
    flag.outsideProbeLinkEntered = false
    flag.outsideProbeLinkCheckAt = 0.0
    flag.outsideProbeLinkCheckX = nil
    flag.outsideProbeLinkCheckZ = nil
    flag.outsideProbeFallback = nil
    flag.outsideProbeStartedAt = nil
    flag.outsideProbeTickAt = 0.0
    flag.outsideProbeDispatched = false
    flag.outsideProbeSourceKey = nil
    flag.outsideProbeWitness = nil
    flag.outsideProbeCrossGoal = nil
    flag.outsideProbeCrossUntil = 0.0
    flag.outsideProbeCrossTickAt = 0.0
    flag.outsideProbeCrossSourceKey = nil
    flag.outsideProbeCrossWitness = nil
    flag.outsideProbeStageEntry = nil
    flag.outsideProbeStageTarget = nil
    flag.outsideProbeStageSourceKey = nil
    flag.outsideProbeStageFallback = nil
    flag.outsideProbeStageUntil = 0.0
    flag.outsideProbeStageTickAt = 0.0
    flag.outsideProbeSideCheckAt = 0.0
    flag.outsideProbeSideCheckX = nil
    flag.outsideProbeSideCheckZ = nil
    flag.disconnectedGoal = nil
    flag.outsideProbeAt = Clock.now + (fastRejectBanned and OUTSIDE_PROBE.BANNED_REPLY_COOLDOWN or OUTSIDE_PROBE.COOLDOWN)
    if timedOut then
        cancelProbeNav(bot, prevProbe, true)
    end
    if fallback and not Water.IsDeep(fallback) and not outsideArea(fallback, team)
        and not BadGoals.Near(fallback) and (not teamRoofBadY or fallback.y <= teamRoofBadY - ROOF_SKIP_DY) then
        flag.goal = fallback
        flag.patrolling = true
        return true
    end
    return false
end

-- Resolves and selects the final per-bot flag goal with crowd spreading, inside-spot verification,
-- and per-bot reachable floor fallback when a roof-demoted shared floor is disconnected from this bot.
local function selectFinalFlagGoal(bot, flag, p, feet, radius, team, teamRoofBadY)
    local botId = bot.player and bot.player.id or nil
    local resolved = resolveGoal(p, flag.offsetX, flag.offsetZ, botId, feet, team, true)
    local finalGoal = nil
    local notedPatrol = false
    if resolved and LocalNav.CrowdHeat and team then
        local bestGoal, bestOx, bestOz = resolved, flag.offsetX, flag.offsetZ
        local bestInBounds = not outsideArea(resolved, team)
        local bestCrowd = bestInBounds and initialSpotCrowd(resolved, team, botId) or math.huge
        if (not bestInBounds or bestCrowd >= INITIAL_CROWD_FAST_EXIT) and hasFastResolveCache(p, team) then
            for _ = 2, INITIAL_GOAL_SAMPLES do
                local angle = math.random() * TWO_PI
                local fraction = APPROACH_SPREAD_FRAC * math.sqrt(math.random())
                local ox, oz = math.cos(angle) * fraction, math.sin(angle) * fraction
                local cand = resolveGoal(p, ox, oz, botId, feet, team, true)
                if cand and not outsideArea(cand, team) then
                    if bestInBounds and flat(cand, bestGoal) < 1.0 then
                        break -- single-point ledge/anchor: extra samples cannot spread further
                    end
                    local crowd = initialSpotCrowd(cand, team, botId)
                    if (not bestInBounds) or crowd < bestCrowd then
                        bestGoal, bestOx, bestOz, bestCrowd, bestInBounds = cand, ox, oz, crowd, true
                        if bestCrowd < INITIAL_CROWD_FAST_EXIT then
                            break
                        end
                    end
                end
            end
        end
        local freshFc = p.key and floorCache[p.key] or nil
        local insideList = (freshFc and not freshFc.failed and flat(freshFc, p.position) < 2.0) and freshFc.insideSpots or nil
        local bestGoalDisconnected = false
        if insideList and #insideList > 0 and bestInBounds and NavMesh and NavMesh.IsReachable then
            local okB, onMeshB = NavMesh:IsReachable(feet, bestGoal)
            bestGoalDisconnected = onMeshB == true and not okB
        end
        if insideList and #insideList > 0 and (not bestInBounds or bestGoalDisconnected or bestCrowd >= INITIAL_CROWD_FAST_EXIT) then
            local hasTwoFloors = freshFc.lowerY ~= nil and freshFc.lowerY ~= freshFc.topY
            local baseRoofBadY = activeRoofBadY(freshFc, team)
            local nearestIdx = 0
            if bestGoalDisconnected then
                local bestDist = math.huge
                for i = 1, #insideList do
                    local cand = insideList[i]
                    if cand and not Water.IsDeep(cand.pos) and not BadGoals.Near(cand.pos)
                        and (not baseRoofBadY or cand.y <= baseRoofBadY - ROOF_SKIP_DY)
                        and not outsideArea(cand.pos, team) then
                        local d = flat(cand.pos, feet)
                        if d < bestDist then
                            bestDist, nearestIdx = d, i
                        end
                    end
                end
            end
            local prevIdx = 0
            for sample = 1, math.min(#insideList, INSIDE_SPOT.SAMPLES) do
                local pickIdx
                if sample == 1 and nearestIdx > 0 then
                    pickIdx = nearestIdx
                else
                    pickIdx = math.random(1, #insideList)
                    if pickIdx == prevIdx and #insideList > 1 then
                        pickIdx = (pickIdx % #insideList) + 1
                    end
                end
                prevIdx = pickIdx
                local entry = insideList[pickIdx]
                if entry and not Water.IsDeep(entry.pos) and not BadGoals.Near(entry.pos)
                    and (not baseRoofBadY or entry.y <= baseRoofBadY - ROOF_SKIP_DY)
                    and not outsideArea(entry.pos, team) then
                    local reachOk = true
                    if NavMesh and NavMesh.IsReachable then
                        local okFeet, onMeshFeet = NavMesh:IsReachable(feet, entry.pos)
                        if onMeshFeet == true and not okFeet then
                            reachOk = false
                        elseif onMeshFeet ~= true and bestInBounds then
                            local okGoal, onMeshGoal = NavMesh:IsReachable(bestGoal, entry.pos)
                            if onMeshGoal == true and not okGoal then
                                reachOk = false
                            end
                        end
                    end
                    local levelOk = reachOk and math.abs(entry.y - bestGoal.y) <= SNAP_HEIGHT_TOLERANCE
                    if reachOk and not levelOk and not hasTwoFloors and not entry.indoors then
                        if freshFc.surfaceIndoors == nil or freshFc.surfaceIndoorsY == nil
                            or math.abs(freshFc.surfaceIndoorsY - bestGoal.y) > SNAP_HEIGHT_TOLERANCE then
                            freshFc.surfaceIndoors = rayHits(bestGoal + vector.create(0, 2, 0), bestGoal + vector.create(0, 12, 0))
                            freshFc.surfaceIndoorsY = bestGoal.y
                        end
                        if not freshFc.surfaceIndoors then
                            local horiz = flat(entry.pos, bestGoal)
                            local dy = math.abs(entry.y - bestGoal.y)
                            if dy <= math.max(OUTDOOR_PATROL_MIN_DY, horiz * OUTDOOR_PATROL_SLOPE)
                                and NavMesh and NavMesh.IsReachable then
                                local ok, onMesh = NavMesh:IsReachable(bestGoal, entry.pos)
                                levelOk = onMesh == true and ok == true
                            end
                        end
                    end
                    if levelOk then
                        local crowd = initialSpotCrowd(entry.pos, team, botId)
                        if (not bestInBounds) or bestGoalDisconnected or crowd < bestCrowd then
                            bestGoal, bestCrowd, bestInBounds, bestGoalDisconnected = entry.pos, crowd, true, false
                            bestOx = (entry.x - p.position.x) / radius
                            bestOz = (entry.z - p.position.z) / radius
                            if bestCrowd < INITIAL_CROWD_FAST_EXIT then
                                break
                            end
                        end
                    end
                end
            end
        end
        flag.offsetX, flag.offsetZ = bestOx, bestOz
        if bestInBounds then
            finalGoal = bestGoal
            notedPatrol = true
        end
    elseif resolved and not outsideArea(resolved, team) then
        finalGoal = resolved
    end
    if finalGoal and NavMesh and NavMesh:IsAvailable() then
        local freshFc = p.key and floorCache[p.key] or nil
        local sameFresh = freshFc ~= nil and flat(freshFc, p.position) < 2.0
        local effRoofBadY = (sameFresh and activeRoofBadY(freshFc, team)) or teamRoofBadY
        if sameFresh and freshFc.failed then
            local maxDist = math.max(radius + INSIDE_SPOT.RECOVERY_PAD, INSIDE_SPOT.RECOVERY_MIN_DIST)
            local validWitness = not outsideArea(finalGoal, team) and not Water.IsDeep(finalGoal)
                and not BadGoals.Near(finalGoal)
                and (not effRoofBadY or finalGoal.y <= effRoofBadY - ROOF_SKIP_DY)
                and flat(finalGoal, p.position) <= maxDist
                and NavMesh.IsReachable ~= nil
            if validWitness then
                local ok, onMesh = NavMesh:IsReachable(feet, finalGoal)
                validWitness = ok == true and onMesh == true
            end
            if not validWitness then
                finalGoal = nil
                noDryDiag.localOnly = true
            end
        elseif effRoofBadY and NavMesh.IsReachable then
            local can, onMesh = NavMesh:IsReachable(feet, finalGoal)
            if not (onMesh == true and can == true) then
                local alt = findPersonalRoofFloor(sameFresh and freshFc or nil, p, flag, feet, radius, team, effRoofBadY, botId)
                local fromPersonalRoof = false
                if not alt and sameFresh and flag.roofRecheckFc == freshFc and Clock.now >= (flag.roofRecheckAt or 0) then
                    flag.roofRecheckFc = nil
                    flag.roofRecheckAt = nil
                    if not (freshFc.teamRoofConfirmed and freshFc.teamRoofConfirmed[team]) then
                        alt = recheckPersonalRoof(p, flag, feet, radius, team, effRoofBadY)
                        fromPersonalRoof = alt ~= nil
                    end
                    if not alt then
                        alt = probePersonalSideRim(p, flag, feet, radius, team, effRoofBadY, botId)
                    end
                end
                if alt then
                    finalGoal = alt
                    if fromPersonalRoof then
                        flag.personalRoofGoal = alt
                    end
                    if radius > 0 then
                        flag.offsetX = (alt.x - p.position.x) / radius
                        flag.offsetZ = (alt.z - p.position.z) / radius
                    end
                else
                    -- Native mesh reports this roof-demoted floor disconnected and no same-side platform was found.
                    -- Allow one path request so an off-mesh nav link can still connect, while preventing a second
                    -- failure from writing this cross-floor goal into shared BadGoals.
                    flag.disconnectedGoal = finalGoal
                    if bot.nav then
                        bot.nav.lastResultGoal = nil
                        bot.nav.lastResultState = nil
                        bot.nav.lastResultEnd = nil
                    end
                end
            end
        end
    end
    if finalGoal and notedPatrol then
        notePatrolSpot(finalGoal)
    end
    return finalGoal
end

local function enterNoGoalFallback(p, flag, feet, radius, team, inside, inWater, localOnly, recordDiag)
    flag.localNoFloor = localOnly == true
    local curFc = p.key and floorCache[p.key] or nil
    flag.localNoFloorVer = flag.localNoFloor and ((curFc and curFc.teamFloorVer and team and curFc.teamFloorVer[team]) or 0) or nil
    flag.failedInsideVer = flag.failedInsideVer or {}
    flag.failedInsideVer[p.key] = curFc and (curFc.insideSpotsVer or 0) or 0
    flag.goalAt = nil
    flag.badGoalRepickAt = Clock.now + NO_SURFACE_RETRY
    local curRoofBad = curFc and activeRoofBadY(curFc, team) or nil
    local curDemoted = curRoofBad and curFc.demotedY or nil
    if recordDiag then
        Stats.Add("flagNoDrySurface")
    end
    if not inside or inWater then
        local approachSpot, fromClosest, deferred = flagApproach(p, flag, feet, radius, team, curRoofBad, curDemoted, curFc)
        flag.approach = approachSpot
        flag.approachFromClosest = fromClosest == true
        local approachProbe = false
        if flag.localNoFloor and approachSpot ~= nil and not fromClosest and NavMesh and NavMesh.IsReachable then
            local can, onMesh = NavMesh:IsReachable(feet, approachSpot)
            approachProbe = not (onMesh == true and can == true)
        end
        flag.approachProbe = approachProbe
        if deferred then
            flag.closestApproachPending = p.key
        end
        if flag.approach then
            Stats.Add("flagApproaches")
        else
            flag.timer = 0
        end
    end
    if recordDiag then
        noteNoDryDiag(p, team, curFc, curRoofBad, flag.approach ~= nil)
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
    local teamRoofBadY = sameFlag and activeRoofBadY(fc, team) or nil
    local staleRoofGoal = teamRoofBadY ~= nil and flag.goal and flag.goal ~= flag.personalRoofGoal
        and flag.goal.y > teamRoofBadY - ROOF_SKIP_DY
    local goalBad = false
    if flag.goalFor == p.key and flag.goal and Clock.now >= (flag.badGoalRepickAt or 0)
        and flag.badGoalVersion ~= BadGoals.version then
        flag.badGoalVersion = BadGoals.version
        goalBad = BadGoals.Near(flag.goal)
    end
    local needRepick = shouldRepickFlagGoal(flag, fc, sameFlag, team, p, staleRoofGoal, goalBad)
    if needRepick then
        if flag.goalFor == p.key then
            local angle = math.random() * TWO_PI
            local fraction = APPROACH_SPREAD_FRAC * math.sqrt(math.random())
            flag.offsetX = math.cos(angle) * fraction
            flag.offsetZ = math.sin(angle) * fraction
            flag.badGoalRepickAt = Clock.now + BAD_GOAL_REPICK_COOLDOWN
        else
            flag.badGoalRepickAt = 0
            flag.lastApproachPos = nil
            flag.roofRecheckFc = nil
            flag.roofRecheckAt = nil
            flag.supportFor = nil
            flag.supportReadySince = nil
            flag.supportReadyTickAt = 0.0
            flag.captureProgressFor = nil
            flag.captureProgressAt = 0.0
            if flag.flankFor ~= p.key then
                flag.flankFor = nil
                flag.flankActive = false
                flag.flankDone = false
                flag.flankPoint = nil
            end
            if flag.outsideProbeFor ~= p.key then
                flag.outsideProbeFor = nil
                flag.outsideProbeAt = 0.0
                flag.outsideProbeIdx = 0
                flag.outsideProbeWave = 0
                flag.outsideProbeBannedRejects = 0
                flag.outsideProbeRound = 1
                flag.outsideProbeRoundUntil = 0.0
                flag.outsideProbeTriedRound = nil
                flag.outsideProbeTriedCount = 0
                flag.outsideProbeWitnessSpots = nil
                flag.outsideProbeWitnessVer = -1
                flag.outsideProbeTriedWitnesses = nil
                flag.outsideProbeTriedWitnessCount = 0
                flag.outsideProbeFailedLinks = nil
                flag.outsideProbeFailedTargets = nil
                flag.outsideProbeBanExhausted = nil
                flag.outsideProbeBanExhaustSpots = nil
                flag.outsideProbeBanExhaustVer = -1
                flag.outsideProbeBanExhaustSkipped = nil
                flag.outsideProbeBanExhaustLinks = nil
                clearOutsideProbeScan(flag, true)
            else
                clearOutsideProbeScan(flag, false)
            end
        end
        local oldProbe = flag.disconnectedGoal or flag.outsideProbeCrossGoal or flag.outsideProbeStageEntry
        if oldProbe ~= nil then
            cancelProbeNav(bot, oldProbe, false)
        end
        flag.disconnectedGoal = nil
        flag.personalRoofGoal = nil
        flag.outsideProbeFallback = nil
        flag.outsideProbeStartedAt = nil
        flag.outsideProbeTickAt = 0.0
        flag.outsideProbeDispatched = false
        flag.outsideProbeSourceKey = nil
        flag.outsideProbeWitness = nil
        flag.outsideProbeCrossGoal = nil
        flag.outsideProbeCrossUntil = 0.0
        flag.outsideProbeCrossTickAt = 0.0
        flag.outsideProbeCrossSourceKey = nil
        flag.outsideProbeCrossWitness = nil
        flag.outsideProbeStageEntry = nil
        flag.outsideProbeStageTarget = nil
        flag.outsideProbeStageSourceKey = nil
        flag.outsideProbeStageFallback = nil
        flag.outsideProbeStageUntil = 0.0
        flag.outsideProbeStageTickAt = 0.0
        flag.outsideProbeLinkKey = nil
        flag.outsideProbeLinkExitIdx = nil
        flag.outsideProbeLinkPath = nil
        flag.outsideProbeLinkEntry = nil
        flag.outsideProbeLinkExit = nil
        flag.outsideProbeLinkEntered = false
        flag.outsideProbeLinkCheckAt = 0.0
        flag.outsideProbeLinkCheckX = nil
        flag.outsideProbeLinkCheckZ = nil
        flag.outsideProbeSideCheckAt = 0.0
        flag.outsideProbeSideCheckX = nil
        flag.outsideProbeSideCheckZ = nil
        clearOutsideProbeScan(flag, false)
        flag.goal = selectFinalFlagGoal(bot, flag, p, feet, radius, team, teamRoofBadY)
        flag.failedApproaches[p.key] = nil
        flag.approach = nil
        flag.approachFromClosest = false
        flag.approachProbe = false
        flag.closestApproachPending = nil
        flag.slopePatrolGoal = nil
        flag.goalFor = p.key
        flag.badGoalVersion = BadGoals.version
        if flag.goal then
            flag.localNoFloor = false
            flag.localNoFloorVer = nil
            flag.lastApproachPos = nil
            if flag.failedInsideVer then
                flag.failedInsideVer[p.key] = nil
            end
            flag.goalAt = Clock.now
            if flag.failedLocal then
                flag.failedLocal[p.key] = nil
            end
            if not flag.disconnectedGoal then
                flag.roofRecheckFc = nil
                flag.roofRecheckAt = nil
            end
            Log.Limited("flag goal", string.format("%s flag %s at y %.1f -> goal [%.1f, %.1f, %.1f] (%.1f m below the flag marker)", bot.name,
                p.name, p.position.y, flag.goal.x, flag.goal.y, flag.goal.z, p.position.y - flag.goal.y))
        else
            enterNoGoalFallback(p, flag, feet, radius, team, inside, inWater, noDryDiag.localOnly, true)
        end
    end
    if flag.disconnectedGoal and flag.goal == flag.disconnectedGoal and bot.nav
        and bot.nav.lastResultGoal == flag.disconnectedGoal then
        local resultState = bot.nav.lastResultState
        local resultEnd = bot.nav.lastResultEnd
        bot.nav.lastResultGoal = nil
        bot.nav.lastResultState = nil
        bot.nav.lastResultEnd = nil
        bot.nav.lastResultFloorLock = false
        if resultState == "ready" then
            local readyGoal = flag.goal
            if flag.outsideProbeFallback ~= nil then
                -- Verify the accepted endpoint actually lies on the disconnected target side rather than a same-side
                -- Water.DryGoal relocation; trust confirmed endpoint-to-goal connectivity even if feet already crossed.
                local pathEnd = resultEnd or (bot.nav.path and #bot.nav.path > 0 and bot.nav.path[#bot.nav.path]) or bot.nav.pathGoal
                local sameSideReloc = false
                if pathEnd == nil then
                    sameSideReloc = true
                elseif NavMesh and NavMesh.IsReachable then
                    local okEndGoal, onMeshEndGoal = NavMesh:IsReachable(pathEnd, readyGoal)
                    if onMeshEndGoal == true then
                        sameSideReloc = okEndGoal == false
                    else
                        local okFeetEnd, onMeshFeetEnd = NavMesh:IsReachable(feet, pathEnd)
                        sameSideReloc = onMeshFeetEnd == true and okFeetEnd == true
                    end
                end
                if sameSideReloc then
                    if not restoreOutsideRoofProbe(bot, flag, team, teamRoofBadY, true, feet) then
                        flag.goal = nil
                        enterNoGoalFallback(p, flag, feet, radius, team, inside, inWater, true, false)
                    end
                else
                    syncTrackedOutsideLink(flag, bot.nav, feet, true)
                    local linkKey = flag.outsideProbeLinkKey
                    local bannedLinks = flag.outsideProbeFailedLinks
                    local rejectedResult = nil
                    if flag.outsideProbeSourceKey == "witness" and sameFlag and fc ~= nil
                        and linkKey ~= nil and bannedLinks ~= nil
                        and bannedLinks[linkKey] ~= nil and Clock.now < bannedLinks[linkKey]
                        and (flag.outsideProbeBannedRejects or 0) < OUTSIDE_PROBE.BANNED_REPLY_MAX then
                        rejectedResult = restoreOutsideRoofProbe(
                            bot, flag, team, teamRoofBadY, true, feet, fc, p, radius)
                    end
                    if rejectedResult ~= nil then
                        if not rejectedResult then
                            flag.goal = nil
                            enterNoGoalFallback(p, flag, feet, radius, team, inside, inWater, true, false)
                        end
                    else
                        local crossSourceKey = flag.outsideProbeSourceKey
                        local crossWitness = flag.outsideProbeWitness
                        flag.disconnectedGoal = nil
                        flag.roofRecheckFc = nil
                        flag.roofRecheckAt = nil
                        flag.outsideProbeFallback = nil
                        flag.outsideProbeStartedAt = nil
                        flag.outsideProbeTickAt = 0.0
                        flag.outsideProbeDispatched = false
                        flag.outsideProbeSourceKey = nil
                        flag.outsideProbeWitness = nil
                        flag.outsideProbeBannedRejects = 0
                        flag.outsideProbeAt = Clock.now + OUTSIDE_PROBE.COOLDOWN
                        local crossTime = OUTSIDE_PROBE.CROSS_TIMEOUT
                        local navPath = bot.nav and bot.nav.path
                        if navPath and #navPath >= 1 then
                            local pathLen = flat(feet, navPath[1])
                            for i = 2, #navPath do
                                pathLen += flat(navPath[i - 1], navPath[i])
                            end
                            crossTime = math.clamp(pathLen / OUTSIDE_PROBE.CROSS_MIN_SPEED,
                                OUTSIDE_PROBE.CROSS_TIMEOUT, OUTSIDE_PROBE.CROSS_TIMEOUT_MAX)
                        end
                        flag.outsideProbeCrossGoal = readyGoal
                        flag.outsideProbeCrossUntil = Clock.now + crossTime
                        flag.outsideProbeCrossTickAt = Clock.now
                        flag.outsideProbeCrossSourceKey = crossSourceKey
                        flag.outsideProbeCrossWitness = crossWitness
                        flag.outsideProbeSideCheckAt = 0.0
                        flag.outsideProbeSideCheckX = nil
                        flag.outsideProbeSideCheckZ = nil
                    end
                end
            else
                flag.disconnectedGoal = nil
                flag.roofRecheckFc = nil
                flag.roofRecheckAt = nil
            end
        elseif resultState == "partial" then
            -- Partial path still makes progress toward a possible off-mesh link: keep the probe guard active.
        elseif resultState == "failed" then
            if flag.outsideProbeFallback ~= nil and restoreOutsideRoofProbe(bot, flag, team, teamRoofBadY, false, feet) then
                -- Resumed same-side patrol with cooldown; keep shared BadGoals untouched.
            else
                local curFc = p.key and floorCache[p.key] or nil
                if curFc and team and flat(curFc, p.position) < 2.0 and curFc.roofBadY and curFc.roofBadUntil
                    and (flag.roofRecheckFc ~= curFc or Clock.now >= (flag.roofRecheckAt or 0)) then
                    flag.roofRecheckFc = curFc
                    flag.roofRecheckAt = Clock.now + NO_SURFACE_RETRY
                end
                flag.outsideProbeFallback = nil
                flag.outsideProbeStartedAt = nil
                flag.outsideProbeTickAt = 0.0
                flag.outsideProbeDispatched = false
                flag.outsideProbeSourceKey = nil
                flag.outsideProbeWitness = nil
                flag.outsideProbeCrossGoal = nil
                flag.outsideProbeCrossUntil = 0.0
                flag.outsideProbeCrossTickAt = 0.0
                flag.outsideProbeCrossSourceKey = nil
                flag.outsideProbeCrossWitness = nil
                flag.outsideProbeLinkKey = nil
                flag.outsideProbeLinkExitIdx = nil
                flag.outsideProbeLinkPath = nil
                flag.outsideProbeLinkEntry = nil
                flag.outsideProbeLinkExit = nil
                flag.outsideProbeLinkEntered = false
                flag.outsideProbeLinkCheckAt = 0.0
                flag.outsideProbeLinkCheckX = nil
                flag.outsideProbeLinkCheckZ = nil
                flag.outsideProbeSideCheckAt = 0.0
                flag.outsideProbeSideCheckX = nil
                flag.outsideProbeSideCheckZ = nil
                if flag.outsideProbeFor == p.key then
                    flag.outsideProbeAt = Clock.now + OUTSIDE_PROBE.COOLDOWN
                end
                flag.goal = nil
                flag.disconnectedGoal = nil
                enterNoGoalFallback(p, flag, feet, radius, team, inside, inWater, true, false)
            end
        end
    elseif flag.disconnectedGoal and flag.goal == flag.disconnectedGoal and flag.outsideProbeStartedAt then
        if flag.outsideProbeDispatched and bot.nav ~= nil and bot.nav.goalOwner ~= flag then
            -- Another task cancelled or replaced the in-flight probe; restart the wait budget for re-dispatch.
            flag.outsideProbeStartedAt = Clock.now
            flag.outsideProbeTickAt = Clock.now
            flag.outsideProbeDispatched = false
        elseif flag.reinfStaging == p.key or flag.reinfRetreating then
            -- Pause the probe timeout while staging at or retreating from a reinforcement perimeter so
            -- NavigateTo skips do not falsely expire and ban valid capture targets.
            local lastProbeTick = flag.outsideProbeTickAt or 0.0
            local pauseStep = lastProbeTick > 0.0 and math.max(0.0, Clock.now - lastProbeTick) or deltaTime
            flag.outsideProbeStartedAt = flag.outsideProbeStartedAt + pauseStep
            flag.outsideProbeTickAt = Clock.now
        else
            local lastProbeTick = flag.outsideProbeTickAt or 0.0
            if lastProbeTick > 0.0 then
                local pauseGap = Clock.now - lastProbeTick
                if pauseGap > OUTSIDE_PROBE.CROSS_PAUSE_GAP then
                    flag.outsideProbeStartedAt = flag.outsideProbeStartedAt + pauseGap
                end
            end
            flag.outsideProbeTickAt = Clock.now
        end
        if flag.reinfStaging ~= p.key and not flag.reinfRetreating
            and (Clock.now - flag.outsideProbeStartedAt) >= OUTSIDE_PROBE.TIMEOUT then
            if not restoreOutsideRoofProbe(bot, flag, team, teamRoofBadY, true, feet) then
                flag.goal = nil
                enterNoGoalFallback(p, flag, feet, radius, team, inside, inWater, true, false)
            end
        end
    end
    -- Online two-floor and capture-polygon learning: record dry on-mesh Points.IsInside positions so patrol/approach
    -- picks spread across the true capture zone, and learn lower floors >= 3 m below topY for multi-floor splitting.
    if inside and not inWater then
        if (flag.disconnectedGoal ~= nil and flag.goal == flag.disconnectedGoal)
            or (flag.outsideProbeCrossGoal ~= nil and flag.goal == flag.outsideProbeCrossGoal)
            or (flag.outsideProbeStageEntry ~= nil and flag.goal == flag.outsideProbeStageEntry) then
            cancelProbeNav(bot, flag.disconnectedGoal or flag.outsideProbeCrossGoal or flag.outsideProbeStageEntry, true)
            flag.goal = feet
            flag.slopePatrolGoal = nil
            flag.patrolling = true
            flag.patrolTimer = 0
        end
        flag.outsideProbeFor = nil
        flag.outsideProbeAt = 0.0
        flag.outsideProbeFallback = nil
        flag.outsideProbeStartedAt = nil
        flag.outsideProbeTickAt = 0.0
        flag.outsideProbeDispatched = false
        flag.outsideProbeRound = 1
        flag.outsideProbeRoundUntil = 0.0
        flag.outsideProbeWave = 0
        flag.outsideProbeBannedRejects = 0
        flag.outsideProbeTriedRound = nil
        flag.outsideProbeTriedCount = 0
        flag.outsideProbeWitnessSpots = nil
        flag.outsideProbeWitnessVer = -1
        flag.outsideProbeTriedWitnesses = nil
        flag.outsideProbeTriedWitnessCount = 0
        flag.outsideProbeSourceKey = nil
        flag.outsideProbeWitness = nil
        flag.outsideProbeCrossGoal = nil
        flag.outsideProbeCrossUntil = 0.0
        flag.outsideProbeCrossTickAt = 0.0
        flag.outsideProbeCrossSourceKey = nil
        flag.outsideProbeCrossWitness = nil
        flag.outsideProbeStageEntry = nil
        flag.outsideProbeStageTarget = nil
        flag.outsideProbeStageSourceKey = nil
        flag.outsideProbeStageFallback = nil
        flag.outsideProbeStageUntil = 0.0
        flag.outsideProbeStageTickAt = 0.0
        flag.outsideProbeLinkKey = nil
        flag.outsideProbeLinkExitIdx = nil
        flag.outsideProbeLinkPath = nil
        flag.outsideProbeLinkEntry = nil
        flag.outsideProbeLinkExit = nil
        flag.outsideProbeLinkEntered = false
        flag.outsideProbeLinkCheckAt = 0.0
        flag.outsideProbeLinkCheckX = nil
        flag.outsideProbeLinkCheckZ = nil
        flag.outsideProbeFailedLinks = nil
        flag.outsideProbeFailedTargets = nil
        flag.outsideProbeBanExhausted = nil
        flag.outsideProbeBanExhaustSpots = nil
        flag.outsideProbeBanExhaustVer = -1
        flag.outsideProbeBanExhaustSkipped = nil
        flag.outsideProbeBanExhaustLinks = nil
        flag.outsideProbeSideCheckAt = 0.0
        flag.outsideProbeSideCheckX = nil
        flag.outsideProbeSideCheckZ = nil
        clearOutsideProbeScan(flag, true)
        flag.disconnectedGoal = nil
        flag.supportReadySince = nil
        flag.supportReadyTickAt = 0.0
    end
    if inside then
        flag.captureProgressFor = nil
        flag.captureProgressAt = 0.0
    end
    if inside and not inWater and not Water.IsDeep(feet) and p.key then
        local fc = floorCache[p.key]
        if fc and flat(fc, p.position) < 2.0 then
            local curRoofBadY = activeRoofBadY(fc, team)
            recordInsideSpot(fc, flag, p, feet, curRoofBadY, team)
            if fc.topY and feet.y <= fc.topY - 3.0 and feet.y >= fc.topY - 11.0 then
                if not fc.lowerY then
                    Stats.Add("navMultiFloorLearned")
                end
                fc.lowerY = feet.y
                fc.at = Clock.now
            end
        end
    end
    -- Combined-arms squad support signal (smoke barrage / sector artillery / V-1 crater surge):
    -- accessed through `tick.reinf` so Conquest adds zero module-level LuaJIT upvalues.
    local reinfPush = (tick and tick.reinf and tick.reinf.PushSignal)
        and tick.reinf.PushSignal(bot, feet, p.key) or nil

    -- V-1 incoming staging or artillery/V-1 caller self-safety runs before goal-less early returns,
    -- shouldSupport, and flank logic so holds or approach paths never trap a caller inside its own blast.
    local retreatOwner = flag.reinfRetreatOwner or "reinfRetreat"
    if reinfPush and reinfPush.stageRing ~= nil and reinfPush.target ~= nil and not inWater
        and (reinfPush.isCaller or not inside) then
        local targetDist = flat(reinfPush.target, feet)
        local safeDist = reinfPush.stageRing + reinfPush.retreatMargin
        local retreatExitDist = reinfPush.stageRing + reinfPush.retreatExitPad
        local needRetreat = reinfPush.isCaller and reinfPush.retreatDist ~= nil
            and (targetDist < reinfPush.retreatDist or (flag.reinfRetreating and targetDist < retreatExitDist))
        if needRetreat then
            flag.reinfStaging = nil
            flag.reinfRetreating = true
            flag.supportReadySince = nil
            flag.supportReadyTickAt = 0.0
            if flag.supportFor ~= nil then
                flag.supportFor = nil
                if bot.nav ~= nil and bot.nav.goalOwner == flag.supportOwner and Navigator.ResetTask then
                    Navigator.ResetTask(bot, nil)
                end
            end
            local tol = reinfPush.retreatTol
            local spot = flag.reinfRetreatSpot
            local sameTarget = flag.reinfRetreatTargetX ~= nil and flag.reinfRetreatTargetZ ~= nil
                and math.abs(flag.reinfRetreatTargetX - reinfPush.target.x) <= tol
                and math.abs(flag.reinfRetreatTargetZ - reinfPush.target.z) <= tol
            local nav = bot.nav
            if sameTarget and spot ~= nil and nav ~= nil and nav.goalOwner == retreatOwner then
                local navFailed = nav.failed or 0
                local failBase = flag.reinfRetreatFailBase or 0
                if navFailed < failBase then
                    flag.reinfRetreatFailBase = navFailed
                    failBase = navFailed
                end
                if nav.stuck or navFailed > failBase then
                    flag.reinfRetreatNeedsRepick = true
                end
            end
            local wantRepick = (not sameTarget)
                or (Clock.now >= (flag.reinfRetreatPickAt or 0.0)
                    and (spot == nil or flag.reinfRetreatNeedsRepick or flat(spot, feet) < tol))
            if wantRepick then
                local RETREAT_FAN_DIRS = 5 -- outward/lateral bearings (0, +/-45, +/-90 deg)
                local RETREAT_FAN_OCTANTS = 8 -- 45 deg angular step denominator
                local RETREAT_MIN_TARGET_DIST = 0.1 -- m; fallback to facing vector when standing on ground zero
                local stalledAtCloseSpot = sameTarget and spot ~= nil
                    and targetDist < (flag.reinfRetreatStartDist or 0.0) + reinfPush.retreatMinGain
                local failedPrev = sameTarget and spot ~= nil and (flag.reinfRetreatNeedsRepick or stalledAtCloseSpot)
                local skipStep = failedPrev and flag.reinfRetreatCursor or -1
                local startCursor = failedPrev and (((flag.reinfRetreatCursor or 0) + 1) % RETREAT_FAN_DIRS) or 0
                if Navigator.ResetTask then
                    Navigator.ResetTask(bot, retreatOwner)
                end
                flag.reinfRetreatPickAt = Clock.now + reinfPush.retreatCooldown
                flag.reinfRetreatNeedsRepick = false
                flag.reinfRetreatStartDist = targetDist
                flag.reinfRetreatFailBase = (nav ~= nil and nav.goalOwner == retreatOwner) and (nav.failed or 0) or 0
                local dx = feet.x - reinfPush.target.x
                local dz = feet.z - reinfPush.target.z
                local rx, rz
                if targetDist > RETREAT_MIN_TARGET_DIST then
                    rx, rz = dx / targetDist, dz / targetDist
                else
                    local fwd = transform.forward
                    local fx, fz = -(fwd and fwd.x or 0.0), -(fwd and fwd.z or 1.0)
                    local fl = math.sqrt(fx * fx + fz * fz)
                    if fl > 1e-3 then
                        rx, rz = fx / fl, fz / fl
                    else
                        rx, rz = 0.0, -1.0
                    end
                end
                local bestSpot, bestDist, chosenStep = nil, targetDist + reinfPush.retreatMinGain, nil
                local nearSpot, nearDist, nearStep = nil, targetDist + reinfPush.retreatMinGain, nil
                local navAvail = NavMesh and NavMesh.IsAvailable and NavMesh:IsAvailable() and NavMesh.Snap
                local fanStep = TWO_PI / RETREAT_FAN_OCTANTS
                for offset = 0, RETREAT_FAN_DIRS - 1 do
                    local step = (startCursor + offset) % RETREAT_FAN_DIRS
                    if step ~= skipStep then
                        local sign = (step % 2 == 1) and 1 or -1
                        local mult = math.floor((step + 1) / 2)
                        local ang = step == 0 and 0.0 or (sign * mult * fanStep)
                        local c, s = math.cos(ang), math.sin(ang)
                        local bx, bz = rx * c - rz * s, rx * s + rz * c
                        local raw = vector.create(reinfPush.target.x + bx * safeDist, feet.y, reinfPush.target.z + bz * safeDist)
                        if not outsideArea(raw, team) then
                            local cand = raw
                            if navAvail then
                                cand = NavMesh:Snap(raw)
                            end
                            if cand and not outsideArea(cand, team) and not (Water.IsDeep and Water.IsDeep(cand)) then
                                local cd = flat(cand, reinfPush.target)
                                if flat(cand, feet) >= tol then
                                    if cd >= safeDist - tol then
                                        bestSpot = cand
                                        chosenStep = step
                                        break
                                    elseif cd > bestDist then
                                        bestDist = cd
                                        bestSpot = cand
                                        chosenStep = step
                                    end
                                elseif cd > nearDist then
                                    nearDist = cd
                                    nearSpot = cand
                                    nearStep = step
                                end
                            end
                        end
                    end
                end
                spot = bestSpot or nearSpot
                flag.reinfRetreatSpot = spot
                flag.reinfRetreatCursor = chosenStep or nearStep or startCursor
                flag.reinfRetreatTargetX = reinfPush.target.x
                flag.reinfRetreatTargetZ = reinfPush.target.z
            end
            bot.objective.activity = string.format("clearing %s blast on %s (%.0f m)", tostring(reinfPush.role), p.name, targetDist)
            Stats.Add("reinfStageHoldTicks")
            if spot then
                Navigator.NavigateTo(bot, transform, spot, deltaTime, true, true, retreatOwner)
            else
                Steering.Face(bot, transform, reinfPush.target.x - feet.x, reinfPush.target.z - feet.z, deltaTime)
            end
            return
        end
        local exitedRetreat = flag.reinfRetreating == true
        if exitedRetreat and bot.nav ~= nil and bot.nav.goalOwner == retreatOwner and Navigator.ResetTask then
            Navigator.ResetTask(bot, nil)
        end
        flag.reinfRetreating = nil
        flag.reinfRetreatSpot = nil
        flag.reinfRetreatTargetX = nil
        flag.reinfRetreatTargetZ = nil
        flag.reinfRetreatPickAt = 0.0
        flag.reinfRetreatCursor = 0
        flag.reinfRetreatStartDist = 0.0
        flag.reinfRetreatFailBase = 0
        flag.reinfRetreatNeedsRepick = false
        local holdLimit = (flag.reinfStaging == p.key or exitedRetreat)
            and (reinfPush.stageRing + reinfPush.stageHyst) or reinfPush.stageRing
        local dest = flag.goal or p.position
        local approachingBlast = dest == nil
        if not approachingBlast then
            local dxD, dzD = dest.x - feet.x, dest.z - feet.z
            local dxT, dzT = reinfPush.target.x - feet.x, reinfPush.target.z - feet.z
            approachingBlast = flat(dest, reinfPush.target) <= holdLimit or (dxD * dxT + dzD * dzT) > 0.0
        end
        if targetDist <= holdLimit and approachingBlast then
            flag.reinfStaging = p.key
            flag.supportReadySince = nil
            flag.supportReadyTickAt = 0.0
            if flag.supportFor ~= nil then
                flag.supportFor = nil
                if bot.nav ~= nil and bot.nav.goalOwner == flag.supportOwner and Navigator.ResetTask then
                    Navigator.ResetTask(bot, nil)
                end
            end
            bot.objective.activity = string.format("staging for %s on %s (%.0f m)", tostring(reinfPush.role), p.name, targetDist)
            Steering.Face(bot, transform, reinfPush.target.x - feet.x, reinfPush.target.z - feet.z, deltaTime)
            Stats.Add("reinfStageHoldTicks")
            return
        end
        flag.reinfStaging = nil
    else
        if flag.reinfRetreating and bot.nav ~= nil and bot.nav.goalOwner == retreatOwner and Navigator.ResetTask then
            Navigator.ResetTask(bot, nil)
        end
        flag.reinfStaging = nil
        flag.reinfRetreating = nil
        flag.reinfRetreatSpot = nil
        flag.reinfRetreatTargetX = nil
        flag.reinfRetreatTargetZ = nil
        flag.reinfRetreatPickAt = 0.0
        flag.reinfRetreatCursor = 0
        flag.reinfRetreatStartDist = 0.0
        flag.reinfRetreatFailBase = 0
        flag.reinfRetreatNeedsRepick = false
    end
    local goal = flag.goal
    if not goal then
        flag.supportReadySince = nil
        flag.supportReadyTickAt = 0.0
        runPendingClosestApproach(p, flag, feet, radius, team, inside, inWater)
        if flag.approach and (not inside or inWater) then
            local blocked = flag.badGoalVersion ~= BadGoals.version and BadGoals.Near(flag.approach)
            flag.badGoalVersion = BadGoals.version
            local approachProbe = flag.approachProbe == true
            local approachFailed = false
            if approachProbe and bot.nav and bot.nav.lastResultGoal == flag.approach then
                local resultState = bot.nav.lastResultState
                bot.nav.lastResultGoal = nil
                bot.nav.lastResultState = nil
                bot.nav.lastResultEnd = nil
                if resultState == "ready" then
                    flag.approachProbe = false
                    approachProbe = false
                elseif resultState == "failed" then
                    approachFailed = true
                end
            end
            if not blocked and not approachFailed and flat(flag.approach, feet) > APPROACH_ARRIVAL
                and not outsideArea(flag.approach, team) then
                local nav = bot.nav
                if nav and approachProbe then
                    nav.probeGoal = flag.approach
                    nav.probeCrossing = false
                end
                if not inside then
                    flag.captureProgressFor = p.key
                    flag.captureProgressAt = Clock.now
                end
                Navigator.NavigateTo(bot, transform, flag.approach, deltaTime, true, false, flag)
                if nav then
                    nav.probeGoal = nil
                    nav.probeCrossing = false
                end
                return
            end
            if flag.approachFromClosest and not blocked and not outsideArea(flag.approach, team) then
                flag.lastApproachPos = flag.approach
                flag.closestApproachPending = p.key
            end
            flag.approach = nil
            flag.approachFromClosest = false
            flag.approachProbe = false
            if flag.closestApproachPending ~= p.key then
                flag.timer = 0
            end
        end
        if not inside and not flag.approach and flag.closestApproachPending ~= p.key then
            local failed = floorCache[p.key]
            if failed and flag.localNoFloor then
                flag.failedLocal = flag.failedLocal or {}
                local prev = flag.failedLocal[p.key]
                if not prev or prev.fc ~= failed or Clock.now >= prev.untilAt then
                    local untilAt = (flag.badGoalRepickAt and flag.badGoalRepickAt > Clock.now)
                        and flag.badGoalRepickAt or (Clock.now + NO_SURFACE_RETRY)
                    local failVer = flag.localNoFloorVer or ((failed.teamFloorVer and team and failed.teamFloorVer[team]) or 0)
                    flag.failedLocal[p.key] = { fc = failed, untilAt = untilAt, ver = failVer }
                    if flag.rescuing then
                        Stats.Add("flagRescuesWithoutApproach")
                    end
                end
            elseif failed and floorMissingForTeam(failed, team, p) and flag.failedApproaches[p.key] ~= failed then
                flag.failedApproaches[p.key] = failed
                if flag.rescuing then
                    Stats.Add("flagRescuesWithoutApproach")
                end
            end
        end
        flag.captureProgressFor = nil
        flag.captureProgressAt = 0.0
        if Steering.Hold then
            Steering.Hold(bot)
        end
        return
    end
    local distance = flat(goal, feet)
    local centreDistance = flat(p.position, feet)

    -- Enough teammates inside an unsecured flag (MaxCaptureMultiplier): only park close extra bots briefly on a wider
    -- perimeter (never trap bots in water, outside an already-owned flag, or 3 radii away). Require sustained eligibility
    -- before entering support so periodic roster oscillations do not cancel in-flight paths.
    local supportOwner = flag.supportOwner or "support"
    local shouldSupport = false
    local supportMates = 0
    if not inWater and not inside and not Points.Secured(p, team) then
        supportMates = tick.insideByTeam[p.key] and tick.insideByTeam[p.key][team] or 0
        shouldSupport = supportMates >= p.maxCapture and centreDistance < radius * 1.8
        if shouldSupport and reinfPush and reinfPush.bypassSupportHold then
            shouldSupport = false
            Stats.Add("reinfSurgeSupportBypass")
        end
    end
    if shouldSupport then
        local enteringSupport = flag.supportFor ~= p.key
        local supportReady = not enteringSupport
        if enteringSupport then
            local nav = bot.nav
            local recentFlagAdvance = flag.captureProgressFor == p.key
                and flag.captureProgressAt ~= nil
                and Clock.now >= flag.captureProgressAt
                and (Clock.now - flag.captureProgressAt) <= OUTSIDE_PROBE.HANDOFF_GRACE
            local hasActiveFlagNav = (flag.disconnectedGoal ~= nil and flag.goal == flag.disconnectedGoal
                and flag.outsideProbeStartedAt ~= nil)
                or (flag.outsideProbeCrossGoal ~= nil and flag.goal == flag.outsideProbeCrossGoal)
                or (flag.outsideProbeStageEntry ~= nil and flag.goal == flag.outsideProbeStageEntry)
                or recentFlagAdvance
                or (nav ~= nil
                    and ((nav.request ~= nil and nav.request ~= 0 and (nav.requestOwner == flag or nav.goalOwner == flag))
                        or (nav.goalOwner == flag
                            and (nav.goal ~= nil
                                or (nav.path ~= nil and #nav.path > 0 and (nav.index or 1) <= #nav.path)))))
            if hasActiveFlagNav then
                local lastReadyTick = flag.supportReadyTickAt or 0.0
                if flag.supportReadySince == nil or lastReadyTick <= 0.0
                    or (Clock.now - lastReadyTick) > OUTSIDE_PROBE.CROSS_PAUSE_GAP then
                    flag.supportReadySince = Clock.now
                end
                flag.supportReadyTickAt = Clock.now
                supportReady = (Clock.now - flag.supportReadySince) >= OUTSIDE_PROBE.SUPPORT_ENTER_HOLD
            else
                flag.supportReadySince = nil
                flag.supportReadyTickAt = 0.0
                supportReady = true
            end
        end
        if supportReady then
            flag.supportTimer -= deltaTime
            if enteringSupport or flag.supportTimer <= 0 then
                flag.supportFor = p.key
                flag.supportTimer = 4 + math.random() * 3
                pickSupportSpot(flag, p, feet)
                Stats.Add("supportSpots")
                Log.Limited("support spot", string.format("%s (team %d): %d teammates already inside %s (MaxCaptureMultiplier %d) - support spot %.1f m from it, outside the area",
                    bot.name, team, supportMates, p.name, p.maxCapture, flat(flag.supportSpot, p.position)))
            end
            if enteringSupport then
                flag.captureProgressFor = nil
                flag.captureProgressAt = 0.0
                local wasOutsideProbe = (flag.disconnectedGoal ~= nil and flag.goal == flag.disconnectedGoal
                    and flag.outsideProbeStartedAt ~= nil)
                    or (flag.outsideProbeCrossGoal ~= nil and flag.goal == flag.outsideProbeCrossGoal)
                    or (flag.outsideProbeStageEntry ~= nil and flag.goal == flag.outsideProbeStageEntry)
                local probeFallback = flag.outsideProbeFallback or flag.outsideProbeStageFallback
                if wasOutsideProbe then
                    if not Water.IsDeep(feet) and not outsideArea(feet, team)
                        and not BadGoals.Near(feet) and (not teamRoofBadY or feet.y <= teamRoofBadY - ROOF_SKIP_DY) then
                        flag.goal = feet
                        flag.patrolling = true
                        flag.patrolTimer = 0
                    elseif probeFallback and not Water.IsDeep(probeFallback) and not outsideArea(probeFallback, team)
                        and not BadGoals.Near(probeFallback) and (not teamRoofBadY or probeFallback.y <= teamRoofBadY - ROOF_SKIP_DY) then
                        flag.goal = probeFallback
                        flag.patrolling = true
                        flag.patrolTimer = 0
                    else
                        flag.goalFor = nil
                    end
                    if flag.outsideProbeFor == p.key then
                        flag.outsideProbeAt = math.min(flag.outsideProbeAt or Clock.now, Clock.now)
                    end
                    if flag.outsideProbeStartedAt ~= nil then
                        flag.disconnectedGoal = nil
                    end
                end
                flag.outsideProbeFallback = nil
                flag.outsideProbeStartedAt = nil
                flag.outsideProbeTickAt = 0.0
                flag.outsideProbeDispatched = false
                flag.outsideProbeSourceKey = nil
                flag.outsideProbeWitness = nil
                flag.outsideProbeCrossGoal = nil
                flag.outsideProbeCrossUntil = 0.0
                flag.outsideProbeCrossTickAt = 0.0
                flag.outsideProbeCrossSourceKey = nil
                flag.outsideProbeCrossWitness = nil
                flag.outsideProbeStageEntry = nil
                flag.outsideProbeStageTarget = nil
                flag.outsideProbeStageSourceKey = nil
                flag.outsideProbeStageFallback = nil
                flag.outsideProbeStageUntil = 0.0
                flag.outsideProbeStageTickAt = 0.0
                flag.outsideProbeLinkKey = nil
                flag.outsideProbeLinkExitIdx = nil
                flag.outsideProbeLinkPath = nil
                flag.outsideProbeLinkEntry = nil
                flag.outsideProbeLinkExit = nil
                flag.outsideProbeLinkEntered = false
                flag.outsideProbeLinkCheckAt = 0.0
                flag.outsideProbeLinkCheckX = nil
                flag.outsideProbeLinkCheckZ = nil
                flag.outsideProbeSideCheckAt = 0.0
                flag.outsideProbeSideCheckX = nil
                flag.outsideProbeSideCheckZ = nil
                clearOutsideProbeScan(flag, false)
                flag.slopePatrolGoal = nil
                if Navigator.ResetTask then
                    Navigator.ResetTask(bot, supportOwner)
                end
            end
            bot.objective.activity = "support outside " .. p.name
            if flat(flag.supportSpot, feet) > 2.5 then
                Navigator.NavigateTo(bot, transform, flag.supportSpot, deltaTime, centreDistance > radius * 1.4, false, supportOwner)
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
    else
        flag.supportReadySince = nil
        flag.supportReadyTickAt = 0.0
    end
    if flag.supportFor ~= nil then
        flag.supportFor = nil
        flag.outsideProbeLinkKey = nil
        flag.outsideProbeLinkExitIdx = nil
        flag.outsideProbeLinkPath = nil
        flag.outsideProbeLinkEntry = nil
        flag.outsideProbeLinkExit = nil
        flag.outsideProbeLinkEntered = false
        flag.outsideProbeLinkCheckAt = 0.0
        flag.outsideProbeLinkCheckX = nil
        flag.outsideProbeLinkCheckZ = nil
        if bot.nav and bot.nav.goalOwner == supportOwner and Navigator.ResetTask then
            Navigator.ResetTask(bot, nil)
        end
    end

    -- Under or over the goal on another level: flatten to feet.y only when actually capturing on dry ground (inside);
    -- when not inside (e.g. under a high bridge or in a river below a flag), never pretend the bot arrived below it —
    -- repick a fresh bridge/approach spot after 8 s on dry land, and keep swimming out when in water.
    local dyGoal = math.abs(feet.y - goal.y)
    local verifiedSlopeGoal = inside and flag.slopePatrolGoal ~= nil and goal == flag.slopePatrolGoal
        and not isBotIndoors(flag, feet)
        and (distance > 2.5 or dyGoal < 3)
        and dyGoal <= math.max(OUTDOOR_PATROL_MIN_DY, distance * OUTDOOR_PATROL_SLOPE) + 1.0
    if inside and flag.slopePatrolGoal ~= nil and goal == flag.slopePatrolGoal then
        local dropSlope = false
        local nav = bot.nav
        if nav and nav.path and #nav.path > 0 and (nav.pathCallerGoal == goal or nav.pathGoal == goal) then
            -- Never follow an inside-zone slope patrol path that detours outside the capture zone.
            local maxSq = radius * radius
            for i = math.max(1, nav.index or 1), #nav.path do
                local wp = nav.path[i]
                local wx, wz = wp.x - p.position.x, wp.z - p.position.z
                if wx * wx + wz * wz > maxSq then
                    dropSlope = true
                    break
                end
            end
        end
        if not dropSlope and not verifiedSlopeGoal then
            local stuckBoost = (nav and nav.stuck) and 2.0 or 1.0
            flag.slopeMismatchTimer = (flag.slopeMismatchTimer or 0.0) + deltaTime * stuckBoost
            if flag.slopeMismatchTimer > 2.5 then
                dropSlope = true
            end
        else
            flag.slopeMismatchTimer = 0.0
        end
        if dropSlope then
            local rejectedSlope = goal
            flag.slopePatrolGoal = nil
            flag.slopeMismatchTimer = 0.0
            flag.defenseCover = false
            flag.patrolTimer = 0.0
            verifiedSlopeGoal = false
            markTaken(rejectedSlope)
            flag.goal = feet
            goal = feet
            distance = 0
            dyGoal = 0
            if Navigator.ResetTask then
                Navigator.ResetTask(bot, flag)
            end
        end
    else
        flag.slopeMismatchTimer = 0.0
    end
    local sameLevel = dyGoal < 3 or verifiedSlopeGoal
    local mismatchRange = math.max(5.0, radius * 0.40)
    local activeOutsideProbe = flag.disconnectedGoal ~= nil and flag.goal == flag.disconnectedGoal
        and flag.outsideProbeStartedAt ~= nil
    if not sameLevel and distance < mismatchRange and not inWater and not activeOutsideProbe then
        local stuckBoost = (bot.nav and bot.nav.stuck) and 2.0 or 1.0
        flag.levelMismatchTimer += deltaTime * stuckBoost
        if inside and not Water.IsDeep(feet) and flag.levelMismatchTimer > 2.5 then
            flag.goal = vector.create(goal.x, feet.y, goal.z)
            flag.slopePatrolGoal = nil
            goal = flag.goal
            dyGoal = 0
            flag.levelMismatchTimer = 0
            sameLevel = true
        elseif not inside and flag.levelMismatchTimer > 8.0 then
            local repickedDisconnected = flag.disconnectedGoal ~= nil and flag.goal == flag.disconnectedGoal
            local repickedCross = flag.outsideProbeCrossGoal ~= nil and flag.goal == flag.outsideProbeCrossGoal
            local repickedStage = flag.outsideProbeStageEntry ~= nil and flag.goal == flag.outsideProbeStageEntry
            local repickedProbeGoal = (repickedDisconnected and flag.disconnectedGoal)
                or (repickedCross and flag.outsideProbeCrossGoal)
                or (repickedStage and flag.outsideProbeStageEntry) or nil
            if repickedProbeGoal ~= nil then
                cancelProbeNav(bot, repickedProbeGoal, true)
                flag.disconnectedGoal = nil
                flag.outsideProbeFallback = nil
                flag.outsideProbeStartedAt = nil
                flag.outsideProbeTickAt = 0.0
                flag.outsideProbeDispatched = false
                flag.outsideProbeSourceKey = nil
                flag.outsideProbeWitness = nil
                if flag.outsideProbeFor == p.key
                    and (repickedDisconnected or (flag.outsideProbeAt or 0) <= Clock.now) then
                    flag.outsideProbeAt = Clock.now + OUTSIDE_PROBE.COOLDOWN
                end
            end
            flag.outsideProbeCrossGoal = nil
            flag.outsideProbeCrossUntil = 0.0
            flag.outsideProbeCrossTickAt = 0.0
            flag.outsideProbeCrossSourceKey = nil
            flag.outsideProbeCrossWitness = nil
            flag.outsideProbeStageEntry = nil
            flag.outsideProbeStageTarget = nil
            flag.outsideProbeStageSourceKey = nil
            flag.outsideProbeStageFallback = nil
            flag.outsideProbeStageUntil = 0.0
            flag.outsideProbeStageTickAt = 0.0
            flag.outsideProbeLinkKey = nil
            flag.outsideProbeLinkExitIdx = nil
            flag.outsideProbeLinkPath = nil
            flag.outsideProbeLinkEntry = nil
            flag.outsideProbeLinkExit = nil
            flag.outsideProbeLinkEntered = false
            flag.outsideProbeLinkCheckAt = 0.0
            flag.outsideProbeLinkCheckX = nil
            flag.outsideProbeLinkCheckZ = nil
            flag.outsideProbeSideCheckAt = 0.0
            flag.outsideProbeSideCheckX = nil
            flag.outsideProbeSideCheckZ = nil
            local angle = math.random() * TWO_PI
            local fraction = APPROACH_SPREAD_FRAC * math.sqrt(math.random())
            flag.offsetX = math.cos(angle) * fraction
            flag.offsetZ = math.sin(angle) * fraction
            flag.goalFor = nil
            flag.slopePatrolGoal = nil
            flag.levelMismatchTimer = 0
            if bot.nav then
                bot.nav.stuck = true
            end
            Stats.Add("flagLevelRepicks")
            if repickedProbeGoal ~= nil then
                if Steering.Hold then
                    Steering.Hold(bot)
                end
                return
            end
        end
    else
        flag.levelMismatchTimer = 0
    end
    -- Before arriving the centre region counts too; while patrolling or probing a disconnected goal, walk to the spot.
    local probingDisconnected = flag.disconnectedGoal ~= nil and flag.disconnectedGoal == goal and not inside
    local stagingLink = false
    if flag.outsideProbeStageEntry ~= nil then
        local stageFailed = bot.nav ~= nil and bot.nav.lastResultGoal == flag.outsideProbeStageEntry
            and bot.nav.lastResultState == "failed"
        if flag.outsideProbeStageEntry ~= goal or inside then
            flag.outsideProbeStageEntry = nil
            flag.outsideProbeStageTarget = nil
            flag.outsideProbeStageSourceKey = nil
            flag.outsideProbeStageFallback = nil
            flag.outsideProbeStageUntil = 0.0
            flag.outsideProbeStageTickAt = 0.0
        elseif distance <= OUTSIDE_PROBE.STAGE_ARRIVE and dyGoal < 3 then
            local stageTarget = flag.outsideProbeStageTarget
            local stageSourceKey = flag.outsideProbeStageSourceKey
            local stageFallback = flag.outsideProbeStageFallback
            flag.outsideProbeStageEntry = nil
            flag.outsideProbeStageTarget = nil
            flag.outsideProbeStageSourceKey = nil
            flag.outsideProbeStageFallback = nil
            flag.outsideProbeStageUntil = 0.0
            flag.outsideProbeStageTickAt = 0.0
            if stageTarget and not Water.IsDeep(stageTarget) and not outsideArea(stageTarget, team)
                and not BadGoals.Near(stageTarget) and (not teamRoofBadY or stageTarget.y <= teamRoofBadY - ROOF_SKIP_DY) then
                local validFeet = not inWater and not Water.IsDeep(feet) and not outsideArea(feet, team)
                    and not BadGoals.Near(feet) and (not teamRoofBadY or feet.y <= teamRoofBadY - ROOF_SKIP_DY)
                flag.outsideProbeFallback = validFeet and feet or stageFallback or feet
                flag.outsideProbeStartedAt = Clock.now
                flag.outsideProbeTickAt = Clock.now
                flag.outsideProbeDispatched = false
                flag.outsideProbeSourceKey = stageSourceKey
                flag.outsideProbeWitness = nil
                flag.outsideProbeCrossSourceKey = nil
                flag.outsideProbeCrossWitness = nil
                flag.outsideProbeLinkKey = nil
                flag.outsideProbeLinkExitIdx = nil
                flag.outsideProbeLinkPath = nil
                flag.outsideProbeLinkEntry = nil
                flag.outsideProbeLinkExit = nil
                flag.outsideProbeLinkEntered = false
                flag.outsideProbeLinkCheckAt = 0.0
                flag.outsideProbeLinkCheckX = nil
                flag.outsideProbeLinkCheckZ = nil
                flag.outsideProbeAt = Clock.now + OUTSIDE_PROBE.COOLDOWN
                flag.goal = stageTarget
                flag.disconnectedGoal = stageTarget
                flag.slopePatrolGoal = nil
                if bot.nav then
                    local nav = bot.nav
                    if nav.request and nav.request ~= 0 and NavMesh and NavMesh.CancelPath then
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
                    end
                    nav.lastResultGoal = nil
                    nav.lastResultState = nil
                    nav.lastResultEnd = nil
                    nav.lastResultFloorLock = false
                    nav.stuck = true
                end
                goal = stageTarget
                distance = flat(goal, feet)
                dyGoal = math.abs(feet.y - goal.y)
                probingDisconnected = true
            else
                if flag.outsideProbeFor == p.key then
                    flag.outsideProbeAt = Clock.now + OUTSIDE_PROBE.COOLDOWN
                end
                if stageFallback and not Water.IsDeep(stageFallback) and not outsideArea(stageFallback, team)
                    and not BadGoals.Near(stageFallback) and (not teamRoofBadY or stageFallback.y <= teamRoofBadY - ROOF_SKIP_DY) then
                    flag.goal = stageFallback
                    flag.patrolling = true
                    goal = stageFallback
                    distance = flat(goal, feet)
                    dyGoal = math.abs(feet.y - goal.y)
                else
                    flag.goalFor = nil
                end
            end
        else
            local lastStageTick = flag.outsideProbeStageTickAt or 0.0
            if lastStageTick > 0.0 then
                local pauseGap = Clock.now - lastStageTick
                if pauseGap > OUTSIDE_PROBE.CROSS_PAUSE_GAP then
                    flag.outsideProbeStageUntil = (flag.outsideProbeStageUntil or Clock.now) + pauseGap
                end
            end
            flag.outsideProbeStageTickAt = Clock.now
            if stageFailed or Clock.now >= (flag.outsideProbeStageUntil or 0) then
                local stageFallback = flag.outsideProbeStageFallback
                noteFailedOutsideLink(flag, nil, flag.outsideProbeStageTarget, nil, flag.outsideProbeStageSourceKey)
                cancelProbeNav(bot, flag.outsideProbeStageEntry, true)
                if stageFailed and bot.nav then
                    bot.nav.lastResultGoal = nil
                    bot.nav.lastResultState = nil
                    bot.nav.lastResultEnd = nil
                    bot.nav.lastResultFloorLock = false
                end
                flag.outsideProbeStageEntry = nil
                flag.outsideProbeStageTarget = nil
                flag.outsideProbeStageSourceKey = nil
                flag.outsideProbeStageFallback = nil
                flag.outsideProbeStageUntil = 0.0
                flag.outsideProbeStageTickAt = 0.0
                flag.slopePatrolGoal = nil
                if flag.outsideProbeFor == p.key then
                    flag.outsideProbeAt = Clock.now + OUTSIDE_PROBE.COOLDOWN
                end
                if stageFallback and not Water.IsDeep(stageFallback) and not outsideArea(stageFallback, team)
                    and not BadGoals.Near(stageFallback) and (not teamRoofBadY or stageFallback.y <= teamRoofBadY - ROOF_SKIP_DY) then
                    flag.goal = stageFallback
                    flag.patrolling = true
                    flag.patrolTimer = 0
                elseif not inWater and not Water.IsDeep(feet) and not outsideArea(feet, team)
                    and not BadGoals.Near(feet) and (not teamRoofBadY or feet.y <= teamRoofBadY - ROOF_SKIP_DY) then
                    flag.goal = feet
                    flag.patrolling = true
                    flag.patrolTimer = 0
                else
                    flag.goalFor = nil
                end
                if Steering.Hold then
                    Steering.Hold(bot)
                end
                return
            else
                stagingLink = true
            end
        end
    end
    local crossingLink = false
    local advanceAfterCross = false
    if flag.outsideProbeCrossGoal ~= nil then
        if flag.outsideProbeCrossGoal == goal and not inside then
            local lastCrossTick = flag.outsideProbeCrossTickAt or 0.0
            if lastCrossTick > 0.0 then
                local pauseGap = Clock.now - lastCrossTick
                if pauseGap > OUTSIDE_PROBE.CROSS_PAUSE_GAP then
                    flag.outsideProbeCrossUntil = (flag.outsideProbeCrossUntil or Clock.now) + pauseGap
                end
            end
            flag.outsideProbeCrossTickAt = Clock.now
        end
        if bot.nav ~= nil then
            if bot.nav.lastResultGoal == flag.outsideProbeCrossGoal and bot.nav.lastResultState == "ready" then
                syncTrackedOutsideLink(flag, bot.nav, feet, true)
                bot.nav.lastResultGoal = nil
                bot.nav.lastResultState = nil
                bot.nav.lastResultEnd = nil
                bot.nav.lastResultFloorLock = false
            elseif bot.nav.goalOwner ~= nil and bot.nav.goalOwner ~= flag then
                flag.outsideProbeLinkKey = nil
                flag.outsideProbeLinkExitIdx = nil
                flag.outsideProbeLinkPath = nil
                flag.outsideProbeLinkEntry = nil
                flag.outsideProbeLinkExit = nil
                flag.outsideProbeLinkEntered = false
                flag.outsideProbeLinkCheckAt = 0.0
                flag.outsideProbeLinkCheckX = nil
                flag.outsideProbeLinkCheckZ = nil
            else
                syncTrackedOutsideLink(flag, bot.nav, feet, false)
            end
        end
        local floorLockedCross = bot.nav ~= nil and bot.nav.lastResultFloorLock == true
            and bot.nav.lastResultGoal == flag.outsideProbeCrossGoal
            and bot.nav.lastResultState == "failed"
        if flag.outsideProbeCrossGoal ~= goal or inside then
            flag.outsideProbeCrossGoal = nil
            flag.outsideProbeCrossUntil = 0.0
            flag.outsideProbeCrossTickAt = 0.0
            flag.outsideProbeCrossSourceKey = nil
            flag.outsideProbeCrossWitness = nil
            flag.outsideProbeLinkKey = nil
            flag.outsideProbeLinkExitIdx = nil
            flag.outsideProbeLinkPath = nil
            flag.outsideProbeLinkEntry = nil
            flag.outsideProbeLinkExit = nil
            flag.outsideProbeLinkEntered = false
            flag.outsideProbeLinkCheckAt = 0.0
            flag.outsideProbeLinkCheckX = nil
            flag.outsideProbeLinkCheckZ = nil
            flag.outsideProbeSideCheckAt = 0.0
            flag.outsideProbeSideCheckX = nil
            flag.outsideProbeSideCheckZ = nil
        elseif floorLockedCross then
            bot.nav.lastResultGoal = nil
            bot.nav.lastResultState = nil
            bot.nav.lastResultEnd = nil
            bot.nav.lastResultFloorLock = false
            noteFailedOutsideLink(flag, bot, nil, feet)
            cancelProbeNav(bot, flag.outsideProbeCrossGoal, true)
            flag.outsideProbeCrossGoal = nil
            flag.outsideProbeCrossUntil = 0.0
            flag.outsideProbeCrossTickAt = 0.0
            flag.outsideProbeCrossSourceKey = nil
            flag.outsideProbeCrossWitness = nil
            flag.outsideProbeSideCheckAt = 0.0
            flag.outsideProbeSideCheckX = nil
            flag.outsideProbeSideCheckZ = nil
            flag.slopePatrolGoal = nil
            if flag.outsideProbeFor == p.key then
                flag.outsideProbeAt = Clock.now + OUTSIDE_PROBE.COOLDOWN
            end
            if not inWater and not Water.IsDeep(feet) and not outsideArea(feet, team)
                and not BadGoals.Near(feet) and (not teamRoofBadY or feet.y <= teamRoofBadY - ROOF_SKIP_DY) then
                flag.goal = feet
                flag.patrolling = true
                flag.patrolTimer = 0
            else
                flag.goalFor = nil
            end
            if Steering.Hold then
                Steering.Hold(bot)
            end
            return
        elseif Clock.now >= (flag.outsideProbeCrossUntil or 0) then
            local onTargetSide = false
            if NavMesh and NavMesh.IsReachable then
                local okSide, onMeshSide = NavMesh:IsReachable(feet, goal)
                onTargetSide = onMeshSide == true and okSide == true
            end
            if onTargetSide then
                flag.outsideProbeCrossGoal = nil
                flag.outsideProbeCrossUntil = 0.0
                flag.outsideProbeCrossTickAt = 0.0
                flag.outsideProbeCrossSourceKey = nil
                flag.outsideProbeCrossWitness = nil
                flag.outsideProbeLinkKey = nil
                flag.outsideProbeLinkExitIdx = nil
                flag.outsideProbeLinkPath = nil
                flag.outsideProbeLinkEntry = nil
                flag.outsideProbeLinkExit = nil
                flag.outsideProbeLinkEntered = false
                flag.outsideProbeLinkCheckAt = 0.0
                flag.outsideProbeLinkCheckX = nil
                flag.outsideProbeLinkCheckZ = nil
                flag.outsideProbeSideCheckAt = 0.0
                flag.outsideProbeSideCheckX = nil
                flag.outsideProbeSideCheckZ = nil
                if flag.outsideProbeFor == p.key then
                    flag.outsideProbeAt = Clock.now + OUTSIDE_PROBE.COOLDOWN
                end
                advanceAfterCross = not inside
            else
                noteFailedOutsideLink(flag, bot, nil, feet)
                cancelProbeNav(bot, flag.outsideProbeCrossGoal, true)
                flag.outsideProbeCrossGoal = nil
                flag.outsideProbeCrossUntil = 0.0
                flag.outsideProbeCrossTickAt = 0.0
                flag.outsideProbeCrossSourceKey = nil
                flag.outsideProbeCrossWitness = nil
                flag.outsideProbeSideCheckAt = 0.0
                flag.outsideProbeSideCheckX = nil
                flag.outsideProbeSideCheckZ = nil
                flag.slopePatrolGoal = nil
                if flag.outsideProbeFor == p.key then
                    flag.outsideProbeAt = Clock.now + OUTSIDE_PROBE.COOLDOWN
                end
                if not inWater and not Water.IsDeep(feet) and not outsideArea(feet, team)
                    and not BadGoals.Near(feet) and (not teamRoofBadY or feet.y <= teamRoofBadY - ROOF_SKIP_DY) then
                    flag.goal = feet
                    flag.patrolling = true
                    flag.patrolTimer = 0
                else
                    flag.goalFor = nil
                end
                if Steering.Hold then
                    Steering.Hold(bot)
                end
                return
            end
        else
            crossingLink = true
        end
    end
    local arrived = not probingDisconnected and not stagingLink
        and ((distance <= 2.5 and dyGoal < 3) or (not flag.patrolling and centreDistance <= radius * 0.3))
    if arrived and crossingLink then
        local onTargetSide = false
        if NavMesh and NavMesh.IsReachable then
            local checkX, checkZ = flag.outsideProbeSideCheckX, flag.outsideProbeSideCheckZ
            local movedSq = (checkX and checkZ)
                and ((feet.x - checkX) ^ 2 + (feet.z - checkZ) ^ 2) or math.huge
            local moveThresh = OUTSIDE_PROBE.SIDE_CHECK_MOVE
            if checkX == nil or Clock.now >= (flag.outsideProbeSideCheckAt or 0)
                or movedSq >= moveThresh * moveThresh then
                flag.outsideProbeSideCheckAt = Clock.now + OUTSIDE_PROBE.SIDE_CHECK_INTERVAL
                flag.outsideProbeSideCheckX = feet.x
                flag.outsideProbeSideCheckZ = feet.z
                local okSide, onMeshSide = NavMesh:IsReachable(feet, goal)
                onTargetSide = onMeshSide == true and okSide == true
            end
        end
        if onTargetSide then
            flag.outsideProbeCrossGoal = nil
            flag.outsideProbeCrossUntil = 0.0
            flag.outsideProbeCrossTickAt = 0.0
            flag.outsideProbeCrossSourceKey = nil
            flag.outsideProbeCrossWitness = nil
            flag.outsideProbeLinkKey = nil
            flag.outsideProbeLinkExitIdx = nil
            flag.outsideProbeLinkPath = nil
            flag.outsideProbeLinkEntry = nil
            flag.outsideProbeLinkExit = nil
            flag.outsideProbeLinkEntered = false
            flag.outsideProbeLinkCheckAt = 0.0
            flag.outsideProbeLinkCheckX = nil
            flag.outsideProbeLinkCheckZ = nil
            flag.outsideProbeSideCheckAt = 0.0
            flag.outsideProbeSideCheckX = nil
            flag.outsideProbeSideCheckZ = nil
            if flag.outsideProbeFor == p.key then
                flag.outsideProbeAt = Clock.now + OUTSIDE_PROBE.COOLDOWN
            end
            crossingLink = false
            advanceAfterCross = not inside
        else
            arrived = false
        end
    end
    if advanceAfterCross and (arrived or flat(goal, p.position) > radius - 2.5) then
        -- Crossed onto the target side near a short exit landing while still outside the capture zone:
        -- advance toward a deeper in-zone spot immediately instead of holding outside on patrolTimer.
        flag.patrolling = false
        flag.patrolTimer = 0
        local nextGoal = selectFinalFlagGoal(bot, flag, p, feet, radius, team, teamRoofBadY)
        if nextGoal and flat(nextGoal, feet) > 2.5 then
            flag.goal = nextGoal
            flag.goalFor = p.key
            flag.goalAt = Clock.now
            flag.slopePatrolGoal = nil
            goal = nextGoal
            distance = flat(goal, feet)
            dyGoal = math.abs(feet.y - goal.y)
        else
            pickPatrolSpot(bot, flag, p, feet, false, false)
            if flag.goal then
                goal = flag.goal
                distance = flat(goal, feet)
                dyGoal = math.abs(feet.y - goal.y)
            end
        end
        arrived = false
    elseif advanceAfterCross then
        flag.patrolling = false
        flag.patrolTimer = 0
    end
    -- Inside the capture area on dry ground, a patrol spot on another floor isn't worth the stairs: stay on this level.
    if inside and not inWater and not flag.patrolling then
        flag.patrolling = true
        flag.patrolTimer = 0
        flag.goal = feet
        flag.slopePatrolGoal = nil
        goal = feet
        Log.Limited("inside flag", string.format("%s inside %s (the game's list) at y %.1f, %.1f m from its spot - holding this level",
            bot.name, p.name, feet.y, distance))
    end
    -- Map-agnostic online multi-probe flanking (zero pre-baked waypoints): adapts lateral spread automatically to
    -- runtime flag spacing and splits crowded, high-threat, or stuck-choke corridors using the 2D tactical influence grid.
    local boatLanded = bot.boatLandedAt
    if boatLanded and flag.flankBoatLandedAt ~= boatLanded then
        if inWater then
            flag.flankLastWetAt = Clock.now
        else
            flag.flankBoatLandedAt = boatLanded
            flag.flankFor = nil
            flag.flankActive = false
            flag.flankDone = false
            flag.flankPoint = nil
            local lastSwim = bot.steer and bot.steer.water and bot.steer.water.lastSwimAt or nil
            local wetAt = nil
            if flag.flankLastWetAt and flag.flankLastWetAt >= boatLanded then
                wetAt = flag.flankLastWetAt
            end
            if lastSwim and lastSwim >= boatLanded and (not wetAt or lastSwim > wetAt) then
                wetAt = lastSwim
            end
            flag.flankDryUntil = wetAt and (wetAt + POST_LANDING_FLANK_WINDOW) or 0.0
        end
    elseif not boatLanded then
        flag.flankLastWetAt = nil
        flag.flankDryUntil = 0.0
    end
    local reinfSurge = reinfPush ~= nil and reinfPush.surge == true
    local wantFlankCheck = not inWater and flag.flankFor ~= p.key
    if reinfSurge then
        wantFlankCheck = false
        if flag.flankActive then
            flag.flankActive = false
            flag.flankPoint = nil
            Stats.Add("reinfSurgeFlankBypass")
        end
    end
    local liveP, liveC, liveT, liveK = nil, nil, nil, nil
    if not inWater and not wantFlankCheck and not reinfSurge
        and not flag.flankActive and not flag.flankDone and centreDistance > FLANK_LIVE_MIN_DIST
        and Clock.now >= (flag.recheckFlankAt or 0) and LocalNav.CorridorPressure then
        flag.recheckFlankAt = Clock.now + FLANK_RECHECK_PERIOD
        liveP, liveC, liveT, liveK = LocalNav.CorridorPressure(team, feet.x, feet.z, p.position.x, p.position.z, bot)
        if liveP >= FLANK_LIVE_PRESSURE or liveK >= FLANK_LIVE_CHOKE or liveT >= FLANK_LIVE_THREAT then
            wantFlankCheck = true
        end
    end
    if wantFlankCheck then
        local isLivePivot = flag.flankFor == p.key
        flag.flankFor = p.key
        flag.flankActive = false
        flag.flankPoint = nil
        if not isLivePivot then
            flag.flankDone = false
        end
        flag.recheckFlankAt = Clock.now + FLANK_RECHECK_PERIOD
        local straightCrowd = 0.0
        local corridorP, corridorK, corridorT = 0.0, 0.0, 0.0
        if centreDistance > FLANK_SHORT_MIN_DIST then
            if liveP ~= nil then
                corridorP, straightCrowd, corridorT, corridorK = liveP, liveC, liveT, liveK
            elseif LocalNav.CorridorPressure then
                local cP, cC, cT, cK = LocalNav.CorridorPressure(team, feet.x, feet.z, p.position.x, p.position.z, bot)
                corridorP, straightCrowd, corridorT, corridorK = cP, cC, cT, cK
            elseif centreDistance > 60 and LocalNav.CrowdHeat then
                local mx = (feet.x + p.position.x) * 0.5
                local mz = (feet.z + p.position.z) * 0.5
                straightCrowd = LocalNav.CrowdHeat(team, mx, mz, 18.0, bot.player and bot.player.id or nil)
            end
        end
        local justLanded = (boatLanded ~= nil and (Clock.now - boatLanded) < POST_LANDING_FLANK_WINDOW)
            or Clock.now < (flag.flankDryUntil or 0.0)
        local highPressure = justLanded or straightCrowd >= FLANK_HIGH_CROWD or corridorP >= FLANK_HIGH_PRESSURE
            or corridorK >= FLANK_HIGH_CHOKE or corridorT >= FLANK_HIGH_THREAT
        local flankProb = highPressure and FLANK_HIGH_PROB or FLANK_BASE_PROB
        if (centreDistance > FLANK_BASE_MIN_DIST or (highPressure and centreDistance > FLANK_SHORT_MIN_DIST))
            and math.random() < flankProb then
            local onMesh, out, side = LocalNav.PickOnlineFlank(bot, feet, p.position, team, runtimeFlagSpacing(), highPressure)
            if onMesh then
                flag.flankPoint = onMesh
                flag.flankActive = true
                flag.flankDone = true
                flag.badFlankVersion = -1
                Stats.Add("flankRoutes")
                Stats.Add("navUrbanFlanks")
                if isLivePivot then
                    Stats.Add("navLiveFlankPivots")
                end
                Log.Limited("flank", string.format("%s flanking: by a point %.0f m to the %s of the straight line to %s %.0f m away",
                    bot.name, math.abs(out), side < 0 and "left" or "right", p.name, centreDistance))
            end
        end
    end
    if flag.flankFor == p.key and flag.flankActive and flag.flankPoint then
        local toFlank = flat(flag.flankPoint, feet)
        local flankToFlag = flat(flag.flankPoint, p.position)
        local badFlank = false
        if flag.badFlankVersion ~= BadGoals.version then
            flag.badFlankVersion = BadGoals.version
            badFlank = BadGoals.Near(flag.flankPoint)
        end
        if toFlank < 8 or centreDistance < flankToFlag or centreDistance < radius * FLANK_MERGE_RADIUS_MULT or badFlank then
            flag.flankActive = false -- there, past it, or marked unreachable: on to the flag
            if badFlank then
                flag.flankPoint = nil
                Stats.Add("flankBadDropped")
            end
        else
            flag.holdTimer = 0
            if not inside then
                flag.captureProgressFor = p.key
                flag.captureProgressAt = Clock.now
            end
            bot.objective.activity = "flanking to " .. p.name
            Navigator.NavigateTo(bot, transform, flag.flankPoint, deltaTime, true, false, flag)
            return
        end
    end
    if flag.patrolling and not inside and not inWater and teamRoofBadY ~= nil and not flag.disconnectedGoal
        and not flag.outsideProbeCrossGoal and not flag.outsideProbeStageEntry
        and flag.outsideProbeFor == p.key and Clock.now >= (flag.outsideProbeAt or 0) then
        local probeSpot, probeDeferred, probeStageEntry, probeSourceKey, probeWitness = findOutsideRoofProbe(
            flag, sameFlag and fc or nil, p, feet, radius, team, teamRoofBadY)
        if not probeDeferred then
            flag.outsideProbeAt = Clock.now + OUTSIDE_PROBE.COOLDOWN
        end
        if probeSpot then
            if probeStageEntry then
                local stageDist = flat(feet, probeStageEntry)
                local stageTime = math.clamp(stageDist / OUTSIDE_PROBE.CROSS_MIN_SPEED,
                    OUTSIDE_PROBE.STAGE_TIMEOUT, OUTSIDE_PROBE.CROSS_TIMEOUT_MAX)
                flag.outsideProbeStageEntry = probeStageEntry
                flag.outsideProbeStageTarget = probeSpot
                flag.outsideProbeStageSourceKey = probeSourceKey
                flag.outsideProbeStageFallback = goal
                flag.outsideProbeStageUntil = Clock.now + stageTime
                flag.outsideProbeStageTickAt = Clock.now
                flag.outsideProbeWitness = nil
                flag.outsideProbeCrossSourceKey = nil
                flag.outsideProbeCrossWitness = nil
                flag.outsideProbeLinkKey = nil
                flag.outsideProbeLinkExitIdx = nil
                flag.outsideProbeLinkPath = nil
                flag.outsideProbeLinkEntry = nil
                flag.outsideProbeLinkExit = nil
                flag.outsideProbeLinkEntered = false
                flag.outsideProbeLinkCheckAt = 0.0
                flag.outsideProbeLinkCheckX = nil
                flag.outsideProbeLinkCheckZ = nil
                flag.goal = probeStageEntry
                flag.slopePatrolGoal = nil
                if bot.nav then
                    local nav = bot.nav
                    if nav.request and nav.request ~= 0 and NavMesh and NavMesh.CancelPath then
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
                    end
                    nav.lastResultGoal = nil
                    nav.lastResultState = nil
                    nav.lastResultEnd = nil
                    nav.lastResultFloorLock = false
                    nav.stuck = true
                end
                goal = probeStageEntry
                distance = stageDist
                dyGoal = math.abs(feet.y - goal.y)
                stagingLink = true
                arrived = false
            else
                flag.outsideProbeFallback = goal
                flag.outsideProbeStartedAt = Clock.now
                flag.outsideProbeTickAt = Clock.now
                flag.outsideProbeDispatched = false
                flag.outsideProbeSourceKey = probeSourceKey
                flag.outsideProbeWitness = probeWitness
                flag.outsideProbeCrossSourceKey = nil
                flag.outsideProbeCrossWitness = nil
                flag.outsideProbeLinkKey = nil
                flag.outsideProbeLinkExitIdx = nil
                flag.outsideProbeLinkPath = nil
                flag.outsideProbeLinkEntry = nil
                flag.outsideProbeLinkExit = nil
                flag.outsideProbeLinkEntered = false
                flag.outsideProbeLinkCheckAt = 0.0
                flag.outsideProbeLinkCheckX = nil
                flag.outsideProbeLinkCheckZ = nil
                flag.goal = probeSpot
                flag.disconnectedGoal = probeSpot
                flag.slopePatrolGoal = nil
                if bot.nav then
                    local nav = bot.nav
                    if nav.request and nav.request ~= 0 and NavMesh and NavMesh.CancelPath then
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
                    end
                    nav.lastResultGoal = nil
                    nav.lastResultState = nil
                    nav.lastResultEnd = nil
                    nav.lastResultFloorLock = false
                    nav.stuck = true
                end
                goal = probeSpot
                distance = flat(goal, feet)
                dyGoal = math.abs(feet.y - goal.y)
                arrived = false
            end
        end
    end
    local lockedSlopeGoal = inside and flag.slopePatrolGoal ~= nil and goal == flag.slopePatrolGoal
    if inWater or (not sameLevel and not inside) or ((sameLevel or lockedSlopeGoal) and not arrived) then
        flag.holdTimer = 0
        if reinfSurge then
            bot.objective.activity = string.format("%s surge %s (%.0f m)", tostring(reinfPush.surgeRole), p.name, centreDistance)
            Stats.Add("reinfSurgeTicks")
        else
            bot.objective.activity = string.format("%s %s (%.0f m)", Points.Secured(p, team) and "to defend" or "to capture", p.name, centreDistance)
        end
        -- Sprint on the way in (or straight into the zone during a combined-arms smoke/artillery/V-1 surge);
        -- walk while moving round inside the zone otherwise.
        local nav = bot.nav
        local isStaging = stagingLink or (flag.outsideProbeStageEntry ~= nil and flag.outsideProbeStageEntry == goal)
        if nav and (flag.disconnectedGoal == goal or crossingLink or isStaging) then
            nav.probeGoal = goal
            nav.probeCrossing = crossingLink
        elseif nav then
            nav.probeCrossing = false
        end
        if not inside then
            flag.captureProgressFor = p.key
            flag.captureProgressAt = Clock.now
        end
        Navigator.NavigateTo(bot, transform, goal, deltaTime, reinfSurge or centreDistance > radius, false, flag)
        if flag.disconnectedGoal == goal and flag.outsideProbeStartedAt ~= nil then
            flag.outsideProbeDispatched = true
        end
        if nav and crossingLink then
            if nav.lastResultGoal == goal and nav.lastResultState == "ready" then
                syncTrackedOutsideLink(flag, nav, feet, true)
                nav.lastResultGoal = nil
                nav.lastResultState = nil
                nav.lastResultEnd = nil
                nav.lastResultFloorLock = false
            else
                syncTrackedOutsideLink(flag, nav, feet, false)
            end
        end
        if nav then
            nav.probeGoal = nil
            nav.probeCrossing = false
        end
        return
    end

    -- On the flag.
    flag.patrolling = true
    if not inside and not inWater and teamRoofBadY ~= nil and flag.outsideProbeFor ~= p.key then
        flag.outsideProbeFor = p.key
        flag.outsideProbeAt = Clock.now + OUTSIDE_PROBE.INITIAL_WAIT
    end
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
