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
local WEDGED_STREAK = 9 -- stuck checks at one spot (about 20 s) before a bot is put back on its trail
local WEDGED_PLAYER_RANGE = 40.0 -- m
local TURN_RATE = 6.5 -- radians per second the view may turn (crisper human-like cornering)
local TWO_PI = 2 * math.pi
local CRUMBS = 12 -- breadcrumbs kept for backing out
local STAIR_FLOOR_DY = 1.05 -- stair elevation mismatch threshold matching LocalNav.AdvanceFloorLockedCursor (m)
local FLOOR_MISMATCH_DY = 1.85 -- multi-story floor mismatch threshold (m)
local MID_PATH_STALL_TIME = 0.85 -- seconds inside <0.5 m gate before resolving mid-path stall
local CURSOR_ADVANCE_MAX_DY = 1.50 -- max |dy| to advance directly to the next waypoint on stall (m)
local DETOUR_FAIL_COOLDOWN = 0.35 -- s backoff after all detour probes fail (avoids 30 Hz dead-end sweeps)
local CHOKE_STREAK_WEIGHT = 0.9 -- influence stamp weight on repeated non-traffic stuck
local CHOKE_LONG_STUCK_WEIGHT = 1.6 -- influence stamp weight on non-traffic long stuck

-- Obstacle probes: no water, ragdolls, soldiers or phantoms, with detail collision (railings and props only have
-- detail collision - without it the probes walked through them).
local OBSTACLE_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)

-- Spots any bot got long-stuck at: { x, y, z, at }, the newest 128.
local longStuckSpots = {}

function Steering.ResetLevel()
    longStuckSpots = {}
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
local vaultProbeState, vaultProbeFeet, vaultProbeDx, vaultProbeDz = nil, nil, 0.0, 0.0
local function vaultCachedProbe(height, length)
    return cachedProbe(vaultProbeState, vaultProbeFeet, vaultProbeDx, vaultProbeDz, height, length)
end

local detourProbeFeet = nil
local function detourChestProbe(tx, tz, length)
    return probeBlocked(detourProbeFeet, tx, tz, CHEST_HEIGHT, length)
end

-- Free space straight up from the feet to `height` - a jump under a low roof wedged bots into it.
local function hasHeadroom(feet, height)
    return not anyHit(vector.create(feet.x, feet.y + 0.3, feet.z), vector.create(feet.x, feet.y + height, feet.z))
end

