-- Walking a bot toward a point on foot: facing it (closed loop on the body's real forward), throttle and sprint, short
-- detours round what the chest probe hits, vaults, and stuck handling - jumps, detours, blocking the spot for paths,
-- window escapes, drop vaults and backing out along its own way. Water and doors live in Water.lua / Doors.lua.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Water = require('Water')
local Doors = require('Doors')
local Windows = require('Windows')
local BadGoals = require('BadGoals')
local LocalNav = require('LocalNav')

local Steering = {}

local PROBE_LENGTH = 2.0
local CHEST_HEIGHT = 1.2
local KNEE_HEIGHT = 0.45
local STUCK_PERIOD = 2.0
local STUCK_DISTANCE = 1.0
local TRAIL_BACKTRACK_TIME = 2.2 -- s after two stalled checks
local LONG_BACKTRACK_TIME = 5.0 -- s after a long stall
local TURN_RATE = 6.5 -- radians per second the view may turn (crisper human-like cornering)
local TWO_PI = 2 * math.pi
local CRUMBS = 12 -- breadcrumbs kept for backing out
local STAIR_FLOOR_DY = 1.05 -- stair elevation mismatch threshold matching LocalNav.AdvanceFloorLockedCursor (m)
local FLOOR_MISMATCH_DY = 1.85 -- multi-story floor mismatch threshold (m)
local STAIR_STALL_ADVANCE_DY = 2.45 -- m max next-waypoint height span on stairs during mid-path stall
local STAIR_NEXT_MAX_DY = 4.1 -- m vertical span allowed when stepping through a stair flight waypoint
local STAIR_HAIRPIN = {
    MIN_RISE = 1.5, -- m minimum prev->cur flight rise to classify a 180-deg turn as a hairpin stair
    DOT_MAX = -0.25, -- max horizontal dot product between prev->cur and cur->next for a 180-deg hairpin
    TIGHT_REACH = 0.15, -- m tight horizontal landing radius accepting vertical navmesh-vs-floor offset
    REACH_DY = 0.35, -- m vertical landing reach at wider horizontal radius
    MESH_DY = 0.60, -- m max vertical navmesh-vs-floor offset at TIGHT_REACH
    PUSH_DIST = 0.6, -- m synthetic forward step distance while climbing onto a hairpin landing
    STALL_TIME = 0.65, -- s stall window on a hairpin landing before advancing via CanGoStraight
}
local MID_PATH_STALL_TIME = 0.15 -- s fallback stall window before advancing a mid-path waypoint
local STAIR_STRAIGHT_FAIL_COOLDOWN = 0.5 -- s backoff before retrying stair CanGoStraight after false
local CURSOR_ADVANCE_MAX_DY = 1.65 -- max |dy| to advance directly to the next waypoint on stall (m)
local DETOUR_FAIL_COOLDOWN = 0.35 -- s backoff after all detour probes fail (avoids 30 Hz dead-end sweeps)
local DETOUR_MIN_COMMIT = 0.35 -- s minimum commit on proactive detours before early clear-line exit
local DETOUR_NO_SPRINT_YAW = 1.2 -- rad detour deflection beyond which sprinting is disabled
local CULDESAC_ANCHOR_RADIUS = 6.0 -- m radius around stuckAnchor where backward non-path detours keep stuckStreak alive
local RECOVERY_MIN_COMMIT = 0.65 -- s minimum commit on stuck recovery detours
local RECOVERY_MAX_STEP_DY = 0.85 -- m preferred max elevation delta for recovery ground probe
local RECOVERY_DEEP_REACH = 4.2 -- m deep corridor probe to prefer open exits over shallow pockets
local WATER_HOLD_ESCAPE_TIME = 0.15 -- s canal-edge hold before pivoting onto dry escape path
local WATER_BLOCK = {
    TIME = 3.0, -- s elapsed canal-edge hold window before hard-blocking the water's edge
    RADIUS = 5.0, -- m radius grouping repeated trusted-path water holds at the same bank spot
    WINDOW = 8.0, -- s max gap between repeated holds at the same bank spot before resetting
    MIN_HITS = 3, -- distinct water-hold bounce episodes at the same bank spot before hard-blocking
    HIT_COOLDOWN = 0.5, -- s minimum separation between ticks to count as a new bounce episode
    DRY_RESET = 4.0, -- s continuous non-escape dry walking that resets bank hold accumulator
    ESCAPE_REPLAN_DIST_SQ = 1.5 * 1.5, -- m^2 real dry retreat required to replan immediately upon finishing water backtrack
    ROTS = { { -1, 0 }, { -0.707, 0.707 }, { -0.707, -0.707 }, { 0, 1 }, { 0, -1 } },
}
local SNAG_CHECK_TIME = 0.50 -- s moving-command stall window for proactive ledge vault or corner sidestep
local SNAG_MIN_MOVE = 0.15 -- m minimum horizontal displacement over SNAG_CHECK_TIME before proactive unsnag
local SNAG_ANCHOR_RADIUS = 1.2 -- m radius grouping repeated proactive snags at the same curb or lip
local TRAFFIC_LOWER_ID_STREAK = 4 -- stalled traffic checks before the lower-id bot breaks a narrow-bridge jam
local ESCAPE_REACHABLE_RADIUS = 7.5 -- m radius for FindRandomReachable stuck escapes
local ESCAPE_REACHABLE_MIN_DIST = 3.0 -- m minimum horizontal distance for a reachable escape target
local ESCAPE_REACHABLE_MAX_DY = 1.8 -- m maximum vertical offset for a reachable escape target
local CHOKE_STREAK_WEIGHT = 0.9 -- influence stamp weight on repeated non-traffic stuck
local CHOKE_LONG_STUCK_WEIGHT = 1.6 -- influence stamp weight on non-traffic long stuck
local REDIRECT_FAIL_COOLDOWN = 8.0 -- s cooldown to bypass GetClosestReachable after long-stuck on a substitute path
local ESCAPE_OPT = {
    CRUMB_FAIL_TTL = 25.0, -- s cooldown before reusing a failed or looping breadcrumb
    CRUMB_FAIL_RADIUS = 2.0, -- m horizontal match radius for a failed breadcrumb
    CRUMB_FAIL_MAX_DY = 2.5, -- m vertical match span for a failed breadcrumb
    CRUMB_FAIL_CAP = 8, -- max per-bot failed breadcrumb records kept
    CRUMB_RETURN_WINDOW = 20.0, -- s window linking a finished backtrack back to its origin stuck spot
    CRUMB_RETURN_RADIUS = 3.0, -- m radius matching a return to the same stuck spot after backing out
    CRUMB_PROBE_LEN = 1.8, -- m short clearance probe toward a candidate escape breadcrumb
    CRUMB_MAX_PROBES = 4, -- max breadcrumb clearance ray probes per PickEscapeCrumb call
    CRUMB_WALKABLE_NY = 0.65, -- minimum hit normal.y treated as walkable slope (matching probeBlocked)
    DROP_VAULT_COOLDOWN = 20.0, -- s per-spot cooldown after a drop vault fails to descend
    DROP_VAULT_RADIUS = 2.5, -- m radius grouping repeated failed drop vaults at the same ledge
}
local PHYS_STUCK = {
    WINDOW_SEC = 2.0, -- s effective movement per physical stuck window
    MAX_EXCURSION_SQ = 0.30 * 0.30, -- m^2 max horizontal excursion inside a stalled window
    SUSPECT_WINDOWS = 2, -- consecutive stalled windows to enter suspected physical stuck
    CONFIRM_WINDOWS = 3, -- consecutive stalled windows to confirm physically wedged
    LEAVE_DIST_SQ = 3.0 * 3.0, -- m^2 horizontal displacement from anchor to start escape confirmation
    LEAVE_FAR_SQ = 6.0 * 6.0, -- m^2 horizontal displacement confirming immediate escape
    LEAVE_MOVE_SEC = 0.95, -- s sustained effective movement beyond 3 m to confirm escape
    MOVED_EVIDENCE_SQ = 1.5 * 1.5, -- m^2 healthy displacement proving normal walking history
    FLOOR_CONFIRM_SEC = 0.25, -- s sustained height shift >= FLOOR_MISMATCH_DY (excluding jump apex)
    TRAPPED_TTL = 15.0, -- s physical trapped expiry renewed while physically stuck
    FAIL_DIR_CAP = 8, -- max per-anchor failed escape direction records kept
    FAIL_DIR_TTL = 25.0, -- s hard-exclusion window for an executed failed escape direction
    FAIL_DIR_ANCHOR_SQ = 3.0 * 3.0, -- m^2 anchor radius matching failed escape directions
    FAIL_DIR_COS = 0.85, -- min horizontal dot product matching a failed escape direction (~31.8 deg)
    UNWEDGE_DURATION = 0.45, -- s target crouched execution duration (0.35-0.60 s)
    UNWEDGE_MAX_TIMEOUT = 0.75, -- s total timeout if pose does not switch
    UNWEDGE_STEP_LEN = 1.0, -- m short crouch-unwedge step length and displacement cap (0.8-1.2 m)
    UNWEDGE_DONE_DIST_SQ = 0.50 * 0.50, -- m^2 displacement ending short escape early for walk verification
    UNWEDGE_FAIL_DIST = 0.35, -- m minimum displacement before marking an executed short escape failed
    UNWEDGE_COOLDOWN = 0.20, -- s settle pause between short escape direction attempts
    UNWEDGE_CONFLICT_COOLDOWN = 0.60, -- s cooldown after separation/input conflict aborts unwedge
    BACKOFF_STEPS = { 2.0, 4.0, 8.0, 16.0 }, -- s escalating retry waits when all 3 directions fail
    CRUMB_CURSOR_TTL = 15.0, -- s validity of saved PickEscapeCrumb scan cursor at the same anchor
    CRUMB_CURSOR_RADIUS_SQ = 2.5 * 2.5, -- m^2 anchor radius for saved PickEscapeCrumb scan cursor
    CRUMB_BLOCKED_TTL = 10.0, -- s short-TTL skip for ray-blocked crumbs at the same anchor
    CRUMB_BLOCKED_CAP = 12, -- max bounded ray-blocked crumb entries per bot (matches CRUMBS)
    LIFT_GUARD_RADIUS_SQ = 3.0 * 3.0, -- m^2 radius around a recent lift where re-marking is skipped
    LIFT_GUARD_DY = 2.5, -- m vertical band for recent obstacle lift guard
    LIFT_GUARD_TTL = 8.0, -- s window matching Navigator LIFT_COOLDOWN
    DT_CAP = 0.25, -- s max per-tick dt credited to physical progress timers
}

-- Optional hook wired by Navigator.lua: (bot, isTrapped, duration).
Steering.OnPhysicalTrapped = nil

-- Obstacle probes: no water, ragdolls, soldiers or phantoms, with detail collision (railings and props only have
-- detail collision - without it the probes walked through them).
local OBSTACLE_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)

-- Spots any bot got long-stuck at: { x, y, z, at }, the newest 128.
local longStuckSpots = {}
local vaultProbeState, vaultProbeFeet, vaultProbeDx, vaultProbeDz = nil, nil, 0.0, 0.0
local detourProbeFeet = nil
local detourProbeCheckWater = false

function Steering.ResetLevel()
    longStuckSpots = {}
    vaultProbeState, vaultProbeFeet = nil, nil
    detourProbeFeet = nil
    detourProbeCheckWater = false
end

local function flatDistance(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

local function wrapTwoPi(angle)
    angle = math.fmod(angle, TWO_PI)
    return angle < 0 and angle + TWO_PI or angle
end

local function rotate(dx, dz, angle)
    local c, s = math.cos(angle), math.sin(angle)
    return dx * c - dz * s, dx * s + dz * c
end

-- A hit in the last 2% of a probe counts as none.
local PROBE_REACH = 0.98

-- The nearest hit as a table (position, normal, ...) - for the few places that need where it hit.
local function rayHits(from, to)
    return RaycastManager:Raycast(from, to, OBSTACLE_FLAGS, PROBE_REACH)
end

-- Whether a ray hits anything, without building a hit table (cheaper; the per-tick probes use it).
local function anyHit(from, to)
    return RaycastManager:RaycastHits(OBSTACLE_FLAGS, from, to, PROBE_REACH) ~= false
end

-- A slope-aware probe from the feet at `height` along (dx, dz) hits something within `length` metres.
-- Tilts the ray endpoint along a trusted rising/falling path slope so probes glide parallel to hills/stairs instead
-- of stabbing into rising terrain; hits on surfaces facing up (normal y >= 0.65) don't count.
local activeSlopeRise = 0.0
local function probeBlocked(feet, dx, dz, height, length)
    local fy = feet.y + height
    local endY = fy + math.clamp(activeSlopeRise * length, -0.35, 0.85)
    local normalY = RaycastManager:RaycastHits(
        OBSTACLE_FLAGS,
        vector.create(feet.x, fy, feet.z),
        vector.create(feet.x + dx * length, endY, feet.z + dz * length),
        PROBE_REACH
    )
    return normalY ~= false and normalY < 0.65
end

-- probeBlocked, reused for up to 0.1 s while the bot is within 0.4 m of where it probed, facing the same way (~8 deg) -
-- one slot per probe height (or explicit cache key) mutated in place to avoid per-miss table churn.
local function cachedProbe(state, feet, dx, dz, height, length, slotKey)
    local caches = state.probeCaches
    if not caches then
        caches = {}
        state.probeCaches = caches
    end
    local key = slotKey or height
    local cache = caches[key]
    if cache then
        local cx, cz = feet.x - cache.x, feet.z - cache.z
        if Clock.now - cache.at < 0.1 and math.abs(cache.length - length) < 0.01
            and cx * cx + cz * cz < 0.16 and dx * cache.dx + dz * cache.dz > 0.99 then
            return cache.blocked
        end
    end
    local blocked = probeBlocked(feet, dx, dz, height, length)
    if cache then
        cache.x, cache.z = feet.x, feet.z
        cache.dx, cache.dz = dx, dz
        cache.length, cache.at, cache.blocked = length, Clock.now, blocked
    else
        caches[key] = { x = feet.x, z = feet.z, dx = dx, dz = dz, length = length, at = Clock.now, blocked = blocked }
    end
    return blocked
end

-- Module-level reusable callbacks for LocalNav (eliminates per-tick closure allocations).
local function vaultCachedProbe(height, length)
    return cachedProbe(vaultProbeState, vaultProbeFeet, vaultProbeDx, vaultProbeDz, height, length)
end

local function detourChestProbe(tx, tz, length)
    if probeBlocked(detourProbeFeet, tx, tz, CHEST_HEIGHT, length) then
        return true
    end
    if detourProbeCheckWater
        and Water.StepIntoWater(detourProbeFeet, tx, tz,
            vector.create(detourProbeFeet.x + tx * 4.0, detourProbeFeet.y, detourProbeFeet.z + tz * 4.0), nil, false) then
        return true
    end
    return false
end

-- Free space straight up from the feet to `height` - a jump under a low roof wedged bots into it.
local function hasHeadroom(feet, height)
    return not anyHit(vector.create(feet.x, feet.y + 0.3, feet.z), vector.create(feet.x, feet.y + height, feet.z))
end

-- Checks LocalNav's 12 s per-cell failed-vault blocklist.
local function isVaultCellFailed(state, feet, dx, dz)
    return LocalNav.IsVaultCellFailed ~= nil and LocalNav.IsVaultCellFailed(state, feet, dx, dz) or false
end

local function newUnwedgeState()
    return {
        active = false,
        kind = nil,
        activeBit = 0,
        dirX = 0.0,
        dirZ = 0.0,
        startX = 0.0,
        startY = 0.0,
        startZ = 0.0,
        elapsed = 0.0,
        poseElapsed = 0.0,
        executedTicks = 0,
        triedMask = 0,
        cooldownUntil = 0.0,
        pendingProbe = false,
        hadOrdinaryRecovery = false,
        wantPoseEdge = false,
        wroteCrouch = false,
    }
end

local function newPhysState()
    return {
        anchorX = nil,
        anchorY = nil,
        anchorZ = nil,
        windowAnchorX = nil,
        windowAnchorZ = nil,
        windowExcursionSq = 0.0,
        floorY = nil,
        floorChangeSec = 0.0,
        windowMoveSec = 0.0,
        stalledWindows = 0,
        stage = 0,
        hasMoved = false,
        escapeMoveSec = 0.0,
        eventId = 0,
        obstacleMarkedEvent = 0,
        softBlockedEvent = 0,
        dangerNotedEvent = 0,
        chokeNotedEvent = 0,
        lastClock = nil,
        lastSoldier = nil,
        botUpdateActive = false,
        pendingMove = false,
        pendingDt = 0.0,
        backoffIdx = 0,
        nextRetryAt = 0.0,
        replanGoalX = nil,
        replanGoalY = nil,
        replanGoalZ = nil,
        failedDirs = {},
        backtrackExecTicks = 0,
        backtrackDirX = 0.0,
        backtrackDirZ = 0.0,
        unwedgeBlocked = false,
        unwedge = newUnwedgeState(),
    }
end

local function resetUnwedge(u, triggerExitEdge)
    local wasActive = u.active == true
    u.active = false
    u.kind = nil
    u.activeBit = 0
    u.dirX = 0.0
    u.dirZ = 0.0
    u.startX = 0.0
    u.startY = 0.0
    u.startZ = 0.0
    u.elapsed = 0.0
    u.poseElapsed = 0.0
    u.executedTicks = 0
    u.triedMask = 0
    u.cooldownUntil = 0.0
    u.pendingProbe = false
    u.hadOrdinaryRecovery = false
    u.wroteCrouch = false
    if triggerExitEdge and wasActive then
        u.wantPoseEdge = true
    elseif not triggerExitEdge then
        u.wantPoseEdge = false
    end
end

local function resetPhysState(phys, keepEventSeq, movedEvidence)
    phys.anchorX = nil
    phys.anchorY = nil
    phys.anchorZ = nil
    phys.windowAnchorX = nil
    phys.windowAnchorZ = nil
    phys.windowExcursionSq = 0.0
    phys.floorY = nil
    phys.floorChangeSec = 0.0
    phys.windowMoveSec = 0.0
    phys.stalledWindows = 0
    phys.stage = 0
    phys.hasMoved = movedEvidence == true
    phys.escapeMoveSec = 0.0
    if not keepEventSeq then
        phys.eventId = 0
        phys.obstacleMarkedEvent = 0
        phys.softBlockedEvent = 0
        phys.dangerNotedEvent = 0
        phys.chokeNotedEvent = 0
        phys.lastClock = nil
        phys.lastSoldier = nil
        phys.botUpdateActive = false
    end
    phys.pendingMove = false
    phys.pendingDt = 0.0
    phys.backoffIdx = 0
    phys.nextRetryAt = 0.0
    phys.replanGoalX = nil
    phys.replanGoalY = nil
    phys.replanGoalZ = nil
    if phys.failedDirs then
        table.clear(phys.failedDirs)
    else
        phys.failedDirs = {}
    end
    phys.backtrackExecTicks = 0
    phys.backtrackDirX = 0.0
    phys.backtrackDirZ = 0.0
    phys.unwedgeBlocked = false
    if phys.unwedge then
        resetUnwedge(phys.unwedge, keepEventSeq == true)
    else
        phys.unwedge = newUnwedgeState()
    end
end

local function ensurePhys(state)
    if not state then
        return nil
    end
    local phys = state.phys
    if not phys then
        phys = newPhysState()
        state.phys = phys
    end
    return phys
end

local function clearNavLiftCache(bot)
    local nav = bot and bot.nav
    if nav then
        nav.lastLiftPos = nil
        nav.lastLiftAt = -1e9
        nav.lastEmptyLiftPos = nil
        nav.lastEmptyLiftAt = -1e9
        nav.lastLiftPendingCheck = false
    end
end

local function justLiftedHere(nav, feet)
    if not nav or not feet or not nav.lastLiftPos then
        return false
    end
    local now = Clock.now
    local liftAt = nav.lastLiftAt or -1e9
    if now < liftAt or (now - liftAt) >= PHYS_STUCK.LIFT_GUARD_TTL then
        return false
    end
    local dx = feet.x - nav.lastLiftPos.x
    local dz = feet.z - nav.lastLiftPos.z
    return (dx * dx + dz * dz) < PHYS_STUCK.LIFT_GUARD_RADIUS_SQ
        and math.abs(feet.y - nav.lastLiftPos.y) <= PHYS_STUCK.LIFT_GUARD_DY
end

local function markEscapeDirFailedVec(phys, ax, ay, az, ux, uz)
    if not phys then
        return
    end
    local list = phys.failedDirs
    if not list then
        list = {}
        phys.failedDirs = list
    end
    local now = Clock.now
    local untilTime = now + PHYS_STUCK.FAIL_DIR_TTL
    local evId = phys.eventId or 0
    local slot = nil
    local oldestIdx, oldestTime = 1, math.huge
    for i = 1, #list do
        local rec = list[i]
        local dx, dz = ax - rec.ax, az - rec.az
        if (dx * dx + dz * dz) < PHYS_STUCK.FAIL_DIR_ANCHOR_SQ
            and math.abs(ay - rec.ay) <= FLOOR_MISMATCH_DY
            and (ux * rec.dx + uz * rec.dz) >= PHYS_STUCK.FAIL_DIR_COS then
            rec.ax, rec.ay, rec.az = ax, ay, az
            rec.dx, rec.dz = ux, uz
            rec.untilTime = untilTime
            rec.eventId = evId
            return
        end
        if rec.untilTime <= now and rec.eventId ~= evId and not slot then
            slot = rec
        elseif rec.untilTime < oldestTime then
            oldestIdx, oldestTime = i, rec.untilTime
        end
    end
    if slot then
        slot.ax, slot.ay, slot.az = ax, ay, az
        slot.dx, slot.dz = ux, uz
        slot.untilTime = untilTime
        slot.eventId = evId
    elseif #list < PHYS_STUCK.FAIL_DIR_CAP then
        list[#list + 1] = { ax = ax, ay = ay, az = az, dx = ux, dz = uz, untilTime = untilTime, eventId = evId }
    else
        local rec = list[oldestIdx]
        rec.ax, rec.ay, rec.az = ax, ay, az
        rec.dx, rec.dz = ux, uz
        rec.untilTime = untilTime
        rec.eventId = evId
    end
end

local function isEscapeDirFailedVec(phys, feet, ux, uz)
    if not phys or not phys.failedDirs or #phys.failedDirs == 0 then
        return false, false
    end
    local now = Clock.now
    local evId = phys.eventId or 0
    local activeStuck = (phys.stage or 0) >= 1 and evId > 0
    local softDemoted = false
    for i = 1, #phys.failedDirs do
        local rec = phys.failedDirs[i]
        local dx, dz = feet.x - rec.ax, feet.z - rec.az
        if (dx * dx + dz * dz) < PHYS_STUCK.FAIL_DIR_ANCHOR_SQ
            and math.abs(feet.y - rec.ay) <= FLOOR_MISMATCH_DY
            and (ux * rec.dx + uz * rec.dz) >= PHYS_STUCK.FAIL_DIR_COS then
            if now < rec.untilTime then
                return true, true
            elseif activeStuck and rec.eventId == evId then
                softDemoted = true
            end
        end
    end
    return false, softDemoted
end

function Steering.IsEscapeDirFailed(state, feet, target)
    if not state or not feet or not target then
        return false, false
    end
    local dx, dz = target.x - feet.x, target.z - feet.z
    local len = math.sqrt(dx * dx + dz * dz)
    if len < 1e-3 then
        return false, false
    end
    return isEscapeDirFailedVec(state.phys, feet, dx / len, dz / len)
end

function Steering.MarkEscapeDirFailed(state, anchor, target)
    if not state or not anchor or not target then
        return
    end
    local dx, dz = target.x - anchor.x, target.z - anchor.z
    local len = math.sqrt(dx * dx + dz * dz)
    if len < 1e-3 then
        return
    end
    markEscapeDirFailedVec(ensurePhys(state), anchor.x, anchor.y, anchor.z, dx / len, dz / len)
end

function Steering.IsPhysicallyStuck(bot, feet)
    local phys = bot and bot.steer and bot.steer.phys
    if not phys or (phys.stage or 0) < 1 or phys.anchorX == nil then
        return false, 0
    end
    if feet then
        local dx, dz = feet.x - phys.anchorX, feet.z - phys.anchorZ
        if (dx * dx + dz * dz) >= PHYS_STUCK.LEAVE_DIST_SQ
            or math.abs(feet.y - (phys.anchorY or feet.y)) > FLOOR_MISMATCH_DY then
            return false, 0
        end
    end
    return true, phys.stage
end

local function abortUnwedgeNonFailure(phys, fromConflict, keepCrouch)
    local u = phys and phys.unwedge
    if not u or not u.active then
        return
    end
    u.active = false
    u.activeBit = 0
    u.wroteCrouch = false
    if not keepCrouch then
        u.wantPoseEdge = true
    end
    if fromConflict then
        local untilAt = Clock.now + PHYS_STUCK.UNWEDGE_CONFLICT_COOLDOWN
        if untilAt > (u.cooldownUntil or 0.0) then
            u.cooldownUntil = untilAt
        end
    end
    if ((phys.stage or 0) >= 2 or ((phys.stage or 0) >= 1 and u.hadOrdinaryRecovery))
        and Clock.now >= (phys.nextRetryAt or 0.0) then
        u.pendingProbe = true
    end
end

function Steering.CancelUnwedge(bot, fromConflict)
    local state = bot and bot.steer
    local phys = state and state.phys
    if not phys then
        return
    end
    phys.pendingMove = false
    phys.pendingDt = 0.0
    if phys.unwedge and phys.unwedge.active then
        if phys.unwedge.wroteCrouch and (state.lowCeilingHold or 0.0) <= 0.0 then
            bot.wantCrouch = false
        end
        abortUnwedgeNonFailure(phys, fromConflict == true, bot.wantCrouch == true)
    end
end

function Steering.OnTaskReset(bot)
    local phys = bot and bot.steer and bot.steer.phys
    if not phys then
        return
    end
    phys.backtrackExecTicks = 0
    abortUnwedgeNonFailure(phys, false, bot and bot.wantCrouch == true)
end

function Steering.ResetPhysicalProgress(bot, feet, soldier)
    local state = bot and bot.steer
    if not state then
        return
    end
    local phys = ensurePhys(state)
    resetPhysState(phys, false, false)
    phys.lastClock = Clock.now
    phys.lastSoldier = soldier
    if feet then
        phys.anchorX, phys.anchorY, phys.anchorZ = feet.x, feet.y, feet.z
        phys.windowAnchorX, phys.windowAnchorZ = feet.x, feet.z
        phys.floorY = feet.y
    end
    if Steering.OnPhysicalTrapped then
        Steering.OnPhysicalTrapped(bot, false)
    end
end

function Steering.OnRevive(bot)
    Steering.ResetPhysicalProgress(bot, nil, nil)
    if bot then
        bot.wantCrouch = false
    end
end

function Steering.SettlePhysicalProgress(bot, soldier, feet)
    local state = bot and bot.steer
    if not state or not feet then
        return
    end
    local phys = ensurePhys(state)
    if phys.unwedge then
        phys.unwedge.wroteCrouch = false
    end
    local now = Clock.now
    if (phys.lastClock ~= nil and now < phys.lastClock)
        or (soldier ~= nil and phys.lastSoldier ~= nil and soldier ~= phys.lastSoldier) then
        resetPhysState(phys, false, false)
        if Steering.OnPhysicalTrapped then
            Steering.OnPhysicalTrapped(bot, false)
        end
    end
    phys.lastClock = now
    if soldier ~= nil then
        phys.lastSoldier = soldier
    end
    if phys.anchorX == nil then
        phys.anchorX, phys.anchorY, phys.anchorZ = feet.x, feet.y, feet.z
        phys.windowAnchorX, phys.windowAnchorZ = feet.x, feet.z
        phys.windowExcursionSq = 0.0
        phys.floorY = feet.y
        phys.pendingMove = false
        phys.pendingDt = 0.0
        return
    end
    if phys.windowAnchorX == nil then
        phys.windowAnchorX, phys.windowAnchorZ = feet.x, feet.z
        phys.windowExcursionSq = 0.0
    end
    local dt = math.min(phys.pendingDt or 0.0, PHYS_STUCK.DT_CAP)
    local jumping = (state.jumpCooldown or 0.0) > 0.45 or (state.vaultHoldTimer or 0.0) > 0.0
    local dyFloor = math.abs(feet.y - (phys.floorY or feet.y))
    if dyFloor >= FLOOR_MISMATCH_DY and not jumping then
        phys.floorChangeSec = (phys.floorChangeSec or 0.0) + (dt > 0 and dt or 0.05)
        if phys.floorChangeSec >= PHYS_STUCK.FLOOR_CONFIRM_SEC then
            resetPhysState(phys, true, true)
            phys.anchorX, phys.anchorY, phys.anchorZ = feet.x, feet.y, feet.z
            phys.windowAnchorX, phys.windowAnchorZ = feet.x, feet.z
            phys.floorY = feet.y
            clearNavLiftCache(bot)
            if Steering.OnPhysicalTrapped then
                Steering.OnPhysicalTrapped(bot, false)
            end
            return
        end
    else
        phys.floorChangeSec = 0.0
    end
    local adx, adz = feet.x - phys.anchorX, feet.z - phys.anchorZ
    local adSq = adx * adx + adz * adz
    local wdx, wdz = feet.x - phys.windowAnchorX, feet.z - phys.windowAnchorZ
    local wdSq = wdx * wdx + wdz * wdz
    if wdSq > (phys.windowExcursionSq or 0.0) then
        phys.windowExcursionSq = wdSq
    end
    if adSq >= PHYS_STUCK.MOVED_EVIDENCE_SQ and (phys.stage or 0) == 0 then
        phys.hasMoved = true
    end
    if adSq > PHYS_STUCK.LEAVE_DIST_SQ then
        if phys.pendingMove then
            phys.escapeMoveSec = (phys.escapeMoveSec or 0.0) + dt
        end
        if (phys.stage or 0) == 0 then
            phys.anchorX, phys.anchorY, phys.anchorZ = feet.x, feet.y, feet.z
            phys.windowAnchorX, phys.windowAnchorZ = feet.x, feet.z
            phys.windowExcursionSq = 0.0
            phys.floorY = feet.y
            phys.windowMoveSec = 0.0
            phys.stalledWindows = 0
            phys.escapeMoveSec = 0.0
            phys.hasMoved = true
            clearNavLiftCache(bot)
            phys.pendingMove = false
            phys.pendingDt = 0.0
            return
        elseif (phys.escapeMoveSec or 0.0) >= PHYS_STUCK.LEAVE_MOVE_SEC or adSq >= PHYS_STUCK.LEAVE_FAR_SQ then
            resetPhysState(phys, true, true)
            phys.anchorX, phys.anchorY, phys.anchorZ = feet.x, feet.y, feet.z
            phys.windowAnchorX, phys.windowAnchorZ = feet.x, feet.z
            phys.floorY = feet.y
            clearNavLiftCache(bot)
            if Steering.OnPhysicalTrapped then
                Steering.OnPhysicalTrapped(bot, false)
            end
            return
        end
    else
        phys.escapeMoveSec = 0.0
    end
    local u = phys.unwedge
    if u and u.active then
        local udx, udz = feet.x - u.startX, feet.z - u.startZ
        if (udx * udx + udz * udz) >= PHYS_STUCK.UNWEDGE_DONE_DIST_SQ then
            u.active = false
            u.activeBit = 0
            u.wantPoseEdge = true
            u.triedMask = 0
            u.pendingProbe = false
            phys.backoffIdx = 0
            phys.nextRetryAt = 0.0
        end
    end
    if phys.pendingMove and dt > 0 then
        phys.windowMoveSec = (phys.windowMoveSec or 0.0) + dt
        if phys.windowMoveSec >= PHYS_STUCK.WINDOW_SEC then
            local windowExcursionSq = phys.windowExcursionSq or 0.0
            phys.windowMoveSec = 0.0
            phys.windowAnchorX, phys.windowAnchorZ = feet.x, feet.z
            phys.windowExcursionSq = 0.0
            if (phys.stage or 0) == 0 and adSq >= PHYS_STUCK.MOVED_EVIDENCE_SQ
                and windowExcursionSq >= PHYS_STUCK.MAX_EXCURSION_SQ then
                phys.stalledWindows = 0
                phys.anchorX, phys.anchorY, phys.anchorZ = feet.x, feet.y, feet.z
                phys.floorY = feet.y
                phys.hasMoved = true
            elseif (phys.stage or 0) >= 1 and windowExcursionSq >= PHYS_STUCK.MOVED_EVIDENCE_SQ then
                -- Actively walking out of the 3 m zone (>= 1.5 m in this window): do not re-trigger unwedge mid-escape.
                if Steering.OnPhysicalTrapped then
                    Steering.OnPhysicalTrapped(bot, true, PHYS_STUCK.TRAPPED_TTL)
                end
            else
                -- Still inside the stuck zone without escaping (< 1.5 m in this window):
                -- escalate even under 0.30-1.49 m oscillation and re-arm unwedge retries once confirmed.
                phys.stalledWindows = (phys.stalledWindows or 0) + 1
                if (phys.stage or 0) == 0 and phys.stalledWindows >= PHYS_STUCK.SUSPECT_WINDOWS then
                    phys.stage = 1
                    phys.eventId = (phys.eventId or 0) + 1
                    if u then
                        u.triedMask = 0
                        u.hadOrdinaryRecovery = (state.stuckStreak or 0) >= 1 or (state.backtrackTimer or 0) > 0
                    end
                    if Steering.OnPhysicalTrapped then
                        Steering.OnPhysicalTrapped(bot, true, PHYS_STUCK.TRAPPED_TTL)
                    end
                elseif phys.stage == 1 and (phys.stalledWindows >= PHYS_STUCK.CONFIRM_WINDOWS or (u and u.hadOrdinaryRecovery)) then
                    phys.stage = 2
                    if u and not u.active and now >= (phys.nextRetryAt or 0.0) then
                        u.pendingProbe = true
                    end
                    if Steering.OnPhysicalTrapped then
                        Steering.OnPhysicalTrapped(bot, true, PHYS_STUCK.TRAPPED_TTL)
                    end
                elseif phys.stage >= 2 then
                    if u and not u.active and now >= (phys.nextRetryAt or 0.0) then
                        u.pendingProbe = true
                    end
                    if Steering.OnPhysicalTrapped then
                        Steering.OnPhysicalTrapped(bot, true, PHYS_STUCK.TRAPPED_TTL)
                    end
                end
            end
        end
    end
    phys.pendingMove = false
    phys.pendingDt = 0.0
end

local function resolveHorizontalBasis(transform)
    local f = transform and transform.forward
    local fx, fz = f and f.x or 0.0, f and f.z or 1.0
    local fl = math.sqrt(fx * fx + fz * fz)
    if fl > 1e-3 then
        fx, fz = fx / fl, fz / fl
    else
        fx, fz = 0.0, 1.0
    end
    local r = transform and transform.right
    local rx, rz
    if r then
        rx, rz = r.x, r.z
        local rl = math.sqrt(rx * rx + rz * rz)
        if rl > 1e-3 then
            rx, rz = rx / rl, rz / rl
        else
            rx, rz = fz, -fx
        end
    else
        rx, rz = fz, -fx
    end
    return fx, fz, rx, rz
end

-- Checks before Bot:ApplyPose whether post-separation / post-combat movement conflicts with an active unwedge
-- action, cancelling cleanly with conflict cooldown so separation-reversed ticks never trigger SetPose(Crouch).
function Steering.CheckUnwedgeConflict(bot, transform)
    local state = bot and bot.steer
    local phys = state and state.phys
    local u = phys and phys.unwedge
    if not u or not u.active then
        return false
    end
    local move = bot.move
    local fwd = move and (move.forward or 0.0) or 0.0
    local str = move and (move.strafe or 0.0) or 0.0
    local mag = math.abs(fwd) + math.abs(str)
    if (move and move.prone == true) or mag <= 0.1 or not transform then
        Steering.CancelUnwedge(bot, true)
        return true
    end
    local fx, fz, rx, rz = resolveHorizontalBasis(transform)
    local wx = fx * fwd - rx * str
    local wz = fz * fwd - rz * str
    local wlen = math.sqrt(wx * wx + wz * wz)
    if wlen <= 1e-3 or ((wx * u.dirX + wz * u.dirZ) / wlen) <= 0.25 then
        Steering.CancelUnwedge(bot, true)
        return true
    end
    return false
end

function Steering.RecordExecutedMove(bot, soldier, transform, deltaTime, validFootMove, fromBotUpdate, unwedgeAllowed)
    local state = bot and bot.steer
    if not state then
        return
    end
    local phys = ensurePhys(state)
    if fromBotUpdate then
        phys.botUpdateActive = true
    end
    local move = bot.move
    local fwd = move and (move.forward or 0.0) or 0.0
    local str = move and (move.strafe or 0.0) or 0.0
    local mag = math.abs(fwd) + math.abs(str)
    local dt = math.min(deltaTime or 0.0, PHYS_STUCK.DT_CAP)
    local wx, wz, wlen = 0.0, 0.0, 0.0
    if mag > 0.1 and transform then
        local fx, fz, rx, rz = resolveHorizontalBasis(transform)
        wx = fx * fwd - rx * str
        wz = fz * fwd - rz * str
        wlen = math.sqrt(wx * wx + wz * wz)
    end
    local canKeepUnwedge = unwedgeAllowed
    if canKeepUnwedge == nil then
        canKeepUnwedge = validFootMove
    end
    local u = phys.unwedge
    if u and u.active then
        local aborted = (not canKeepUnwedge) or (move and move.prone == true) or mag <= 0.1 or wlen <= 1e-3
        if not aborted then
            local dot = (wx * u.dirX + wz * u.dirZ) / wlen
            if dot <= 0.25 then
                aborted = true
            end
        end
        if aborted then
            if (state.lowCeilingHold or 0.0) <= 0.0 then
                bot.wantCrouch = false
            end
            abortUnwedgeNonFailure(phys, true)
        elseif validFootMove then
            u.executedTicks = (u.executedTicks or 0) + 1
            u.elapsed = (u.elapsed or 0.0) + dt
            local crouched = (soldier == nil)
                or (CharacterPoseType ~= nil and soldier.pose == CharacterPoseType.CharacterPoseType_Crouch)
            if crouched then
                u.poseElapsed = (u.poseElapsed or 0.0) + dt
            end
        else
            -- Same-direction teammate yield: keep elapsed timeout bounded without crediting executedTicks or
            -- poseElapsed so yield ticks never hard-fail a valid escape direction.
            u.elapsed = (u.elapsed or 0.0) + dt
        end
    end
    if state.backtrackTimer > 0 and state.backtrackTo ~= nil and not state.backtrackWater
        and validFootMove and wlen > 1e-3 then
        local bx, bz = phys.backtrackDirX or 0.0, phys.backtrackDirZ or 0.0
        if bx == 0.0 and bz == 0.0 and state.backtrackFrom ~= nil then
            local dx = state.backtrackTo.x - state.backtrackFrom.x
            local dz = state.backtrackTo.z - state.backtrackFrom.z
            local bl = math.sqrt(dx * dx + dz * dz)
            if bl > 1e-3 then
                bx, bz = dx / bl, dz / bl
            end
        end
        if (bx ~= 0.0 or bz ~= 0.0) and ((wx * bx + wz * bz) / wlen) > 0.25 then
            phys.backtrackExecTicks = (phys.backtrackExecTicks or 0) + 1
        end
    end
    phys.pendingMove = validFootMove == true and mag > 0.1
    phys.pendingDt = dt
end

-- Per-bot steering state.
local function newState()
    return {
        viewYaw = 0.0,
        viewPitch = 0.0,
        viewYawKnown = false,
        detourTimer = 0.0,
        detourYaw = 0.0,
        detourDirX = nil,
        detourDirZ = nil,
        detourMinTimer = 0.0,
        detourFromStuck = false,
        detourOnStairs = false,
        recoveryIndex = 0,      -- the next of RECOVERY_OFFSETS a stuck detour tries (pickRecovery)
        recoverySide = nil,     -- +-1: which way round this bot sweeps them
        recoveryPoint = nil,    -- the last detour's point, its start and time: stuck there again = failed
        recoveryFrom = nil,
        recoveryAt = 0.0,
        recoveryTicks = 0,
        recoveryDetourActive = false,
        recoveryFailed = {},    -- { x, y, z, untilTime }: detour points that didn't free it
        jumpCooldown = 0.0,
        progressTimer = 0.0,
        progressMark = nil,
        snagTimer = 0.0,
        snagMark = nil,
        snagAnchor = nil,
        snagDirX = nil,
        snagDirZ = nil,
        snagCount = 0,
        stuckStreak = 0,
        stuckAnchor = nil,
        lastStuckAt = -1e9,
        trafficStuckStreak = 0,
        trafficAnchor = nil,
        lastTrafficStuckAt = -1e9,
        backtrackTimer = 0.0,
        backtrackTo = nil,
        backtrackFrom = nil,
        backtrackIsCrumb = false,
        backtrackWater = false,
        backtrackStartX = nil,
        backtrackStartZ = nil,
        lastBacktrackCrumb = nil,
        lastBacktrackTarget = nil,
        lastBacktrackFrom = nil,
        lastBacktrackEndAt = -1e9,
        failedCrumbs = nil,
        crumbProbeCursor = nil,
        crumbProbeAnchorX = nil,
        crumbProbeAnchorY = nil,
        crumbProbeAnchorZ = nil,
        crumbProbeLen = 0,
        crumbProbeAt = -1e9,
        crumbProbeMinDist = nil,
        crumbProbeMaxDist = nil,
        crumbProbeMaxDy = nil,
        crumbProbeFallbackMin = nil,
        crumbProbeFallbackMaxDy = nil,
        crumbProbeAllowWater = nil,
        crumbProbeTail = nil,
        crumbBlocked = nil,
        swimBacktrackUntil = nil,
        crumbs = {},
        turnSlowTime = 0.0,
        sprinting = false,
        sprintRunDistance = -1.0,
        ceilingTimer = 0.0,
        lowCeilingHold = 0.0,
        steerGoalY = nil,
        stairAdvanceFailAt = 0.0,
        stairAdvancePath = nil,
        stairAdvanceIndex = 0,
        water = Water.NewState(),
        doorTimer = 0.0,
        doorActionAt = -1e9,
        windowTimer = 0.0,      -- > 0: leaving a building through a window (windowWall, outward windowDirX / Z)
        windowWall = nil,
        windowDirX = 0.0,
        windowDirZ = 0.0,
        windowInfo = nil,       -- the level's window volume (Windows.lua: width, depth, cosMax); nil for one found by rays
        dropVaultTimer = 0.0,   -- > 0: long-stuck above a lower navmesh waypoint - straight at it, vaulting
        dropVaultFromY = 0.0,   -- ... the height it started at (down 0.6 m+: it got over)
        dropVaultFailPos = nil,
        dropVaultFailUntil = 0.0,
        vaultHoldTimer = 0.0,   -- > 0: holding EIAJump+EIAVault briefly so Frostbite enters mantle reliably
        vaultCommit = nil,      -- tracks progress after a smart vault to avoid re-jumping unvaultable props
        vaultFailed = nil,      -- per-cell cooldown table for failed smart vaults
        phys = newPhysState(),
    }
end

-- Breadcrumbs: every 2 m the bot walks while not stuck, its position - ground it really crossed, so the way back along
-- them is open even where the navmesh is wrong.
local function dropCrumb(state, feet)
    local crumbs = state.crumbs
    local last = crumbs[#crumbs]
    if last and flatDistance(feet, last) > 30 then
        table.clear(crumbs) -- a new life: the old trail is somewhere else
        last = nil
    end
    if not last or flatDistance(feet, last) > 2 then
        table.insert(crumbs, feet)
        if #crumbs > CRUMBS then
            table.remove(crumbs, 1)
        end
    end
end

-- A long stuck at a spot bots got long-stuck at before (within 3 m, last 60 s): something the navmesh doesn't know is
-- there (wire, a fortification) - block the obstacle ahead for paths, 10 minutes at a chokepoint (3+ in 5 minutes).
-- Returns true when a redirected GetClosestReachable substitute path was dropped so callers skip condemning the real goal.
local function noteLongStuck(bot, feet, dx, dz)
    local now = Clock.now
    local nav = bot.nav
    if nav and nav.steering and (nav.pathRedirected or nav.requestRedirected) and nav.goal then
        -- Stalled along a GetClosestReachable substitute path: drop the substitute and let the full planner
        -- try the original logical goal before ever condemning it in shared BadGoals.
        if nav.request and nav.request ~= 0 and NavMesh.CancelPath then
            NavMesh:CancelPath(nav.request)
            nav.request = 0
        end
        nav.failedRedirectGoal = nav.goal
        nav.failedRedirectUntil = now + REDIRECT_FAIL_COOLDOWN
        nav.path = {}
        nav.index = 1
        nav.requestGoal = nil
        nav.requestLogicalGoal = nil
        nav.requestRedirected = false
        nav.requestCallerGoal = nil
        nav.requestId = 0
        nav.requestIsProbe = false
        nav.pathGoal = nil
        nav.pathCallerGoal = nil
        nav.pathRedirected = false
        nav.pathMoving = false
        nav.pathIsProbe = false
        nav.stuck = true
        nav.requestCooldown = 0
        nav.retryTimer = 0
        return true
    end
    -- Require the tracked goal to be static in its own category and match this tick's live static target so switching
    -- between moving and static goals while a new path is pending never condemns the previous target.
    local live = nav and nav.steering and nav.liveGoal or nil
    local goal = live and not nav.pathRedirected and not nav.requestRedirected
        and (nav.pathGoal or nav.requestGoal or nav.goal) or nil
    local goalStatic = false
    local goalFromProbe = false
    if nav then
        if nav.pathGoal ~= nil then
            goalStatic = not nav.pathMoving
            goalFromProbe = nav.pathIsProbe == true
        elseif nav.requestGoal ~= nil then
            goalStatic = not nav.requestMoving
            goalFromProbe = nav.requestIsProbe == true
        else
            goalStatic = not nav.requestMoving
            goalFromProbe = nav.goalIsProbe == true
        end
    end
    local entryMoving = not (nav and nav.steering and live ~= nil and goalStatic)
    local phys = ensurePhys(bot.steer)
    local botId = bot and ((bot.player and bot.player.id) or bot.id) or 0
    local evId = phys and (phys.eventId or 0) or 0
    local repeated, repeatedStatic, recent = false, false, 0
    local sameEventRecorded = false
    local selfEventCounted = false
    for _, spot in ipairs(longStuckSpots) do
        local near = math.sqrt((spot.x - feet.x) ^ 2 + (spot.z - feet.z) ^ 2) < 3
            and math.abs((spot.y or feet.y) - feet.y) < 2.5
        if near and now - spot.at < 60 then
            repeated = true
            if not spot.moving then
                repeatedStatic = true
            end
            if evId > 0 and spot.botId == botId and spot.eventId == evId and spot.moving == entryMoving then
                sameEventRecorded = true
            end
        end
        if near and now - spot.at < 300 then
            if evId > 0 and spot.botId == botId and spot.eventId == evId then
                if not selfEventCounted then
                    selfEventCounted = true
                    recent += 1
                end
            else
                recent += 1
            end
        end
    end
    if not sameEventRecorded then
        table.insert(longStuckSpots, { x = feet.x, y = feet.y, z = feet.z, at = now, moving = entryMoving, botId = botId, eventId = evId })
        if #longStuckSpots > 128 then
            table.remove(longStuckSpots, 1)
        end
    end
    if not repeated then
        return false
    end
    -- Feed repeated long-stuck chokepoints into LocalNav's ephemeral danger memory at most once per stuck event.
    if evId == 0 or phys.dangerNotedEvent ~= evId then
        if evId > 0 then
            phys.dangerNotedEvent = evId
        end
        LocalNav.NoteDangerSpot(bot.player.teamId, feet, 0.75)
    end
    local chokepoint = recent >= 2
    -- Within 8 m of a static goal itself: the goal is the trouble - on the bad-goal list (it is moved toward the bot).
    if repeatedStatic and goal and goalStatic and goal.x == live.x and goal.y == live.y and goal.z == live.z
        and math.sqrt((goal.x - feet.x) ^ 2 + (goal.z - feet.z) ^ 2) < 8 then
        local activeProbe = nav.probeGoal ~= nil and live == nav.probeGoal
        if activeProbe or goalFromProbe then
            if activeProbe then
                local unconfirmedProbe = not nav.probeCrossing
                if nav.request and nav.request ~= 0 and NavMesh.CancelPath then
                    NavMesh:CancelPath(nav.request)
                    nav.request = 0
                end
                nav.requestGoal = nil
                nav.requestLogicalGoal = nil
                nav.requestRedirected = false
                nav.requestCallerGoal = nil
                nav.requestId = 0
                nav.requestIsProbe = false
                nav.path = {}
                nav.index = 1
                nav.pathGoal = nil
                nav.pathCallerGoal = nil
                nav.pathRedirected = false
                nav.pathMoving = false
                nav.pathIsProbe = false
                nav.goalIsProbe = false
                nav.lastResultFloorLock = false
                if unconfirmedProbe then
                    nav.lastResultGoal = nav.probeGoal
                    nav.lastResultState = "failed"
                    nav.lastResultEnd = nil
                    return true
                end
                return false
            end
            -- Reverse handoff: an ordinary static caller inherited an unreplaced probe partial path.
            -- Drop the inherited probe state so the new caller issues its own request before blaming the goal.
            nav.stuck = true
            nav.requestCooldown = 0
            nav.retryTimer = 0
            nav.path = {}
            nav.index = 1
            nav.pathGoal = nil
            nav.pathCallerGoal = nil
            nav.pathRedirected = false
            nav.pathMoving = false
            nav.pathIsProbe = false
            nav.goalIsProbe = false
            return true
        end
        BadGoals.Note(goal)
    end
    local at = feet + vector.create(dx * 2.5, 0, dz * 2.5)
    -- Never poison an interactive doorway as a 10-minute solid obstacle.
    if Doors.Near(feet, 2.0) or Doors.Near(at, 2.0) then
        Stats.Add("navDoorBlocksAvoided")
        bot.nav.stuck = true
        return false
    end
    -- Skip duplicate obstacle marking when no path exists, right after a same-spot lift, or already marked this event.
    local hasNoPath = nav ~= nil and #nav.path == 0 and (nav.failed or 0) >= 1
    local alreadyMarkedEvent = evId > 0 and (phys.stage or 0) >= 2 and phys.obstacleMarkedEvent == evId
    if hasNoPath or alreadyMarkedEvent or justLiftedHere(nav, feet) then
        bot.nav.stuck = true
        return false
    end
    -- (Near an MCOM too: without a mark every re-plan leads back into the same wedge.)
    bot.nav.stuck = true
    if evId > 0 then
        phys.obstacleMarkedEvent = evId
    end
    -- By the water an obstacle mark would lift the water's own block with it: a hard block there instead.
    -- Only place a 10-minute wide chokepoint mark when a real chest-high solid wall is confirmed ahead; knee-high
    -- rubble or snow ridges get a shorter narrow mark so mountain passes do not self-seal.
    local chestWall = probeBlocked(feet, dx, dz, CHEST_HEIGHT, 1.4)
    local nearWater = Water.Near(at)
    local wideChoke = chokepoint and chestWall
    local markSec = wideChoke and 600 or ((nearWater or chestWall) and 90 or 45)
    if nearWater then
        NavMesh:MarkHardBlocked(feet + vector.create(dx * 1.5, 0, dz * 1.5), wideChoke and 3.0 or 2.0, markSec)
    elseif wideChoke then
        NavMesh:MarkObstacle(at, 2.0, markSec)
    else
        NavMesh:MarkObstacle(at, 1.0, markSec)
    end
    Stats.Add(wideChoke and "chokepointBlocks" or "obstacleBlocks")
    Log.Limited("repeated long stuck", string.format("%s: repeated long stuck at [%.1f, %.1f, %.1f] (chest/knee %s/%s) - blocking the obstacle ahead for paths (%s), re-planning",
        bot.name, feet.x, feet.y, feet.z, tostring(chestWall), tostring(probeBlocked(feet, dx, dz, KNEE_HEIGHT, 1.2)),
        markSec == 600 and "10 min" or string.format("%d s", markSec)))
    return false
end

-- A window within `range` found by rays in 12 directions: wall at sill height, open at chest, ground just past it.
-- Returns the wall point and outward direction closest to (prefX, prefZ), or nil.
local function findWindow(feet, prefX, prefZ, range)
    local best, bestWall, bestX, bestZ = -2, nil, 0, 0
    for k = 0, 11 do
        local angle = 0.5235988 * k
        local wx, wz = math.cos(angle), math.sin(angle)
        local sill = feet + vector.create(0, 0.9, 0)
        local wall = rayHits(sill, sill + vector.create(wx * range, 0, wz * range))
        if wall then -- a wall at sill height
            local d = math.sqrt((wall.position.x - feet.x) ^ 2 + (wall.position.z - feet.z) ^ 2)
            local chest = feet + vector.create(0, 1.5, 0)
            if not rayHits(chest, chest + vector.create(wx * (d + 0.8), 0, wz * (d + 0.8))) then -- an opening, not solid wall
                local x, z = feet.x + wx * (d + 1.2), feet.z + wz * (d + 1.2)
                local ground = rayHits(vector.create(x, feet.y + 1.0, z), vector.create(x, feet.y - 2.5, z))
                if ground and not Water.IsDeep(ground.position)
                    and not Water.IsWaterAt(ground.position.x, ground.position.y, ground.position.z) then -- dry ground past it, no drop
                    local score = wx * prefX + wz * prefZ
                    if score > best then
                        best, bestWall, bestX, bestZ = score, vector.create(feet.x + wx * d, feet.y, feet.z + wz * d), wx, wz
                    end
                end
            end
        end
    end
    return bestWall, bestX, bestZ
end

-- The stuck detour's direction: checks all 7 angles symmetrically by closeness to the wanted way (flipped by each bot's
-- recoverySide), using level probes (independent of forward downhill activeSlopeRise) so hillside/rubble slopes do not
-- falsely reject every direction into a blind random fling. Falls back to the best chest-clear and grounded angle when
-- all knee rays catch low curbs or rubble.
local RECOVERY_OFFSETS = { math.rad(45), math.rad(-45), math.rad(90), math.rad(-90), math.rad(135), math.rad(-135), math.rad(180) }
local RECOVERY_REACH = 1.8
local RECOVERY_GROUND_DROP = 1.8
local RECOVERY_FAILED = 10.0

local function pickRecovery(state, feet, dx, dz)
    local now = Clock.now
    if state.recoveryPoint and (state.recoveryTicks or 0) >= 3
        and flatDistance(feet, state.recoveryFrom) < 2.5 and now - state.recoveryAt < 5 then
        table.insert(state.recoveryFailed, { x = state.recoveryPoint.x, y = state.recoveryPoint.y, z = state.recoveryPoint.z,
            untilTime = now + RECOVERY_FAILED })
        if #state.recoveryFailed > 4 then
            table.remove(state.recoveryFailed, 1)
        end
        Stats.Add("recoveryFailed")
    end
    state.recoveryPoint = nil
    state.recoveryTicks = 0
    state.recoveryDetourActive = false
    state.recoverySide = state.recoverySide or (math.random() < 0.5 and -1 or 1)
    local savedSlope = activeSlopeRise
    activeSlopeRise = 0.0
    local nOff = #RECOVERY_OFFSETS
    local startIdx = state.recoveryIndex % nOff
    state.recoveryIndex += 1
    local hasReachable = NavMesh ~= nil and NavMesh.IsReachable ~= nil
    local hasStraight = NavMesh ~= nil and NavMesh.CanGoStraight ~= nil
    local straightOffset, straightPoint = nil, nil
    local clearOffset, clearPoint = nil, nil
    local steepOffset, steepPoint = nil, nil
    local chestOffset, chestPoint = nil, nil
    for k = 0, nOff - 1 do
        local offset = RECOVERY_OFFSETS[(startIdx + k) % nOff + 1] * state.recoverySide
        local ax, az = rotate(dx, dz, offset)
        local point = feet + vector.create(ax * RECOVERY_REACH, 0, az * RECOVERY_REACH)
        local failed = false
        for _, f in ipairs(state.recoveryFailed) do
            if now < f.untilTime and flatDistance(f, point) < 0.9 and math.abs(f.y - point.y) < 2 then
                failed = true
                break
            end
        end
        local wet = not state.water.swimming
            and Water.StepIntoWater(feet, ax, az, vector.create(feet.x + ax * 4.0, feet.y, feet.z + az * 4.0), nil, false)
        local ground = (not failed and not wet and not probeBlocked(feet, ax, az, CHEST_HEIGHT, RECOVERY_REACH))
            and rayHits(point + vector.create(0, 1.0, 0), point - vector.create(0, RECOVERY_GROUND_DROP, 0)) or nil
        if ground then
            local gentleSlope = math.abs(ground.position.y - feet.y) <= RECOVERY_MAX_STEP_DY
            local meshOk = true
            if hasReachable then
                local reach, onMesh = NavMesh:IsReachable(feet, point)
                if onMesh and not reach then
                    meshOk = false
                end
            end
            if not probeBlocked(feet, ax, az, KNEE_HEIGHT, RECOVERY_REACH) then
                if meshOk and gentleSlope and (not hasStraight or NavMesh:CanGoStraight(feet, point)) then
                    local farPoint = feet + vector.create(ax * RECOVERY_DEEP_REACH, 0, az * RECOVERY_DEEP_REACH)
                    local deepOpen = not probeBlocked(feet, ax, az, CHEST_HEIGHT, RECOVERY_DEEP_REACH)
                        and (not hasStraight or NavMesh:CanGoStraight(feet, farPoint))
                    if deepOpen then
                        activeSlopeRise = savedSlope
                        return offset, false, point
                    elseif not straightOffset then
                        straightOffset, straightPoint = offset, point
                    end
                elseif meshOk and gentleSlope and not clearOffset then
                    clearOffset, clearPoint = offset, point
                elseif meshOk and not steepOffset then
                    steepOffset, steepPoint = offset, point
                end
            elseif meshOk and gentleSlope and not chestOffset then
                chestOffset, chestPoint = offset, point
            elseif meshOk and not steepOffset then
                steepOffset, steepPoint = offset, point
            end
        end
    end
    activeSlopeRise = savedSlope
    if straightOffset then
        return straightOffset, false, straightPoint
    end
    if clearOffset then
        return clearOffset, false, clearPoint
    end
    if chestOffset then
        Stats.Add("recoveryChestFallback")
        return chestOffset, true, chestPoint
    end
    if steepOffset then
        return steepOffset, true, steepPoint
    end
    return nil, true, nil
end

-- Queries NavMesh:FindRandomReachable for a guaranteed reachable open escape spot near `feet`,
-- favoring open corridors that also make progress toward the active navigation goal while excluding
-- directions that recently failed at this anchor before scoring.
local function findReachableEscape(bot, feet)
    if not NavMesh or not NavMesh.FindRandomReachable then
        return nil
    end
    local state = bot and bot.steer
    local team = bot and bot.player and bot.player.teamId
    local navGoal = bot and bot.nav and bot.nav.goal
    local goalDist = navGoal and flatDistance(feet, navGoal) or nil
    local chestFrom = vector.create(feet.x, feet.y + CHEST_HEIGHT, feet.z)
    local bestSpot, bestScore = nil, -1e9
    local fallbackSpot, fallbackScore = nil, -1e9
    for _ = 1, 5 do
        local cand = NavMesh:FindRandomReachable(feet, ESCAPE_REACHABLE_RADIUS, feet)
        if cand and math.abs(cand.y - feet.y) <= ESCAPE_REACHABLE_MAX_DY and not Water.IsDeep(cand)
            and not (team and Game and Game.IsOutsideCombatArea and Game:IsOutsideCombatArea(cand, team)) then
            local hardFailed, softDemoted = Steering.IsEscapeDirFailed(state, feet, cand)
            if not hardFailed then
                local d = flatDistance(cand, feet)
                if d >= ESCAPE_REACHABLE_MIN_DIST
                    and not anyHit(chestFrom, vector.create(cand.x, cand.y + CHEST_HEIGHT, cand.z)) then
                    local progress = goalDist and (goalDist - flatDistance(cand, navGoal)) or 0.0
                    local score = d + progress * 0.45
                    if not softDemoted then
                        if score > bestScore then
                            bestSpot, bestScore = cand, score
                        end
                    elseif score > fallbackScore then
                        fallbackSpot, fallbackScore = cand, score
                    end
                end
            end
        end
    end
    return bestSpot or fallbackSpot
end

-- Clears any active detour and cancels unexecuted recovery-point accounting so cancelled detours are never marked failed.
local function clearDetour(state, keepRecovery)
    state.detourTimer = 0.0
    state.detourDirX = nil
    state.detourDirZ = nil
    state.detourMinTimer = 0.0
    state.detourFromStuck = false
    state.detourOnStairs = false
    state.recoveryDetourActive = false
    if not keepRecovery and (state.recoveryTicks or 0) < 3 then
        state.recoveryPoint = nil
        state.recoveryTicks = 0
    end
end

-- Locks a detour in world XZ coordinates so orbiting a nearby waypoint cannot trace circles.
local function setWorldDetour(state, dx, dz, yaw, duration, minCommit, fromStuck, keepRecovery)
    local rx, rz = rotate(dx, dz, yaw)
    state.detourYaw = yaw
    state.detourDirX = rx
    state.detourDirZ = rz
    state.detourTimer = duration
    state.detourMinTimer = minCommit or DETOUR_MIN_COMMIT
    state.detourFromStuck = fromStuck == true
    state.detourOnStairs = (fromStuck == true) and (state.onStairs == true)
    state.recoveryDetourActive = keepRecovery == true
    if not keepRecovery and (state.recoveryTicks or 0) < 3 then
        state.recoveryPoint = nil
        state.recoveryTicks = 0
    end
end

-- A swimmer without an exit can follow its own trail. Bound the lifetime even if another task takes control.
local function followTrail(state, feet, point, duration, isCrumb)
    state.backtrackTo = point
    state.backtrackFrom = feet
    state.backtrackIsCrumb = isCrumb == true
    state.backtrackTimer = duration
    state.backtrackWater = false
    state.backtrackStartX = nil
    state.backtrackStartZ = nil
    state.progressMark = feet
    state.progressTimer = STUCK_PERIOD
    clearDetour(state)
    local phys = ensurePhys(state)
    phys.backtrackExecTicks = 0
    local dx, dz = point.x - feet.x, point.z - feet.z
    local len = math.sqrt(dx * dx + dz * dz)
    if len > 1e-3 then
        phys.backtrackDirX, phys.backtrackDirZ = dx / len, dz / len
    else
        phys.backtrackDirX, phys.backtrackDirZ = 0.0, 0.0
    end
    local swimming = state.water.swimming or Water.InWater(feet.x, feet.y, feet.z)
    state.swimBacktrackUntil = swimming and Clock.now + duration or nil
end

local function isCrumbFailed(state, point)
    local list = state.failedCrumbs
    if not list then
        return false
    end
    local now = Clock.now
    for i = 1, #list do
        local rec = list[i]
        if rec.untilTime > now
            and flatDistance(rec, point) < ESCAPE_OPT.CRUMB_FAIL_RADIUS
            and math.abs(rec.y - point.y) <= ESCAPE_OPT.CRUMB_FAIL_MAX_DY then
            return true
        end
    end
    return false
end

local function markCrumbFailed(state, point)
    if not point then
        return
    end
    local list = state.failedCrumbs
    if not list then
        list = {}
        state.failedCrumbs = list
    end
    local now = Clock.now
    local untilTime = now + ESCAPE_OPT.CRUMB_FAIL_TTL
    local slot = nil
    local oldestIdx, oldestTime = 1, math.huge
    for i = 1, #list do
        local rec = list[i]
        if flatDistance(rec, point) < ESCAPE_OPT.CRUMB_FAIL_RADIUS
            and math.abs(rec.y - point.y) <= ESCAPE_OPT.CRUMB_FAIL_MAX_DY then
            rec.x, rec.y, rec.z, rec.untilTime = point.x, point.y, point.z, untilTime
            return
        end
        if rec.untilTime <= now and not slot then
            slot = rec
        elseif rec.untilTime < oldestTime then
            oldestIdx, oldestTime = i, rec.untilTime
        end
    end
    if slot then
        slot.x, slot.y, slot.z, slot.untilTime = point.x, point.y, point.z, untilTime
    elseif #list < ESCAPE_OPT.CRUMB_FAIL_CAP then
        list[#list + 1] = { x = point.x, y = point.y, z = point.z, untilTime = untilTime }
    else
        local rec = list[oldestIdx]
        rec.x, rec.y, rec.z, rec.untilTime = point.x, point.y, point.z, untilTime
    end
end

function Steering.MarkCrumbFailed(state, point)
    if state and point then
        markCrumbFailed(state, point)
    end
end

-- Unified completion/failure handler for crumb, reachable, radial, and onMesh backtracks (both checkStuck stalls
-- and Steer expiry/arrival). Only records a direction/crumb failed after movement actually executed without progress.
function Steering.FinishBacktrack(bot, state, feet, stalled)
    local phys = ensurePhys(state)
    local wasWater = state.backtrackWater == true
    local inWaterNow = state.water ~= nil and (state.water.swimming or Water.InWater(feet.x, feet.y, feet.z))
    local escapedFar = wasWater and state.backtrackStartX ~= nil
        and ((feet.x - state.backtrackStartX) ^ 2 + (feet.z - state.backtrackStartZ) ^ 2) >= WATER_BLOCK.ESCAPE_REPLAN_DIST_SQ
    local from = state.backtrackFrom
    local to = state.backtrackTo
    local isCrumb = state.backtrackIsCrumb == true
    local moveFrom = from or state.progressMark
    local moved = moveFrom ~= nil and flatDistance(feet, moveFrom) >= STUCK_DISTANCE
    local minExec = phys.botUpdateActive and 2 or 1
    local executed = (phys.backtrackExecTicks or 0) >= minExec
    if not wasWater and not inWaterNow and to ~= nil and from ~= nil then
        if (stalled or not moved) and executed then
            if isCrumb then
                markCrumbFailed(state, to)
            end
            Steering.MarkEscapeDirFailed(state, from, to)
            if phys.unwedge then
                phys.unwedge.hadOrdinaryRecovery = true
            end
        elseif not stalled and moved then
            state.progressMark = feet
            state.progressTimer = STUCK_PERIOD
            state.lastBacktrackCrumb = isCrumb and to or nil
            state.lastBacktrackTarget = to
            state.lastBacktrackFrom = from
            state.lastBacktrackEndAt = Clock.now
        end
    end
    state.backtrackTimer = 0.0
    state.backtrackTo = nil
    state.backtrackFrom = nil
    state.backtrackIsCrumb = false
    state.backtrackWater = false
    state.backtrackStartX = nil
    state.backtrackStartZ = nil
    state.swimBacktrackUntil = nil
    phys.backtrackExecTicks = 0
    phys.backtrackDirX = 0.0
    phys.backtrackDirZ = 0.0
    if not stalled then
        if not wasWater or escapedFar or (state.water.replanTimer or 0) <= 0 then
            bot.nav.stuck = true
            if wasWater then
                state.water.replanTimer = 1.5
            end
        end
    end
end

local function isBlockedHit(hit)
    return hit ~= false and hit ~= nil and (type(hit) ~= "number" or hit < ESCAPE_OPT.CRUMB_WALKABLE_NY)
end

local function crumbLineClear(feet, point, dist, allowWater)
    if not (RaycastManager and RaycastManager.RaycastHits) then
        return true
    end
    local reach = math.min(math.max(dist - 0.3, 0.4), ESCAPE_OPT.CRUMB_PROBE_LEN)
    local frac = reach / dist
    local ux = (point.x - feet.x) / dist
    local uz = (point.z - feet.z) / dist
    local tx, tz = feet.x + ux * reach, feet.z + uz * reach
    local endY = feet.y + (point.y - feet.y) * frac
    if allowWater then
        local chest = RaycastManager:RaycastHits(OBSTACLE_FLAGS,
            vector.create(feet.x, feet.y + CHEST_HEIGHT, feet.z), vector.create(tx, endY + CHEST_HEIGHT, tz),
            PROBE_REACH)
        return not isBlockedHit(chest)
    end
    local chest, knee = RaycastManager:RaycastHits(OBSTACLE_FLAGS,
        vector.create(feet.x, feet.y + CHEST_HEIGHT, feet.z), vector.create(tx, endY + CHEST_HEIGHT, tz),
        vector.create(feet.x, feet.y + KNEE_HEIGHT, feet.z), vector.create(tx, endY + KNEE_HEIGHT, tz),
        PROBE_REACH)
    return not isBlockedHit(chest) and not isBlockedHit(knee)
end

local function isCrumbRayBlocked(state, feet, c, inWater, now)
    local list = state and state.crumbBlocked
    if not list then
        return false
    end
    for i = 1, #list do
        local rec = list[i]
        if rec.allowWater == inWater and now >= rec.at and now < rec.untilTime
            and math.abs(feet.y - rec.ay) <= FLOOR_MISMATCH_DY
            and math.abs(c.y - rec.cy) <= ESCAPE_OPT.CRUMB_FAIL_MAX_DY then
            local adx, adz = feet.x - rec.ax, feet.z - rec.az
            local cdx, cdz = c.x - rec.cx, c.z - rec.cz
            if (adx * adx + adz * adz) < PHYS_STUCK.CRUMB_CURSOR_RADIUS_SQ
                and (cdx * cdx + cdz * cdz) < 0.25 then
                return true
            end
        end
    end
    return false
end

local function markCrumbRayBlocked(state, feet, c, inWater, now)
    local list = state.crumbBlocked
    if not list then
        list = {}
        state.crumbBlocked = list
    end
    local untilTime = now + PHYS_STUCK.CRUMB_BLOCKED_TTL
    local slot = nil
    local oldestIdx, oldestTime = 1, math.huge
    for i = 1, #list do
        local rec = list[i]
        if rec.allowWater == inWater and math.abs(c.y - rec.cy) <= ESCAPE_OPT.CRUMB_FAIL_MAX_DY
            and (c.x - rec.cx) ^ 2 + (c.z - rec.cz) ^ 2 < 0.25
            and (feet.x - rec.ax) ^ 2 + (feet.z - rec.az) ^ 2 < PHYS_STUCK.CRUMB_CURSOR_RADIUS_SQ then
            rec.ax, rec.ay, rec.az = feet.x, feet.y, feet.z
            rec.cx, rec.cy, rec.cz = c.x, c.y, c.z
            rec.at, rec.untilTime = now, untilTime
            return
        end
        if (now < rec.at or now >= rec.untilTime) and not slot then
            slot = rec
        elseif rec.untilTime < oldestTime then
            oldestIdx, oldestTime = i, rec.untilTime
        end
    end
    if slot then
        slot.ax, slot.ay, slot.az = feet.x, feet.y, feet.z
        slot.cx, slot.cy, slot.cz = c.x, c.y, c.z
        slot.allowWater, slot.at, slot.untilTime = inWater, now, untilTime
    elseif #list < PHYS_STUCK.CRUMB_BLOCKED_CAP then
        list[#list + 1] = {
            ax = feet.x, ay = feet.y, az = feet.z,
            cx = c.x, cy = c.y, cz = c.z,
            allowWater = inWater, at = now, untilTime = untilTime,
        }
    else
        local rec = list[oldestIdx]
        rec.ax, rec.ay, rec.az = feet.x, feet.y, feet.z
        rec.cx, rec.cy, rec.cz = c.x, c.y, c.z
        rec.allowWater, rec.at, rec.untilTime = inWater, now, untilTime
    end
end

-- Selects a non-failed breadcrumb for backing out. When checkClear is true, only returns a candidate whose
-- slope-aware clearance probe passed (never falling back to ray-blocked crumbs). Distinguishes hitting the 4-probe
-- budget from ray-blocked candidates via a full-signature cursor plus a bounded short-TTL ray-blocked cache so
-- alternating Steering/Navigator ranges advance cleanly without pruning unprobed history.
function Steering.PickEscapeCrumb(state, feet, minDist, maxDist, maxDy, checkClear, fallbackMinDist, fallbackMaxDy, allowWater)
    local crumbs = state and state.crumbs
    if not crumbs or #crumbs == 0 then
        return nil
    end
    local now = Clock.now
    local inWater = allowWater == true
    local tailCrumb = crumbs[#crumbs]
    local startCi = #crumbs
    if checkClear and state.crumbProbeCursor ~= nil and state.crumbProbeAnchorX ~= nil
        and state.crumbProbeLen == #crumbs
        and state.crumbProbeTail == tailCrumb
        and state.crumbProbeMinDist == minDist
        and state.crumbProbeMaxDist == maxDist
        and state.crumbProbeMaxDy == maxDy
        and state.crumbProbeFallbackMin == fallbackMinDist
        and state.crumbProbeFallbackMaxDy == fallbackMaxDy
        and state.crumbProbeAllowWater == inWater
        and now >= (state.crumbProbeAt or -1e9)
        and (now - (state.crumbProbeAt or -1e9)) < PHYS_STUCK.CRUMB_CURSOR_TTL
        and math.abs(feet.y - (state.crumbProbeAnchorY or feet.y)) <= FLOOR_MISMATCH_DY then
        local adx = feet.x - state.crumbProbeAnchorX
        local adz = feet.z - state.crumbProbeAnchorZ
        if adx * adx + adz * adz < PHYS_STUCK.CRUMB_CURSOR_RADIUS_SQ then
            startCi = math.min(state.crumbProbeCursor, #crumbs)
            if startCi < 1 then
                startCi = #crumbs
            end
        end
    end
    local chosenIdx, fallbackClearIdx = nil, nil
    local demotedPrimaryIdx, demotedFallbackIdx = nil, nil
    local probesLeft = checkClear and ESCAPE_OPT.CRUMB_MAX_PROBES or 0
    local budgetHitAt = nil
    for ci = startCi, 1, -1 do
        local c = crumbs[ci]
        local cd = flatDistance(feet, c)
        local dy = math.abs(c.y - feet.y)
        local inPrimary = cd >= minDist and cd <= maxDist and dy <= maxDy
        local inFallback = (not inPrimary) and fallbackMinDist ~= nil
            and cd >= fallbackMinDist and cd < minDist and dy <= (fallbackMaxDy or maxDy)
        if (inPrimary or inFallback) and not isCrumbFailed(state, c) and (inWater or not Water.IsDeep(c)) then
            local hardDirFailed, softDirDemoted = false, false
            if not inWater then
                hardDirFailed, softDirDemoted = Steering.IsEscapeDirFailed(state, feet, c)
            end
            if not hardDirFailed and not (checkClear and isCrumbRayBlocked(state, feet, c, inWater, now)) then
                local clear = not checkClear
                if checkClear then
                    if probesLeft <= 0 then
                        budgetHitAt = ci
                        break
                    end
                    probesLeft -= 1
                    clear = crumbLineClear(feet, c, cd, inWater)
                    if not clear then
                        markCrumbRayBlocked(state, feet, c, inWater, now)
                    end
                end
                if clear then
                    if inPrimary then
                        if not softDirDemoted then
                            chosenIdx = ci
                            break
                        elseif not demotedPrimaryIdx then
                            demotedPrimaryIdx = ci
                        end
                    elseif not softDirDemoted then
                        if not fallbackClearIdx then
                            fallbackClearIdx = ci
                        end
                    elseif not demotedFallbackIdx then
                        demotedFallbackIdx = ci
                    end
                elseif checkClear and probesLeft <= 0 and ci > 1 then
                    budgetHitAt = ci - 1
                    break
                end
            end
        end
    end
    local pickIdx = chosenIdx or fallbackClearIdx or demotedPrimaryIdx or demotedFallbackIdx
    if not pickIdx then
        if checkClear and budgetHitAt ~= nil and budgetHitAt >= 1 then
            state.crumbProbeCursor = budgetHitAt
            state.crumbProbeAnchorX = feet.x
            state.crumbProbeAnchorY = feet.y
            state.crumbProbeAnchorZ = feet.z
            state.crumbProbeLen = #crumbs
            state.crumbProbeTail = tailCrumb
            state.crumbProbeAt = now
            state.crumbProbeMinDist = minDist
            state.crumbProbeMaxDist = maxDist
            state.crumbProbeMaxDy = maxDy
            state.crumbProbeFallbackMin = fallbackMinDist
            state.crumbProbeFallbackMaxDy = fallbackMaxDy
            state.crumbProbeAllowWater = inWater
        else
            state.crumbProbeCursor = nil
            state.crumbProbeTail = nil
            state.crumbProbeMinDist = nil
            state.crumbProbeMaxDist = nil
            state.crumbProbeMaxDy = nil
            state.crumbProbeFallbackMin = nil
            state.crumbProbeFallbackMaxDy = nil
            state.crumbProbeAllowWater = nil
        end
        return nil
    end
    state.crumbProbeCursor = nil
    state.crumbProbeTail = nil
    state.crumbProbeMinDist = nil
    state.crumbProbeMaxDist = nil
    state.crumbProbeMaxDy = nil
    state.crumbProbeFallbackMin = nil
    state.crumbProbeFallbackMaxDy = nil
    state.crumbProbeAllowWater = nil
    local picked = crumbs[pickIdx]
    for i = #crumbs, pickIdx + 1, -1 do
        table.remove(crumbs, i)
    end
    return picked
end

-- Little progress over STUCK_PERIOD while trying to move: jump a knee-high ledge or hop down a lip, else a hard sideways
-- detour (with a jump); block the cell ahead for paths; three windows at one spot is a long stuck.
local function checkStuck(bot, state, feet, dx, dz, distance, trustPath, goalDx, goalDz, waterHeld, backtracking)
    local gdx = goalDx or dx
    local gdz = goalDz or dz
    local probeDx, probeDz = dx, dz
    if state.detourTimer > 0 then
        local gl = math.sqrt(gdx * gdx + gdz * gdz)
        if gl > 1e-3 then
            probeDx, probeDz = gdx / gl, gdz / gl
        end
    end
    local backingDetour = not backtracking and state.detourTimer > 0
        and (not trustPath or math.abs(state.detourYaw or 0) > DETOUR_NO_SPRINT_YAW)
    local anchorDist = state.stuckAnchor and flatDistance(feet, state.stuckAnchor) or math.huge
    local anchorForward = state.stuckAnchor
        and ((feet.x - state.stuckAnchor.x) * gdx + (feet.z - state.stuckAnchor.z) * gdz) or math.huge
    local markForward = state.progressMark
        and ((feet.x - state.progressMark.x) * gdx + (feet.z - state.progressMark.z) * gdz) or math.huge
    local inCulDeSac = not backtracking and not trustPath and state.stuckStreak > 0
        and anchorDist < CULDESAC_ANCHOR_RADIUS and anchorForward < STUCK_DISTANCE
    local noProgress = state.progressMark ~= nil and (
        flatDistance(feet, state.progressMark) < STUCK_DISTANCE
        or ((backingDetour or inCulDeSac) and markForward < STUCK_DISTANCE)
    )
    if noProgress then
        if backtracking then
            -- Stalled while backing out: run unified completion/failure handler (retires failed crumbs and directions
            -- only when movement actually executed, and aborts backtrack cleanly).
            Steering.FinishBacktrack(bot, state, feet, true)
        elseif state.lastBacktrackTarget ~= nil and state.lastBacktrackFrom ~= nil
            and Clock.now - (state.lastBacktrackEndAt or -1e9) < ESCAPE_OPT.CRUMB_RETURN_WINDOW
            and flatDistance(feet, state.lastBacktrackFrom) < ESCAPE_OPT.CRUMB_RETURN_RADIUS
            and math.abs(feet.y - state.lastBacktrackFrom.y) <= ESCAPE_OPT.CRUMB_FAIL_MAX_DY then
            -- Backed out and ended right back at the same stuck spot: retire that crumb and world direction.
            if state.lastBacktrackCrumb ~= nil then
                markCrumbFailed(state, state.lastBacktrackCrumb)
            end
            Steering.MarkEscapeDirFailed(state, state.lastBacktrackFrom, state.lastBacktrackTarget)
            state.lastBacktrackCrumb = nil
            state.lastBacktrackTarget = nil
            state.lastBacktrackFrom = nil
        end
        local goalDy = state.steerGoalY and state.steerGoalY - feet.y or 0
        local stuckKind, yieldSide, blockerId, blockerIsHuman = LocalNav.ClassifyStuck(bot, feet, probeDx, probeDz, goalDy)
        if stuckKind == "traffic" then
            -- Friendly soldier ahead in a corridor or doorway: sidestep cleanly without poisoning the NavMesh,
            -- unless we stay pinned at the same spot (mutual traffic jam in a dead-end corner/pocket).
            local sameTraffic = (state.trafficStuckStreak or 0) > 0
                and Clock.now - (state.lastTrafficStuckAt or -1e9) < 6.0
                and state.trafficAnchor ~= nil and flatDistance(feet, state.trafficAnchor) < 2.5
            state.trafficStuckStreak = sameTraffic and (state.trafficStuckStreak + 1) or 1
            if not sameTraffic then
                state.trafficAnchor = feet
            end
            state.lastTrafficStuckAt = Clock.now
            -- Of two bots jammed on each other the higher id escalates first (at streak 3), while the lower id keeps
            -- yielding until TRAFFIC_LOWER_ID_STREAK (or immediately at streak 3 if blocked by a human) so jams break.
            if state.trafficStuckStreak < 3
                or ((bot.player.id or 0) < (blockerId or 0) and not blockerIsHuman and state.trafficStuckStreak < TRAFFIC_LOWER_ID_STREAK) then
                if waterHeld then
                    local sx, sz = rotate(probeDx, probeDz, yieldSide * 0.95)
                    local sideCand = vector.create(feet.x + sx * 2.5, feet.y, feet.z + sz * 2.5)
                    if not Water.StepIntoWater(feet, sx, sz, sideCand, feet.y, false)
                        and not probeBlocked(feet, sx, sz, CHEST_HEIGHT, 1.8) then
                        state.backtrackTo = sideCand
                        state.backtrackFrom = feet
                        state.backtrackIsCrumb = false
                        state.backtrackTimer = 1.2
                        state.backtrackWater = true
                        state.backtrackStartX = feet.x
                        state.backtrackStartZ = feet.z
                        state.progressMark = feet
                        state.progressTimer = STUCK_PERIOD
                    end
                else
                    setWorldDetour(state, probeDx, probeDz, yieldSide * 0.95, 0.85, DETOUR_MIN_COMMIT, true)
                end
                state.progressMark = feet
                state.progressTimer = STUCK_PERIOD
                return
            end
            -- Consecutive traffic stalls at the same spot: escalate to real recovery (detour/replan/
            -- backtrack) while keeping stuckKind == "traffic", so nothing is marked blocked (see noteLongStuck below).
            Stats.Add("navTrafficDeadlockEscapes")
        else
            state.trafficStuckStreak = 0
        end
        local sameSpotRadius = (not trustPath and (backingDetour or inCulDeSac)) and CULDESAC_ANCHOR_RADIUS or 2.5
        local sameSpot = state.stuckStreak > 0 and Clock.now - (state.lastStuckAt or -1e9) < 5
            and state.stuckAnchor ~= nil and anchorDist < sameSpotRadius
        local nextStreak = sameSpot and (state.stuckStreak + 1) or 1
        local triedReachEscape = false
        local ledge = not waterHeld and probeBlocked(feet, probeDx, probeDz, KNEE_HEIGHT, 1.0)
            and not probeBlocked(feet, probeDx, probeDz, CHEST_HEIGHT, 1.2)
        local dropHop = not waterHeld and not ledge and goalDy < -0.4
            and not probeBlocked(feet, probeDx, probeDz, KNEE_HEIGHT, 1.0)
            and not probeBlocked(feet, probeDx, probeDz, CHEST_HEIGHT, 1.2)
        if dropHop then
            Stats.Add("dropHops")
        end
        if (ledge or dropHop) and hasHeadroom(feet, 2.3) then
            bot.move.jump = true
            state.jumpCooldown = 1.0
            clearDetour(state)
            Stats.Add("ledgeJumps")
        elseif waterHeld then
            local recovery, _, recPoint = pickRecovery(state, feet, probeDx, probeDz)
            local dryRecovery = false
            if recovery and recPoint then
                local rdx, rdz = recPoint.x - feet.x, recPoint.z - feet.z
                local rl = math.sqrt(rdx * rdx + rdz * rdz)
                if rl > 1e-3 and not Water.IsDeep(recPoint)
                    and not Water.StepIntoWater(feet, rdx / rl, rdz / rl, recPoint, feet.y, false) then
                    dryRecovery = true
                    clearDetour(state)
                    state.recoveryPoint, state.recoveryFrom, state.recoveryAt, state.recoveryTicks = recPoint, feet, Clock.now, 0
                    state.backtrackTo = recPoint
                    state.backtrackFrom = feet
                    state.backtrackIsCrumb = false
                    state.backtrackTimer = 1.6
                    state.backtrackWater = true
                    state.backtrackStartX = feet.x
                    state.backtrackStartZ = feet.z
                    state.progressMark = feet
                    state.progressTimer = STUCK_PERIOD
                    Stats.Add("recoveryProbed")
                end
            end
            if not dryRecovery then
                triedReachEscape = true
                local reachEscape = findReachableEscape(bot, feet)
                if reachEscape then
                    followTrail(state, feet, reachEscape, TRAIL_BACKTRACK_TIME)
                    state.backtrackWater = true
                    Stats.Add("recoveryReachableEscape")
                end
            end
        else
            local recovery, kneeBlocked, recPoint = pickRecovery(state, feet, probeDx, probeDz)
            local usedReachEscape = false
            local jumpCd = 1.5
            if recovery and (not kneeBlocked or nextStreak == 1) then
                state.recoveryPoint, state.recoveryFrom, state.recoveryAt, state.recoveryTicks = recPoint, feet, Clock.now, 0
                Stats.Add("recoveryProbed")
                setWorldDetour(state, probeDx, probeDz, recovery, 1.25, RECOVERY_MIN_COMMIT, true, true)
                if kneeBlocked then
                    jumpCd = 1.2
                end
            else
                triedReachEscape = true
                local reachEscape = findReachableEscape(bot, feet)
                if reachEscape then
                    followTrail(state, feet, reachEscape, TRAIL_BACKTRACK_TIME)
                    Stats.Add("recoveryReachableEscape")
                    usedReachEscape = true
                elseif recovery then
                    state.recoveryPoint, state.recoveryFrom, state.recoveryAt, state.recoveryTicks = recPoint, feet, Clock.now, 0
                    Stats.Add("recoveryProbed")
                    setWorldDetour(state, probeDx, probeDz, recovery, 1.25, RECOVERY_MIN_COMMIT, true, true)
                    jumpCd = 1.2
                else
                    Stats.Add("recoveryRandom")
                    local randYaw = (math.random() < 0.5 and -1 or 1) * (1.2 + math.random() * 0.8)
                    setWorldDetour(state, probeDx, probeDz, randYaw, 1.25, RECOVERY_MIN_COMMIT, true)
                end
            end
            if not usedReachEscape and state.jumpCooldown <= 0 and hasHeadroom(feet, 2.3) then
                bot.move.jump = true
                state.jumpCooldown = jumpCd
            end
        end
        local phys = ensurePhys(state)
        if phys.unwedge then
            phys.unwedge.hadOrdinaryRecovery = true
            if (phys.stage or 0) >= 1 and not phys.unwedge.active and Clock.now >= (phys.nextRetryAt or 0.0) then
                phys.unwedge.pendingProbe = true
            end
        end
        bot.nav.stuck = true
        local hasNoPath = bot.nav ~= nil and #bot.nav.path == 0 and (bot.nav.failed or 0) >= 1
        local evId = phys.eventId or 0
        local softAlreadyMarked = evId > 0 and (phys.stage or 0) >= 2 and phys.softBlockedEvent == evId
        if stuckKind == "blocked" and not hasNoPath and not softAlreadyMarked and not justLiftedHere(bot.nav, feet) then
            NavMesh:MarkBlocked(feet + vector.create(probeDx * 1.5, 0, probeDz * 1.5), 1.0, 20)
            if evId > 0 then
                phys.softBlockedEvent = evId
            end
        end
        Stats.Add("stuckMoves")
        -- Caught on an open gate's leaf, perhaps: the door step (Steering.DoorStep, after all movement) closes it and
        -- reopens it the other way.
        state.doorStuck = true

        if not sameSpot then
            state.stuckStreak = 1
            state.stuckAnchor = feet
        else
            state.stuckStreak = nextStreak
            if state.stuckStreak == 2 and state.backtrackTimer <= 0 then
                if stuckKind ~= "traffic" and LocalNav.NoteChokeSpot and (evId == 0 or phys.chokeNotedEvent ~= evId) then
                    if evId > 0 then
                        phys.chokeNotedEvent = evId
                    end
                    LocalNav.NoteChokeSpot(bot.player and bot.player.teamId, feet, CHOKE_STREAK_WEIGHT)
                end
                -- Already failed one recovery at this pocket: pull back along own recent trail before wedging into a longStuck.
                local inWaterNow = state.water.swimming or Water.InWater(feet.x, feet.y, feet.z)
                local bestCrumb = Steering.PickEscapeCrumb(state, feet, 3.5, 10.0, 2.2, true, 2.2, 1.8, inWaterNow)
                if bestCrumb then
                    followTrail(state, feet, bestCrumb, TRAIL_BACKTRACK_TIME, true)
                    if waterHeld then
                        state.backtrackWater = true
                    end
                elseif not triedReachEscape then
                    local reachEscape = findReachableEscape(bot, feet)
                    if reachEscape then
                        followTrail(state, feet, reachEscape, TRAIL_BACKTRACK_TIME, false)
                        Stats.Add("recoveryReachableEscape")
                    end
                end
            end
            if state.stuckStreak >= 3 and state.stuckStreak % 3 == 0 then
                Stats.Add("longStucks")
                -- Drop vault: next path point close and 0.6-3 m lower means the navmesh drops over what holds the bot (a
                -- railing, a low wall) - vault straight at it for 3 s, no detour. (Not in water: swimmers climb out.)
                local waypointDrop = state.steerGoalY and feet.y - state.steerGoalY or 0
                local dropVaultCooling = state.dropVaultFailPos ~= nil
                    and Clock.now < (state.dropVaultFailUntil or 0)
                    and flatDistance(feet, state.dropVaultFailPos) < ESCAPE_OPT.DROP_VAULT_RADIUS
                    and math.abs(feet.y - state.dropVaultFailPos.y) <= FLOOR_MISMATCH_DY
                if not waterHeld and not dropVaultCooling and trustPath and distance < 6
                    and waypointDrop >= 0.6 and waypointDrop <= 3
                    and state.dropVaultTimer <= 0
                    and not state.water.swimming and not Water.InWater(feet.x, feet.y, feet.z) then
                    state.dropVaultTimer = 3.0
                    state.dropVaultFromY = feet.y
                    clearDetour(state)
                    Stats.Add("dropVaults")
                    Log.Limited("drop vault", string.format("%s: long-stuck at [%.1f, %.1f, %.1f] above a waypoint %.1f m away and %.1f m down - vaulting straight at it",
                        bot.name, feet.x, feet.y, feet.z, distance, waypointDrop))
                end
                -- (Not for a jam with a teammate: a crowd would block a corridor or a flag spot for everyone.)
                local redirectDropped = false
                if stuckKind ~= "traffic" then
                    redirectDropped = noteLongStuck(bot, feet, probeDx, probeDz)
                    if not redirectDropped and LocalNav.NoteChokeSpot and (evId == 0 or phys.chokeNotedEvent ~= evId) then
                        if evId > 0 then
                            phys.chokeNotedEvent = evId
                        end
                        LocalNav.NoteChokeSpot(bot.player and bot.player.teamId, feet, CHOKE_LONG_STUCK_WEIGHT)
                    end
                end
                -- Indoors (a roof overhead) with somewhere to be outside: leave through a window instead of a jammed door.
                if not waterHeld and state.dropVaultTimer <= 0 and state.windowTimer <= 0 and distance > 6
                    and rayHits(feet + vector.create(0, 1, 0), feet + vector.create(0, 6, 0)) then
                    -- Ray search, 4 s to get through.
                    local wall, wx, wz = findWindow(feet, probeDx, probeDz, 4.0)
                    if wall then
                        state.windowTimer = 4.0
                        state.windowWall, state.windowDirX, state.windowDirZ = wall, wx, wz
                        state.windowInfo, state.windowKey = nil, nil
                        Stats.Add("windowEscapesRays")
                        Log.Limited("window", string.format("%s: stuck indoors at [%.1f, %.1f, %.1f] - leaving through a window %.1f m away (%.2f toward the goal)",
                            bot.name, feet.x, feet.y, feet.z, flatDistance(wall, feet), wx * dx + wz * dz))
                    end
                end
                -- On a flag, going between spots: that spot can't be reached from here - pick another (Conquest).
                if not redirectDropped and Steering.OnLongStuck then
                    Steering.OnLongStuck(bot, feet, distance)
                end
                -- Not in a window escape or drop vault: back out along own breadcrumbs to a clear non-failed crumb
                -- 5-16 m away, falling back to an open reachable escape spot if breadcrumbs are blocked or exhausted.
                if state.windowTimer <= 0 and state.dropVaultTimer <= 0
                    and (not waterHeld or state.backtrackTimer <= 0) then
                    local inWaterNow = state.water.swimming or Water.InWater(feet.x, feet.y, feet.z)
                    local backCrumb = Steering.PickEscapeCrumb(state, feet, 5.0, 16.0, 2.5, true, nil, nil, inWaterNow)
                    if backCrumb then
                        local back = flatDistance(backCrumb, feet)
                        followTrail(state, feet, backCrumb, LONG_BACKTRACK_TIME, true)
                        if waterHeld then
                            state.backtrackWater = true
                        end
                        Stats.Add("backtracks")
                        Log.Limited("backtrack", string.format("%s: long stuck at [%.1f, %.1f, %.1f], %.0f m from the point - backing out %.1f m along its own way",
                            bot.name, feet.x, feet.y, feet.z, distance, back))
                    elseif not triedReachEscape then
                        local reachEscape = findReachableEscape(bot, feet)
                        if reachEscape then
                            followTrail(state, feet, reachEscape, LONG_BACKTRACK_TIME, false)
                            if waterHeld then
                                state.backtrackWater = true
                            end
                            Stats.Add("recoveryReachableEscape")
                        end
                    end
                end
                -- Only request a door exit when no window, backtrack, or drop vault escape is already active.
                if state.windowTimer <= 0 and state.backtrackTimer <= 0 and state.dropVaultTimer <= 0 then
                    bot.nav.doorExitWanted = true -- Navigator: out through a door within 6 m, if there is one
                end
            end
        end
        state.lastStuckAt = Clock.now
    elseif state.stuckStreak > 0 and not backingDetour and (not state.stuckAnchor
        or (trustPath and anchorDist > 3.0)
        or (not trustPath and (anchorDist > CULDESAC_ANCHOR_RADIUS
            or (anchorDist > 3.0 and (anchorForward >= STUCK_DISTANCE or markForward >= STUCK_DISTANCE))))
        or Clock.now - (state.lastStuckAt or -1e9) >= 6.0) then
        -- Stuck streak ends once the bot moves > 3 m from its stuck anchor or makes normal progress for 6 s.
        state.stuckStreak = 0
        state.stuckAnchor = nil
        state.trafficStuckStreak = 0
    elseif state.progressMark then
        state.trafficStuckStreak = 0
    end
    state.progressMark = feet
    state.progressTimer = STUCK_PERIOD
end

-- Crouch under something between 1.2 m and standing head height 0.8 m or 1.6 m ahead (scaffolding, pipes, low arches).
local function checkCeiling(bot, state, feet, dx, dz, deltaTime, onStairs)
    state.ceilingTimer -= deltaTime
    if state.ceilingTimer <= 0 then
        state.ceilingTimer = 0.2
        if onStairs then
            -- On stairs, probing 1.6 m ahead hits the next flight's underside or upper slab and forces crouching;
            -- check only directly above the soldier (0.35 m ahead) for a true low beam.
            local nearX, nearZ = feet.x + dx * 0.35, feet.z + dz * 0.35
            local near = RaycastManager:RaycastHits(OBSTACLE_FLAGS,
                vector.create(nearX, feet.y + 1.25, nearZ), vector.create(nearX, feet.y + 1.82, nearZ), PROBE_REACH)
            if near ~= false then
                state.lowCeilingHold = 0.45
            end
        else
            -- Both spots in one call (they're nearly always both cast: a ceiling is rare).
            local nearX, nearZ = feet.x + dx * 0.8, feet.z + dz * 0.8
            local farX, farZ = feet.x + dx * 1.6, feet.z + dz * 1.6
            local near, far = RaycastManager:RaycastHits(OBSTACLE_FLAGS,
                vector.create(nearX, feet.y + 1.2, nearZ), vector.create(nearX, feet.y + 1.85, nearZ),
                vector.create(farX, feet.y + 1.2, farZ), vector.create(farX, feet.y + 1.85, farZ), PROBE_REACH)
            if near ~= false or far ~= false then
                local ahead = near ~= false and 0.8 or 1.6
                if state.lowCeilingHold <= 0 then
                    Log.Limited("ceiling", string.format("%s: low ceiling %.1f m ahead at [%.1f, %.1f, %.1f] - crouching", bot.name, ahead,
                        feet.x + dx * ahead, feet.y, feet.z + dz * ahead))
                end
                state.lowCeilingHold = 0.6
            end
        end
    end
    state.lowCeilingHold -= deltaTime
    if state.lowCeilingHold > 0 then
        bot.wantCrouch = true
        bot.move.sprint = false
        bot.move.prone = false
        state.sprinting = false
    end
end

-- The body's flat forward (fx, fz) from `transform` (the soldier's worldTransform), or nil when it points straight up
-- or down. Seeds the view yaw the first time (on foot the view yaw is -atan2(fx, fz)); every turn after that is closed
-- loop on this forward, by Steering.Steer or by combat (Combat/Aiming), never both in one tick.
function Steering.EnsureView(bot, transform)
    local state = bot.steer
    local forward = transform.forward
    local fwdLength = math.sqrt(forward.x ^ 2 + forward.z ^ 2)
    if fwdLength < 1e-3 then
        return nil, nil
    end
    local fx, fz = forward.x / fwdLength, forward.z / fwdLength
    if not state.viewYawKnown then
        -- (Pitch starts level: the last life's, e.g. a revive's look-down, isn't carried over.)
        state.viewYaw = wrapTwoPi(-math.atan2(fx, fz))
        state.viewPitch = 0.0
        state.viewYawKnown = true
    end
    return fx, fz
end

-- The bot stands on purpose this tick (a gear action, guarding or using an MCOM, waiting for a path or a rally): no
-- walking, so the stuck check starts over when walking resumes and sprint drops. (Not for combat: Steering.Pause.)
-- Only the progress mark goes: escapes a long stuck started keep running. Fights don't call this, so walking time adds
-- up across them (resetting on every combat hold kept wedged bots from ever reaching a long stuck).
function Steering.Hold(bot)
    bot.steer.progressMark = nil
    bot.steer.snagMark = nil
    bot.steer.snagTimer = 0.0
    bot.steer.snagAnchor = nil
    bot.steer.snagDirX = nil
    bot.steer.snagDirZ = nil
    bot.steer.snagCount = 0
end

-- After all movement, every think: a gate leaf the bot got stuck on is reopened the other way, and a closed door ahead
-- is opened every 0.25 s while the bot presses forward.
function Steering.DoorStep(bot, transform, deltaTime)
    local state = bot.steer
    local feet = transform.trans
    state.doorTimer -= deltaTime
    if state.doorStuck then
        state.doorStuck = false
        if Doors.Reswing(bot, feet) then
            state.doorActionAt = Clock.now
            state.doorTimer = 0      -- reopen (the other way) as soon as it has swung shut
            clearDetour(state)       -- keep walking at the doorway, not off on a detour
            state.progressMark = nil -- waiting for the door to swing is not "stuck"
        end
    end
    if state.doorTimer <= 0 and bot.move.forward > 0.1 then
        state.doorTimer = 0.25
        local forward = transform.forward
        local length = math.sqrt(forward.x ^ 2 + forward.z ^ 2)
        if length > 1e-3 and Doors.OpenAhead(bot, feet, forward.x / length, forward.z / length) then
            state.doorActionAt = Clock.now
            state.progressMark = nil
        end
    end
    -- Runs after Bot:ApplySeparation on every on-foot tick, so clear the per-tick stair flag here rather than inside
    -- Steering.Steer (where clearing early blinded LocalNav.SeparationRadius's 1.15 m stair spacing).
    state.onStairs = false
end

-- Turns the view toward the flat direction (dx, dz) at the turn rate and levels the pitch, standing. Not a walk: Hold
-- is applied, so no stuck check.
function Steering.Face(bot, transform, dx, dz, deltaTime)
    Steering.Hold(bot)
    local fx, fz = Steering.EnsureView(bot, transform)
    local length = math.sqrt(dx * dx + dz * dz)
    if not fx or length < 1e-3 then
        return
    end
    dx, dz = dx / length, dz / length
    local state = bot.steer
    local step = TURN_RATE * deltaTime
    state.viewYaw = wrapTwoPi(state.viewYaw + math.clamp(math.atan2(fx * dz - fz * dx, fx * dx + fz * dz), -step, step))
    state.viewPitch += math.clamp(-state.viewPitch, -step, step)
end

-- Turns the view by `rate` radians a second (a slow look-around while holding a spot) and levels the pitch.
function Steering.LookAround(bot, transform, rate, deltaTime)
    Steering.Hold(bot)
    if not Steering.EnsureView(bot, transform) then
        return
    end
    local state = bot.steer
    local step = TURN_RATE * deltaTime
    state.viewYaw = wrapTwoPi(state.viewYaw + rate * deltaTime)
    state.viewPitch += math.clamp(-state.viewPitch, -step, step)
end

-- Effective window vault normal: uses the window volume's own (fx, fz) oriented along windowDir when available.
local function windowDir(state)
    local wdx, wdz = state.windowDirX, state.windowDirZ
    local info = state.windowInfo
    if info and info.fx and info.fz then
        local sign = (info.fx * wdx + info.fz * wdz) >= 0 and 1.0 or -1.0
        return info.fx * sign, info.fz * sign
    end
    return wdx, wdz
end

-- Checks NavMesh:CanGoStraight(feet, nextWp) with a 0.5 s cooldown on false so stair cursor advances never spam
-- blocked checks or skip past a stairwell divider or balcony ledge.
local function canAdvanceStairStraight(state, feet, nextWp)
    if not NavMesh or not NavMesh.CanGoStraight then
        return true
    end
    if Clock.now < (state.stairAdvanceFailAt or 0) then
        return false
    end
    if NavMesh:CanGoStraight(feet, nextWp) then
        return true
    end
    state.stairAdvanceFailAt = Clock.now + STAIR_STRAIGHT_FAIL_COOLDOWN
    return false
end

-- Probes at most one untried short crouch-unwedge direction (reverse first, then unfailed sides, max 3) and
-- activates the short crouch-unwedge action if safe; advances backoff when all 3 directions fail.
local function stepUnwedgeProbe(bot, state, phys, transform, feet)
    local u = phys.unwedge
    local fx, fz, rx, rz = resolveHorizontalBasis(transform)
    local sideSign = state.recoverySide or (math.random() < 0.5 and -1 or 1)
    state.recoverySide = sideSign
    local mask = u.triedMask or 0
    local candBit, candKind, candX, candZ = nil, nil, 0.0, 0.0
    if mask % 2 == 0 then
        candBit, candKind, candX, candZ = 1, "reverse", -fx, -fz
    elseif math.floor(mask / 2) % 2 == 0 then
        candBit = 2
        if sideSign > 0 then
            candKind, candX, candZ = "strafeLeft", -rx, -rz
        else
            candKind, candX, candZ = "strafeRight", rx, rz
        end
    elseif math.floor(mask / 4) % 2 == 0 then
        candBit = 4
        if sideSign > 0 then
            candKind, candX, candZ = "strafeRight", rx, rz
        else
            candKind, candX, candZ = "strafeLeft", -rx, -rz
        end
    else
        u.triedMask = 0
        u.pendingProbe = false
        return false
    end
    local hardFailed = isEscapeDirFailedVec(phys, feet, candX, candZ)
    local ok = not hardFailed and LocalNav.ProbeCrouchUnwedge ~= nil
        and LocalNav.ProbeCrouchUnwedge(bot, feet, candX, candZ, PHYS_STUCK.UNWEDGE_STEP_LEN)
    if ok then
        u.active = true
        u.kind = candKind
        u.activeBit = candBit
        u.dirX = candX
        u.dirZ = candZ
        u.startX = feet.x
        u.startY = feet.y
        u.startZ = feet.z
        u.elapsed = 0.0
        u.poseElapsed = 0.0
        u.executedTicks = 0
        u.wantPoseEdge = true
        u.pendingProbe = false
        clearDetour(state)
        state.jumpCooldown = math.max(state.jumpCooldown or 0.0, 0.8)
        Stats.Add("crouchUnwedgeStarts")
        return true
    end
    u.triedMask = mask + candBit
    if u.triedMask >= 7 then
        phys.backoffIdx = math.min((phys.backoffIdx or 0) + 1, #PHYS_STUCK.BACKOFF_STEPS)
        phys.nextRetryAt = Clock.now + PHYS_STUCK.BACKOFF_STEPS[phys.backoffIdx]
        u.triedMask = 0
        u.pendingProbe = false
        if Steering.OnPhysicalTrapped then
            Steering.OnPhysicalTrapped(bot, true, PHYS_STUCK.TRAPPED_TTL)
        end
    end
    return false
end

-- Shared context gate matching Bot:Update so Steering.Steer never starts or keeps a short crouch-unwedge during
-- an active door exit, immediately after a door swing, while falling/airborne, or during interaction.
local function unwedgeAllowedByContext(bot, state)
    if state.phys and state.phys.unwedgeBlocked then
        return false
    end
    if bot.nav and bot.nav.doorExit ~= nil then
        return false
    end
    local now = Clock.now
    if state.doorActionAt ~= nil and now >= state.doorActionAt and (now - state.doorActionAt) < 0.35 then
        return false
    end
    if bot.fall and ((bot.fall.time or 0.0) > 0.3 or bot.fall.airborneExit == true) then
        return false
    end
    if bot.action and bot.action.interact then
        return false
    end
    return true
end

-- Manages the mutually exclusive short crouch-unwedge / reverse / strafe escape on confirmed physical wedge:
-- completes/fails active actions, probes at most one untried direction per tick, and writes crouch + world-projected
-- movement inputs at Steering.Steer's normal move write so Bot:Update separation/bounds/water/combat/melee still run.
local function runUnwedgeStep(bot, state, transform, feet, deltaTime, keepView, canUnwedge)
    local phys = ensurePhys(state)
    local u = phys.unwedge
    if not u then
        return false
    end
    local allowed = canUnwedge == true and unwedgeAllowedByContext(bot, state)
    if u.active then
        if not allowed then
            if u.wroteCrouch and (state.lowCeilingHold or 0.0) <= 0.0 then
                bot.wantCrouch = false
            end
            abortUnwedgeNonFailure(phys, false, bot.wantCrouch == true)
        else
            local udx, udz = feet.x - u.startX, feet.z - u.startZ
            local uDist = math.sqrt(udx * udx + udz * udz)
            if uDist >= PHYS_STUCK.UNWEDGE_STEP_LEN
                or (u.poseElapsed or 0.0) >= PHYS_STUCK.UNWEDGE_DURATION
                or (u.elapsed or 0.0) >= PHYS_STUCK.UNWEDGE_MAX_TIMEOUT then
                local doneBit = u.activeBit or 0
                u.active = false
                u.activeBit = 0
                u.wantPoseEdge = true
                local minExec = phys.botUpdateActive and 2 or 1
                if uDist < PHYS_STUCK.UNWEDGE_FAIL_DIST and (u.executedTicks or 0) >= minExec then
                    markEscapeDirFailedVec(phys, u.startX, u.startY, u.startZ, u.dirX, u.dirZ)
                    if doneBit > 0 and math.floor((u.triedMask or 0) / doneBit) % 2 == 0 then
                        u.triedMask = (u.triedMask or 0) + doneBit
                    end
                    Stats.Add("crouchUnwedgeFailed")
                    if (u.triedMask or 0) >= 7 then
                        phys.backoffIdx = math.min((phys.backoffIdx or 0) + 1, #PHYS_STUCK.BACKOFF_STEPS)
                        phys.nextRetryAt = Clock.now + PHYS_STUCK.BACKOFF_STEPS[phys.backoffIdx]
                        u.triedMask = 0
                        u.pendingProbe = false
                        if Steering.OnPhysicalTrapped then
                            Steering.OnPhysicalTrapped(bot, true, PHYS_STUCK.TRAPPED_TTL)
                        end
                    else
                        u.pendingProbe = true
                        u.cooldownUntil = Clock.now + PHYS_STUCK.UNWEDGE_COOLDOWN
                    end
                elseif uDist >= PHYS_STUCK.UNWEDGE_FAIL_DIST then
                    phys.backoffIdx = 0
                    phys.nextRetryAt = 0.0
                    u.triedMask = 0
                    u.pendingProbe = false
                    Stats.Add("crouchUnwedgeMoved")
                else
                    -- Timed out without enough executed non-yield ticks: back off briefly without marking failed.
                    u.cooldownUntil = math.max(u.cooldownUntil or 0.0, Clock.now + PHYS_STUCK.UNWEDGE_CONFLICT_COOLDOWN)
                    u.pendingProbe = true
                end
            end
        end
    end
    if not u.active and allowed and u.pendingProbe
        and ((phys.stage or 0) >= 2 or ((phys.stage or 0) >= 1 and u.hadOrdinaryRecovery))
        and Clock.now >= (phys.nextRetryAt or 0.0) and Clock.now >= (u.cooldownUntil or 0.0) then
        local nearAnchor = phys.anchorX == nil
            or (((feet.x - phys.anchorX) ^ 2 + (feet.z - phys.anchorZ) ^ 2) < PHYS_STUCK.LEAVE_DIST_SQ
                and math.abs(feet.y - (phys.anchorY or feet.y)) <= FLOOR_MISMATCH_DY)
        if nearAnchor then
            stepUnwedgeProbe(bot, state, phys, transform, feet)
        else
            u.pendingProbe = false
        end
    end
    if not u.active then
        return false
    end
    state.steerGoalY = nil
    state.jumpCooldown -= deltaTime
    local fx, fz, rx, rz = resolveHorizontalBasis(transform)
    Steering.EnsureView(bot, transform)
    if not keepView then
        local step = TURN_RATE * deltaTime
        state.viewPitch += math.clamp(-state.viewPitch, -step, step)
    end
    local move = bot.move
    move.forward = math.clamp(u.dirX * fx + u.dirZ * fz, -1.0, 1.0)
    move.strafe = math.clamp(-(u.dirX * rx + u.dirZ * rz), -1.0, 1.0)
    move.sprint = false
    move.jump = false
    move.prone = false
    move.crouch = false
    state.sprinting = false
    bot.wantCrouch = true
    u.wroteCrouch = true
    state.lastMoveDirX = u.dirX
    state.lastMoveDirZ = u.dirZ
    checkCeiling(bot, state, feet, fx, fz, deltaTime, false)
    if not phys.botUpdateActive then
        Steering.RecordExecutedMove(bot, nil, transform, deltaTime, true, false)
    end
    return true
end

-- Steers the bot toward (goal.x, goal.z) for this tick, writing bot.move (forward, strafe, sprint, jump) and the view.
-- `transform` is the soldier's worldTransform. trustPath: the point is on a navmesh path (short probes, brief detours).
-- `opts`: optional table ({ boundsReturn = true, keepView = true }) or boolean `true` for bounds return.
function Steering.Steer(bot, transform, goal, deltaTime, allowSprint, trustPath, opts)
    local state = bot.steer
    state.moveDecision = "steer"
    state.lastMoveDirX = 0.0
    state.lastMoveDirZ = 0.0
    if state.water.replanTimer and state.water.replanTimer > 0 then
        state.water.replanTimer = math.max(0.0, state.water.replanTimer - deltaTime)
    end
    local feet = transform.trans
    if not (state.phys and state.phys.botUpdateActive) then
        Steering.SettlePhysicalProgress(bot, nil, feet)
    end
    if not trustPath then
        state.onStairs = false
    end
    local boundsReturn = opts == true or (type(opts) == "table" and opts.boundsReturn == true)
    local keepView = (type(opts) == "table" and opts.keepView == true)
        or ((opts == true or (type(opts) == "table" and opts.boundsReturn == true and opts.keepView ~= false))
            and bot.combat ~= nil and bot.combat.targetVisible == true)

    if state.stuckStreak == 0 and state.backtrackTimer <= 0 then
        dropCrumb(state, feet)
    end

    local goalX, goalZ = goal.x, goal.z
    -- Leaving through a window (a long stuck indoors, or a shortcut the Navigator found - Windows.Across): walk straight
    -- at it and vault when close. A shortcut not through in time is marked failed for 60 s (glass that didn't break).
    local windowMode = false
    local winDirX, winDirZ = state.windowDirX, state.windowDirZ
    if not boundsReturn and state.windowTimer > 0 then
        state.windowTimer -= deltaTime
        local wall = state.windowWall
        winDirX, winDirZ = windowDir(state)
        local past = (feet.x - wall.x) * winDirX + (feet.z - wall.z) * winDirZ
        -- Through: 0.6 m past the opening, and the walk goes on. A Navigator shortcut (windowKey) counts 1 m past it and re-plans.
        if past > (state.windowKey and 1.0 or 0.6) then
            state.windowTimer = 0
            if state.windowKey then
                bot.nav.stuck = true
            end
            Stats.Add("windowsUsed")
            if state.windowKey then
                local vault = state.windowKey:sub(1, 6) == "vault:" -- (a low obstacle - Navigator's vault shortcut)
                Stats.Add(vault and "vaultShortcutsOver" or "windowShortcutsThrough")
                Log.Limited(vault and "vault over" or "window through", string.format("%s %s at [%.1f, %.1f]", bot.name,
                    vault and "over the low obstacle" or "through the window", wall.x, wall.z))
            end
            state.windowKey = nil
        elseif state.windowTimer <= 0 then
            if state.windowKey then
                Windows.MarkFailed(state.windowKey)
                Stats.Add(state.windowKey:sub(1, 6) == "vault:" and "vaultShortcutsFailed" or "windowShortcutsFailed")
                Log.Limited("window failed", string.format("%s couldn't get through the window at [%.1f, %.1f] (%.1f m from it) - not using it for 60 s",
                    bot.name, wall.x, wall.z, flatDistance(wall, feet)))
                bot.nav.stuck = true -- back to a path
            end
            state.windowKey = nil
        else
            -- Straight at a point 1.5 m past the opening along the window's vault normal.
            windowMode = true
            goalX, goalZ = wall.x + winDirX * 1.5, wall.z + winDirZ * 1.5
        end
    end
    -- Water.Steer handles crossing cancellation and rejects exits outside the combat area on return.
    local exit = not windowMode and Water.Steer(bot, state.water, feet, goal, deltaTime) or nil
    if exit then
        goalX, goalZ = exit.x, exit.z
        if state.water.exit then
            clearDetour(state)
        end
    end
    local backtracking = false
    local allowBacktrack = not boundsReturn or state.backtrackWater == true
    if allowBacktrack and not exit and not windowMode and state.backtrackTimer > 0 then
        state.backtrackTimer -= deltaTime
        if not state.backtrackTo or flatDistance(feet, state.backtrackTo) < 1 or state.backtrackTimer <= 0 then
            Steering.FinishBacktrack(bot, state, feet, false)
        else
            backtracking = true
            goalX, goalZ = state.backtrackTo.x, state.backtrackTo.z
            if state.recoveryPoint ~= nil and state.backtrackTo == state.recoveryPoint then
                state.recoveryTicks = (state.recoveryTicks or 0) + 1
            end
            if state.swimBacktrackUntil then
                Stats.Add("swimBacktrackTicks")
            end
        end
    elseif state.backtrackTimer <= 0 then
        state.backtrackFrom = nil
        state.backtrackIsCrumb = false
        state.backtrackWater = false
        state.backtrackStartX = nil
        state.backtrackStartZ = nil
        state.swimBacktrackUntil = nil
        if state.phys then
            state.phys.backtrackExecTicks = 0
        end
    end

    local doorAlignActive, nearDoor = false, false
    if not exit and not windowMode and not backtracking and state.dropVaultTimer <= 0 then
        goalX, goalZ, doorAlignActive, nearDoor = LocalNav.DoorCenterlineTarget(feet, goalX, goalZ, state.steerGoalY)
    end

    local dx, dz = goalX - feet.x, goalZ - feet.z
    local distance = math.sqrt(dx * dx + dz * dz)
    local hairpinPushing = false
    activeSlopeRise = 0.0
    if distance < 0.5 and not exit and state.dropVaultTimer <= 0 then
        -- Navigator owns floor-lock path resets (single unified floorLockCount/floorLockTimer on bot.nav).
        -- Here we advance same-floor mid-path stalls once within 0.5 m of the real waypoint (or up to
        -- STAIR_STALL_ADVANCE_DY on stairs when straight-walkable), and keep checkStuck running whenever
        -- not awaiting a Navigator floor-lock repath so stuck detection is never silently disabled.
        local dy = state.steerGoalY and math.abs(state.steerGoalY - feet.y) or 0.0
        local midPath = trustPath and bot.nav ~= nil and bot.nav.path ~= nil and (bot.nav.index or 1) < #bot.nav.path
        local stairWp = state.onStairs
            or (midPath and LocalNav.IsStairWaypoint ~= nil and LocalNav.IsStairWaypoint(bot.nav))
        local dyLimit = stairWp and STAIR_FLOOR_DY or FLOOR_MISMATCH_DY
        local elevMismatch = bot.nav ~= nil and state.steerGoalY ~= nil and dy > dyLimit
        if elevMismatch or midPath then
            if midPath and (state.stairAdvancePath ~= bot.nav.path or state.stairAdvanceIndex ~= bot.nav.index) then
                state.stairAdvancePath = bot.nav.path
                state.stairAdvanceIndex = bot.nav.index
                state.stairAdvanceFailAt = 0.0
            end
            local curWp = midPath and bot.nav.path[bot.nav.index] or nil
            local curWpDist = curWp and flatDistance(curWp, feet) or distance
            -- Only treat the bot as having reached the waypoint when it is actually within 0.5 m of the real
            -- current waypoint (not merely near a CornerLead/lane blend that cut short of a stair or blocked U-turn).
            if curWp ~= nil and curWpDist >= 0.5 then
                state.floorLockStall = 0
                goalX, goalZ = curWp.x, curWp.z
                dx, dz = goalX - feet.x, goalZ - feet.z
                distance = curWpDist
                state.steerGoalY = curWp.y
            elseif midPath and not elevMismatch then
                local nextWp = bot.nav.path[bot.nav.index + 1]
                local isHairpin = false
                local hairpinAx, hairpinAz, hairpinAl = 0.0, 0.0, 0.0
                if stairWp and curWp ~= nil and nextWp ~= nil then
                    local px, py, pz
                    if LocalNav.StairPrevCoords ~= nil then
                        px, py, pz = LocalNav.StairPrevCoords(bot.nav)
                    else
                        local navPath = bot.nav.path
                        local navIdx = bot.nav.index
                        local prevWp = (navIdx > 1 and navPath[navIdx - 1]) or bot.nav.pathFrom
                        if prevWp ~= nil then
                            px, py, pz = prevWp.x, prevWp.y, prevWp.z
                        end
                    end
                    if px ~= nil and math.abs(curWp.y - py) >= STAIR_HAIRPIN.MIN_RISE then
                        local ax, az = curWp.x - px, curWp.z - pz
                        local bx, bz = nextWp.x - curWp.x, nextWp.z - curWp.z
                        local al, bl = math.sqrt(ax * ax + az * az), math.sqrt(bx * bx + bz * bz)
                        if al > 0.2 and bl > 0.2 and ((ax * bx + az * bz) / (al * bl)) < STAIR_HAIRPIN.DOT_MAX then
                            isHairpin = true
                            hairpinAx, hairpinAz, hairpinAl = ax, az, al
                        end
                    end
                end
                local canAdvanceNext = (not stairWp) and (not isHairpin) and nextWp ~= nil and dy <= CURSOR_ADVANCE_MAX_DY
                    and math.abs(nextWp.y - feet.y) <= FLOOR_MISMATCH_DY
                    and flatDistance(nextWp, feet) >= 0.5
                    and canAdvanceStairStraight(state, feet, nextWp)
                if canAdvanceNext then
                    state.floorLockStall = 0
                    bot.nav.index = bot.nav.index + 1
                    Stats.Add("navStallCursorAdvances")
                    goalX, goalZ = nextWp.x, nextWp.z
                    dx, dz = goalX - feet.x, goalZ - feet.z
                    distance = math.sqrt(dx * dx + dz * dz)
                    state.steerGoalY = nextWp.y
                elseif state.onStairs and isHairpin
                    and (dy > STAIR_HAIRPIN.MESH_DY or (dy > STAIR_HAIRPIN.REACH_DY and distance >= STAIR_HAIRPIN.TIGHT_REACH)) then
                    state.floorLockStall = (state.floorLockStall or 0) + deltaTime
                    if state.floorLockStall >= STAIR_HAIRPIN.STALL_TIME
                        and nextWp and flatDistance(nextWp, feet) >= 0.5
                        and math.abs(nextWp.y - feet.y) <= STAIR_STALL_ADVANCE_DY
                        and (not NavMesh or not NavMesh.CanGoStraight or NavMesh:CanGoStraight(feet, nextWp)) then
                        state.floorLockStall = 0
                        bot.nav.index = bot.nav.index + 1
                        Stats.Add("navStallCursorAdvances")
                        goalX, goalZ = nextWp.x, nextWp.z
                        dx, dz = goalX - feet.x, goalZ - feet.z
                        distance = math.sqrt(dx * dx + dz * dz)
                        state.steerGoalY = nextWp.y
                    else
                        if state.floorLockStall >= STAIR_HAIRPIN.STALL_TIME then
                            state.floorLockStall = STAIR_HAIRPIN.STALL_TIME - STAIR_STRAIGHT_FAIL_COOLDOWN
                        end
                        local fx, fz = curWp.x - feet.x, curWp.z - feet.z
                        local fl = math.sqrt(fx * fx + fz * fz)
                        if fl < 0.1 then
                            fx, fz, fl = hairpinAx, hairpinAz, hairpinAl
                        end
                        dx, dz = fx / fl * STAIR_HAIRPIN.PUSH_DIST, fz / fl * STAIR_HAIRPIN.PUSH_DIST
                        goalX, goalZ = feet.x + dx, feet.z + dz
                        distance = STAIR_HAIRPIN.PUSH_DIST
                        state.steerGoalY = curWp.y
                        hairpinPushing = true
                    end
                else
                    state.floorLockStall = (state.floorLockStall or 0) + deltaTime
                    local maxNextDy = stairWp and STAIR_STALL_ADVANCE_DY or FLOOR_MISMATCH_DY
                    if state.floorLockStall >= MID_PATH_STALL_TIME
                        and nextWp and flatDistance(nextWp, feet) >= 0.5
                        and math.abs(nextWp.y - feet.y) <= maxNextDy then
                        local straightOk = not NavMesh or not NavMesh.CanGoStraight
                            or NavMesh:CanGoStraight(feet, nextWp)
                        if straightOk then
                            state.floorLockStall = 0
                            bot.nav.index = bot.nav.index + 1
                            Stats.Add("navStallCursorAdvances")
                            goalX, goalZ = nextWp.x, nextWp.z
                            dx, dz = goalX - feet.x, goalZ - feet.z
                            distance = math.sqrt(dx * dx + dz * dz)
                            state.steerGoalY = nextWp.y
                        else
                            state.floorLockStall = MID_PATH_STALL_TIME - STAIR_STRAIGHT_FAIL_COOLDOWN
                        end
                    end
                end
            elseif midPath and elevMismatch and stairWp then
                local navPath = bot.nav.path
                local navIdx = bot.nav.index
                if state.stairAdvancePath ~= navPath or state.stairAdvanceIndex ~= navIdx then
                    state.stairAdvancePath = navPath
                    state.stairAdvanceIndex = navIdx
                    state.stairAdvanceFailAt = 0.0
                end
                local nextWp = navPath[navIdx + 1]
                local nextDist = nextWp and flatDistance(nextWp, feet) or 0.0
                local elevHairpinPushing = false
                if nextWp and nextDist >= 0.5 then
                    local nextDy = math.abs(nextWp.y - feet.y)
                    local straightChecked = false
                    local straightOk = false
                    local canAdvanceStair = false
                    if LocalNav.CanAdvanceStairLanding ~= nil and LocalNav.CanAdvanceStairLanding(bot.nav, feet) then
                        straightChecked = true
                        straightOk = canAdvanceStairStraight(state, feet, nextWp)
                        canAdvanceStair = straightOk
                    end
                    if canAdvanceStair then
                        bot.nav.index = navIdx + 1
                        state.stairAdvanceFailAt = 0.0
                        Stats.Add("navStallCursorAdvances")
                        goalX, goalZ = nextWp.x, nextWp.z
                        dx, dz = goalX - feet.x, goalZ - feet.z
                        distance = nextDist
                        state.steerGoalY = nextWp.y
                    elseif nextDy <= STAIR_NEXT_MAX_DY then
                        local stepThrough = LocalNav.CanStepThroughStair ~= nil and LocalNav.CanStepThroughStair(bot.nav, feet)
                        local nonReversing = true
                        local px, pz = nil, nil
                        if not stepThrough and curWp ~= nil then
                            if LocalNav.StairPrevCoords ~= nil then
                                local _
                                px, _, pz = LocalNav.StairPrevCoords(bot.nav)
                            else
                                local prevWp = (navIdx > 1 and navPath[navIdx - 1]) or bot.nav.pathFrom
                                if prevWp ~= nil then
                                    px, pz = prevWp.x, prevWp.z
                                end
                            end
                            if px ~= nil then
                                local ax, az = curWp.x - px, curWp.z - pz
                                local bx, bz = nextWp.x - curWp.x, nextWp.z - curWp.z
                                local al, bl = math.sqrt(ax * ax + az * az), math.sqrt(bx * bx + bz * bz)
                                if al > 0.2 and bl > 0.2 and ((ax * bx + az * bz) / (al * bl)) < 0.0 then
                                    nonReversing = false
                                end
                            end
                        end
                        if (state.onStairs and nonReversing) or stepThrough then
                            if stepThrough and curWp ~= nil
                                and ((feet.x - curWp.x) * (nextWp.x - curWp.x) + (feet.z - curWp.z) * (nextWp.z - curWp.z)) > 0.0 then
                                if not straightChecked then
                                    straightOk = canAdvanceStairStraight(state, feet, nextWp)
                                end
                                if straightOk then
                                    bot.nav.index = navIdx + 1
                                    state.stairAdvanceFailAt = 0.0
                                    Stats.Add("navStallCursorAdvances")
                                end
                            end
                            goalX, goalZ = nextWp.x, nextWp.z
                            dx, dz = goalX - feet.x, goalZ - feet.z
                            distance = nextDist
                            state.steerGoalY = nextWp.y
                        elseif state.onStairs and not nonReversing and curWp ~= nil and dy <= FLOOR_MISMATCH_DY then
                            -- Still climbing toward a 180-deg hairpin landing (<0.5 m flat, >1.05 m vertical):
                            -- keep walking toward the landing without overshooting past 0.5 m, and advance on stall.
                            state.floorLockStall = (state.floorLockStall or 0) + deltaTime
                            if state.floorLockStall >= STAIR_HAIRPIN.STALL_TIME
                                and nextDy <= STAIR_STALL_ADVANCE_DY
                                and canAdvanceStairStraight(state, feet, nextWp) then
                                state.floorLockStall = 0
                                bot.nav.index = navIdx + 1
                                state.stairAdvanceFailAt = 0.0
                                Stats.Add("navStallCursorAdvances")
                                goalX, goalZ = nextWp.x, nextWp.z
                                dx, dz = goalX - feet.x, goalZ - feet.z
                                distance = nextDist
                                state.steerGoalY = nextWp.y
                            else
                                if state.floorLockStall >= STAIR_HAIRPIN.STALL_TIME then
                                    state.floorLockStall = STAIR_HAIRPIN.STALL_TIME - STAIR_STRAIGHT_FAIL_COOLDOWN
                                end
                                local fx, fz = curWp.x - feet.x, curWp.z - feet.z
                                local fl = math.sqrt(fx * fx + fz * fz)
                                if px ~= nil and fl < 0.1 then
                                    fx, fz = curWp.x - px, curWp.z - pz
                                    fl = math.sqrt(fx * fx + fz * fz)
                                end
                                if fl > 1e-3 then
                                    dx, dz = fx / fl * STAIR_HAIRPIN.PUSH_DIST, fz / fl * STAIR_HAIRPIN.PUSH_DIST
                                    goalX, goalZ = feet.x + dx, feet.z + dz
                                    distance = STAIR_HAIRPIN.PUSH_DIST
                                    state.steerGoalY = curWp.y
                                    elevHairpinPushing = true
                                end
                            end
                        end
                    end
                end
                if not elevHairpinPushing then
                    state.floorLockStall = 0
                end
            else
                state.floorLockStall = 0
            end
            if distance < 0.5 then
                local canCloseUnwedge = not boundsReturn and not windowMode and not backtracking and not state.onStairs
                    and not state.water.swimming and not state.water.crossing and not nearDoor and not keepView and not bot.move.prone
                if runUnwedgeStep(bot, state, transform, feet, deltaTime, keepView, canCloseUnwedge) then
                    return
                end
                local hadRecovery = state.detourTimer > 0 or state.backtrackTimer > 0
                if not hadRecovery
                    and ((not elevMismatch) or (not trustPath) or (bot.nav.floorLockCount or 0) > 2) then
                    state.progressTimer -= deltaTime
                    if not state.progressMark or state.progressTimer <= 0 then
                        local fdx, fdz = transform.forward.x, transform.forward.z
                        local fl = math.sqrt(fdx * fdx + fdz * fdz)
                        if fl > 1e-3 then
                            fdx, fdz = fdx / fl, fdz / fl
                        else
                            fdx, fdz = 0.0, 1.0
                        end
                        checkStuck(bot, state, feet, fdx, fdz, distance, trustPath)
                    end
                end
                if not hadRecovery then
                    LocalNav.TickVaultState(state, feet, deltaTime)
                    state.jumpCooldown -= deltaTime
                    state.steerGoalY = nil
                    state.sprintRunDistance = -1.0
                    return
                end
            end
        else
            local canCloseUnwedge = not boundsReturn and not windowMode and not backtracking and not state.onStairs
                and not state.water.swimming and not state.water.crossing and not nearDoor and not keepView and not bot.move.prone
            if runUnwedgeStep(bot, state, transform, feet, deltaTime, keepView, canCloseUnwedge) then
                return
            end
            state.floorLockStall = 0
            LocalNav.TickVaultState(state, feet, deltaTime)
            state.jumpCooldown -= deltaTime
            state.steerGoalY = nil
            state.sprintRunDistance = -1.0
            return
        end
    end
    if not hairpinPushing then
        local keepStairStall = false
        if state.onStairs and (state.floorLockStall or 0) > 0 and trustPath and bot.nav ~= nil
            and bot.nav.path ~= nil and state.stairAdvancePath == bot.nav.path
            and state.stairAdvanceIndex == bot.nav.index then
            local wp = bot.nav.path[bot.nav.index]
            keepStairStall = wp ~= nil and flatDistance(wp, feet) < 1.2
        end
        if not keepStairStall then
            state.floorLockStall = 0
        end
    end
    activeSlopeRise = (trustPath and state.steerGoalY and distance > 0.6)
        and math.clamp((state.steerGoalY - feet.y) / math.max(distance, 1.5), -0.25, 0.55) or 0.0
    if distance > 1e-3 then
        dx, dz = dx / distance, dz / distance
    else
        local fwd = transform.forward
        local fl = math.sqrt(fwd.x * fwd.x + fwd.z * fwd.z)
        dx, dz = fl > 1e-3 and fwd.x / fl or 0.0, fl > 1e-3 and fwd.z / fl or 1.0
    end

    -- Not into the game's water (unless already in it). Gentle beaches wade smoothly into deep water without a 0.6 m
    -- drop-off and enter crossing inside Water.Steer; steep canal quays stay blocked here.
    local waterGoal = (not exit and not backtracking and not doorAlignActive) and goal or vector.create(goalX, 0, goalZ)
    if not exit and not windowMode and not state.water.swimming
        and Water.StepIntoWater(feet, dx, dz, waterGoal, state.steerGoalY, trustPath) then
        local move = bot.move
        move.forward, move.strafe, move.sprint = 0.0, 0.0, false
        local prevHold = state.water.holdTime or 0
        state.water.holdTime = prevHold + deltaTime
        -- Trigger re-plan when the 1.5 s replan cooldown has expired (never on every 0.15 s escape bounce).
        if (state.water.replanTimer or 0) <= 0 then
            bot.nav.stuck = true
            state.water.replanTimer = 1.5
        end
        if trustPath then
            local now = Clock.now
            local pbx, pbz = state.water.pathBlockX, state.water.pathBlockZ
            local sameBank = pbx ~= nil
                and ((feet.x - pbx) ^ 2 + (feet.z - pbz) ^ 2) <= WATER_BLOCK.RADIUS * WATER_BLOCK.RADIUS
                and state.water.pathBlockAt ~= nil and (now - state.water.pathBlockAt) <= WATER_BLOCK.WINDOW
            if not sameBank then
                state.water.pathBlockX = feet.x
                state.water.pathBlockZ = feet.z
                state.water.pathBlockHits = 0
                state.water.pathBlockHitAt = nil
            end
            if prevHold == 0
                and (state.water.pathBlockHitAt == nil or (now - state.water.pathBlockHitAt) >= WATER_BLOCK.HIT_COOLDOWN) then
                state.water.pathBlockHits = (state.water.pathBlockHits or 0) + 1
                state.water.pathBlockHitAt = now
            end
            state.water.pathBlockAt = now
            state.water.pathBlockDryTime = 0.0
            -- Held 3 s continuously or bounced >= WATER_BLOCK.MIN_HITS times at the same canal quay
            -- on a trusted path: hard-block the water's edge (2 m, 120 s) so the next path routes around it.
            if state.water.holdTime > WATER_BLOCK.TIME
                or (state.water.pathBlockHits or 0) >= WATER_BLOCK.MIN_HITS then
                state.water.holdTime = 0
                state.water.pathBlockDryTime = 0.0
                state.water.pathBlockHits = 0
                state.water.pathBlockHitAt = nil
                state.water.pathBlockX = nil
                state.water.pathBlockZ = nil
                state.water.pathBlockAt = nil
                bot.nav.stuck = true
                state.water.replanTimer = 1.5
                NavMesh:MarkHardBlocked(feet + vector.create(dx * 1.5, 0, dz * 1.5), 2.0, 120)
                Stats.Add("waterHoldBlocks")
            end
        end
        -- Held at a canal quay / embankment with no path (or > WATER_HOLD_ESCAPE_TIME): walk back onto dry navmesh or
        -- laterally away from the water's edge immediately instead of freezing at zero throttle.
        if not trustPath or state.water.holdTime > WATER_HOLD_ESCAPE_TIME then
            local escape = nil
            local onMesh = NavMesh:Snap(feet)
            if onMesh and not Water.IsDeep(onMesh) then
                local mdx, mdz = onMesh.x - feet.x, onMesh.z - feet.z
                local md = math.sqrt(mdx * mdx + mdz * mdz)
                if md > 0.8 and md <= 8.0 and math.abs(onMesh.y - feet.y) < 2.6
                    and not Water.StepIntoWater(feet, mdx / md, mdz / md, onMesh, onMesh.y, false) then
                    -- Step 1.1 m past the navmesh boundary so backtrack's 1.0 m arrival radius lands squarely ON mesh.
                    local ux, uz = mdx / md, mdz / md
                    local deep = NavMesh:Snap(vector.create(onMesh.x + ux * 1.2, onMesh.y + 0.5, onMesh.z + uz * 1.2))
                    if deep and not Water.IsDeep(deep) and math.abs(deep.y - onMesh.y) < 1.5 then
                        escape = deep
                    else
                        escape = onMesh
                    end
                end
            end
            if not escape then
                local rots = WATER_BLOCK.ROTS
                for ri = 1, #rots do
                    local rot = rots[ri]
                    local ex = dx * rot[1] - dz * rot[2]
                    local ez = dx * rot[2] + dz * rot[1]
                    local cand = vector.create(feet.x + ex * 3.0, feet.y, feet.z + ez * 3.0)
                    if not Water.StepIntoWater(feet, ex, ez, cand, feet.y, false)
                        and not probeBlocked(feet, ex, ez, CHEST_HEIGHT, 2.2) then
                        escape = cand
                        break
                    end
                end
            end
            if escape then
                state.backtrackTo = escape
                state.backtrackFrom = feet
                state.backtrackIsCrumb = false
                state.backtrackTimer = trustPath and 1.6 or 2.5
                state.backtrackWater = true
                state.backtrackStartX = feet.x
                state.backtrackStartZ = feet.z
                state.progressMark = feet
                state.progressTimer = STUCK_PERIOD
                state.swimBacktrackUntil = nil
                state.water.holdTime = 0
                state.steerGoalY = nil
                state.sprintRunDistance = -1.0
                Stats.Add(trustPath and "waterHoldsOnPath" or "waterHolds")
                return
            end
            LocalNav.TickVaultState(state, feet, deltaTime)
            state.jumpCooldown -= deltaTime
            state.progressTimer -= deltaTime
            if not state.progressMark or state.progressTimer <= 0 then
                checkStuck(bot, state, feet, dx, dz, distance, trustPath, dx, dz, true)
            end
        end
        Stats.Add(trustPath and "waterHoldsOnPath" or "waterHolds")
        local ahead = vector.create(feet.x + dx * 1.5, feet.y, feet.z + dz * 1.5)
        local depth, surface = Water.Depth(ahead.x, feet.y, ahead.z)
        Log.Limited("water hold", string.format("%s held back from stepping into water at [%.1f, %.1f, %.1f] (%s, goal y %s, surface %.2f, %.1f m deep) - re-planning",
            bot.name, ahead.x, ahead.y, ahead.z, trustPath and "on a path" or "no path", state.steerGoalY and string.format("%.1f", state.steerGoalY) or "?",
            surface or 0, depth))
        state.steerGoalY = nil
        state.sprintRunDistance = -1.0
        return
    end

    local preDetourDx, preDetourDz = dx, dz
    state.water.holdTime = 0
    if state.water.pathBlockX ~= nil then
        if not backtracking then
            state.water.pathBlockDryTime = (state.water.pathBlockDryTime or 0.0) + deltaTime
        end
        local pbx, pbz = state.water.pathBlockX, state.water.pathBlockZ
        if (state.water.pathBlockDryTime or 0.0) > WATER_BLOCK.DRY_RESET
            or (not backtracking and ((feet.x - pbx) ^ 2 + (feet.z - pbz) ^ 2) > WATER_BLOCK.RADIUS * WATER_BLOCK.RADIUS)
            or (state.water.pathBlockAt ~= nil and (Clock.now - state.water.pathBlockAt) > WATER_BLOCK.WINDOW) then
            state.water.pathBlockDryTime = 0.0
            state.water.pathBlockHits = 0
            state.water.pathBlockHitAt = nil
            state.water.pathBlockX = nil
            state.water.pathBlockZ = nil
            state.water.pathBlockAt = nil
        end
    end
    LocalNav.TickVaultState(state, feet, deltaTime)
    local onStairs = state.onStairs == true
    if onStairs then
        Stats.Add("navStairTicks")
    end

    local canUnwedge = not boundsReturn and not exit and not windowMode and not backtracking and not onStairs
        and state.dropVaultTimer <= 0 and not state.water.swimming and not state.water.crossing
        and not nearDoor and not keepView and not bot.move.prone
    if runUnwedgeStep(bot, state, transform, feet, deltaTime, keepView, canUnwedge) then
        return
    end

    -- (No "climb step" block for tall path steps: it closed real ways up. The stuck handling jumps them.)

    -- Multi-band smart vault check runs BEFORE CHEST_HEIGHT detour so 1.2-1.6 m sandbags/fences and 1.6-2.05 m
    -- high mantles are squared up and vaulted instead of triggering a sideways detour. Only disabled on steep
    -- indoor stair flights (kept active on mild outdoor slopes/hills so trenches and low cover are vaulted cleanly).
    local smartVaultKind, smartVaultChecked = nil, false
    local steepStair = onStairs and state.steerGoalY ~= nil and math.abs(state.steerGoalY - feet.y) >= 1.15 and distance < 3.5
    local canAlignVault = not keepView
    if not canAlignVault then
        local bf = transform.forward
        local bfl = math.sqrt(bf.x * bf.x + bf.z * bf.z)
        canAlignVault = bfl > 1e-3 and ((bf.x * dx + bf.z * dz) / bfl) >= LocalNav.VaultAlignCos()
    end
    if canAlignVault and not steepStair and not exit and not windowMode and not backtracking and state.dropVaultTimer <= 0
        and state.detourTimer <= 0 and (state.vaultHoldTimer or 0) <= 0 and state.jumpCooldown <= 0 then
        smartVaultChecked = true
        vaultProbeState, vaultProbeFeet, vaultProbeDx, vaultProbeDz = state, feet, dx, dz
        smartVaultKind = LocalNav.AnalyzeVault(
            state, feet, dx, dz, state.steerGoalY, trustPath,
            vaultCachedProbe,
            anyHit,
            hasHeadroom,
            nearDoor
        )
        vaultProbeState, vaultProbeFeet = nil, nil
    end
    local vaultHolding = (state.vaultHoldTimer or 0) > 0

    -- Keep a detour going for its duration, otherwise check the straight line.
    -- While climbing stairs on a trusted NavMesh path, follow the stair spine directly so horizontal chest rays
    -- meeting rising steps or U-turn walls don't shove the bot sideways into the banister.
    local climbingStairs = onStairs and trustPath and distance >= 0.5 and state.steerGoalY ~= nil and state.steerGoalY > feet.y + 0.30
    local probeLength = trustPath and 1.2 or PROBE_LENGTH
    local chestSlot = probeLength > 1.25 and "chestLong" or nil
    local appliedRecoveryDetour = false
    local detourApplied = false
    state.detourFailTimer = math.max(0, (state.detourFailTimer or 0) - deltaTime)
    if state.water.exit or windowMode or state.dropVaultTimer > 0 or smartVaultKind or vaultHolding
        or (climbingStairs and not (state.detourTimer > 0 and state.detourFromStuck and state.detourOnStairs)) then
        clearDetour(state) -- straight at the ledge / the opening / over to the lower waypoint / smart vault / stair spine
    elseif backtracking then
        clearDetour(state, state.recoveryPoint ~= nil and state.backtrackTo == state.recoveryPoint)
    elseif state.detourTimer > 0 then
        state.detourTimer -= deltaTime
        state.detourMinTimer = math.max(0.0, (state.detourMinTimer or 0.0) - deltaTime)
        if not state.detourFromStuck and state.detourMinTimer <= 0.0
            and not cachedProbe(state, feet, dx, dz, CHEST_HEIGHT, math.max(probeLength, 1.8), "chestClear")
            and not cachedProbe(state, feet, dx, dz, KNEE_HEIGHT, 1.4, "kneeClear") then
            -- Straight line to the waypoint opened up: resume decisive travel without lingering sideways.
            clearDetour(state)
            Stats.Add("detourEarlyClears")
        elseif state.detourDirX and state.detourDirZ then
            dx, dz = state.detourDirX, state.detourDirZ
            detourApplied = true
            appliedRecoveryDetour = state.recoveryDetourActive == true and state.recoveryPoint ~= nil
        else
            dx, dz = rotate(dx, dz, state.detourYaw)
            detourApplied = true
            appliedRecoveryDetour = state.recoveryDetourActive == true and state.recoveryPoint ~= nil
        end
        if state.detourTimer <= 0 then
            state.detourFromStuck = false
            state.detourOnStairs = false
            state.recoveryDetourActive = false
        end
    elseif state.detourFailTimer <= 0 and cachedProbe(state, feet, dx, dz, CHEST_HEIGHT, probeLength, chestSlot) then
        detourProbeFeet = feet
        detourProbeCheckWater = not exit and not windowMode and not state.water.swimming
        local ctxDx, ctxDz, ctxYaw, ctxOk = LocalNav.ContextDetour(
            state, feet, dx, dz, probeLength, detourChestProbe, doorAlignActive or nearDoor, bot
        )
        detourProbeFeet = nil
        detourProbeCheckWater = false
        if ctxOk then
            state.detourYaw = ctxYaw
            state.detourDirX = ctxDx
            state.detourDirZ = ctxDz
            state.detourTimer = trustPath and 0.50 or 0.80
            state.detourMinTimer = DETOUR_MIN_COMMIT
            state.detourFromStuck = false
            state.detourOnStairs = false
            state.recoveryDetourActive = false
            if (state.recoveryTicks or 0) < 3 then
                state.recoveryPoint = nil
                state.recoveryTicks = 0
            end
            dx, dz = ctxDx, ctxDz
            detourApplied = true
        else
            state.detourFailTimer = DETOUR_FAIL_COOLDOWN
        end
    end

    local yieldSpeedScale = 1.0
    if not exit and not windowMode and not backtracking and state.dropVaultTimer <= 0 and state.detourTimer <= 0
        and not smartVaultKind and not vaultHolding then
        local wdx, wdz, wAvoided = LocalNav.WireAvoidSteer(feet, dx, dz)
        if wAvoided and not cachedProbe(state, feet, wdx, wdz, CHEST_HEIGHT, math.min(probeLength, 1.1), "yield")
            and (state.water.swimming or not Water.StepIntoWater(feet, wdx, wdz, vector.create(feet.x + wdx * 4.0, feet.y, feet.z + wdz * 4.0), nil, false)) then
            dx, dz = wdx, wdz
        end
        local ydx, ydz, yielded, yscale = LocalNav.ApplyFriendlyYield(bot, feet, dx, dz, doorAlignActive or nearDoor or onStairs)
        if yielded then
            if not onStairs and not cachedProbe(state, feet, ydx, ydz, CHEST_HEIGHT, math.min(probeLength, 1.1), "yield")
                and (state.water.swimming or not Water.StepIntoWater(feet, ydx, ydz, vector.create(feet.x + ydx * 4.0, feet.y, feet.z + ydz * 4.0), nil, false)) then
                dx, dz = ydx, ydz
                yieldSpeedScale = yscale
            elseif yscale < 1.0 then
                -- Even when a narrow doorframe, stairwell, or canal edge blocks sidestepping, keep the priority
                -- throttle yield so the opposing teammate clears cleanly without freezing or stepping into water.
                yieldSpeedScale = yscale
            end
        end
    end

    -- Proactive micro-snag relief: if normal forward walking makes < SNAG_MIN_MOVE over SNAG_CHECK_TIME (without
    -- yielding to friendlies), immediately vault a knee-high snag or trigger a smooth ContextDetour instead of grinding
    -- for the full 2.0 s stuck window.
    if not exit and not windowMode and not backtracking and not onStairs and state.dropVaultTimer <= 0
        and state.detourTimer <= 0 and not smartVaultKind and not vaultHolding and yieldSpeedScale >= 0.95 then
        if state.snagDirX and (dx * state.snagDirX + dz * state.snagDirZ) < 0.5 then
            state.snagMark = nil
            state.snagTimer = 0.0
            state.snagAnchor = nil
            state.snagDirX = nil
            state.snagDirZ = nil
            state.snagCount = 0
        end
        if not state.snagMark then
            state.snagMark = feet
            state.snagTimer = 0.0
            state.snagDirX = dx
            state.snagDirZ = dz
        else
            state.snagTimer = (state.snagTimer or 0.0) + deltaTime
            if flatDistance(feet, state.snagMark) >= SNAG_MIN_MOVE then
                state.snagMark = feet
                state.snagTimer = 0.0
                state.snagDirX = dx
                state.snagDirZ = dz
                if state.snagAnchor and flatDistance(feet, state.snagAnchor) >= SNAG_ANCHOR_RADIUS then
                    state.snagAnchor = nil
                    state.snagCount = 0
                end
            elseif state.snagTimer >= SNAG_CHECK_TIME then
                state.snagMark = feet
                state.snagTimer = 0.0
                if state.snagAnchor and flatDistance(feet, state.snagAnchor) < SNAG_ANCHOR_RADIUS
                    and state.snagDirX and (dx * state.snagDirX + dz * state.snagDirZ) >= 0.5 then
                    state.snagCount = (state.snagCount or 0) + 1
                else
                    state.snagAnchor = feet
                    state.snagDirX = dx
                    state.snagDirZ = dz
                    state.snagCount = 1
                end
                local chestClear = not cachedProbe(state, feet, dx, dz, CHEST_HEIGHT, 1.2)
                local kneeHit = chestClear and cachedProbe(state, feet, dx, dz, KNEE_HEIGHT, 1.0)
                local bf = transform.forward
                local bfl = math.sqrt(bf.x * bf.x + bf.z * bf.z)
                local bodyAligned = bfl > 1e-3 and ((bf.x * dx + bf.z * dz) / bfl) >= 0.65
                local canSnagJump = false
                if canAlignVault and bodyAligned and not nearDoor and state.jumpCooldown <= 0 and chestClear and kneeHit and state.snagCount == 1 then
                    if not isVaultCellFailed(state, feet, dx, dz) and hasHeadroom(feet, 2.3)
                        and hasHeadroom(vector.create(feet.x + dx, feet.y, feet.z + dz), 2.3) then
                        local pathDrop = trustPath and state.steerGoalY and (feet.y - state.steerGoalY) or 0
                        local landDepth = math.min(math.max(1.3, pathDrop + 0.65), 6.0)
                        local lx, lz = feet.x + dx * 1.65, feet.z + dz * 1.65
                        local landPos = vector.create(lx, feet.y, lz)
                        if not Water.IsDeep(landPos)
                            and not Water.StepIntoWater(feet, dx, dz, landPos, nil, false) then
                            canSnagJump = anyHit(vector.create(lx, feet.y + 0.95, lz), vector.create(lx, feet.y - landDepth, lz))
                        end
                    end
                end
                if canSnagJump then
                    if LocalNav.BeginVault then
                        LocalNav.BeginVault(state, feet, dx, dz, "snag")
                    else
                        state.vaultHoldTimer = 0.20
                        state.jumpCooldown = 1.0
                    end
                    bot.move.jump = true
                    vaultHolding = true
                    Stats.Add("proactiveSnagVaults")
                elseif state.detourFailTimer <= 0 then
                    detourProbeFeet = feet
                    detourProbeCheckWater = not exit and not windowMode and not state.water.swimming
                    local ctxDx, ctxDz, ctxYaw, ctxOk = LocalNav.ContextDetour(
                        state, feet, dx, dz, math.max(probeLength, 1.5), detourChestProbe, doorAlignActive or nearDoor, bot
                    )
                    detourProbeFeet = nil
                    detourProbeCheckWater = false
                    if ctxOk then
                        state.detourYaw = ctxYaw
                        state.detourDirX = ctxDx
                        state.detourDirZ = ctxDz
                        state.detourTimer = 0.65
                        state.detourMinTimer = DETOUR_MIN_COMMIT
                        state.detourFromStuck = true
                        state.detourOnStairs = state.onStairs == true
                        state.recoveryDetourActive = false
                        if (state.recoveryTicks or 0) < 3 then
                            state.recoveryPoint = nil
                            state.recoveryTicks = 0
                        end
                        dx, dz = ctxDx, ctxDz
                        detourApplied = true
                        Stats.Add("proactiveSnagDetours")
                    else
                        state.detourFailTimer = DETOUR_FAIL_COOLDOWN
                    end
                end
            end
        end
    else
        state.snagMark = nil
        state.snagTimer = 0.0
    end

    -- If a detour, yield, or snag sidestep redirected travel significantly from the already-checked forward heading,
    -- re-verify Water.StepIntoWater along the final heading so world-locked detours never walk off a canal quay.
    if not exit and not windowMode and not state.water.swimming
        and (dx * preDetourDx + dz * preDetourDz) < 0.95
        and Water.StepIntoWater(feet, dx, dz, vector.create(feet.x + dx * 4.0, feet.y, feet.z + dz * 4.0), nil, false) then
        if not detourApplied then
            dx, dz = preDetourDx, preDetourDz
        else
            clearDetour(state)
            bot.move.forward, bot.move.strafe, bot.move.sprint = 0.0, 0.0, false
            if (state.water.replanTimer or 0.0) <= 0.0 then
                bot.nav.stuck = true
                state.water.replanTimer = 1.5
            end
            state.progressTimer -= deltaTime
            if not state.progressMark or state.progressTimer <= 0 then
                checkStuck(bot, state, feet, preDetourDx, preDetourDz, distance, trustPath)
            end
            state.jumpCooldown -= deltaTime
            state.steerGoalY = nil
            state.sprintRunDistance = -1.0
            return
        end
    end

    local vaultActive = vaultHolding
    if not vaultActive and smartVaultKind and state.jumpCooldown <= 0 then
        local bf = transform.forward
        local bfl = math.sqrt(bf.x * bf.x + bf.z * bf.z)
        if bfl > 1e-3 and ((bf.x * dx + bf.z * dz) / bfl) >= LocalNav.VaultAlignCos() then
            vaultActive = true
        end
    end
    state.progressTimer -= deltaTime
    if not vaultActive and (not state.progressMark or state.progressTimer <= 0) then
        checkStuck(bot, state, feet, dx, dz, distance, trustPath, preDetourDx, preDetourDz, false, backtracking)
    end
    -- The next point's height is this tick's only: set again by the next caller that knows it (a direct Steer with no
    -- height - a revive walk, the way back into the combat area - must not reuse the last waypoint's).
    -- state.onStairs stays set until Steering.DoorStep (after Bot:ApplySeparation reads it) or the next non-path Steer.
    local steerGoalY = state.steerGoalY
    state.steerGoalY = nil
    state.jumpCooldown -= deltaTime

    -- Face the travel direction (closed loop on the body's real forward), level pitch.
    -- When keepView is set (e.g. boundsReturn while engaging a combat target), preserve the combat aim.
    local fx, fz = Steering.EnsureView(bot, transform)
    if not fx then
        state.sprintRunDistance = -1.0
        return
    end
    local facing = fx * dx + fz * dz
    if not keepView then
        local cross = fx * dz - fz * dx
        local step = TURN_RATE * deltaTime
        state.viewYaw = wrapTwoPi(state.viewYaw + math.clamp(math.atan2(cross, facing), -step, step))
        state.viewPitch += math.clamp(-state.viewPitch, -step, step)
    end

    local move = bot.move
    -- (Swim exit, window, drop vault, low-obstacle vault: the shared jump cooldown keeps it to one press.)
    if exit and state.jumpCooldown <= 0 and Water.ExitJump(state.water, feet, facing) then
        move.jump = true -- jump + vault: the game's own climb onto the ledge
        state.jumpCooldown = 1.0
    end
    if windowMode then
        -- Press only inside the game's window-vault limits (reach, off-line, approach angle) with a margin: a press
        -- outside is a plain jump whose cooldown blocks the press that would work.
        local wall, info = state.windowWall, state.windowInfo
        local ox, oz = wall.x - feet.x, wall.z - feet.z
        local ahead = ox * fx + oz * fz
        local offLine = math.abs(ox * fz - oz * fx)
        local along = fx * winDirX + fz * winDirZ
        local allowed = (info and info.width or 0.4) - (1 - math.abs(along)) * (info and info.depth or 1.0) * 0.5
        local cosMax = info and info.cosMax or math.cos(math.rad(45))
        if not info then
            -- A window found by rays (the long-stuck escape): press within 1.3 m of the wall, facing along it.
            if math.sqrt(ox * ox + oz * oz) < 1.3 and along > 0.7 and state.jumpCooldown <= 0 then
                move.jump = true
                state.vaultHoldTimer = 0.20
                state.jumpCooldown = 1.0
                Stats.Add("windowVaults")
            end
        elseif ahead > 0.1 and ahead < 1.10 and offLine < allowed - 0.03 and along > cosMax + 0.03 and state.jumpCooldown <= 0 then
            move.jump = true
            state.vaultHoldTimer = 0.20
            state.jumpCooldown = 1.0
            Stats.Add("windowVaults")
            bot.windowVaults = (bot.windowVaults or 0) + 1
            Log.Limited("window press", string.format("%s presses vault at the window [%.1f, %.1f]: %.2f m ahead, %.2f m off the facing line (allowed %.2f), %.0f deg off its axis",
                bot.name, wall.x, wall.z, ahead, offLine, allowed, math.deg(math.acos(math.clamp(along, -1, 1)))))
        end
    end
    if state.dropVaultTimer > 0 then
        -- A drop vault: facing the lower waypoint, press jump each second (the navmesh is the landing check, the headroom
        -- still applies). Done once 0.6 m down.
        state.dropVaultTimer -= deltaTime
        if feet.y < state.dropVaultFromY - 0.6 then
            state.dropVaultTimer = 0
            state.dropVaultFailPos = nil
            state.dropVaultFailUntil = 0.0
            Stats.Add("dropVaultsDown")
        elseif state.dropVaultTimer <= 0 then
            state.dropVaultTimer = 0
            state.dropVaultFailPos = feet
            state.dropVaultFailUntil = Clock.now + ESCAPE_OPT.DROP_VAULT_COOLDOWN
        elseif state.jumpCooldown <= 0 and facing > 0.85 and hasHeadroom(feet, 2.3)
            and hasHeadroom(feet + vector.create(dx, 0, dz), 2.3) then
            move.jump = true
            state.jumpCooldown = 1.0
        end
    elseif vaultHolding then
        -- Sustain EIAJump+EIAVault briefly (~0.20 s) while pushing forward so Frostbite's mantle catches cleanly.
        move.jump = true
    elseif smartVaultKind then
        -- Square up toward the obstacle before pressing vault so we don't burn cooldown on a sideways plain jump.
        if facing >= LocalNav.VaultAlignCos() and state.jumpCooldown <= 0 then
            LocalNav.BeginVault(state, feet, dx, dz, smartVaultKind)
            move.jump = true
            Stats.Add("vaults")
            bot.vaults = (bot.vaults or 0) + 1
        end
    -- (Legacy fallback only when LocalNav.AnalyzeVault was not invoked, e.g. mid-detour; nearDoor already covers <= 2.2 m.)
    elseif canAlignVault and not smartVaultChecked and not onStairs and not windowMode and not exit and not backtracking and not nearDoor
        and state.jumpCooldown <= 0 and facing >= 0.72 and not isVaultCellFailed(state, feet, dx, dz)
        and cachedProbe(state, feet, dx, dz, 0.9, 0.9) and not cachedProbe(state, feet, dx, dz, 1.6, 1.0) then
        -- Vault a low obstacle (blocked at 0.9 m, clear at 1.6 m) with ground 1.8 m past it and headroom. On a path whose
        -- next point is lower, the landing may go down to that point's height (+0.6 m, at most 6 m).
        local pathDrop = trustPath and steerGoalY and feet.y - steerGoalY or 0
        local landDepth = math.min(math.max(1.2, pathDrop + 0.6), 6.0)
        local landX, landZ = feet.x + dx * 1.8, feet.z + dz * 1.8
        if anyHit(vector.create(landX, feet.y + 0.5, landZ), vector.create(landX, feet.y - landDepth, landZ))
            and hasHeadroom(feet, 2.3) and hasHeadroom(feet + vector.create(dx, 0, dz), 2.3) then
            move.jump = true
            state.jumpCooldown = 1.2
            Stats.Add("vaults")
            bot.vaults = (bot.vaults or 0) + 1
        elseif state.detourTimer <= 0 then
            -- Nothing to land on: a wall, go around.
            setWorldDetour(state, dx, dz, (math.random() < 0.5 and -1 or 1) * 1.2, 1.0, DETOUR_MIN_COMMIT)
            state.jumpCooldown = 0.5
        end
    end
    move.forward = (facing > 0.5 and 1.0 or 0.35) * yieldSpeedScale -- slow down while turning hard or yielding at doors
    if appliedRecoveryDetour and state.recoveryPoint and move.forward > 0.1 then
        state.recoveryTicks = (state.recoveryTicks or 0) + 1
    end
    if vaultHolding then
        move.forward = 1.0
    elseif smartVaultKind and facing < LocalNav.VaultAlignCos() then
        move.forward = math.min(move.forward, 0.45)
    end
    -- Close to the point and not lined up: turn first, without overriding lower yield/vault alignment speeds.
    if not vaultHolding and distance < 3.5 and facing < 0.78 and state.turnSlowTime < 0.6 then
        move.forward = math.min(move.forward, math.max(0.55, facing))
        state.turnSlowTime += deltaTime
    elseif facing >= 0.78 or distance >= 3.5 then
        state.turnSlowTime = 0
    end

    -- Sprint with responsive hysteresis: keep bots moving energetically through streets & objectives instead of
    -- jogging slowly every time an objective script passes allowSprint=false at 15-30 m or after a mild corner.
    local runDistance = math.max(distance, state.sprintRunDistance or -1.0)
    state.sprintRunDistance = -1.0
    local engagedVisible = bot.combat ~= nil and bot.combat.targetVisible == true
    local sharpDetour = (detourApplied or state.detourTimer > 0)
        and (not trustPath or math.abs(state.detourYaw or 0) > DETOUR_NO_SPRINT_YAW)
    local wantSprint = not sharpDetour and (allowSprint or (not engagedVisible and runDistance > 5.5 and not backtracking))
    if onStairs then
        if not wantSprint or facing < 0.72 or distance < 2.2 then
            state.sprinting = false
        elseif facing > 0.88 and runDistance > 5.5 then
            state.sprinting = true
        end
    elseif not wantSprint or facing < 0.50 or runDistance < 3.0 then
        state.sprinting = false
    elseif facing > 0.78 and runDistance > 5.5 then
        state.sprinting = true
    end
    move.sprint = state.sprinting
    if wantSprint then
        Stats.Add("sprintAllowedTicks")
        if state.sprinting then
            Stats.Add("sprintTicks")
        end
    end
    if move.forward > 0 then
        state.lastMoveDirX = dx
        state.lastMoveDirZ = dz
    end

    checkCeiling(bot, state, feet, dx, dz, deltaTime, onStairs)
    if not (state.phys and state.phys.botUpdateActive) then
        local validMove = not boundsReturn and not state.water.swimming and not state.water.crossing
            and (state.trafficStuckStreak or 0) == 0
        Steering.RecordExecutedMove(bot, nil, transform, deltaTime, validMove, false)
    end
end

-- The Navigator found a window shortcut (Windows.Across): out through `wall` along (dx, dz), up to 6 s. `key` marks
-- the window failed if the bot isn't through in time.
function Steering.TakeWindow(bot, wall, dx, dz, key, window)
    local state = bot.steer
    state.windowTimer = 6.0
    state.windowWall, state.windowDirX, state.windowDirZ = wall, dx, dz
    state.windowKey = key
    state.windowInfo = window
    clearDetour(state)
    state.backtrackTimer = 0
    state.backtrackTo = nil
    state.backtrackFrom = nil
    state.backtrackIsCrumb = false
    state.backtrackWater = false
    state.backtrackStartX = nil
    state.backtrackStartZ = nil
    state.swimBacktrackUntil = nil
    Steering.CancelUnwedge(bot)
end

-- A new soldier: clear all per-life movement overrides, stuck counters, and water state; view is read from the new body.
function Steering.Reset(bot)
    vaultProbeState, vaultProbeFeet = nil, nil
    detourProbeFeet = nil
    detourProbeCheckWater = false
    local state = bot.steer
    if not state then
        bot.steer = newState()
        return
    end
    state.dropVaultTimer = 0.0
    state.dropVaultFailPos = nil
    state.dropVaultFailUntil = 0.0
    state.vaultHoldTimer = 0.0
    state.vaultCommit = nil
    state.jumpCooldown = 0.0
    state.viewYawKnown = false
    state.windowTimer = 0.0
    state.windowWall = nil
    state.windowKey = nil
    state.windowInfo = nil
    state.backtrackTimer = 0.0
    state.backtrackTo = nil
    state.backtrackFrom = nil
    state.backtrackIsCrumb = false
    state.backtrackWater = false
    state.backtrackStartX = nil
    state.backtrackStartZ = nil
    state.lastBacktrackCrumb = nil
    state.lastBacktrackTarget = nil
    state.lastBacktrackFrom = nil
    state.lastBacktrackEndAt = -1e9
    if state.failedCrumbs then
        table.clear(state.failedCrumbs)
    end
    state.crumbProbeCursor = nil
    state.crumbProbeAnchorX = nil
    state.crumbProbeAnchorY = nil
    state.crumbProbeAnchorZ = nil
    state.crumbProbeLen = 0
    state.crumbProbeTail = nil
    state.crumbProbeAt = -1e9
    state.crumbProbeMinDist = nil
    state.crumbProbeMaxDist = nil
    state.crumbProbeMaxDy = nil
    state.crumbProbeFallbackMin = nil
    state.crumbProbeFallbackMaxDy = nil
    state.crumbProbeAllowWater = nil
    if state.crumbBlocked then
        table.clear(state.crumbBlocked)
    end
    state.doorActionAt = -1e9
    if state.phys then
        resetPhysState(state.phys, false, false)
    else
        state.phys = newPhysState()
    end
    if Steering.OnPhysicalTrapped then
        Steering.OnPhysicalTrapped(bot, false)
    end
    state.swimBacktrackUntil = nil
    state.detourTimer = 0.0
    state.detourDirX = nil
    state.detourDirZ = nil
    state.detourMinTimer = 0.0
    state.detourFromStuck = false
    state.detourOnStairs = false
    state.detourFailTimer = 0.0
    state.recoveryPoint = nil
    state.recoveryFrom = nil
    state.recoveryAt = 0.0
    state.recoveryTicks = 0
    state.recoveryDetourActive = false
    state.lowCeilingHold = 0.0
    state.stuckStreak = 0
    state.stuckAnchor = nil
    state.lastStuckAt = -1e9
    state.progressMark = nil
    state.progressTimer = STUCK_PERIOD
    state.snagMark = nil
    state.snagTimer = 0.0
    state.snagAnchor = nil
    state.snagDirX = nil
    state.snagDirZ = nil
    state.snagCount = 0
    state.sprintRunDistance = -1.0
    state.turnSlowTime = 0.0
    state.sprinting = false
    state.steerGoalY = nil
    state.onStairs = false
    state.doorStuck = false
    state.floorLockStall = 0.0
    state.stairAdvanceFailAt = 0.0
    state.stairAdvancePath = nil
    state.stairAdvanceIndex = 0
    state.trafficStuckStreak = 0
    state.trafficAnchor = nil
    state.lastTrafficStuckAt = -1e9
    if state.crumbs then
        table.clear(state.crumbs)
    end
    local water = state.water
    if water then
        water.swimming = false
        water.swimTime = 0.0
        water.sampleTimer = 0.0
        water.lastSwimAt = -1e9
        water.lastDryY = nil
        water.exit = nil
        water.exitGoal = nil
        water.exitFrom = nil
        water.landings = nil
        water.landingGoal = nil
        water.interruptedGoal = nil
        water.interruptedUntil = 0.0
        water.exitSurfaceY = nil
        water.exitTime = 0.0
        water.exitStartDist = 0.0
        water.exitBest = math.huge
        water.exitProgressTime = 0.0
        water.exitJumps = 0
        water.exitJumpAt = 0.0
        water.exitWetAt = nil
        water.exitSearch = 0.0
        water.badExits = nil
        water.badExitIdx = 0
        water.holdTime = 0.0
        water.replanTimer = 0.0
        water.dryGoal = nil
        water.crossing = false
        water.crossingGoal = nil
        water.crossingWetAt = nil
        water.crossingSurfaceY = nil
        water.missedShoreGoal = nil
        water.crossingBest = math.huge
        water.crossingProgressAt = 0.0
        water.crossingCooldownUntil = 0.0
        water.oobCrossingUntil = 0.0
    else
        state.water = Water.NewState()
    end
end

-- Timed for TEST PERF ("steer": the probes, detours, stuck checks and vaults - also counted in "navigator" when the
-- Navigator calls it).
do
    local Perf = require('../Perf')
    local steer = Steering.Steer
    Steering.Steer = function(...)
        local start = Perf.Start()
        local a, b, c = steer(...)
        Perf.Stop("steer", start)
        return a, b, c
    end
end

return Steering