-- Per-bot steering state.
local function newState()
    return {
        viewYaw = 0.0,
        viewPitch = 0.0,
        viewYawKnown = false,
        detourTimer = 0.0,
        detourYaw = 0.0,
        recoveryIndex = 0,      -- the next of RECOVERY_OFFSETS a stuck detour tries (pickRecovery)
        recoverySide = nil,     -- +-1: which way round this bot sweeps them
        recoveryPoint = nil,    -- the last detour's point, its start and time: stuck there again = failed
        recoveryFrom = nil,
        recoveryAt = 0.0,
        recoveryFailed = {},    -- { x, y, z, untilTime }: detour points that didn't free it
        jumpCooldown = 0.0,
        progressTimer = 0.0,
        progressMark = nil,
        stuckStreak = 0,
        stuckAnchor = nil,
        lastStuckAt = -1e9,
        trafficStuckStreak = 0,
        trafficAnchor = nil,
        lastTrafficStuckAt = -1e9,
        backtrackTimer = 0.0,
        backtrackTo = nil,
        backtrackWater = false,
        swimBacktrackUntil = nil,
        crumbs = {},
        turnSlowTime = 0.0,
        sprinting = false,
        sprintRunDistance = -1.0,
        ceilingTimer = 0.0,
        lowCeilingHold = 0.0,
        steerGoalY = nil,
        water = Water.NewState(),
        doorTimer = 0.0,
        windowTimer = 0.0,      -- > 0: leaving a building through a window (windowWall, outward windowDirX / Z)
        windowWall = nil,
        windowDirX = 0.0,
        windowDirZ = 0.0,
        windowInfo = nil,       -- the level's window volume (Windows.lua: width, depth, cosMax); nil for one found by rays
        dropVaultTimer = 0.0,   -- > 0: long-stuck above a lower navmesh waypoint - straight at it, vaulting
        dropVaultFromY = 0.0,   -- ... the height it started at (down 0.6 m+: it got over)
        vaultHoldTimer = 0.0,   -- > 0: holding EIAJump+EIAVault briefly so Frostbite enters mantle reliably
        vaultCommit = nil,      -- tracks progress after a smart vault to avoid re-jumping unvaultable props
        vaultFailed = nil,      -- per-cell cooldown table for failed smart vaults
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
local function noteLongStuck(bot, feet, dx, dz)
    local now = Clock.now
    local repeated, recent = false, 0
    for _, spot in ipairs(longStuckSpots) do
        local near = math.sqrt((spot.x - feet.x) ^ 2 + (spot.z - feet.z) ^ 2) < 3
            and math.abs((spot.y or feet.y) - feet.y) < 2.5
        repeated = repeated or (near and now - spot.at < 60)
        recent += (near and now - spot.at < 300) and 1 or 0
    end
    table.insert(longStuckSpots, { x = feet.x, y = feet.y, z = feet.z, at = now })
    if #longStuckSpots > 128 then
        table.remove(longStuckSpots, 1)
    end
    if not repeated then
        return
    end
    -- Feed repeated long-stuck chokepoints into LocalNav's ephemeral danger memory so flanking squads route around them.
    LocalNav.NoteDangerSpot(bot.player.teamId, feet, 0.75)
    local chokepoint = recent >= 2
    -- Within 8 m of a static goal itself: the goal is the trouble - on the bad-goal list (it is moved toward the bot).
    local goal = bot.nav and bot.nav.goal
    if goal and not bot.nav.requestMoving and math.sqrt((goal.x - feet.x) ^ 2 + (goal.z - feet.z) ^ 2) < 8 then
        BadGoals.Note(goal)
    end
    local at = feet + vector.create(dx * 2.5, 0, dz * 2.5)
    -- Never poison an interactive doorway as a 10-minute solid obstacle.
    if Doors.Near(feet, 2.0) or Doors.Near(at, 2.0) then
        Stats.Add("navDoorBlocksAvoided")
        bot.nav.stuck = true
        return
    end
    -- (Near an MCOM too: without a mark every re-plan leads back into the same wedge.)
    bot.nav.stuck = true
    -- By the water an obstacle mark would lift the water's own block with it: a hard block there instead.
    if Water.Near(at) then
        NavMesh:MarkHardBlocked(feet + vector.create(dx * 1.5, 0, dz * 1.5), chokepoint and 3.0 or 2.0, chokepoint and 600 or 90)
    else
        NavMesh:MarkObstacle(at, chokepoint and 2.0 or 1.0, chokepoint and 600 or 90)
    end
    Stats.Add(chokepoint and "chokepointBlocks" or "obstacleBlocks")
    Log.Limited("repeated long stuck", string.format("%s: repeated long stuck at [%.1f, %.1f, %.1f] (chest/knee %s/%s) - blocking the obstacle ahead for paths (%s), re-planning",
        bot.name, feet.x, feet.y, feet.z, tostring(probeBlocked(feet, dx, dz, CHEST_HEIGHT, 1.2)), tostring(probeBlocked(feet, dx, dz, KNEE_HEIGHT, 1.2)),
        chokepoint and "10 min" or "90 s"))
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
                if rayHits(vector.create(x, feet.y + 1.0, z), vector.create(x, feet.y - 2.5, z)) then -- ground past it, no drop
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
    if state.recoveryPoint and flatDistance(feet, state.recoveryFrom) < 2.5 and now - state.recoveryAt < 5 then
        table.insert(state.recoveryFailed, { x = state.recoveryPoint.x, y = state.recoveryPoint.y, z = state.recoveryPoint.z,
            untilTime = now + RECOVERY_FAILED })
        if #state.recoveryFailed > 4 then
            table.remove(state.recoveryFailed, 1)
        end
        Stats.Add("recoveryFailed")
    end
    state.recoveryPoint = nil
    state.recoverySide = state.recoverySide or (math.random() < 0.5 and -1 or 1)
    local savedSlope = activeSlopeRise
    activeSlopeRise = 0.0
    local nOff = #RECOVERY_OFFSETS
    local startIdx = state.recoveryIndex % nOff
    state.recoveryIndex += 1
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
        if not failed and not probeBlocked(feet, ax, az, CHEST_HEIGHT, RECOVERY_REACH)
            and rayHits(point + vector.create(0, 1.0, 0), point - vector.create(0, RECOVERY_GROUND_DROP, 0)) then
            if not probeBlocked(feet, ax, az, KNEE_HEIGHT, RECOVERY_REACH) then
                activeSlopeRise = savedSlope
                state.recoveryPoint, state.recoveryFrom, state.recoveryAt = point, feet, now
                return offset
            elseif not chestOffset then
                chestOffset, chestPoint = offset, point
            end
        end
    end
    activeSlopeRise = savedSlope
    if chestOffset then
        state.recoveryPoint, state.recoveryFrom, state.recoveryAt = chestPoint, feet, now
        Stats.Add("recoveryChestFallback")
        return chestOffset
    end
    return nil
end

-- A swimmer without an exit can follow its own trail. Bound the lifetime even if another task takes control.
local function followTrail(state, feet, point, duration)
    state.backtrackTo = point
    state.backtrackTimer = duration
    state.backtrackWater = false
    state.detourTimer = 0.0
    local swimming = state.water.swimming or Water.InWater(feet.x, feet.y, feet.z)
    state.swimBacktrackUntil = swimming and Clock.now + duration or nil
end

-- Wedged where neither walking nor jumping gets it out (WEDGED_STREAK checks at one spot): put back on its own trail, as
-- long as no player is near enough to see it. True if it was moved.
local function freeWedged(bot, state, feet)
    for _, player in ipairs(PlayerManager:GetPlayers()) do
        local body = player.onlineId ~= 0 and player.soldier
        if body and flatDistance(body.worldTransform.trans, feet) < WEDGED_PLAYER_RANGE then
            return false
        end
    end
    local soldier = bot:Soldier()
    for k = #state.crumbs, 1, -1 do
        local back = flatDistance(state.crumbs[k], feet)
        if soldier and back >= 3 and back <= 16 then
            soldier:SetPosition(state.crumbs[k] + vector.create(0, 0.2, 0))
            Stats.Add("wedgedFreed")
            Log.Limited("wedged", string.format("%s: wedged at [%.1f, %.1f, %.1f] - put back %.1f m on its own way", bot.name, feet.x,
                feet.y, feet.z, back))
            return true
        end
    end
    return false
end

-- Little progress over STUCK_PERIOD while trying to move: jump a knee-high ledge or hop down a lip, else a hard sideways
-- detour (with a jump); block the cell ahead for paths; three windows at one spot is a long stuck.
local function checkStuck(bot, state, feet, dx, dz, distance, trustPath)
    if state.progressMark and flatDistance(feet, state.progressMark) < STUCK_DISTANCE then
        local goalDy = state.steerGoalY and state.steerGoalY - feet.y or 0
        local stuckKind, yieldSide, blockerId, blockerIsHuman = LocalNav.ClassifyStuck(bot, feet, dx, dz, goalDy)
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
            -- yielding until streak 6 (or immediately at streak 3 if blocked by a human) so deadlocks always break.
            if state.trafficStuckStreak < 3
                or ((bot.player.id or 0) < (blockerId or 0) and not blockerIsHuman and state.trafficStuckStreak < 6) then
                state.detourYaw = yieldSide * 0.95
                state.detourTimer = 0.85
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
        local ledge = probeBlocked(feet, dx, dz, KNEE_HEIGHT, 1.0) and not probeBlocked(feet, dx, dz, CHEST_HEIGHT, 1.2)
        local dropHop = not ledge and goalDy < -0.4 and not probeBlocked(feet, dx, dz, KNEE_HEIGHT, 1.0)
            and not probeBlocked(feet, dx, dz, CHEST_HEIGHT, 1.2)
        if dropHop then
            Stats.Add("dropHops")
        end
        if (ledge or dropHop) and hasHeadroom(feet, 2.3) then
            bot.move.jump = true
            state.jumpCooldown = 1.0
            state.detourTimer = 0.0
            Stats.Add("ledgeJumps")
        else
            local recovery = pickRecovery(state, feet, dx, dz)
            Stats.Add(recovery and "recoveryProbed" or "recoveryRandom")
            state.detourYaw = recovery or (math.random() < 0.5 and -1 or 1) * (1.2 + math.random() * 0.8)
            state.detourTimer = 1.5
            if state.jumpCooldown <= 0 and hasHeadroom(feet, 2.3) then
                bot.move.jump = true
                state.jumpCooldown = 1.5
            end
        end
        bot.nav.stuck = true
        if stuckKind == "blocked" then
            NavMesh:MarkBlocked(feet + vector.create(dx * 1.5, 0, dz * 1.5), 1.0, 20)
        end
        Stats.Add("stuckMoves")
        -- Caught on an open gate's leaf, perhaps: the door step (Steering.DoorStep, after all movement) closes it and
        -- reopens it the other way.
        state.doorStuck = true

        local sameSpot = state.stuckStreak > 0 and Clock.now - (state.lastStuckAt or -1e9) < 5
            and state.stuckAnchor ~= nil and flatDistance(feet, state.stuckAnchor) < 2.5
        if not sameSpot then
            state.stuckStreak = 1
            state.stuckAnchor = feet
        else
            state.stuckStreak += 1
            if state.stuckStreak == 2 and state.backtrackTimer <= 0 and #state.crumbs >= 2 then
                if stuckKind ~= "traffic" and LocalNav.NoteChokeSpot then
                    LocalNav.NoteChokeSpot(bot.player and bot.player.teamId, feet, CHOKE_STREAK_WEIGHT)
                end
                -- Already failed one recovery at this pocket: pull back along own recent trail before wedging into a longStuck.
                local bestCrumb = nil
                for ci = #state.crumbs, 1, -1 do
                    local c = state.crumbs[ci]
                    local cd = flatDistance(feet, c)
                    if cd >= 3.5 and cd <= 10.0 and math.abs(c.y - feet.y) <= 2.2 then
                        bestCrumb = c
                        break
                    elseif not bestCrumb and cd >= 2.2 and cd < 3.5 and math.abs(c.y - feet.y) <= 1.8 then
                        bestCrumb = c
                    end
                end
                if bestCrumb then
                    followTrail(state, feet, bestCrumb, TRAIL_BACKTRACK_TIME)
                end
            end
            if state.stuckStreak >= 3 and state.stuckStreak % 3 == 0 then
                Stats.Add("longStucks")
                if state.stuckStreak >= WEDGED_STREAK and not state.water.swimming and freeWedged(bot, state, feet) then
                    state.stuckStreak, state.stuckAnchor = 0, nil
                    state.progressMark, state.progressTimer = nil, STUCK_PERIOD
                    return
                end
                -- Drop vault: next path point close and 0.6-3 m lower means the navmesh drops over what holds the bot (a
                -- railing, a low wall) - vault straight at it for 3 s, no detour. (Not in water: swimmers climb out.)
                local waypointDrop = state.steerGoalY and feet.y - state.steerGoalY or 0
                if trustPath and distance < 6 and waypointDrop >= 0.6 and waypointDrop <= 3 and state.dropVaultTimer <= 0
                    and not state.water.swimming and not Water.InWater(feet.x, feet.y, feet.z) then
                    state.dropVaultTimer = 3.0
                    state.dropVaultFromY = feet.y
                    state.detourTimer = 0
                    Stats.Add("dropVaults")
                    Log.Limited("drop vault", string.format("%s: long-stuck at [%.1f, %.1f, %.1f] above a waypoint %.1f m away and %.1f m down - vaulting straight at it",
                        bot.name, feet.x, feet.y, feet.z, distance, waypointDrop))
                end
                -- (Not for a jam with a teammate: a crowd would block a corridor or a flag spot for everyone.)
                if stuckKind ~= "traffic" then
                    noteLongStuck(bot, feet, dx, dz)
                    if LocalNav.NoteChokeSpot then
                        LocalNav.NoteChokeSpot(bot.player and bot.player.teamId, feet, CHOKE_LONG_STUCK_WEIGHT)
                    end
                end
                -- Indoors (a roof overhead) with somewhere to be outside: leave through a window instead of a jammed door.
                if state.dropVaultTimer <= 0 and state.windowTimer <= 0 and distance > 6
                    and rayHits(feet + vector.create(0, 1, 0), feet + vector.create(0, 6, 0)) then
                    -- Ray search, 4 s to get through.
                    local wall, wx, wz = findWindow(feet, dx, dz, 4.0)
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
                if Steering.OnLongStuck then
                    Steering.OnLongStuck(bot, feet, distance)
                end
                -- Not in a window escape or drop vault: back out along own breadcrumbs to the newest one 5-16 m away, then re-plan.
                if state.windowTimer <= 0 and state.dropVaultTimer <= 0 then
                    for k = #state.crumbs, 1, -1 do
                        local back = flatDistance(state.crumbs[k], feet)
                        if back >= 5 and back <= 16 then
                            followTrail(state, feet, state.crumbs[k], LONG_BACKTRACK_TIME)
                            Stats.Add("backtracks")
                            Log.Limited("backtrack", string.format("%s: long stuck at [%.1f, %.1f, %.1f], %.0f m from the point - backing out %.1f m along its own way",
                                bot.name, feet.x, feet.y, feet.z, distance, back))
                            break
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
    elseif state.stuckStreak > 0 and (not state.stuckAnchor or flatDistance(feet, state.stuckAnchor) > 3.0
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
            state.doorTimer = 0      -- reopen (the other way) as soon as it has swung shut
            state.detourTimer = 0    -- keep walking at the doorway, not off on a detour
            state.progressMark = nil -- waiting for the door to swing is not "stuck"
        end
    end
    if state.doorTimer <= 0 and bot.move.forward > 0.1 then
        state.doorTimer = 0.25
        local forward = transform.forward
        local length = math.sqrt(forward.x ^ 2 + forward.z ^ 2)
        if length > 1e-3 and Doors.OpenAhead(bot, feet, forward.x / length, forward.z / length) then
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

-- Steers the bot toward (goal.x, goal.z) for this tick, writing bot.move (forward, strafe, sprint, jump) and the view.
-- `transform` is the soldier's worldTransform. trustPath: the point is on a navmesh path (short probes, brief detours).
-- `opts`: optional table ({ boundsReturn = true, keepView = true }) or boolean `true` for bounds return.
function Steering.Steer(bot, transform, goal, deltaTime, allowSprint, trustPath, opts)
    local state = bot.steer
    state.moveDecision = "steer"
    local feet = transform.trans
    if not trustPath then
        state.onStairs = false
    end
    local boundsReturn = opts == true or (type(opts) == "table" and opts.boundsReturn == true)
    local keepView = (type(opts) == "table" and opts.keepView == true)
        or (boundsReturn and bot.combat ~= nil and bot.combat.targetVisible == true)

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
            state.detourTimer = 0
        end
    end
    local backtracking = false
    local allowBacktrack = not boundsReturn or state.backtrackWater == true
    if allowBacktrack and not exit and not windowMode and state.backtrackTimer > 0 then
        state.backtrackTimer -= deltaTime
        if not state.backtrackTo or flatDistance(feet, state.backtrackTo) < 1 or state.backtrackTimer <= 0 then
            state.backtrackTimer = 0
            state.backtrackWater = false
            state.swimBacktrackUntil = nil
            bot.nav.stuck = true -- there: re-plan from open ground
        else
            backtracking = true
            goalX, goalZ = state.backtrackTo.x, state.backtrackTo.z
            if state.swimBacktrackUntil then
                Stats.Add("swimBacktrackTicks")
            end
        end
    elseif state.backtrackTimer <= 0 then
        state.backtrackWater = false
        state.swimBacktrackUntil = nil
    end

    local doorAlignActive, nearDoor = false, false
    if not exit and not windowMode and not backtracking and state.dropVaultTimer <= 0 then
        goalX, goalZ, doorAlignActive, nearDoor = LocalNav.DoorCenterlineTarget(feet, goalX, goalZ, state.steerGoalY)
    end

    local dx, dz = goalX - feet.x, goalZ - feet.z
    local distance = math.sqrt(dx * dx + dz * dz)
    activeSlopeRise = (trustPath and state.steerGoalY and distance > 0.6)
        and math.clamp((state.steerGoalY - feet.y) / math.max(distance, 1.5), -0.25, 0.55) or 0.0
    if distance < 0.5 and not exit and state.dropVaultTimer <= 0 then
        -- Navigator owns floor-lock path resets (single unified floorLockCount/floorLockTimer on bot.nav).
        -- Here we only advance same-floor mid-path stalls when straight-walkable, and keep checkStuck running
        -- whenever not awaiting a Navigator floor-lock repath so stuck detection is never silently disabled.
        local dy = state.steerGoalY and math.abs(state.steerGoalY - feet.y) or 0.0
        local dyLimit = state.onStairs and STAIR_FLOOR_DY or FLOOR_MISMATCH_DY
        local elevMismatch = trustPath and bot.nav ~= nil and state.steerGoalY ~= nil and dy > dyLimit
        local midPath = trustPath and bot.nav ~= nil and bot.nav.path ~= nil and (bot.nav.index or 1) < #bot.nav.path
        if elevMismatch or midPath then
            if midPath and not elevMismatch then
                state.floorLockStall = (state.floorLockStall or 0) + deltaTime
                if state.floorLockStall >= MID_PATH_STALL_TIME then
                    state.floorLockStall = 0
                    local nextWp = bot.nav.path[bot.nav.index + 1]
                    if nextWp and dy <= CURSOR_ADVANCE_MAX_DY and math.abs(nextWp.y - feet.y) <= FLOOR_MISMATCH_DY
                        and flatDistance(nextWp, feet) >= 0.5
                        and (not NavMesh or not NavMesh.CanGoStraight or NavMesh:CanGoStraight(feet, nextWp)) then
                        bot.nav.index = bot.nav.index + 1
                        Stats.Add("navStallCursorAdvances")
                    end
                end
            else
                state.floorLockStall = 0
            end
            if (not elevMismatch) or (bot.nav.floorLockCount or 0) > 2 then
                state.progressTimer -= deltaTime
                if state.progressTimer <= 0 then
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
        else
            state.floorLockStall = 0
        end
        LocalNav.TickVaultState(state, feet, deltaTime)
        state.jumpCooldown -= deltaTime
        state.steerGoalY = nil
        state.sprintRunDistance = -1.0
        return
    end
    state.floorLockStall = 0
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
        state.water.replanTimer = (state.water.replanTimer or 0) - deltaTime
        -- Trigger re-plan on initial hold or every 1.5 s (never every 60 Hz tick, which spams RequestPath when off-mesh).
        if prevHold == 0 or state.water.replanTimer <= 0 then
            bot.nav.stuck = true
            state.water.replanTimer = 1.5
        end
        -- Held at a canal quay / embankment with no path (or >0.6 s): walk back onto dry navmesh or laterally away
        -- from the water's edge instead of freezing forever and poisoning the only nearby navmesh.
        if not trustPath or state.water.holdTime > 0.6 then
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
                for _, rot in ipairs({ { 0, 1 }, { 0, -1 }, { -0.707, 0.707 }, { -0.707, -0.707 }, { -1, 0 } }) do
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
                state.backtrackTimer = trustPath and 1.6 or 2.5
                state.backtrackWater = true
                state.swimBacktrackUntil = nil
                state.water.holdTime = 0
                state.water.replanTimer = 1.5
                state.steerGoalY = nil
                state.sprintRunDistance = -1.0
                Stats.Add(trustPath and "waterHoldsOnPath" or "waterHolds")
                return
            end
        end
        -- Held 3 s in a row on a trusted path: hard-block the water's edge (2 m, 120 s) so the next path goes another way.
        if trustPath and state.water.holdTime > 3 then
            state.water.holdTime = 0
            NavMesh:MarkHardBlocked(feet + vector.create(dx * 1.5, 0, dz * 1.5), 2.0, 120)
            Stats.Add("waterHoldBlocks")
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

    state.water.holdTime = 0
    LocalNav.TickVaultState(state, feet, deltaTime)
    local onStairs = state.onStairs == true
    if onStairs then
        Stats.Add("navStairTicks")
    end

    -- (No "climb step" block for tall path steps: it closed real ways up. The stuck handling jumps them.)

    -- Multi-band smart vault check runs BEFORE CHEST_HEIGHT detour so 1.2-1.6 m sandbags/fences and 1.6-2.05 m
    -- high mantles are squared up and vaulted instead of triggering a sideways detour. Only disabled on steep
    -- indoor stair flights (kept active on mild outdoor slopes/hills so trenches and low cover are vaulted cleanly).
    local smartVaultKind, smartVaultChecked = nil, false
    local steepStair = onStairs and state.steerGoalY ~= nil and math.abs(state.steerGoalY - feet.y) >= 1.15 and distance < 3.5
    if not steepStair and not exit and not windowMode and not backtracking and state.dropVaultTimer <= 0 and state.detourTimer <= 0
        and (state.vaultHoldTimer or 0) <= 0 and state.jumpCooldown <= 0 then
        smartVaultChecked = true
        vaultProbeState, vaultProbeFeet, vaultProbeDx, vaultProbeDz = state, feet, dx, dz
        smartVaultKind = LocalNav.AnalyzeVault(
            state, feet, dx, dz, state.steerGoalY, trustPath,
            vaultCachedProbe,
            anyHit,
            hasHeadroom,
            nearDoor
        )
    end
    local vaultHolding = (state.vaultHoldTimer or 0) > 0

    -- Keep a detour going for its duration, otherwise check the straight line.
    -- While climbing stairs on a trusted NavMesh path, follow the stair spine directly so horizontal chest rays
    -- meeting rising steps or U-turn walls don't shove the bot sideways into the banister.
    local climbingStairs = onStairs and trustPath and state.steerGoalY ~= nil and state.steerGoalY > feet.y + 0.30
    local probeLength = trustPath and 1.2 or PROBE_LENGTH
    state.detourFailTimer = math.max(0, (state.detourFailTimer or 0) - deltaTime)
    if state.water.exit or windowMode or state.dropVaultTimer > 0 or smartVaultKind or vaultHolding or climbingStairs then
        state.detourTimer = 0 -- straight at the ledge / the opening / over to the lower waypoint / smart vault / stair spine
    elseif backtracking then
        state.detourTimer = 0
    elseif state.detourTimer > 0 then
        state.detourTimer -= deltaTime
        dx, dz = rotate(dx, dz, state.detourYaw)
    elseif state.detourFailTimer <= 0 and cachedProbe(state, feet, dx, dz, CHEST_HEIGHT, probeLength) then
        detourProbeFeet = feet
        local ctxDx, ctxDz, ctxYaw, ctxOk = LocalNav.ContextDetour(
            state, feet, dx, dz, probeLength, detourChestProbe, doorAlignActive or nearDoor, bot
        )
        if ctxOk then
            state.detourYaw = ctxYaw
            state.detourTimer = trustPath and 0.50 or 0.80
            dx, dz = ctxDx, ctxDz
        else
            state.detourFailTimer = DETOUR_FAIL_COOLDOWN
        end
    end

    local yieldSpeedScale = 1.0
    if not exit and not windowMode and not backtracking and state.dropVaultTimer <= 0 and state.detourTimer <= 0
        and not smartVaultKind and not vaultHolding then
        local wdx, wdz, wAvoided = LocalNav.WireAvoidSteer(feet, dx, dz)
        if wAvoided and not cachedProbe(state, feet, wdx, wdz, CHEST_HEIGHT, math.min(probeLength, 1.1), "yield") then
            dx, dz = wdx, wdz
        end
        local ydx, ydz, yielded, yscale = LocalNav.ApplyFriendlyYield(bot, feet, dx, dz, doorAlignActive or nearDoor or onStairs)
        if yielded then
            if not onStairs and not cachedProbe(state, feet, ydx, ydz, CHEST_HEIGHT, math.min(probeLength, 1.1), "yield") then
                dx, dz = ydx, ydz
                yieldSpeedScale = yscale
            elseif yscale < 1.0 then
                -- Even when a narrow doorframe or stairwell blocks sidestepping, keep the priority throttle yield so
                -- the opposing teammate clears cleanly instead of causing a head-on jamb/banister deadlock.
                yieldSpeedScale = yscale
            end
        end
    end

    state.progressTimer -= deltaTime
    if not state.progressMark or state.progressTimer <= 0 then
        checkStuck(bot, state, feet, dx, dz, distance, trustPath)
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
            Stats.Add("dropVaultsDown")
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
    elseif not smartVaultChecked and not onStairs and not windowMode and not exit and not backtracking and not nearDoor
        and state.jumpCooldown <= 0 and facing >= 0.72 and cachedProbe(state, feet, dx, dz, 0.9, 0.9) and not cachedProbe(state, feet, dx, dz, 1.6, 1.0) then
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
            state.detourYaw = (math.random() < 0.5 and -1 or 1) * 1.2
            state.detourTimer = 1.0
            state.jumpCooldown = 0.5
        end
    end
    move.forward = (facing > 0.5 and 1.0 or 0.35) * yieldSpeedScale -- slow down while turning hard or yielding at doors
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
    local wantSprint = allowSprint or (not engagedVisible and runDistance > 5.5 and not backtracking)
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

    checkCeiling(bot, state, feet, dx, dz, deltaTime, onStairs)
end

-- The Navigator found a window shortcut (Windows.Across): out through `wall` along (dx, dz), up to 6 s. `key` marks
-- the window failed if the bot isn't through in time.
function Steering.TakeWindow(bot, wall, dx, dz, key, window)
    local state = bot.steer
    state.windowTimer = 6.0
    state.windowWall, state.windowDirX, state.windowDirZ = wall, dx, dz
    state.windowKey = key
    state.windowInfo = window
    state.detourTimer = 0
    state.backtrackTimer = 0
    state.backtrackWater = false
    state.swimBacktrackUntil = nil
end

-- A new soldier: clear all per-life movement overrides, stuck counters, and water state; view is read from the new body.
function Steering.Reset(bot)
    local state = bot.steer
    if not state then
        bot.steer = newState()
        return
    end
    state.dropVaultTimer = 0.0
    state.vaultHoldTimer = 0.0
    state.vaultCommit = nil
    state.viewYawKnown = false
    state.windowTimer = 0.0
    state.windowWall = nil
    state.windowKey = nil
    state.windowInfo = nil
    state.backtrackTimer = 0.0
    state.backtrackTo = nil
    state.backtrackWater = false
    state.swimBacktrackUntil = nil
    state.detourTimer = 0.0
    state.lowCeilingHold = 0.0
    state.stuckStreak = 0
    state.stuckAnchor = nil
    state.lastStuckAt = -1e9
    state.progressMark = nil
    state.progressTimer = STUCK_PERIOD
    state.sprintRunDistance = -1.0
    state.turnSlowTime = 0.0
    state.sprinting = false
    state.steerGoalY = nil
    state.onStairs = false
    state.doorStuck = false
    state.floorLockStall = 0.0
    state.trafficStuckStreak = 0
    state.trafficAnchor = nil
    state.lastTrafficStuckAt = -1e9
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
