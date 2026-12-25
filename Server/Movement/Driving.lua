-- Bots in the level's vehicles: taking a free one (35% of lives) or riding along with a teammate, driving a navmesh
-- vehicle route to the goal, gun posts, watercraft and swimming ashore from ships, and stuck handling (reverse toward
-- breadcrumbs, then bail). The guns are Combat/TankGun's.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Vehicles = require('../Vehicles')
local Navigator = require('Navigator')
local Bounds = require('Bounds')
local TankGun = require('../Combat/TankGun')
local GameMode = require('../Objectives/GameMode')
local Perf = require('../Perf')
local Points = require('../Objectives/Points')
local VehicleTraps = require('VehicleTraps')
local VehicleRepair = require('VehicleRepair')
local Water = require('Water')
local Steering = require('Steering')
local Flying = require('Flying')

local Driving = {}

-- Gun posts: a stationary emplacement (some built by supports) or a towable gun. A bot holding its team's flag mans one
-- within POST_RANGE as a gunner seat; out after POST_IDLE s with nothing to shoot, or once the flag is lost.
local POST_RANGE = 30.0
local POST_FLAG_RANGE = 40.0
local POST_IDLE = 45.0
local AREA_MARGIN = 20.0 -- m: a route cut at the combat area ends this far short of the line
-- Only with a fight coming (held flags are mostly quiet): the flag contested, or an enemy within POST_ENEMY_RANGE of it.
local POST_ENEMY_RANGE = 120.0

local function gunPostType(controllableType)
    local lower = (controllableType or ""):lower()
    return lower:find("/veh_stationary_", 1, true) ~= nil or lower:find("/veh_towable_", 1, true) ~= nil
end

local TOWABLE_ARMOUR_RANGE = 150.0
local AA_POST_RANGE = 60.0        -- m walking distance to claim an uncrewed AA emplacement
local AA_CLAIM_RANGE = 500.0      -- m flat range within which a crewed enemy plane justifies manning AA
local AA_MAX_GUNNERS_PER_TEAM = 1 -- max bots per team manning stationary/towable AA simultaneously
local AA_PLANE_CACHE_TTL = 1.0    -- s refresh interval for per-team enemy aircraft presence cache

local function aaGunPost(controllableType)
    return gunPostType(controllableType) and TankGun.IsAAGun(controllableType)
end

-- Per-team enemy aircraft presence, refreshed at most once per AA_PLANE_CACHE_TTL (avoids per-bot vehicle scans on plane-free maps).
local enemyPlaneCache = { at = -1e9, byTeam = { false, false } }

local function hasEnemyPlane(team)
    if Clock.now - enemyPlaneCache.at >= AA_PLANE_CACHE_TTL then
        enemyPlaneCache.at = Clock.now
        enemyPlaneCache.byTeam[1] = false
        enemyPlaneCache.byTeam[2] = false
        for _, v in ipairs(Vehicles.List()) do
            if v.airplane and (v.crewTeam == 1 or v.crewTeam == 2) then
                enemyPlaneCache.byTeam[3 - v.crewTeam] = true
            end
        end
    end
    return enemyPlaneCache.byTeam[team] == true
end

-- Crewed enemy combat aircraft within `range` (flat) of `position`.
local function enemyPlaneNear(position, team, range)
    if not hasEnemyPlane(team) then
        return false
    end
    local rangeSq = range * range
    for _, v in ipairs(Vehicles.List()) do
        if v.airplane and v.crewTeam == 3 - team and (v.position.x - position.x) ^ 2 + (v.position.z - position.z) ^ 2 <= rangeSq then
            return true
        end
    end
    return false
end

-- Crewed enemy armour within `range` of `position`.
local function enemyArmourNear(position, team, range)
    for _, v in ipairs(Vehicles.List()) do
        if v.armour and (v.crewTeam == 3 - team) and (v.position.x - position.x) ^ 2 + (v.position.z - position.z) ^ 2 <= range * range then
            return true
        end
    end
    return false
end

-- Enemy soldiers and crewed enemy vehicles, by team: positions, read at most once a second for every bot's check.
local enemyCache = { at = -1e9, byTeam = { {}, {} } }

local function enemiesNear(position, team, range)
    if Clock.now - enemyCache.at >= 1.0 then
        enemyCache.at = Clock.now
        local byTeam = { {}, {} }
        for _, s in ipairs(PlayerManager:GetSoldierSnapshot()) do
            if (s.team == 1 or s.team == 2) and not s.manDown and s.position then
                table.insert(byTeam[s.team], s.position)
            end
        end
        for _, v in ipairs(Vehicles.List()) do
            if v.crewTeam == 1 or v.crewTeam == 2 then
                table.insert(byTeam[v.crewTeam], v.position)
            end
        end
        enemyCache.byTeam = byTeam
    end
    for _, p in ipairs(enemyCache.byTeam[3 - team] or {}) do
        if (p.x - position.x) ^ 2 + (p.z - position.z) ^ 2 <= range * range then
            return true
        end
    end
    return false
end

local CLAIM_RANGE = 40.0
local RIDE_RANGE = 25.0
local ARRIVE = 8.0
local WAYPOINT_REACHED = 6.5

-- Evolved vehicle navigation constants (Pure-Pursuit + PD damping + parallel 3-bumper corridor + K-turn recovery).
local PROBE_TTL = 0.14         -- ~7 Hz cached obstacle probes (eliminates per-tick raycast churn)
local PROBE_HEIGHT = 0.55      -- low bumper height catches 0.6 m bollards, barriers & curbs as well as walls
local PROBE_START = 2.0        -- starts right at front/rear bumper rather than 3.0 m past it
local STEER_KP = 1.75
local STEER_KD = 0.20
local AVOID_GAIN = 0.95
local PROG_PERIOD = 2.0        -- s stuck progress window (faster response before deep wall wedging)

local applySteering -- (below)
local claims = {}       -- vehicle id .. ":0" -> the bot walking to / sitting in its driver seat
local countedAA = {}    -- scratch vehicle-id set for teamAAGunners deduplication

-- Active AA emplacement gunners (seated or claimed in any phase) for `team`.
-- Counting every aaPost claim closes the 0.25 s window between switching to "manning" and Vehicles.List() updating crewTeam.
local function teamAAGunners(team)
    for k in pairs(countedAA) do
        countedAA[k] = nil
    end
    local count = 0
    for _, v in ipairs(Vehicles.List()) do
        if aaGunPost(v.type) and v.crewTeam == team then
            countedAA[v.id] = true
            count += 1
        end
    end
    for _, claimer in pairs(claims) do
        local d = claimer.drive
        if d and d.aaPost and not countedAA[d.vehicleId] and claimer.player and claimer.player.isValid
            and claimer.player.teamId == team then
            countedAA[d.vehicleId] = true
            count += 1
        end
    end
    return count
end
local reservations = {} -- vehicle id .. ":" .. seat -> { bot, untilTime }: a passenger seat, held 10 s at a time by the
                        -- bot walking to it (one bot per seat)
local abandoned = {}    -- vehicle id -> { at, position }: left stuck by its crew
local postBarred = {}   -- gun post vehicle id -> Clock.now until which no bot takes it (refused, or idle)
local man               -- (the gun post's gunner, defined with ride)
local unloads = {}      -- watercraft id -> Clock.now its boat landed (its riders get out)
local deckBound = {}    -- amphibian id -> Clock.now banned on an HQ ship deck (crew/riders get out without boatLandedAt)
local voyageStarts = {} -- watercraft/amphibian id -> { from, at }: preserved across mid-voyage driver handovers
local recentLandings = {} -- recent watercraft landing points ({ team, at, x, z }) for beachhead dispersion
local laneClaims = {}   -- vehicleId -> { team, pos, goal, fighting, at } for macro multi-tank lane spreading
-- Reusable forward-blocker buffer (mutated in place inside nearbyVehicleAvoidance to avoid per-tick allocations).
local blockerBuf = {}
-- Deck spots walled in all round, per map: an amphibian there is never taken and its spawner gets no bot deploys.
-- A new one is only logged ("walled deck spot?"), checked by hand, then added here.
local WALLED_RANGE = 15.0
local walled = {
    MP_WakeIsland = { vector.create(-244.1, 0, -158.1), vector.create(-279.9, 0, -291.5), vector.create(-237.0, 0, -141.5) },
    -- (A ship's hold.)
    MP_Jungle = { vector.create(-585.8, 0, 221.0) },
}

local NONE = {}
local function walledMap()
    local map = (Game and Game.GetMapName and Game:GetMapName()) or ""
    return walled[map:match("([^/]+)$") or map] or NONE
end

-- Whether this spot is on a walled-in deck spot of this map (optional custom range).
function Driving.Walled(position, range)
    local r = range or WALLED_RANGE
    local r2 = r * r
    for _, spot in ipairs(walledMap()) do
        if (position.x - spot.x) ^ 2 + (position.z - spot.z) ^ 2 < r2 then
            return true
        end
    end
    return false
end

-- Keep VehicleTraps from placing NavMesh:MarkBlocked on/near HQ ship decks (shared infantry navmesh).
VehicleTraps.SetSkipCheck(function(position)
    return Driving.Walled(position, 25.0)
end)

local steerAxes = {}      -- vehicle uniqueId -> calibrated steering axis state
local steerAxesByType = {} -- vehicle typeName -> confirmed land steering axis shared across same hull type
local halfLenCache = {}   -- typeName -> half-length in metres (memoized)

local DEAD_STEER_MIN_RAD = 0.08 -- rad turned in commanded direction to confirm steering axis works
local DEAD_STEER_TURN_CMD = 0.65 -- min steering command to run the dead-steering watchdog
local DEAD_STEER_WINDOW = 2.0 -- s of unresponsive steering before recalibrating or flipping axis
local DEAD_STEER_MIN_SPEED = 0.8 -- m/s min speed for rolling dead-steering watchdog
local DEAD_STEER_TRACKED_SPEED = 1.5 -- m/s min speed for moving tracked recalibration
local DRIVE_OPT = {
    PROBE_MIN_LEN = 5.5,
    PROBE_MAX_LEN = 12.0,
    LOOK_BASE = 5.5, -- m Pure-Pursuit minimum lookahead
    LOOK_SPEED_GAIN = 0.90, -- s lookahead preview proportional to ground speed
    LOOK_MAX = 14.5,
    HULL_TURN_BUSY_THRESHOLD = 0.1, -- min TankGun hull-turn demand that defers ground self-repair
    REPAIR_CLOSE_THREAT_RANGE = 75.0, -- m target distance below which ground self-repair is blocked or aborted
    STEEP_TRACKED_PITCH = 0.29, -- ~16.9 deg post-stall tracked hillside diagnosis threshold
    STEEP_WHEELED_PITCH = 0.26, -- ~15.1 deg post-stall wheeled hillside diagnosis threshold
    STEEP_TRACKED_STEP = 1.65, -- m ground rise ahead for tracked steep stall
    STEEP_WHEELED_STEP = 1.50, -- m ground rise ahead for wheeled steep stall
    SLOPE_PIVOT_MIN_THROTTLE = 0.38, -- min throttle for sharp tracked turn on >9 deg slope
    SLOPE_STALL_TRACKED_PITCH = 0.34, -- ~19.9 deg tracked hillside traction-stall trigger pitch
    SLOPE_STALL_WHEELED_PITCH = 0.30, -- ~17.5 deg wheeled hillside traction-stall trigger pitch
    SLOPE_STALL_WAIT = 0.60, -- s stalled on a steep hillside before contour K-turn (exceeds 2x 4 Hz Vehicles velocity EMA)
    SLOPE_STALL_SPEED = 1.6, -- m/s max ground speed to count as stalled on a steep hillside
    SLOPE_STALL_MIN_THROTTLE = 0.45, -- min prior-tick throttle command required to count as an uphill traction stall
    SLOPE_TURN_CAP = 0.55, -- max turn command on open mild uphill grades to avoid tracked torque loss
    CORNER_GRIP_TRACKED = 4.5, -- m/s^2 target lateral acceleration ceiling for tracked hulls
    CORNER_GRIP_WHEELED = 5.2, -- m/s^2 target lateral acceleration ceiling for wheeled hulls
    CORNER_TURN_FLOOR = 0.35, -- minimum turn magnitude kept when lateral-grip capping reduces a sharp steer
    CONVOY_SAFE_GAP = 5.2, -- m static bumper spacing target behind friendly hulls
    CONVOY_TTC_GAIN = 0.85, -- s closing-speed lead added to dynamic safe bumper gap
    CONVOY_BACK_GAP = 4.2, -- m bumper gap below which a stopped or reversing friendly triggers backoff
    CONVOY_OVERTAKE_GAP = 3.8, -- m minimum bumper gap required to steer around a stopped friendly
    CONVOY_OVERTAKE_SIDE = 5.5, -- m minimum lateral clearance needed to overtake a stopped friendly
    CONVOY_CLEAR_GAP = 5.2, -- m hysteretic exit gap for convoy backoff
    CONVOY_BACK_DURATION = 1.15, -- s max continuous convoy backoff before reassessing
    CONVOY_WAIT_MAX = 1.8, -- s max standstill behind a blocked friendly before K-turn and repath
    CONVOY_PROGRESS_DIST = 1.5, -- m hull travel that resets convoy wait timer while overtaking
    CONVOY_STAGNANT_SWAPS = 2, -- consecutive stationary-blocker swaps without CONVOY_PROGRESS_DIST before keeping wait timer
    BLOCKED_WAIT_MAX = 2.0, -- s max progress pause behind a crewed vehicle ahead
    VEH_REACHABLE_MAX_DY = 3.0, -- m max elevation offset for NavMesh:GetClosestReachable vehicle route redirect
    VEH_REACHABLE_MAX_GOAL_DIST = 18.0, -- m max flat offset from goal for NavMesh:GetClosestReachable vehicle redirect
    LANDING_SPREAD_MIN_DIST = 120.0, -- m min ship-to-goal span to fan out watercraft landings along the beach
    LANDING_RECENT_TTL = 90.0, -- s lifetime of recent beach landing marks for dispersion scoring
    LANDING_RECENT_RADIUS = 55.0, -- m repulsion radius between recent watercraft beach landings
    LANDING_RECENT_PENALTY = 120.0, -- score penalty at 0 m separation from a recent landing
    LANDING_MAX_RECENT = 24, -- max recent landing entries tracked across teams
    BOAT_INLAND_PAD = 8.0, -- m inland dry-sand advance for landing craft so troops unload past deep surf
    AMPHIB_INLAND_PAD = 18.0, -- m inland dry-sand advance for amphibious tanks
    BOAT_CLOSE_UNLOAD = 7.0, -- m close-in boat unload distance when deep water meets a steep shore
    BOAT_HULL_SNAP_MAX = 3.5, -- m max flat NavMesh snap drift to treat a boat hull or bow as touching dry shore
    BOAT_MAX_SHORE_RISE = 2.2, -- m max height above water surface for a climbable shore snap (excludes sheer seawalls/cliffs)
    BOAT_BOW_REACH = 7.5, -- m forward bow probe reach for Higgins craft grounded bow-first on a steep shore
    BOAT_BOW_AGROUND_RANGE = 25.0, -- m max distance to landing point where a bow-grounded reverse triggers unload
    BOAT_HIGH_SHORE_WAIT = 6.0, -- s persistent excessive landing height at close range before reselecting shore
    BOAT_HIGH_SHORE_HOLD = 15.0, -- m hysteresis range keeping high-shore reselect timer running while reversing
    BOAT_SHORE_PROBE_TTL = 0.25, -- s cache TTL for local dry-shore hull/bow snaps in boatCanUnload
    LANDING_RETRY_COOLDOWN = 4.0, -- s backoff before re-probing coastline when all bearings were blocked
    AMPHIB_WATER_PROG_PERIOD = 5.0, -- s progress window for an amphibious hull floating in clear open water
    AMPHIB_WATER_DEPTH = 0.6, -- m min water depth to treat an amphibious hull as floating in open water
    AMPHIB_WATER_MAX_PITCH = 0.18, -- ~10.2 deg max hull pitch for clear open-water floating grace
    AMPHIB_WATER_MAX_STEP = 1.0, -- m max forward ground rise for clear open-water floating grace
    AMPHIB_WATER_CREEP_TIME = 14.0, -- s stuck-timer base for water-mode creep checks (matches sailing)
    AMPHIB_WATER_CREEP_MOVED = 2.5, -- m progress in a water window that exempts creep-stuck backoff
    SAIL_HULL_WEIGHT = 0.65, -- hull-vs-velocity heading blend while sailing (reduces sideslip phase lag)
    SAIL_STEER_KP_LOW = 1.15, -- proportional steering gain at low sailing speed (<= SAIL_KP_SPEED_LOW)
    SAIL_STEER_KP_HIGH = 0.68, -- proportional steering gain at high planing speed (>= LOW + SPAN)
    SAIL_KP_SPEED_LOW = 6.0, -- m/s speed where sailing Kp starts tapering down
    SAIL_KP_SPEED_SPAN = 12.0, -- m/s speed span over which sailing Kp tapers to SAIL_STEER_KP_HIGH
    SAIL_STEER_KD = 0.42, -- yaw-rate damping gain while sailing (brakes hull inertia before overshoot)
    SAIL_DEADBAND = 0.035, -- rad (~2 deg) open-water heading deadband to ignore wave chop
    SAIL_DEADBAND_AVOID = 0.05, -- max |activeAvoid| allowing open-water heading deadband
    SAIL_TURN_RATE = 2.6, -- max rudder slew rate (/s) during open-water cruise
    SAIL_SLEW_MAX_ERR = 0.70, -- rad (~40 deg) max heading error where rudder slew limit applies
    SAIL_SLEW_MAX_AVOID = 0.35, -- max |activeAvoid| where rudder slew limit applies
    YAW_RATE_CAP = 3.0, -- rad/s sanity clamp on measured hull yaw rate
    SHIP_DECK_WALLED_RANGE = 25.0, -- m protection radius around walled HQ ship decks (matches VehicleTraps skip)
    SHIP_DECK_START_RANGE = 60.0, -- m max distance from spawn to treat an unsailed amphibian over water as on deck
    SHIP_DECK_MAX_HEIGHT = 8.0, -- m max height above water surface for an HQ ship deck
}

local LANDING_SPREAD_ANGLES = { 0.0, 0.16, -0.16, 0.32, -0.32 }
local LANDING_FALLBACK_ANGLES = { 0.28, -0.28 }
local DECK_HULL_ANGLES = { 0, 10, -10, 20, -20 }
local DECK_AIM_ANGLES = { 0, 22.5, -22.5, 45, -45, 90, -90, 135, -135, 180 }
local DECK_PROBE_REACHES = { 6, 9, 12, 16, 20, 24, 28, 34, 40, 46, 52 }

function Driving.Reset()
    claims, reservations, abandoned, postBarred, unloads, deckBound, voyageStarts = {}, {}, {}, {}, {}, {}, {}
    recentLandings, laneClaims, steerAxes, steerAxesByType, halfLenCache = {}, {}, {}, {}, {}
    table.clear(blockerBuf)
    enemyCache.at = -1e9
    enemyCache.byTeam[1] = {}
    enemyCache.byTeam[2] = {}
    enemyPlaneCache.at = -1e9
    enemyPlaneCache.byTeam[1] = false
    enemyPlaneCache.byTeam[2] = false
    Flying.Reset()
end

local function groundType(controllableType)
    local lower = (controllableType or ""):lower()
    return lower:find("/veh_tank_", 1, true) or lower:find("/veh_halftrack_", 1, true) or lower:find("/veh_armoredcar_", 1, true)
        or lower:find("/veh_transport_", 1, true)
end

-- Watercraft: some HQs are ship decks with no navmesh, and water has no vehicle route. Afloat, a watercraft steers
-- straight for a landing point on the line to its goal; ashore, a boat is left with everyone out, an amphibian (LVT,
-- Ka-Mi) drives on like any tank.
local function watercraftType(controllableType)
    local lower = (controllableType or ""):lower()
    return lower:find("higgins", 1, true) ~= nil or lower:find("/veh_tank_lvt", 1, true) ~= nil
        or lower:find("ka-mi", 1, true) ~= nil or lower:find("/veh_boat_", 1, true) ~= nil
end

local function amphibiousType(controllableType)
    local lower = (controllableType or ""):lower()
    return lower:find("/veh_tank_lvt", 1, true) ~= nil or lower:find("ka-mi", 1, true) ~= nil
end

local function drivableType(controllableType)
    return groundType(controllableType) or watercraftType(controllableType)
end

local BOARD_WAIT = 6.0     -- s a watercraft's driver waits at the ship for riders to get in
local LANDED = 15.0        -- m from the landing point a boat counts as landed
local LANDED_KEEP = 120.0  -- s a soldier just landed by boat takes no watercraft
-- Swimming ashore: a bot spawned on a ship and still near it SWIM_AFTER s later (no boat took it) goes over the side and
-- swims for the landing point toward its goal, else the nearest capturable flag. SWIM_AFTER leaves boats time to load.
local DRIVE_ON_AFTER = 6.0
local SWIM_AFTER = 50.0
local SWIM_SHIP_RANGE = 80.0
local SWIM_GIVE_UP = 420.0 -- (long swims of 500 m+ at ~2 m/s)
local SURF_RESWIM_COOLDOWN = 4.0 -- s after landing ashore before a failed/partial route may re-enter surfReswim
local SURF_RESWIM_MIN_DIST = 6.0 -- m a surfReswim must travel from its start before landing at the point
local SURF_RESWIM_MIN_TIME = 2.0 -- s a surfReswim runs before dryOnMesh may declare it landed again
local SURF_RESWIM_MAX_RETRIES = 2 -- max consecutive surfReswim / waterBailSaved attempts without >= 6 m progress
local DECK_FAIL_COOLDOWN = 15.0 -- s before retrying a deck-edge probe after a vehicle-blocked ramp timeout
local DECK_FAIL_MAX_STREAK = 3 -- max consecutive vehicle-blocked deck aborts before capping retry cooldown
local DECK_FAIL_MOVE_DIST = 15.0 -- m moved from a wall-failed deck-edge spot before another deck-edge probe is allowed

-- A hull at the water surface (origin 4.5 m under to 2.8 m over it): afloat. Ocean swells can dip an LVT 3+ m in a
-- trough OR heave it 2+ m on a wave crest while still far out at sea. (Not by navmesh: a flooded well deck has navmesh.)
local function afloat(position)
    local surface = Water.Surface(position)
    return surface ~= nil and position.y > surface - 4.5 and position.y < surface + 2.8
end

local onLand = Water.OnLand

-- True only when a hull is physically sitting in water/surf (never on dry coastal land or a +5 m ship deck).
local function inWaterHull(position, minDepth)
    local surface = Water.Surface(position)
    if not surface or position.y > surface + 2.2 then
        return false
    end
    local depth = Water.Depth(position.x, surface, position.z)
    if depth >= (minDepth or 0.6) then
        return true
    end
    return position.y < surface - 0.15 or (not onLand(position) and afloat(position))
end

-- True when an amphibian is on walkable dry or shallow beach NavMesh (shared by ashore and reswim checks so the two
-- thresholds do not overlap into a tick-by-tick surfReswim/ashore loop).
local function isDryOnMesh(position, waterSurf, waterDepth, dryLand)
    if dryLand == nil then
        dryLand = onLand(position)
    end
    return dryLand and (not waterSurf or (waterDepth < 0.7 and position.y >= waterSurf - 0.35))
end

local function outsideCombatArea(pos, team)
    if not team then
        return false
    end
    if Game and Game.IsOutsideCombatArea then
        return Game:IsOutsideCombatArea(pos, team) == true
    end
    return Bounds and Bounds.IsOutside and Bounds.IsOutside(pos, team) == true or false
end

-- True when walkable dry NavMesh exists within maxFlat metres horizontally of pos (unlike Water.OnLand, rejects
-- distant shoreline snaps from deep offshore water).
local function nearDryMesh(pos, waterSurf, maxFlat, team)
    local snap = NavMesh:Snap(vector.create(pos.x, (waterSurf or pos.y) + 1.5, pos.z))
    if not snap then
        return false
    end
    local dx, dz = snap.x - pos.x, snap.z - pos.z
    if dx * dx + dz * dz > maxFlat * maxFlat then
        return false
    end
    if waterSurf and (snap.y < waterSurf - 0.5 or snap.y > waterSurf + DRIVE_OPT.BOAT_MAX_SHORE_RISE) then
        return false
    end
    if Water.IsDeep(snap) then
        return false
    end
    if outsideCombatArea(snap, team) then
        return false
    end
    return true
end

local function clearLandingState(d)
    d.landing, d.landingGoal, d.landingValid, d.landingRetryAt = nil, nil, nil, nil
    d.highLanding, d.highLandingGoal, d.closeTooHighSince = nil, nil, nil
    d.nearDryAt, d.nearDryHull, d.nearDryBow, d.nearDryTargetBow, d.nearDryCheckedBow, d.nearDryX, d.nearDryZ, d.nearDryTeam = nil, nil, nil, nil, nil, nil, nil, nil
    d.holdingClosest = false
end

local function canSurfReswimRetry(d, position)
    local origin = d.surfReswimOrigin
    if origin then
        local dx = position.x - origin.x
        local dz = position.z - origin.z
        if dx * dx + dz * dz >= SURF_RESWIM_MIN_DIST * SURF_RESWIM_MIN_DIST then
            d.surfReswimTries = 0
            d.surfReswimOrigin = nil
        end
    end
    return (d.surfReswimTries or 0) < SURF_RESWIM_MAX_RETRIES
end

local function canDeckSail(d, position)
    local failedPos = d.deckFailedPos
    if failedPos then
        local dx = position.x - failedPos.x
        local dz = position.z - failedPos.z
        return (dx * dx + dz * dz) >= DECK_FAIL_MOVE_DIST * DECK_FAIL_MOVE_DIST
    end
    if d.deckFailedAt ~= nil then
        local cd = DECK_FAIL_COOLDOWN * math.min(DECK_FAIL_MAX_STREAK, math.max(1, d.deckFailStreak or 1))
        return Clock.now - d.deckFailedAt >= cd
    end
    return true
end

-- Unload check for non-amphibious landing craft: requires local hull shallow/dry ground or close approach rather than
-- distant Water.OnLand snaps, and detects bow-grounded craft stopped on a steep drop-off after their first reverse.
local function boatCanUnload(position, fwdX, fwdZ, landing, toLanding, waterSurf, waterDepth, d, awayFromShip, floating, team)
    if not d.sailed or not awayFromShip then
        d.closeTooHighSince = nil
        return false, false, false
    end
    if outsideCombatArea(position, team) then
        if landing and d.landingValid ~= false and outsideCombatArea(landing, team) then
            d.highLanding, d.highLandingGoal = landing, d.landingGoal
            d.landingValid = false
            d.landingRetryAt = Clock.now
        end
        d.closeTooHighSince = nil
        return false, false, false
    end
    if floating and toLanding >= 45 and d.reverseCount < 1 and waterSurf ~= nil and waterDepth >= 2.2 then
        d.closeTooHighSince = nil
        d.nearDryAt, d.nearDryHull, d.nearDryBow, d.nearDryTargetBow, d.nearDryCheckedBow, d.nearDryTeam = nil, false, false, false, false, nil
        return false, false, false
    end
    local needHullProbe = (waterSurf ~= nil and waterDepth >= 1.2) or d.reverseCount >= 1
    local needBowProbe = d.reverseCount >= 1 and toLanding < DRIVE_OPT.BOAT_BOW_AGROUND_RANGE
    local hullOnMesh = false
    local realBowGrounded = false
    local targetBowGrounded = false
    if needHullProbe or needBowProbe then
        local movedSq = (d.nearDryX and d.nearDryZ)
            and ((position.x - d.nearDryX) ^ 2 + (position.z - d.nearDryZ) ^ 2) or math.huge
        -- Re-verify any cached positive shore hit live before it can authorize an unload (atPoint, ashore, or aground),
        -- while keeping the short cooldown for negative misses on offshore approaches.
        local reverifyPositive = (needHullProbe and d.nearDryHull == true
                and (toLanding < LANDED
                    or (not floating and (not waterSurf or position.y >= waterSurf - 0.5))
                    or d.reverseCount >= 1))
            or (needBowProbe and (d.nearDryBow == true or d.nearDryTargetBow == true))
        local cacheValid = d.nearDryAt ~= nil
            and Clock.now >= d.nearDryAt
            and (Clock.now - d.nearDryAt) < DRIVE_OPT.BOAT_SHORE_PROBE_TTL
            and movedSq < 4.0
            and d.nearDryTeam == team
            and (not needBowProbe or d.nearDryCheckedBow == true)
            and not reverifyPositive
        if cacheValid then
            hullOnMesh = d.nearDryHull == true
            realBowGrounded = needBowProbe and (d.nearDryBow == true) or false
            targetBowGrounded = needBowProbe and (d.nearDryTargetBow == true) or false
        else
            if needHullProbe then
                hullOnMesh = nearDryMesh(position, waterSurf, DRIVE_OPT.BOAT_HULL_SNAP_MAX, team)
            end
            if needBowProbe then
                local reach = DRIVE_OPT.BOAT_BOW_REACH
                local bow = vector.create(position.x + fwdX * reach, position.y, position.z + fwdZ * reach)
                realBowGrounded = nearDryMesh(bow, waterSurf, DRIVE_OPT.BOAT_HULL_SNAP_MAX, team)
                if not realBowGrounded and landing and toLanding > 0.5 then
                    local ux, uz = (landing.x - position.x) / toLanding, (landing.z - position.z) / toLanding
                    local aimBow = vector.create(position.x + ux * reach, position.y, position.z + uz * reach)
                    targetBowGrounded = nearDryMesh(aimBow, waterSurf, DRIVE_OPT.BOAT_HULL_SNAP_MAX, team)
                end
            end
            d.nearDryAt = Clock.now
            d.nearDryX, d.nearDryZ = position.x, position.z
            d.nearDryHull = hullOnMesh
            d.nearDryBow = realBowGrounded
            d.nearDryTargetBow = targetBowGrounded
            d.nearDryCheckedBow = needBowProbe
            d.nearDryTeam = team
        end
    end
    local landingOOB = landing ~= nil and outsideCombatArea(landing, team)
    if landingOOB and d.landingValid ~= false then
        d.highLanding, d.highLandingGoal = landing, d.landingGoal
        d.landingValid = false
        d.landingRetryAt = Clock.now
        d.closeTooHighSince = nil
    end
    local landingUsable = landing ~= nil and d.landingValid ~= false and not landingOOB
    local landingApproachOOB = false
    if landingUsable and ((d.reverseCount >= 1 and toLanding < 45) or toLanding < LANDED) then
        local mid = vector.create((position.x + landing.x) * 0.5, (position.y + landing.y) * 0.5, (position.z + landing.z) * 0.5)
        local bowReach = math.min(toLanding, DRIVE_OPT.BOAT_BOW_REACH)
        local fwdBow = vector.create(position.x + fwdX * bowReach, position.y, position.z + fwdZ * bowReach)
        landingApproachOOB = outsideCombatArea(mid, team) or outsideCombatArea(fwdBow, team)
    end
    local boatShallow = (not waterSurf) or waterDepth < 1.2 or hullOnMesh
    local ashore = (not floating) and boatShallow and (not waterSurf or position.y >= waterSurf - 0.5)
    local aground = d.reverseCount >= 1
        and (hullOnMesh or realBowGrounded
            or (landingUsable and not landingApproachOOB
                and (targetBowGrounded or (toLanding < 45 and (not waterSurf or waterDepth < 2.2)))))
    local closeSafe = false
    local closeTooHigh = false
    local holdTooHigh = false
    if not boatShallow and d.landingValid ~= false and landing and not landingOOB then
        local inClose = toLanding < DRIVE_OPT.BOAT_CLOSE_UNLOAD
        local inHold = not inClose and d.closeTooHighSince ~= nil and toLanding < DRIVE_OPT.BOAT_HIGH_SHORE_HOLD
        if inClose or inHold then
            local landSurf = Water.Surface(landing) or waterSurf
            local heightOk = (not landSurf) or landing.y <= landSurf + DRIVE_OPT.BOAT_MAX_SHORE_RISE
            if inClose then
                closeSafe = heightOk
                closeTooHigh = not heightOk
            elseif not heightOk then
                holdTooHigh = true
            end
        end
    end
    if closeTooHigh or holdTooHigh then
        d.closeTooHighSince = d.closeTooHighSince or Clock.now
        if Clock.now - d.closeTooHighSince >= DRIVE_OPT.BOAT_HIGH_SHORE_WAIT then
            d.highLanding, d.highLandingGoal = landing, d.landingGoal
            d.landingValid = false
            d.landingRetryAt = Clock.now
            d.closeTooHighSince = nil
        end
    else
        d.closeTooHighSince = nil
    end
    local atPoint = landingUsable and not landingApproachOOB and toLanding < LANDED and (boatShallow or closeSafe)
    return ashore or atPoint or aground, ashore, atPoint
end

local function validLanding(cand, goal, team)
    if not cand then
        return false
    end
    local candSurf = Water.Surface(cand)
    if candSurf and cand.y > candSurf + DRIVE_OPT.BOAT_MAX_SHORE_RISE then
        return false
    end
    if outsideCombatArea(cand, team) then
        return false
    end
    if NavMesh and NavMesh.IsReachable then
        local ok, onMesh = NavMesh:IsReachable(cand, goal)
        if onMesh == true and not ok then
            return false
        end
    end
    return true
end

local function sampleShorePoint(from, ux, uz, t, surface)
    local x, z = from.x + ux * t, from.z + uz * t
    local snap = NavMesh:Snap(vector.create(x, surface + 3, z))
    local land = false
    if snap and math.abs(snap.x - x) < 1 and math.abs(snap.z - z) < 1 then
        local riseBase = Water.Surface(snap) or surface
        land = snap.y > riseBase - 0.5 and snap.y <= riseBase + DRIVE_OPT.BOAT_MAX_SHORE_RISE
            and not Water.IsDeep(snap)
    end
    return snap, land, x, z
end

-- Scans one bearing (ux, uz) from `from` out to `maxDist` for the first walkable beach past deep water
-- (or immediately when alreadyInWater is true, e.g. surf reswim in shallow water where depth < 1.4 m).
-- For amphibious tanks (inlandPad > 0), advances up to inlandPad metres further inland onto dry NavMesh ground
-- so LVTs drive cleanly past the breaking surf before switching from sailing to land NavMesh routing.
local function scanLandingRay(from, ux, uz, maxDist, surface, minDistance, lastShore, avoidFrom, inlandPad, alreadyInWater)
    local crossedWater = alreadyInWater == true
    local shore = nil
    local shoreT = nil
    local minDist = minDistance or 0
    local avoidR2 = avoidFrom and (SWIM_SHIP_RANGE * SWIM_SHIP_RANGE) or 0
    for t = crossedWater and 4 or 8, maxDist, 6 do
        local snap, land, x, z = sampleShorePoint(from, ux, uz, t, surface)
        local nearShip = avoidFrom ~= nil and land and ((snap.x - avoidFrom.x) ^ 2 + (snap.z - avoidFrom.z) ^ 2 < avoidR2)
        if land and not nearShip and crossedWater and not shore and t >= minDist then
            shore, shoreT = snap, t
            if not lastShore then
                break
            end
        end
        if not land and Water.Depth(x, surface, z) >= 1.4 then
            crossedWater = true
            shore, shoreT = nil, nil
        end
    end
    if shore and inlandPad and inlandPad > 0 and shoreT then
        local capInlandRise = inlandPad <= DRIVE_OPT.BOAT_INLAND_PAD
        local best = shore
        local prevY = shore.y
        for istep = 6, inlandPad, 6 do
            local tt = shoreT + istep
            if tt > maxDist then
                break
            end
            local ix, iz = from.x + ux * tt, from.z + uz * tt
            local isnap = NavMesh:Snap(vector.create(ix, prevY + 3, iz))
            if isnap and math.abs(isnap.x - ix) < 1.5 and math.abs(isnap.z - iz) < 1.5
                and isnap.y > surface + 0.35 and (isnap.y - prevY) < 2.6 then
                local iSurf = Water.Surface(isnap)
                local riseBase = capInlandRise and (iSurf or surface) or iSurf
                if (not riseBase or isnap.y <= riseBase + DRIVE_OPT.BOAT_MAX_SHORE_RISE)
                    and Water.Depth(isnap.x, surface, isnap.z) < 0.3 then
                    best = isnap
                    prevY = isnap.y
                else
                    break
                end
            else
                break
            end
        end
        return best
    end
    return shore
end

-- Evaluates one coastline bearing for landingPoint without per-call closure allocation.
-- Returns (candidateOrNil, score, fastExit, rejectedByValidation).
local function scoreLandingBearing(from, goal, ux, uz, ang, maxDist, length, surface, minDistance, lastShore, avoidFrom, pad, alreadyInWater, spreadTeam, allowFastExit)
    local c, s = math.cos(ang), math.sin(ang)
    local bx, bz = ux * c - uz * s, ux * s + uz * c
    local cand = scanLandingRay(from, bx, bz, maxDist, surface, minDistance, lastShore, avoidFrom, pad, alreadyInWater)
    if not cand then
        return nil, math.huge, false, false
    end
    if not validLanding(cand, goal, spreadTeam) then
        return nil, math.huge, false, true
    end
    local crowdPen = 0.0
    for i = 1, #recentLandings do
        local rec = recentLandings[i]
        if rec.team == spreadTeam then
            local d = math.sqrt((cand.x - rec.x) ^ 2 + (cand.z - rec.z) ^ 2)
            if d < DRIVE_OPT.LANDING_RECENT_RADIUS then
                crowdPen += DRIVE_OPT.LANDING_RECENT_PENALTY * (1.0 - d / DRIVE_OPT.LANDING_RECENT_RADIUS)
            end
        end
    end
    local distGoal = math.sqrt((cand.x - goal.x) ^ 2 + (cand.z - goal.z) ^ 2)
    if allowFastExit and crowdPen == 0.0 and distGoal <= length * 0.65 then
        return cand, 0.0, true, false
    end
    local score = distGoal * 0.25 + crowdPen + math.abs(ang) * 20.0
    return cand, score, false, false
end

-- Where a watercraft at `from` lands for `goal`: the first navmesh ground on the line to it after deep water (not the
-- ship's own deck), falling back to +-16 deg bearings if a coastal cliff blocks the straight line, else the goal.
-- For open-water ship assaults (spreadTeam set and span >= LANDING_SPREAD_MIN_DIST), fans bearings across the legal
-- reachable coastline and avoids recently chosen landing spots so successive boats do not stack on one killbox.
local function landingPoint(from, goal, minDistance, lastShore, avoidFrom, inlandPad, alreadyInWater, spreadTeam, spreadId)
    local dx, dz = goal.x - from.x, goal.z - from.z
    local length = math.sqrt(dx * dx + dz * dz)
    if length < 1 then
        return goal, false
    end
    local surface = Water.Surface(from) or from.y
    local ux, uz = dx / length, dz / length
    local maxDist = math.min(length, 800)
    if spreadTeam ~= nil then
        local pad = inlandPad or DRIVE_OPT.BOAT_INLAND_PAD
        local rejectedAny = false
        if length >= DRIVE_OPT.LANDING_SPREAD_MIN_DIST then
            for i = #recentLandings, 1, -1 do
                if Clock.now - recentLandings[i].at >= DRIVE_OPT.LANDING_RECENT_TTL then
                    table.remove(recentLandings, i)
                end
            end
            local count = #LANDING_SPREAD_ANGLES
            local startIdx = ((spreadId or 0) % count) + 1
            local bestShore, bestScore, bestAng = nil, math.huge, 0.0
            for step = 0, count - 1 do
                local idx = ((startIdx - 1 + step) % count) + 1
                local ang = LANDING_SPREAD_ANGLES[idx]
                local cand, score, fastExit, rejected = scoreLandingBearing(
                    from, goal, ux, uz, ang, maxDist, length, surface, minDistance, lastShore, avoidFrom, pad, alreadyInWater, spreadTeam, step == 0
                )
                if rejected then
                    rejectedAny = true
                elseif cand then
                    if fastExit then
                        bestShore, bestAng = cand, ang
                        break
                    elseif score < bestScore then
                        bestShore, bestScore, bestAng = cand, score, ang
                    end
                end
            end
            if not bestShore then
                for i = 1, #LANDING_FALLBACK_ANGLES do
                    local ang = LANDING_FALLBACK_ANGLES[i]
                    local cand, score, _, rejected = scoreLandingBearing(
                        from, goal, ux, uz, ang, maxDist, length, surface, minDistance, lastShore, avoidFrom, pad, alreadyInWater, spreadTeam, false
                    )
                    if rejected then
                        rejectedAny = true
                    elseif cand and score < bestScore then
                        bestShore, bestScore, bestAng = cand, score, ang
                    end
                end
            end
            if bestShore then
                if #recentLandings >= DRIVE_OPT.LANDING_MAX_RECENT then
                    table.remove(recentLandings, 1)
                end
                recentLandings[#recentLandings + 1] = { team = spreadTeam, at = Clock.now, x = bestShore.x, z = bestShore.z }
                if bestAng ~= 0.0 then
                    Stats.Add("boatLandingSpread")
                end
                return bestShore, true
            end
            if not rejectedAny and not outsideCombatArea(goal, spreadTeam) then
                return goal, false
            end
            return nil, false
        end
        -- Short-range approach (< LANDING_SPREAD_MIN_DIST): skip coastline dispersion but still validate combat area
        -- and reachability across the straight line and +-16 deg fallback bearings before confirming a landing shore.
        local shortShore = scanLandingRay(from, ux, uz, maxDist, surface, minDistance, lastShore, avoidFrom, pad, alreadyInWater)
        if shortShore then
            if validLanding(shortShore, goal, spreadTeam) then
                return shortShore, true
            end
            rejectedAny = true
        end
        for i = 1, #LANDING_FALLBACK_ANGLES do
            local ang = LANDING_FALLBACK_ANGLES[i]
            local c, s = math.cos(ang), math.sin(ang)
            local alt = scanLandingRay(from, ux * c - uz * s, ux * s + uz * c, maxDist, surface, minDistance, lastShore, avoidFrom, pad, alreadyInWater)
            if alt then
                if validLanding(alt, goal, spreadTeam) then
                    return alt, true
                end
                rejectedAny = true
            end
        end
        if not rejectedAny and not outsideCombatArea(goal, spreadTeam) then
            return goal, false
        end
        return nil, false
    end
    local shore = scanLandingRay(from, ux, uz, maxDist, surface, minDistance, lastShore, avoidFrom, inlandPad, alreadyInWater)
    if shore then
        return shore, true
    end
    -- Straight line hit a cliff or had no beach: try +-16 deg fan bearings to find the nearest walkable beach.
    for i = 1, #LANDING_FALLBACK_ANGLES do
        local ang = LANDING_FALLBACK_ANGLES[i]
        local c, s = math.cos(ang), math.sin(ang)
        local alt = scanLandingRay(from, ux * c - uz * s, ux * s + uz * c, maxDist, surface, minDistance, lastShore, avoidFrom, inlandPad, alreadyInWater)
        if alt then
            return alt, true
        end
    end
    return goal, false
end


local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

local function wrapPi(angle)
    angle = math.fmod(angle + math.pi, 2 * math.pi)
    if angle < 0 then
        angle += 2 * math.pi
    end
    return angle - math.pi
end

local function seatKey(vehicleId, seat)
    return tostring(vehicleId) .. ":" .. seat
end

-- A trip's route search still under way: cancelled, or the native job stays queued until the level ends.
local function cancelRoute(d)
    if d and (d.request or 0) ~= 0 then
        if NavMesh and NavMesh.CancelPath then
            NavMesh:CancelPath(d.request)
        end
        d.request = 0
        d.requestGoal = nil
    end
end

local function release(bot, why)
    local d = bot.drive
    cancelRoute(d)
    if d and claims[seatKey(d.vehicleId, d.seat)] == bot then
        claims[seatKey(d.vehicleId, d.seat)] = nil
    end
    if d and why then
        Log.Limited("drive end", string.format("%s: %s", bot.name, why))
    end
    -- (A Higgins' passenger reads inVehicle false but its seat still holds it: check the seat too.)
    if bot.player.inVehicle or (d and d.vehicle and d.vehicle.isValid and d.vehicle:GetPlayerInEntry(d.seat) == bot.player) then
        bot.player:ExitVehicle(true)
    end
    TankGun.Forget(bot)
    bot.drive = nil
end

local function applyTripType(d, controllableType)
    local raw = (controllableType and controllableType ~= "" and controllableType ~= "?") and controllableType or nil
    local lower = raw and raw:lower() or ""
    d.typeName = raw and (raw:match("[^/]+$") or raw) or "?"
    -- A tank or a Universal Carrier turns on its tracks (pivots); the rest steer their front wheels.
    d.tracked = lower:find("/veh_tank_", 1, true) ~= nil or lower:find("universalcarrier", 1, true) ~= nil
    d.heavyTank = lower:find("/veh_tank_", 1, true) ~= nil
    d.longWheeled = lower:find("/veh_halftrack_", 1, true) ~= nil or lower:find("/veh_armoredcar_", 1, true) ~= nil
    d.watercraft = watercraftType(raw)
    d.amphibious = amphibiousType(raw)
end

local function classifyDriverTrip(d, typeName)
    if d.phase ~= "driving" or d.seat ~= 0 then
        return
    end
    if gunPostType(typeName) then
        cancelRoute(d)
        d.phase = "manning"
        d.post = true
        d.aaPost = aaGunPost(typeName)
        d.idle = d.idle or 0.0
        d.crew = false
    elseif d.amphibious then
        d.crew = true
    end
end

-- If a trip began while vehicle.controllableType was unavailable ("?"), sync classification once the registry
-- resolves the real type for the same entity, preserving seat, path, and timers.
local function syncTripType(d, v)
    if not d or d.typeName ~= "?" then
        return
    end
    local resolved = (v and v.type and v.type ~= "?" and v.type ~= "") and v.type or nil
    if not resolved and d.vehicle and d.vehicle.isValid then
        local vt = d.vehicle.controllableType
        if vt and vt ~= "" and vt ~= "?" then
            resolved = vt
        end
    end
    if not resolved then
        return
    end
    applyTripType(d, resolved)
    classifyDriverTrip(d, resolved)
end

-- A trip's state. Timers count in bot think time (the real time since the bot's last think).
local function newTrip(vehicleId, entity, controllableType, seat, goal, phase)
    local d = { vehicleId = vehicleId, vehicle = entity, seat = seat, goal = goal, phase = phase, walkTime = 0.0,
        typeName = "?", tracked = false, heavyTank = false, longWheeled = false, watercraft = false, amphibious = false,
        inTime = 0.0, request = 0, path = nil, waypoint = 1, repathTimer = 0.0, traceTimer = 0.0,
        progressTimer = 0.0, progressMark = nil, waterProgGrace = false, reverseTimer = 0.0, pivotTimer = 0.0, reverseTurn = 1.0, reverseCount = 0,
        blockedWait = 0.0, stuckTimer = 0.0, bestGoal = nil, goalMark = nil, markWaypoint = 1,
        crew = false, holdTimer = 0.0, holds = 0 }
    applyTripType(d, controllableType)
    return d
end

-- A bot that spawned in a vehicle's driver seat (TankDeploys): its crew. A crew stays in at the goal and holds still
-- when stuck instead of getting out (a tanker has only a pistol on foot).
function Driving.Adopt(bot, vehicle)
    local d = newTrip(vehicle.uniqueId, vehicle, vehicle.controllableType, 0, nil, "driving")
    d.crew = true
    d.progressMark, d.startPosition = vehicle.transform.trans, vehicle.transform.trans
    claims[seatKey(d.vehicleId, 0)] = bot
    bot.drive = d
    Vehicles.Track(vehicle)
end

-- The obstacle probes' rays (Steering's obstacle flags: static geometry and thin props).
local PROBE_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)

-- Per-vehicle steering axis state (declared near Driving.Reset so it clears on level change).
local function hullYaw(v)
    return math.atan2(v.forward.x, v.forward.z)
end

-- After the drive's own steering (bot.move.turn, + = toward a smaller heading): the calibration, then the turn onto the
-- learned axis, plus runtime self-healing if a locked axis stops turning the hull.
applySteering = function(bot, d, v, deltaTime, stop)
    local move = bot.move
    -- Boats and swimming/deck-launching amphibians are never calibrated on a ship deck or in ocean waves
    -- (bulkheads and swell produce junk/inverted axes that leave LVTs drifting off-course at sea);
    -- all BFV watercraft & LVTs turn on EIAYaw/EIAStrafe with sign +. Calibration runs on solid land once ashore.
    if d.watercraft and (not d.amphibious or not d.ashore) then
        -- Always clear any stale deck-tick calibration phase so sailing progressTimer / reverses are never frozen.
        d.calPhase = 0
        move.strafe = move.turn
        return
    end
    -- Never calibrate an amphibious hull while still floating/bobbing in surf (waves corrupt EIAStrafe).
    -- Cached on a 0.35 s timer so amphibians don't sample water depth every tick.
    if d.amphibious and v.position then
        d.inWaterHullTimer = (d.inWaterHullTimer or 0.0) - deltaTime
        if d.inWaterHullTimer <= 0.0 then
            d.inWaterHullTimer = 0.35
            d.inWaterHullCached = inWaterHull(v.position, 0.6)
        end
        if d.inWaterHullCached then
            d.calPhase = 0
            move.strafe = move.turn
            return
        end
    end
    local axisKey = v.id or bot.name
    local axis = steerAxes[axisKey]
    if not axis then
        axis = { known = false, strafe = false, sign = 1.0, attempts = 0, flips = 0 }
        steerAxes[axisKey] = axis
    end
    -- (Unknown types all read "?", so they don't share an axis.)
    if not axis.known and d.typeName and d.typeName ~= "?" then
        local shared = steerAxesByType[d.typeName]
        if shared and (not d.tracked or not shared.strafe) then
            axis.known = true
            axis.strafe = shared.strafe
            axis.sign = shared.sign
            axis.otherSign = shared.otherSign
            axis.flips = 0
            d.calPhase = 0
        end
    end
    -- Only start/continue chassis steering calibration during normal forward driving or intentional tracked
    -- in-place pivots (never while reversing, stopped to fight, parked, K-turn pivoting, or repairing).
    local fwd = move.forward or 0.0
    local trackedPivot = d.tracked and fwd == 0.0 and math.abs(move.turn or 0.0) > 0.5 and not stop
    local canCalibrate = (fwd > 0.05 or trackedPivot)
        and not stop
        and not VehicleRepair.IsRepairing(v.id)
        and (d.reverseTimer or 0) <= 0 and (d.pivotTimer or 0) <= 0
        and (d.convoyBackTimer or 0) <= 0 and (d.convoyWaitTimer or 0) <= 0 and not d.convoyEscalate
        and (d.reverseCount or 0) == 0 and (d.stuckTimer or 0) < 4.0
    if not canCalibrate then
        d.calPhase = 0
    elseif not axis.known and axis.attempts < 4 and (d.calPhase or 0) == 0 then
        d.calPhase, d.calTimer, d.calStartYaw = 1, 0.7, hullYaw(v)
    end
    if (d.calPhase or 0) ~= 0 then
        d.calTimer -= deltaTime
        move.forward = 0.5
        move.turn = d.calPhase == 2 and 1.0 or 0.0
        move.strafe = d.calPhase == 1 and 1.0 or 0.0
        if d.calTimer > 0 then
            return
        end
        local delta = wrapPi(hullYaw(v) - d.calStartYaw)
        if d.calPhase == 1 then
            d.calStrafeDelta, d.calPhase, d.calTimer, d.calStartYaw = delta, 2, 0.7, hullYaw(v)
            return
        end
        d.calPhase = 0
        axis.attempts += 1
        local strafeDelta, yawDelta = d.calStrafeDelta or 0.0, delta
        local absStrafe, absYaw = math.abs(strafeDelta), math.abs(yawDelta)
        local best, other = math.max(absYaw, absStrafe), math.min(absYaw, absStrafe)
        -- Require a clear >= 0.12 rad (~7 deg) turn with a 2x margin over the other axis.
        -- Tracked land hulls steer on EIAYaw in BFV, so exclude them from EIAStrafe to avoid wet-beach false locks.
        if best >= 0.12 and best >= other * 2.0 then
            local pickStrafe = not d.tracked and absStrafe > absYaw and absStrafe >= 0.14 and absYaw < 0.05
            if pickStrafe or absYaw >= 0.12 then
                axis.known = true
                axis.strafe = pickStrafe
                axis.flips = 0
                local turned = axis.strafe and strafeDelta or yawDelta
                local otherTurned = axis.strafe and yawDelta or strafeDelta
                axis.sign = turned < 0 and 1.0 or -1.0
                axis.otherSign = math.abs(otherTurned) > 0.02 and (otherTurned < 0 and 1.0 or -1.0) or nil
                if d.typeName and d.typeName ~= "?" and not axis.strafe then
                    steerAxesByType[d.typeName] = {
                        strafe = axis.strafe,
                        sign = axis.sign,
                        otherSign = axis.otherSign,
                    }
                end
            end
        end
        Log.Limited("steer calibration", string.format("steering calibration for %s by %s: EIAStrafe turned the hull %.3f rad, EIAYaw %.3f rad -> %s",
            tostring(v.type), bot.name, strafeDelta, yawDelta, axis.known and string.format("steer with %s (sign %s)",
                axis.strafe and "EIAStrafe" or "EIAYaw", axis.sign > 0 and "+" or "-") or "inconclusive, retry later"))
        return
    end
    if not axis.known then
        return
    end
    local rawTurn = move.turn
    -- Runtime dead-steering watchdog: if strong steering (>= DEAD_STEER_TURN_CMD) while moving freely or pivoting
    -- produces < DEAD_STEER_MIN_RAD progress in the commanded direction over DEAD_STEER_WINDOW s, flip to the other
    -- axis or recalibrate. Never trigger while wedged/reversing, and never flip tracked land hulls onto EIAStrafe.
    local spd = math.sqrt((v.velocityX or 0) ^ 2 + (v.velocityZ or 0) ^ 2)
    local wedgedOrReversing = (d.reverseCount or 0) > 0 or (d.stuckTimer or 0) >= 3.0
    local trackedPivot = d.tracked and not wedgedOrReversing and (d.pivotTimer or 0) > 0
    local activeTurnMove = spd >= DEAD_STEER_MIN_SPEED or trackedPivot
    if math.abs(rawTurn) >= DEAD_STEER_TURN_CMD and activeTurnMove and not wedgedOrReversing then
        local curYaw = hullYaw(v)
        local cmdSign = rawTurn > 0 and 1.0 or -1.0
        if (d.deadSteerTimer or 0) == 0 then
            d.deadSteerStartYaw, d.deadSteerMaxTurn, d.deadSteerSign = curYaw, 0.0, cmdSign
        elseif d.deadSteerSign ~= cmdSign then
            -- Keep accumulating deadSteerTimer across forward <-> reverse polarity swaps, only re-anchoring yaw.
            d.deadSteerStartYaw, d.deadSteerSign = curYaw, cmdSign
        else
            local yawDiff = wrapPi(curYaw - d.deadSteerStartYaw)
            -- Forward +turn moves toward smaller heading (-yaw); use signed progress when driving forward so a rock
            -- bouncing the hull the opposite way does not mask a dead steering axis.
            local dev = move.forward >= 0 and (-yawDiff * cmdSign) or math.abs(yawDiff)
            if dev > (d.deadSteerMaxTurn or 0.0) then
                d.deadSteerMaxTurn = dev
            end
        end
        if (d.deadSteerMaxTurn or 0.0) >= DEAD_STEER_MIN_RAD then
            -- Hull is turning normally: reset window immediately.
            d.deadSteerTimer, d.deadSteerStartYaw, d.deadSteerMaxTurn = 0.0, curYaw, 0.0
        else
            d.deadSteerTimer = (d.deadSteerTimer or 0.0) + deltaTime
            if d.deadSteerTimer >= DEAD_STEER_WINDOW then
                local peakTurn = d.deadSteerMaxTurn or 0.0
                d.deadSteerTimer, d.deadSteerMaxTurn = 0.0, 0.0
                if d.tracked and not axis.strafe then
                    -- Tracked land hulls steer on EIAYaw only; recalibrate when moving freely or pivoting in place.
                    if spd >= DEAD_STEER_TRACKED_SPEED or trackedPivot then
                        axis.known, axis.attempts, axis.flips = false, 0, 0
                        if not trackedPivot and d.typeName and d.typeName ~= "?"
                            and steerAxesByType[d.typeName] and not steerAxesByType[d.typeName].strafe then
                            steerAxesByType[d.typeName] = nil
                        end
                        Stats.Add("steerAxisRecalibrate")
                        Log.Limited("steer watchdog", string.format("steering watchdog for %s (%s): tracked EIAYaw turned only %.3f rad in %.1f s at %.1f m/s%s -> re-calibrating",
                            tostring(v.type), bot.name, peakTurn, DEAD_STEER_WINDOW, spd, trackedPivot and " (pivot)" or ""))
                    end
                else
                    if d.typeName and d.typeName ~= "?" and steerAxesByType[d.typeName] and steerAxesByType[d.typeName].strafe == axis.strafe then
                        steerAxesByType[d.typeName] = nil
                    end
                    axis.flips = (axis.flips or 0) + 1
                    if axis.flips == 1 then
                        axis.strafe = not axis.strafe
                        if axis.otherSign then
                            axis.sign = axis.otherSign
                        end
                        Stats.Add("steerAxisFlipped")
                        Log.Limited("steer watchdog", string.format("steering watchdog for %s (%s): turned only %.3f rad in %.1f s at %.1f m/s -> switched to %s (sign %s)",
                            tostring(v.type), bot.name, peakTurn, DEAD_STEER_WINDOW, spd, axis.strafe and "EIAStrafe" or "EIAYaw", axis.sign > 0 and "+" or "-"))
                    else
                        axis.known, axis.attempts, axis.flips = false, 0, 0
                        Stats.Add("steerAxisRecalibrate")
                        Log.Limited("steer watchdog", string.format("steering watchdog for %s (%s): both axes unresponsive -> re-calibrating",
                            tostring(v.type), bot.name))
                    end
                end
            end
        end
    elseif math.abs(rawTurn) < 0.35 or wedgedOrReversing then
        d.deadSteerTimer, d.deadSteerMaxTurn, d.deadSteerSign = 0.0, 0.0, nil
    end
    local turn = rawTurn * axis.sign
    if axis.strafe then
        move.strafe, move.turn = turn, 0.0
    else
        move.turn = turn
    end
end

-- A bot found in a vehicle with no trip (spawned in one from the deploy screen, or entered one it lost track of): takes
-- it over - a driver's trip in seat 0, a ride in another - once the vehicle list has it. True when it did.
function Driving.TakeOver(bot)
    for _, v in ipairs(Vehicles.List()) do
        if v.entity.isValid then
            for seat = 0, v.entity.entryCount - 1 do
                if v.entity:GetPlayerInEntry(seat) == bot.player then
                    local d = newTrip(v.id, v.entity, v.type, seat, nil, seat == 0 and "driving" or "riding")
                    d.progressMark, d.startPosition = v.position, v.position
                    classifyDriverTrip(d, v.type)
                    if seat == 0 then
                        claims[seatKey(v.id, 0)] = bot
                    end
                    bot.drive = d
                    Stats.Add("vehicleTakeOvers")
                    Log.Limited("drive in", string.format("%s took over the %s (seat %d)", bot.name, d.typeName, seat))
                    return true
                end
            end
        end
    end
    return false
end

-- A vehicle its crew left stuck is passed over for 5 minutes - while it still stands within 5 m of where it was left
-- (one that got moved is fine again).
local function wedged(v)
    local left = abandoned[v.id]
    return left ~= nil and Clock.now - left.at < 300 and flat(v.position, left.position) < 5
end

local function boatRetired(vehicleId)
    return unloads[vehicleId] ~= nil or deckBound[vehicleId] ~= nil
end

-- Picks a friendly non-full watercraft still at sea / on the HQ ship (never an inland fighting LVT or beached boat)
-- so ship-borne bots respawn directly into BOTH landing craft (packed 8/8) AND amphibious tanks (LVTs) instead of
-- leaving all LVTs empty on deck.
function Driving.PickSpawnBoat(teamId)
    local drivenBoats, hasFreeBoat = 0, false
    local list = Vehicles.List()
    for _, v in ipairs(list) do
        if watercraftType(v.type) and v.entity.isValid and v.entity.acceptsPlayers
            and not boatRetired(v.id) and not wedged(v) then
            local isAmphib = amphibiousType(v.type)
            local driver = v.entity:GetPlayerInEntry(0)
            if driver and driver.teamId == teamId then
                if not isAmphib then
                    drivenBoats += 1
                end
            elseif not driver and not isAmphib and not claims[seatKey(v.id, 0)]
                and not Bounds.IsOutside(v.position, teamId) then
                local surf = Water.Surface(v.position)
                if afloat(v.position) or (surf ~= nil and Water.Depth(v.position.x, surf, v.position.z) >= 1.4) then
                    hasFreeBoat = true
                end
            end
        end
    end
    local bestV, bestSeat, bestTier, bestScore = nil, nil, 99, -1e9
    for _, v in ipairs(list) do
        if watercraftType(v.type) and v.entity.isValid and v.entity.acceptsPlayers
            and not boatRetired(v.id) and not wedged(v)
            and not (amphibiousType(v.type) and Driving.Walled(v.position))
            and not Bounds.IsOutside(v.position, teamId) then
            local isAmphib = amphibiousType(v.type)
            local surf = Water.Surface(v.position)
            local waterHere = afloat(v.position) or (surf ~= nil and Water.Depth(v.position.x, surf, v.position.z) >= 1.4)
            -- Skip LVTs/boats already ashore inland (not afloat and no deep water underneath).
            if waterHere or not onLand(v.position) then
                local driver = v.entity:GetPlayerInEntry(0)
                if driver and driver.teamId == teamId then
                    local freeSeat, occupied = nil, 1
                    for s = 1, v.entity.entryCount - 1 do
                        if v.entity:GetPlayerInEntry(s) then
                            occupied += 1
                        elseif not freeSeat then
                            local res = reservations[seatKey(v.id, s)]
                            if not (res and res.untilTime > Clock.now) then
                                freeSeat = s
                            end
                        end
                    end
                    -- If all remaining free seats have walk-over reservations, still allow spawning into one if underway!
                    if not freeSeat and ((v.velocityX or 0) ^ 2 + (v.velocityZ or 0) ^ 2) >= 9.0 then
                        for s = 1, v.entity.entryCount - 1 do
                            if not v.entity:GetPlayerInEntry(s) then
                                freeSeat = s
                                break
                            end
                        end
                    end
                    -- Cap LVT passenger fill at 3 crew (driver + 2 gunners) while free boats exist so landing craft pack full.
                    local capOk = (not isAmphib) or (occupied < 3) or (not hasFreeBoat)
                    if freeSeat and capOk then
                        -- Tier 3: pack driven Higgins to 8/8; Tier 4 (once 2 Higgins exist) / Tier 5: add LVT gunners.
                        local tier = isAmphib and (drivenBoats >= 2 and 4 or 5) or 3
                        -- Pack partially-filled boats to 8/8 first; slight bonus for boats already underway!
                        local speed = math.sqrt((v.velocityX or 0) ^ 2 + (v.velocityZ or 0) ^ 2)
                        local score = occupied * 10.0 + math.min(speed, 20.0) * 0.5
                        if tier < bestTier or (tier == bestTier and score > bestScore) then
                            bestV, bestSeat, bestTier, bestScore = v, freeSeat, tier, score
                        end
                    end
                elseif not driver and not claims[seatKey(v.id, 0)] and waterHere then
                    local tier, score = nil, 0.0
                    if isAmphib then
                        -- Crew EVERY available amphibious tank (all 4 LVTs/Ka-Mis, not just 2!) right after the
                        -- first Higgins has a driver (or immediately if no Higgins exists).
                        tier = (drivenBoats >= 1 or not hasFreeBoat) and 2 or 3
                    else
                        -- Tier 1: first Higgins driver; Tier 4: 2nd Higgins driver; Tier 5: 3rd+ Higgins driver.
                        tier = drivenBoats == 0 and 1 or (drivenBoats < 2 and 4 or 5)
                    end
                    if tier < bestTier or (tier == bestTier and score > bestScore) then
                        bestV, bestSeat, bestTier, bestScore = v, 0, tier, score
                    end
                end
            end
        end
    end
    return bestV, bestSeat
end

-- Seats a freshly-spawned bot directly into a chosen non-full watercraft and hands control to Driving.
function Driving.AttachSpawnBoat(bot, v, seat)
    if not bot or not bot.player or not v or not v.entity or not v.entity.isValid or boatRetired(v.id) then
        return false
    end
    local targetSeat = seat
    if v.entity:GetPlayerInEntry(targetSeat) ~= nil then
        targetSeat = nil
        for s = 1, v.entity.entryCount - 1 do
            if not v.entity:GetPlayerInEntry(s) then
                targetSeat = s
                break
            end
        end
        if not targetSeat then
            return false
        end
    end
    local entered = bot.player:EnterVehicle(v.entity, targetSeat)
    if not entered and v.entity:GetPlayerInEntry(targetSeat) ~= bot.player and not bot.player.inVehicle then
        return false
    end
    bot.shipBorneAt, bot.shipBorneFrom = nil, nil
    bot.wantsVehicle = (targetSeat == 0)
    if not Driving.TakeOver(bot) then
        -- Engine seat sync can lag by one tick right after EnterVehicle: attach the trip directly so the driver never stalls.
        local d = newTrip(v.id, v.entity, v.type, targetSeat, nil, targetSeat == 0 and "driving" or "riding")
        d.progressMark, d.startPosition = v.position, v.position
        if targetSeat == 0 then
            claims[seatKey(v.id, 0)] = bot
        end
        bot.drive = d
    end
    if targetSeat == 0 and bot.drive then
        bot.drive.inTime = 0.0
        if bot.drive.amphibious then
            bot.drive.crew = true
        end
    end
    local aboard = 0
    for s = 0, v.entity.entryCount - 1 do
        if v.entity:GetPlayerInEntry(s) then
            aboard += 1
        end
    end
    Stats.Add("spawnsInBoat")
    Log.Limited("boat respawn", string.format("%s respawned directly into %s (seat %d, %d/%d aboard)",
        bot.name, (v.type or "?"):match("[^/]+$") or "?", targetSeat, aboard, v.entity.entryCount))
    return true
end

local function nearestCapturablePoint(position)
    local nearest, nearestD = nil, math.huge
    for _, p in ipairs(Points.List()) do
        if Points.IsCapturable(p) then
            local dist = flat(position, p.position)
            if dist < nearestD then
                nearest, nearestD = p.position, dist
            end
        end
    end
    return nearest
end

-- A trip to start (no enemy in view): ride in a teammate-driven vehicle with a free seat within 25 m, man a gun post,
-- or - if it wants a vehicle this life - drive the nearest free one within 40 m. About once a second (seat reads cost).
function Driving.Consider(bot, feet, goal)
    if bot.steer and bot.steer.water and bot.steer.water.crossing then
        return false
    end
    bot.driveCheck = (bot.driveCheck or 0) - 1
    if bot.driveCheck > 0 then
        return false
    end
    bot.driveCheck = 30 -- (about once a second at 30 thinks / s)
    local team = bot.player.teamId
    -- Just landed by boat: no watercraft for LANDED_KEEP s (riders in the shallows read as stranded).
    local justLanded = bot.boatLandedAt ~= nil and Clock.now - bot.boatLandedAt < LANDED_KEEP
    -- Left on the ships with no boat: over the side and swim (SWIM_AFTER).
    local onShip = false
    if bot.shipBorneAt then
        bot.shipBorneFrom = bot.shipBorneFrom or feet
        local sSurf = Water.Surface(feet)
        -- Once a Breakthrough sector falls and HQ moves ashore, bots spawned on dry inland ground (Depth == 0 or
        -- >10 m above sea level, even off-mesh in a trench) clear shipBorneAt immediately instead of "swimming" inland!
        local onDryInland = (not sSurf) or Water.Depth(feet.x, sSurf, feet.z) < 0.5 or (feet.y - sSurf) > 10.0
        onShip = not justLanded and not onDryInland and flat(feet, bot.shipBorneFrom) < SWIM_SHIP_RANGE
        if not onShip then
            bot.shipBorneAt, bot.shipBorneFrom = nil, nil
        elseif Clock.now - bot.shipBorneAt > SWIM_AFTER and goal then
            bot.shipBorneAt, bot.shipBorneFrom = nil, nil
            -- (80 m out at least: the ship's own decks read as land.)
            -- (The islet rule in sector modes only: elsewhere the first shore can be connected land across a lagoon.)
            local lastShore = GameMode.HasSectors()
            local landing = landingPoint(feet, goal, SWIM_SHIP_RANGE, lastShore)
            if landing == goal then
                -- (No land on the line to the goal: toward the nearest capturable flag.)
                local nearest = nearestCapturablePoint(feet)
                if nearest then
                    landing = landingPoint(feet, nearest, SWIM_SHIP_RANGE, lastShore)
                end
            end
            bot.drive = { phase = "swimming", vehicleId = "swim", seat = -1, goal = goal, landing = landing,
                start = Clock.now, from = feet, wet = false, lastFeet = feet, jumpTimer = 0.0 }
            Stats.Add("swimsAshore")
            Log.Limited("swim ashore", string.format("%s: no boat in %.0f s - over the side at [%.1f, %.1f, %.1f], swimming for [%.1f, %.1f, %.1f] %.0f m away",
                bot.name, SWIM_AFTER, feet.x, feet.y, feet.z, landing.x, landing.y, landing.z, flat(feet, landing)))
            return true
        end
    end
    for _, v in ipairs(Vehicles.List()) do
        local id = v.id
        local isWatercraft = watercraftType(v.type)
        local rideRange = (onShip and isWatercraft) and CLAIM_RANGE or RIDE_RANGE
        local movingFast = isWatercraft and ((v.velocityX or 0) ^ 2 + (v.velocityZ or 0) ^ 2) >= 16.0
        if drivableType(v.type) and id ~= bot.avoidVehicleId and v.entity.isValid and v.entity.acceptsPlayers
            and not movingFast and flat(feet, v.position) <= rideRange and not boatRetired(id)
            and not Bounds.IsOutside(v.position, team) -- (after the cheap range test: a native call per vehicle)
            and not (justLanded and isWatercraft)
            and not (amphibiousType(v.type) and Driving.Walled(v.position)) then
            local driver = v.entity:GetPlayerInEntry(0)
            -- (A watercraft's driver may still be walking to it: its claim counts, so a boat fills before it leaves.)
            local claimer = isWatercraft and claims[seatKey(id, 0)]
            if (driver and driver ~= bot.player and driver.teamId == team)
                or (not driver and claimer and claimer ~= bot and claimer.player and claimer.player.teamId == team) then
                for s = 1, v.entity.entryCount - 1 do
                    local key = seatKey(id, s)
                    local reserved = reservations[key]
                    if not v.entity:GetPlayerInEntry(s) and not (reserved and reserved.bot ~= bot and reserved.untilTime > Clock.now) then
                        reservations[key] = { bot = bot, untilTime = Clock.now + 10 }
                        bot.drive = newTrip(id, v.entity, v.type, s, goal, "walking")
                        Stats.Add("rideClaims")
                        Log.Limited("drive start", string.format("%s going to ride in seat %d of the %s %.0f m away", bot.name, s,
                            bot.drive.typeName, flat(feet, v.position)))
                        return true
                    end
                end
            end
        end
    end
    -- A gun post by the flag it holds (bot and gun within POST_FLAG_RANGE of it, gun within POST_RANGE of the bot).
    local o = bot.objective
    local flag = o and o.flag and Points.Get(o.flag.key)
    local aaGunners = nil
    if flag and Points.Secured(flag, team) and flat(feet, flag.position) <= POST_FLAG_RANGE
        and (flag.contested or enemiesNear(flag.position, team, POST_ENEMY_RANGE)) then
        for _, v in ipairs(Vehicles.List()) do
            local id = v.id
            local key = seatKey(id, 0)
            local isAA = aaGunPost(v.type)
            if isAA and aaGunners == nil then
                aaGunners = teamAAGunners(team)
            end
            if gunPostType(v.type) and (not isAA or aaGunners < AA_MAX_GUNNERS_PER_TEAM)
                and v.entity.isValid and v.entity.acceptsPlayers and not v.entity:GetPlayerInEntry(0)
                and not (claims[key] and claims[key] ~= bot) and Clock.now >= (postBarred[id] or 0)
                and flat(feet, v.position) <= POST_RANGE and flat(flag.position, v.position) <= POST_FLAG_RANGE
                and not Bounds.IsOutside(v.position, team) then
                claims[key] = bot
                bot.drive = newTrip(id, v.entity, v.type, 0, nil, "walking")
                bot.drive.post = true
                bot.drive.aaPost = isAA
                bot.drive.postFlag = flag.key
                Stats.Add("gunPostClaims")
                Log.Limited("gun post", string.format("%s going to man the %s %.0f m away (flag %s)", bot.name, bot.drive.typeName,
                    flat(feet, v.position), flag.name))
                return true
            end
        end
    end
    -- A stationary or towable cannon (AT gun or dual-purpose Type 10): taken while crewed enemy armour is within range.
    -- Automatic AA guns (Bofors / Flak 38) are excluded here and claimed for aircraft via the AA branch below.
    for _, v in ipairs(Vehicles.List()) do
        local id = v.id
        local key = seatKey(id, 0)
        if TankGun.IsCannonEmplacement(v.type)
            and v.entity.isValid and v.entity.acceptsPlayers and not v.entity:GetPlayerInEntry(0)
            and not (claims[key] and claims[key] ~= bot) and Clock.now >= (postBarred[id] or 0)
            and flat(feet, v.position) <= POST_RANGE and not Bounds.IsOutside(v.position, team) then
            local isAA = aaGunPost(v.type)
            if isAA and aaGunners == nil then
                aaGunners = teamAAGunners(team)
            end
            if (not isAA or aaGunners < AA_MAX_GUNNERS_PER_TEAM) and enemyArmourNear(v.position, team, TOWABLE_ARMOUR_RANGE) then
                claims[key] = bot
                bot.drive = newTrip(id, v.entity, v.type, 0, nil, "walking")
                bot.drive.post = true
                bot.drive.aaPost = isAA
                Stats.Add("towableClaims")
                Log.Limited("gun post", string.format("%s going to man the %s %.0f m away (enemy armour within %.0f m)", bot.name,
                    bot.drive.typeName, flat(feet, v.position), TOWABLE_ARMOUR_RANGE))
                return true
            end
        end
    end
    -- A stationary or towable AA gun anywhere inside our combat area: taken while a crewed enemy plane is in range,
    -- capped at AA_MAX_GUNNERS_PER_TEAM per team so flags keep infantry and AA does not blanket the sky.
    local planesActive = hasEnemyPlane(team)
    if planesActive and aaGunners == nil then
        aaGunners = teamAAGunners(team)
    end
    if planesActive and aaGunners < AA_MAX_GUNNERS_PER_TEAM then
        for _, v in ipairs(Vehicles.List()) do
            local id = v.id
            local key = seatKey(id, 0)
            if aaGunPost(v.type) and v.entity.isValid and v.entity.acceptsPlayers and not v.entity:GetPlayerInEntry(0)
                and not (claims[key] and claims[key] ~= bot) and Clock.now >= (postBarred[id] or 0)
                and flat(feet, v.position) <= AA_POST_RANGE and not Bounds.IsOutside(v.position, team)
                and enemyPlaneNear(v.position, team, AA_CLAIM_RANGE) then
                claims[key] = bot
                bot.drive = newTrip(id, v.entity, v.type, 0, nil, "walking")
                bot.drive.post = true
                bot.drive.aaPost = true
                Stats.Add("aaPostClaims")
                Log.Limited("gun post", string.format("%s going to man the %s %.0f m away (enemy aircraft within %.0f m)", bot.name,
                    bot.drive.typeName, flat(feet, v.position), AA_CLAIM_RANGE))
                return true
            end
        end
    end
    -- Stranded on an HQ ship (even when its deck has soldier navmesh!) or off the navmesh (not swimming in mid-ocean)
    -- with an UNCREWED docked watercraft nearby: board it ashore, whatever the 35% wantsVehicle roll.
    if not bot.wantsVehicle and not justLanded and not Water.InWater(feet.x, feet.y, feet.z) then
        for _, v in ipairs(Vehicles.List()) do
            local movingFast = ((v.velocityX or 0) ^ 2 + (v.velocityZ or 0) ^ 2) >= 4.0
            if watercraftType(v.type) and v.id ~= bot.avoidVehicleId and v.entity.isValid and v.entity.acceptsPlayers
                and not wedged(v) and not boatRetired(v.id) and not movingFast
                and not v.entity:GetPlayerInEntry(0) and not claims[seatKey(v.id, 0)]
                and flat(feet, v.position) <= CLAIM_RANGE and not Bounds.IsOutside(v.position, team)
                and not (amphibiousType(v.type) and Driving.Walled(v.position)) then
                if not onShip and onLand(feet) then
                    break
                end
                bot.wantsVehicle = true
                Stats.Add("strandedBoarding")
                Log.Limited("boat stranded", string.format("%s %s at [%.1f, %.1f, %.1f] with the %s %.0f m away - taking it ashore",
                    bot.name, onShip and "is on an HQ ship" or "is off the navmesh",
                    feet.x, feet.y, feet.z, (v.type or "?"):match("[^/]+$") or "?", flat(feet, v.position)))
                break
            end
        end
    end
    if not bot.wantsVehicle then
        return false
    end
    local best, bestD = nil, CLAIM_RANGE
    -- Bots on an HQ ship are NOT ashore even when the ship deck has navmesh, so they can board Higgins boats immediately!
    local ashore = nil
    if onShip then
        ashore = false
    end
    for _, v in ipairs(Vehicles.List()) do
        local id = v.id
        local boat = watercraftType(v.type) and not amphibiousType(v.type)
        if boat and ashore == nil and flat(feet, v.position) < bestD then
            ashore = onLand(feet)
        end
        -- (CLAIM_RANGE + 15: an amphibian counts 15 m nearer below; the range test saves a native area check per vehicle.)
        if drivableType(v.type) and id ~= bot.avoidVehicleId and v.entity.isValid and v.entity.acceptsPlayers and not wedged(v)
            and flat(feet, v.position) <= CLAIM_RANGE + 15 and not Bounds.IsOutside(v.position, team)
            and not boatRetired(id) and not (boat and ashore ~= false) and not (justLanded and watercraftType(v.type))
            and not (amphibiousType(v.type) and Driving.Walled(v.position)) then
            -- (An amphibian counts 15 m nearer for a bot off the navmesh: it drives on ashore, and a parked one blocks
            -- its spawner's deploys.)
            local d = flat(feet, v.position)
            if amphibiousType(v.type) then
                if ashore == nil then
                    ashore = onLand(feet)
                end
                if ashore == false then
                    d -= 15
                end
            end
            local claim = claims[seatKey(id, 0)]
            if d < bestD and not v.entity:GetPlayerInEntry(0) and not (claim and claim ~= bot) then
                best, bestD = v, d
            end
        end
    end
    if not best then
        bot.wantsVehicle = false -- nothing near: on foot this life
        return false
    end
    claims[seatKey(best.id, 0)] = bot
    bot.drive = newTrip(best.id, best.entity, best.type, 0, goal, "walking")
    Stats.Add("driveClaims")
    Log.Limited("drive start", string.format("%s going to drive the %s %.0f m away", bot.name, bot.drive.typeName, bestD))
    return true
end

-- Walking to the vehicle and getting in. True while walking (it owns the move).
local function walk(bot, transform, deltaTime)
    local d = bot.drive
    local v = Vehicles.Find(d.vehicleId)
    if not v or not d.vehicle.isValid then
        release(bot, "the vehicle is gone")
        return false
    end
    local distance = flat(transform.trans, v.position)
    if d.seat > 0 then
        -- A ride: while a teammate drives it within range and the seat is free - no time limit. The reservation is renewed
        -- as it walks. Watercraft on HQ ships allow boarding across the full deck (CLAIM_RANGE + 10 m).
        local driver = d.vehicle:GetPlayerInEntry(0)
        local claimer = d.watercraft and not driver and claims[seatKey(d.vehicleId, 0)]
        local maxRide = d.watercraft and (CLAIM_RANGE + 10.0) or RIDE_RANGE
        if (not driver and not claimer) or (driver and driver.teamId ~= bot.player.teamId) or distance > maxRide
            or d.vehicle:GetPlayerInEntry(d.seat) then
            release(bot, "the ride in the " .. d.typeName .. " is off")
            return false
        end
        reservations[seatKey(d.vehicleId, d.seat)] = { bot = bot, untilTime = Clock.now + 10 }
        local enterDist = d.watercraft and 6.0 or 5.0
        if distance >= enterDist then
            Navigator.NavigateTo(bot, transform, v.position, deltaTime, true, true, d)
            return true
        end
        if bot.player:EnterVehicle(d.vehicle, d.seat) then
            d.phase = "riding"
            d.progressMark, d.startPosition = v.position, v.position
            Stats.Add("rideEntered")
            Log.Limited("drive in", string.format("%s in the %s, seat %d", bot.name, d.typeName, d.seat))
            return true
        end
        release(bot, "the " .. d.typeName .. " refused seat " .. d.seat)
        return false
    end
    -- The driver's seat: taken by someone else, or 30 s of walking - on foot this life.
    d.walkTime += deltaTime
    if d.vehicle:GetPlayerInEntry(0) or d.walkTime > 30 then
        Stats.Add("driveWalkTimeouts")
        bot.wantsVehicle = false
        release(bot, "the " .. d.typeName .. " is taken or out of reach")
        return false
    end
    local enterDist = d.watercraft and 6.0 or 4.5
    if distance >= enterDist then
        Navigator.NavigateTo(bot, transform, v.position, deltaTime, true, true, d)
        return true
    end
    local entered = bot.player:EnterVehicle(d.vehicle, 0)
    if d.post then
        if entered then
            d.phase = "manning"
            d.idle = 0.0
            Stats.Add("gunPostEntered")
            Log.Limited("gun post in", string.format("%s manning the %s", bot.name, d.typeName))
            return true
        end
        postBarred[d.vehicleId] = Clock.now + 60
        release(bot, "the " .. d.typeName .. " refused its gunner")
        return false
    end
    bot.wantsVehicle = entered
    if entered then
        d.phase = "driving"
        d.progressMark, d.startPosition = v.position, v.position
        Stats.Add("driveEntered")
        Log.Limited("drive in", string.format("%s in the %s, seat 0", bot.name, d.typeName))
        return true
    end
    release(bot, "the " .. d.typeName .. " refused the driver's seat")
    return false
end


-- Approximate half-length (m) of a vehicle hull for bumper-to-bumper spacing and convoy avoidance (memoized per type).
local function vehHalfLen(typeName)
    if not typeName then
        return 2.3
    end
    local cached = halfLenCache[typeName]
    if cached then
        return cached
    end
    local lower = typeName:lower()
    local len = 2.3
    if lower:find("higgins", 1, true) or lower:find("/veh_boat_", 1, true) then
        len = 5.5
    elseif lower:find("/veh_tank_lvt", 1, true) or lower:find("ka-mi", 1, true) then
        len = 4.2
    elseif lower:find("/veh_tank_", 1, true) then
        len = 3.5
    elseif lower:find("halftrack", 1, true) or lower:find("armoredcar", 1, true) or lower:find("staghound", 1, true) then
        len = 3.1
    end
    halfLenCache[typeName] = len
    return len
end

-- A crewed vehicle ahead of this one (60-degree cone, hull-aware distance) - a blocker that moves on its own.
local function crewedVehicleAhead(v, gapMargin)
    local fx, fz = v.forward.x, v.forward.z
    local length = math.sqrt(fx * fx + fz * fz)
    if length < 1e-3 then
        return false
    end
    local selfHalf = vehHalfLen(v.type)
    local margin = gapMargin or 4.5
    for _, other in ipairs(Vehicles.List()) do
        if other.id ~= v.id and (other.crewTeam == 1 or other.crewTeam == 2) and other.position
            and math.abs(other.position.y - v.position.y) < 4.0 then
            local ox, oz = other.position.x - v.position.x, other.position.z - v.position.z
            local od = math.sqrt(ox * ox + oz * oz)
            local limit = math.max(9.0, selfHalf + vehHalfLen(other.type) + margin)
            if od > 0.5 and od < limit and (ox * fx + oz * fz) / (od * length) > 0.5 then
                return true
            end
        end
    end
    return false
end

-- Module-level zero-closure ray clearance query for vehicle bumper / rear / K-turn probes (supports optional pitch slopeY).
local function rayClearDist(fx, fy, fz, dx, dz, len, slopeY)
    local from = vector.create(fx, fy, fz)
    local sy = slopeY or 0.0
    local hit = RaycastManager:Raycast(from, vector.create(fx + dx * len, fy + sy * len, fz + dz * len), PROBE_FLAGS, 0.98)
    if hit then
        if hit.fraction ~= nil and hit.fraction >= 0 and hit.fraction <= 1 then
            return hit.fraction * len
        end
        if hit.position ~= nil then
            return math.min(len, flat(from, hit.position))
        end
    end
    return len
end

-- Pure-Pursuit lookahead point interpolated `lookDist` metres ahead along `path` starting at `wp`.
local function purePursuitTarget(path, wp, position, lookDist)
    local count = #path
    if count == 0 then
        return nil
    end
    local idx = math.min(wp, count)
    local curX, curZ = position.x, position.z
    local rem = lookDist
    local aim = path[idx]
    while idx <= count do
        local pt = path[idx]
        local sx, sz = pt.x - curX, pt.z - curZ
        local segLen = math.sqrt(sx * sx + sz * sz)
        if segLen >= rem and segLen > 1e-3 then
            local t = rem / segLen
            return vector.create(curX + sx * t, pt.y, curZ + sz * t)
        end
        rem -= segLen
        curX, curZ = pt.x, pt.z
        aim = pt
        idx += 1
    end
    return aim
end

-- Scans the first 85 m of a land vehicle's NavMesh route for undriveable cliffs/bunker embankments (>25.5 deg
-- uphill over >=1.35 m rise, sheer drop-offs >=1.85 m, or sunken V-trenches/anti-tank ditches >=1.35 m deep).
-- Uses a 1.5 m sliding anchor starting from points[start] (NavMesh ground height, never a submerged hull origin).
local function findSteepPathSpot(points, start, position, tracked)
    local maxUp = tracked and 0.48 or 0.44
    local minUpRise = tracked and 1.38 or 1.25
    local maxDown = tracked and 0.52 or 0.48
    local minDownDrop = tracked and 1.85 or 1.65
    local anchor = (points and points[start]) or position
    local walked = 0.0
    local peakY, peakWalked = anchor.y, 0.0
    local troughY, troughPos, troughWalked = anchor.y, anchor, 0.0
    for k = start + 1, #points do
        local pt = points[k]
        local hd = flat(anchor, pt)
        if hd >= 1.5 then
            local dy = pt.y - anchor.y
            if (dy > minUpRise and (dy / hd) > maxUp) or (dy < -minDownDrop and (-dy / hd) > maxDown) then
                return vector.create((anchor.x + pt.x) * 0.5, (anchor.y + pt.y) * 0.5, (anchor.z + pt.z) * 0.5), dy / hd
            end
            walked += hd
            if walked - peakWalked > 18.0 or (pt.y > peakY and (peakY - troughY) < 1.0) then
                peakY, peakWalked = pt.y, walked
                troughY, troughPos, troughWalked = pt.y, pt, walked
            else
                if pt.y < troughY then
                    troughY, troughPos, troughWalked = pt.y, pt, walked
                end
                local dropD = peakY - troughY
                local riseD = pt.y - troughY
                if dropD >= 1.35 and riseD >= 1.25 then
                    local dropGrad = dropD / math.max(troughWalked - peakWalked, 1.5)
                    local riseGrad = riseD / math.max(walked - troughWalked, 1.5)
                    if dropGrad > 0.34 or riseGrad > 0.34 then
                        return troughPos, math.max(dropGrad, riseGrad)
                    end
                end
            end
            if walked > 85.0 then
                return nil
            end
            anchor = pt
        end
    end
    return nil
end

-- Hull-aware probe start distance, half-width offset, and ray height so rays ALWAYS start outside the vehicle's own
-- collision hull (Higgins ~11 m / 7 m bow, LVT/Ka-Mi ~8 m, tanks ~5.8-7.4 m, halftracks/armored cars ~5.5-6.2 m,
-- Universal Carrier ~3.65 m, light jeeps/Kettenkrad ~3.0-3.8 m).
local function hullProbeSpec(d)
    if d.watercraft and not d.amphibious then
        return 8.5, 1.85, 1.75
    elseif d.amphibious then
        return 4.8, 1.85, 0.85
    elseif d.heavyTank then
        return 3.7, 1.60, 0.70
    elseif d.longWheeled then
        return 3.4, 1.35, 0.62
    elseif d.tracked then
        return 2.4, 1.15, 0.62
    end
    return PROBE_START, 1.15, PROBE_HEIGHT
end

-- Lazy 3-point downward terrain check around a bumper/rear hit at `hitD` metres along (dirX, dirZ).
-- Distinguishes smooth driveable slopes (sand dunes, ramps, crater banks up to `maxGrad`) from sheer walls/cliffs.
local function probeDriveableSlope(position, dirX, dirZ, startOff, hitD, maxGrad)
    local lim = maxGrad or 0.48
    local d0 = math.max(0.6, hitD - 0.5)
    local d1 = hitD + 0.5
    local d2 = hitD + 2.5
    local span1 = d1 - d0
    if span1 < 0.4 then
        return nil
    end
    local topY = position.y + math.min(4.0, math.max(2.2, d2 * 0.55))
    local botY = position.y - 3.5
    local h0 = RaycastManager:Raycast(
        vector.create(position.x + dirX * d0, topY, position.z + dirZ * d0),
        vector.create(position.x + dirX * d0, botY, position.z + dirZ * d0), PROBE_FLAGS)
    if not h0 or h0.fraction <= 0.01 then
        return nil
    end
    local y0 = h0.position.y
    if y0 - position.y > d0 * lim + 0.25 or y0 - position.y < -d0 * lim - 1.5 then
        return nil
    end
    local h1 = RaycastManager:Raycast(
        vector.create(position.x + dirX * d1, topY, position.z + dirZ * d1),
        vector.create(position.x + dirX * d1, botY, position.z + dirZ * d1), PROBE_FLAGS)
    if not h1 or h1.fraction <= 0.01 then
        return nil
    end
    local y1 = h1.position.y
    local g1 = (y1 - y0) / span1
    if g1 < -0.05 or g1 > lim then
        return nil
    end
    local h2 = RaycastManager:Raycast(
        vector.create(position.x + dirX * d2, topY, position.z + dirZ * d2),
        vector.create(position.x + dirX * d2, botY, position.z + dirZ * d2), PROBE_FLAGS)
    if not h2 or h2.fraction <= 0.01 then
        return nil
    end
    local y2 = h2.position.y
    local g2 = (y2 - y1) / (d2 - d1)
    if g2 < -0.15 or g2 > lim then
        return nil
    end
    local grad = math.max(g1, g2)
    if grad < 0.08 then
        return nil
    end
    local groundAtStart = math.clamp(y0 + (startOff - d0) * grad, position.y - 1.5, position.y + startOff * lim + 0.25)
    return grad, groundAtStart
end

-- Cached parallel 3-bumper swept-corridor clearance probe (left, center, right) starting cleanly outside the hull
-- and following both uphill hull pitch (slopeY) and concave/diagonal upcoming terrain slopes so sand dunes and ramps
-- never trigger phantom obstacle braking or swerving.
local function sampleBumperClearance(d, position, fwdX, fwdZ, heading, probeLen, slopeY)
    local now = Clock.now
    local sy = slopeY or 0.0
    local pc = d.probeCache
    if pc and (now - pc.at) < PROBE_TTL
        and math.abs(position.x - pc.x) + math.abs(position.z - pc.z) < 0.85
        and math.abs(wrapPi(heading - pc.yaw)) < 0.16
        and math.abs(probeLen - pc.len) < 1.5
        and math.abs(sy - (pc.sy or 0.0)) < 0.08 then
        return pc.left, pc.mid, pc.right, pc.widePref
    end
    -- Right vector in XZ for forward (fwdX, fwdZ): right = (fwdZ, -fwdX)
    local rx, rz = fwdZ, -fwdX
    local startOff, latOff, probeH = hullProbeSpec(d)
    local py = position.y + probeH + math.max(0.0, sy) * startOff
    local bx = position.x + fwdX * startOff
    local bz = position.z + fwdZ * startOff
    local mid = rayClearDist(bx, py, bz, fwdX, fwdZ, probeLen, sy)
    local left = rayClearDist(bx - rx * latOff, py, bz - rz * latOff, fwdX, fwdZ, probeLen, sy)
    local right = rayClearDist(bx + rx * latOff, py, bz + rz * latOff, fwdX, fwdZ, probeLen, sy)
    local effPy, effSy = py, sy
    local minRay = math.min(mid, math.min(left, right))
    if mid < probeLen * 0.90 or (sy > 0.06 and minRay < probeLen * 0.90) then
        local maxClimb = d.tracked and 0.49 or 0.40
        local probeOrigin = position
        if mid >= probeLen * 0.90 then
            -- Diagonal hillside hit on left or right bumper ray while pitched on a slope: sample along that bumper track!
            local latSign = (left < right) and -latOff or latOff
            probeOrigin = vector.create(position.x + rx * latSign, position.y, position.z + rz * latSign)
        end
        local grad, groundAtStart = probeDriveableSlope(probeOrigin, fwdX, fwdZ, startOff, startOff + minRay, maxClimb)
        if grad and (grad > sy + 0.03 or groundAtStart + probeH > py + 0.05) then
            effSy = math.min(maxClimb + 0.04, math.max(sy, grad + 0.06))
            effPy = math.max(py, groundAtStart + probeH)
            mid = rayClearDist(bx, effPy, bz, fwdX, fwdZ, probeLen, effSy)
            left = rayClearDist(bx - rx * latOff, effPy, bz - rz * latOff, fwdX, fwdZ, probeLen, effSy)
            right = rayClearDist(bx + rx * latOff, effPy, bz + rz * latOff, fwdX, fwdZ, probeLen, effSy)
        end
    end
    local widePref = 0
    if mid < probeLen * 0.90 and math.abs(left - right) < probeLen * 0.20 then
        local c, s = math.cos(0.55), math.sin(0.55)
        local ldx, ldz = fwdX * c - fwdZ * s, fwdX * s + fwdZ * c
        local rdx, rdz = fwdX * c + fwdZ * s, -fwdX * s + fwdZ * c
        local wL = rayClearDist(position.x + ldx * startOff, effPy, position.z + ldz * startOff, ldx, ldz, 10.0, effSy)
        local wR = rayClearDist(position.x + rdx * startOff, effPy, position.z + rdz * startOff, rdx, rdz, 10.0, effSy)
        widePref = wL >= wR and 1.0 or -1.0
    end
    if pc then
        pc.at, pc.x, pc.z, pc.yaw, pc.len, pc.sy = now, position.x, position.z, heading, probeLen, sy
        pc.left, pc.mid, pc.right, pc.widePref = left, mid, right, widePref
    else
        d.probeCache = { at = now, x = position.x, z = position.z, yaw = heading, len = probeLen, sy = sy,
            left = left, mid = mid, right = right, widePref = widePref }
    end
    return left, mid, right, widePref
end

-- Cached forward water obstacle probe (~4 Hz, 28 m ahead, 1.8 m above waterline) for boats & swimming amphibians.
-- Starts cleanly past the Higgins' stern-biased 11 m hull (~7 m bow) and guards against wave-pitched self-hits.
local function sampleWaterClearance(d, position, fwdX, fwdZ, heading)
    local now = Clock.now
    local wc = d.waterProbeCache
    if wc and (now - wc.at) < 0.25
        and math.abs(position.x - wc.x) + math.abs(position.z - wc.z) < 2.0
        and math.abs(wrapPi(heading - wc.yaw)) < 0.14 then
        return wc.left, wc.mid, wc.right
    end
    local startOff = (d.watercraft and not d.amphibious) and 8.5 or 5.0
    local py = math.max(position.y, Water.Surface(position) or position.y) + 1.8
    local probeLen = 28.0
    local c, s = math.cos(0.45), math.sin(0.45)
    local ldx, ldz = fwdX * c - fwdZ * s, fwdX * s + fwdZ * c
    local rdx, rdz = fwdX * c + fwdZ * s, -fwdX * s + fwdZ * c
    local mid = rayClearDist(position.x + fwdX * startOff, py, position.z + fwdZ * startOff, fwdX, fwdZ, probeLen)
    local left = rayClearDist(position.x + ldx * startOff, py, position.z + ldz * startOff, ldx, ldz, probeLen)
    local right = rayClearDist(position.x + rdx * startOff, py, position.z + rdz * startOff, rdx, rdz, probeLen)
    -- Self-hull guard: a 0 m hit while cruising at speed with clear flanks and clear water 3 m further ahead is own bow/ramp.
    if mid < 1.0 and (d.speed or 0) > 2.0 and left > 18.0 and right > 18.0 then
        local farMid = rayClearDist(position.x + fwdX * (startOff + 3.0), py, position.z + fwdZ * (startOff + 3.0), fwdX, fwdZ, probeLen)
        if farMid > 22.0 then
            mid = probeLen
        end
    end
    if wc then
        wc.at, wc.x, wc.z, wc.yaw = now, position.x, position.z, heading
        wc.left, wc.mid, wc.right = left, mid, right
    else
        d.waterProbeCache = { at = now, x = position.x, z = position.z, yaw = heading,
            left = left, mid = mid, right = right }
    end
    return left, mid, right
end

-- Cached rear clearance probe during reverse so the vehicle never grinds into a rear wall (or hits its own stern).
local function sampleRearClearance(d, position, fwdX, fwdZ, backSlopeY)
    local now = Clock.now
    local sy = backSlopeY or 0.0
    local rc = d.rearCache
    if rc and (now - rc.at) < PROBE_TTL
        and math.abs(position.x - rc.x) + math.abs(position.z - rc.z) < 0.85 then
        return rc.free
    end
    local startOff, _, probeH = hullProbeSpec(d)
    local bx = position.x - fwdX * startOff
    local bz = position.z - fwdZ * startOff
    local py = position.y + probeH + math.max(0.0, sy) * startOff
    local free = rayClearDist(bx, py, bz, -fwdX, -fwdZ, 4.5, sy)
    if free < 1.2 then
        local grad, groundAtStart = probeDriveableSlope(position, -fwdX, -fwdZ, startOff, startOff + free)
        if grad and (grad > sy + 0.03 or groundAtStart + probeH > py + 0.05) then
            local effSy = math.min(0.50, math.max(sy, grad + 0.06))
            local effPy = math.max(py, groundAtStart + probeH)
            free = rayClearDist(bx, effPy, bz, -fwdX, -fwdZ, 4.5, effSy)
        end
    end
    if rc then
        rc.at, rc.x, rc.z, rc.free = now, position.x, position.z, free
    else
        d.rearCache = { at = now, x = position.x, z = position.z, free = free }
    end
    return free
end

-- Evaluates one live vehicle or lingering wreck as a lateral steer-avoidance hull and/or forward-braking blocker.
-- Steering gap (minGap) and forward-braking gap (minBlockGap) are tracked independently so enumeration order never
-- lets a side-by-side hull mask a close vehicle directly ahead.
local function checkNearbyHull(v, fwdX, fwdZ, rx, rz, selfHalf, teamId, other, isWreck, bestBias, minGap, minBlockGap, hasBlocker)
    if other.id == v.id or not other.position or math.abs(other.position.y - v.position.y) >= 4.0 then
        return bestBias, minGap, minBlockGap, hasBlocker
    end
    local ox, oz = other.position.x - v.position.x, other.position.z - v.position.z
    local d2 = ox * ox + oz * oz
    if d2 <= 2.25 or d2 >= 400.0 then
        return bestBias, minGap, minBlockGap, hasBlocker
    end
    local ahead = ox * fwdX + oz * fwdZ
    local lat = ox * rx + oz * rz
    if ahead <= -1.0 or math.abs(lat) >= 5.2 then
        return bestBias, minGap, minBlockGap, hasBlocker
    end
    local od = math.sqrt(d2)
    local gap = math.max(0.0, od - (selfHalf + vehHalfLen(other.type)))
    if ahead <= 1.0 and gap >= 4.5 then
        return bestBias, minGap, minBlockGap, hasBlocker
    end
    local wantSteer = gap < minGap
    local wantBlock = ahead > 0.5 and gap < 13.0 and math.abs(lat) < 4.6 and gap < minBlockGap
    if not wantSteer and not wantBlock then
        return bestBias, minGap, minBlockGap, hasBlocker
    end
    local sameTeam = (not isWreck) and teamId ~= nil and other.crewTeam == teamId
    local ovx = isWreck and 0.0 or (other.velocityX or 0.0)
    local ovz = isWreck and 0.0 or (other.velocityZ or 0.0)
    local otherSpd = math.sqrt(ovx * ovx + ovz * ovz)
    local headDot = 1.0
    if not isWreck and other.forward then
        local ofl = math.sqrt(other.forward.x ^ 2 + other.forward.z ^ 2)
        if ofl > 1e-3 then
            headDot = (fwdX * other.forward.x + fwdZ * other.forward.z) / ofl
        end
    end
    local headOn = sameTeam and headDot < -0.25
    -- Head-on friendly vehicles both steer right (-turn) so they pass cleanly port-to-port.
    local sign = headOn and -1.0 or (lat >= 0 and 1.0 or -1.0)
    if wantSteer then
        minGap = gap
        if isWreck then
            bestBias = sign * math.clamp((13.0 - gap) / 6.5, 0.35, 1.20)
        else
            bestBias = sign * math.clamp((12.0 - gap) / 7.0, 0.28, 1.15)
        end
    end
    if wantBlock then
        minBlockGap = gap
        hasBlocker = true
        local selfAlong = (v.velocityX or 0.0) * fwdX + (v.velocityZ or 0.0) * fwdZ
        local otherAlong = ovx * fwdX + ovz * fwdZ
        local closingSpd = math.max(0.0, selfAlong - otherAlong)
        local safeGap = DRIVE_OPT.CONVOY_SAFE_GAP + closingSpd * DRIVE_OPT.CONVOY_TTC_GAIN
        local otherBacking = sameTeam and headDot > 0.25 and otherAlong < -0.3
        local stationary = isWreck or otherSpd < 0.8
        local yieldBack = sameTeam and (
            (headOn and gap < 5.0 and (v.id or 0) > (other.id or 0))
            or (gap < DRIVE_OPT.CONVOY_BACK_GAP and (stationary or otherBacking))
        )
        blockerBuf.id = other.id
        blockerBuf.gap = gap
        blockerBuf.safeGap = safeGap
        blockerBuf.closingSpd = closingSpd
        blockerBuf.friendly = sameTeam
        blockerBuf.stationary = stationary
        blockerBuf.headOn = headOn
        blockerBuf.otherBacking = otherBacking
        blockerBuf.yieldBack = yieldBack
        blockerBuf.turnAway = sign
    end
    return bestBias, minGap, minBlockGap, hasBlocker
end

-- Bumper-gap-aware vehicle & wreck repulsion, friendly convoy spacing, and head-on right-hand deadlock resolver.
-- Returns (steerBias, minBumperGap, blockerInfoOrNil).
local function nearbyVehicleAvoidance(v, fwdX, fwdZ, teamId)
    local rx, rz = fwdZ, -fwdX -- right vector (+lat = other hull on our right; +turn steers left, -turn steers right)
    local selfHalf = vehHalfLen(v.type)
    local bestBias, minGap, minBlockGap, hasBlocker = 0.0, 18.0, 13.0, false
    for _, other in ipairs(Vehicles.List()) do
        bestBias, minGap, minBlockGap, hasBlocker = checkNearbyHull(v, fwdX, fwdZ, rx, rz, selfHalf, teamId, other, false, bestBias, minGap, minBlockGap, hasBlocker)
    end
    if Vehicles.Wrecks then
        for _, wreck in ipairs(Vehicles.Wrecks()) do
            bestBias, minGap, minBlockGap, hasBlocker = checkNearbyHull(v, fwdX, fwdZ, rx, rz, selfHalf, teamId, wreck, true, bestBias, minGap, minBlockGap, hasBlocker)
        end
    end
    return bestBias, minGap, hasBlocker and blockerBuf or nil
end

local function boatFull(vehicle)
    for s = 0, vehicle.entryCount - 1 do
        if not vehicle:GetPlayerInEntry(s) then
            return false
        end
    end
    return true
end

local function ridersComing(vehicleId, vehicle)
    for s = 1, vehicle.entryCount - 1 do
        if not vehicle:GetPlayerInEntry(s) then
            local r = reservations[seatKey(vehicleId, s)]
            if r and r.untilTime > Clock.now and r.bot and r.bot.drive and r.bot.drive.vehicleId == vehicleId then
                return true
            end
        end
    end
    return false
end

local function hitIsVehicle(hitPos, selfId, vehList)
    for _, other in ipairs(vehList or Vehicles.List()) do
        if other.id ~= selfId and other.position then
            local ox, oz = other.position.x - hitPos.x, other.position.z - hitPos.z
            if ox * ox + oz * oz < 30.25 and math.abs(other.position.y - hitPos.y) < 3.5 then
                return true
            end
        end
    end
    return false
end

-- Clear stale heading / intent history on early-return stops so resuming driving does not spike smoothYawRate.
local function clearTurnHistory(d)
    d.lastHeading, d.lastIntent, d.smoothYawRate, d.sailTurn = nil, nil, 0.0, 0.0
    d.yawHeading, d.yawAt = nil, nil
    d.lastThrottle, d.slopeStallTimer = nil, 0.0
end

-- Watercraft sailing state machine: landing selection/revalidation, ship departure/deck drop, and landing unload.
-- Returns (sailing, earlyReturn).
local function updateSailing(bot, d, v, position, fwdX, fwdZ, deltaTime)
    local floating = afloat(position)
    if not d.sailed and not floating and d.amphibious and not d.forceSail then
        d.ashore = true -- (a boat always sails: it can start well above the water inside its ship)
    end
    local sailing = not d.ashore
    if not sailing then
        return false, false
    end
    cancelRoute(d)
    d.path = nil
    if not d.sailed and not d.forceSail then
        local prevVoyage = voyageStarts[d.vehicleId]
        if prevVoyage and prevVoyage.from and flat(position, prevVoyage.from) >= 25.0 then
            d.sailed, d.sailStart, d.sailFrom, d.surfReswim = true, prevVoyage.at, prevVoyage.from, false
            d.exitAstern, d.exitDrop, d.exitPoint = false, false, nil
        end
    end
    local sailGoal = d.goal
    local shipRef = d.sailFrom or position
    local goalSurf = Water.Surface(sailGoal)
    local goalOverDeepWater = goalSurf ~= nil and Water.Depth(sailGoal.x, goalSurf, sailGoal.z) >= 1.4
    if (not d.surfReswim and flat(shipRef, sailGoal) < SWIM_SHIP_RANGE) or goalOverDeepWater then
        sailGoal = nearestCapturablePoint(position) or sailGoal
    end
    local teamId = bot.player and bot.player.teamId or nil
    local landingGoalMoved = d.landingGoal ~= nil and flat(d.landingGoal, sailGoal) > 30
    if landingGoalMoved then
        d.highLanding, d.highLandingGoal, d.closeTooHighSince = nil, nil, nil
    end
    local retryLanding = d.landingValid == false and Clock.now >= (d.landingRetryAt or 0)
    if (not d.landing and d.landingValid ~= false) or landingGoalMoved or retryLanding then
        local hadLanding = d.landing ~= nil
        local goalSpan = flat(position, sailGoal)
        local awayFromShipStart = d.sailed and d.sailFrom ~= nil and flat(position, d.sailFrom) > SWIM_SHIP_RANGE
        local minLanding = (d.surfReswim or awayFromShipStart) and 0
            or (goalSpan > SWIM_SHIP_RANGE and SWIM_SHIP_RANGE or (goalSpan * 0.5))
        local avoidFrom = (not d.surfReswim) and d.sailFrom or nil
        local spreadTeam = (not d.surfReswim) and teamId or nil
        local pad = d.amphibious and DRIVE_OPT.AMPHIB_INLAND_PAD or DRIVE_OPT.BOAT_INLAND_PAD
        local inWaterNow = d.surfReswim == true
        if not inWaterNow and awayFromShipStart then
            if floating then
                inWaterNow = true
            else
                local curSurf = Water.Surface(position)
                inWaterNow = curSurf ~= nil and Water.Depth(position.x, curSurf, position.z) >= 1.4
            end
        end
        local nextLanding, landingConfirmed = landingPoint(position, sailGoal, minLanding, nil, avoidFrom, pad, inWaterNow, spreadTeam, d.vehicleId)
        if nextLanding and landingConfirmed then
            d.landing, d.landingGoal, d.landingValid, d.landingRetryAt = nextLanding, sailGoal, true, nil
            d.highLanding, d.highLandingGoal, d.closeTooHighSince = nil, nil, nil
            Stats.Add("boatCourses")
            Log.Limited("boat course", string.format("%s's %s at [%.1f, %.1f, %.1f] (water %s): landing at [%.1f, %.1f, %.1f], %.0f m away, for a goal %.0f m away",
                bot.name, d.typeName, position.x, position.y, position.z, tostring(Water.Surface(position)), d.landing.x,
                d.landing.y, d.landing.z, flat(position, d.landing), flat(position, sailGoal)))
        else
            local prevOOB = d.landing ~= nil and outsideCombatArea(d.landing, teamId)
            local goalOOB = outsideCombatArea(sailGoal, teamId)
            local keepPrev = d.landingValid and d.landing and not prevOOB
            if not keepPrev then
                if nextLanding then
                    d.landing = nextLanding
                elseif not goalOOB then
                    d.landing = sailGoal
                else
                    d.landing = nil
                end
            end
            d.landingGoal, d.landingValid = sailGoal, false
            d.landingRetryAt = Clock.now + DRIVE_OPT.LANDING_RETRY_COOLDOWN
            if nextLanding and not hadLanding then
                Stats.Add("boatCourses")
            end
        end
    end
    -- If an alternate shore was not found after a close high-shore timeout, revalidate the saved original shore
    -- once water rises back within BOAT_MAX_SHORE_RISE (clearing it on goal change, OOB, or disconnect).
    if d.landingValid == false and d.highLanding then
        if not d.highLandingGoal or flat(d.highLandingGoal, sailGoal) > 30 then
            d.highLanding, d.highLandingGoal = nil, nil
        else
            local hlSurf = Water.Surface(d.highLanding) or Water.Surface(position)
            if (not hlSurf) or d.highLanding.y <= hlSurf + DRIVE_OPT.BOAT_MAX_SHORE_RISE then
                if validLanding(d.highLanding, sailGoal, teamId) then
                    d.landing, d.landingGoal, d.landingValid, d.landingRetryAt = d.highLanding, sailGoal, true, nil
                    d.highLanding, d.highLandingGoal, d.closeTooHighSince = nil, nil, nil
                else
                    d.highLanding, d.highLandingGoal = nil, nil
                end
            end
        end
    end
    if d.edgeRetryAt then
        if Clock.now < d.edgeRetryAt then
            d.edgeWaitTotal = (d.edgeWaitTotal or 0.0) + deltaTime
            bot.move.forward, bot.move.turn = 0.0, 0.0
            d.stuckTimer, d.progressTimer, d.progressMark = 0.0, 0.0, position
            clearTurnHistory(d)
            return true, true
        end
        d.edgeRetryAt = nil
        d.sailed = false
    end
    if not d.sailed then
        local waitTarget = ridersComing(d.vehicleId, d.vehicle) and 11.0 or BOARD_WAIT
        if d.inTime < waitTarget and not boatFull(d.vehicle) then
            bot.move.forward, bot.move.turn = 0.0, 0.0
            d.stuckTimer, d.progressTimer, d.progressMark = 0.0, 0.0, position
            clearTurnHistory(d)
            return true, true
        end
        d.sailed, d.sailStart, d.sailFrom, d.surfReswim = true, Clock.now, position, false
            -- Out of the ship first: 35 m straight along the way it lies (turning at once spins it against the hull),
            -- astern when the way ahead is blocked and astern is free.
            -- (Start 8.5 m ahead / 6 m astern on a Higgins: its stern-biased 11 m hull extends ~7 m forward of origin.)
            local function free(sign)
                local off = (d.watercraft and not d.amphibious) and (sign > 0 and 8.5 or 6.0) or 5.0
                local from = vector.create(position.x + fwdX * off * sign, position.y + 1.8, position.z + fwdZ * off * sign)
                local hit = RaycastManager:Raycast(from, vector.create(from.x + fwdX * 30 * sign, from.y, from.z + fwdZ * 30 * sign),
                    PROBE_FLAGS, 0.98)
                return hit and flat(from, hit.position) or 30.0
            end
            local ahead, astern = free(1), free(-1)
            d.exitAstern = astern > ahead + 3 and not d.deckPath
            local sign = d.exitAstern and -1 or 1
            d.exitPoint = vector.create(position.x + fwdX * 35 * sign, position.y, position.z + fwdZ * 35 * sign)
            -- A deck amphibian (forceSail) drives off the deck's ramp/edge into the water.
            -- Probe hull-forward bearings first (LST bow ramps align with parked LVTs), then landing-relative bearings,
            -- tracing segments along the actual deck/ramp slope from ellipse-fitted hull clearance so side bulwarks
            -- (4.5 m abeam) are not skipped and sloping bow ramps pass cleanly beneath overhead bow gantries.
            local edge = nil
            if d.forceSail then
                local surface = Water.Surface(position) or (position.y - 5)
                local aimRef = d.landing or sailGoal
                local base = math.atan2(aimRef.x - position.x, aimRef.z - position.z)
                local hullA = math.atan2(fwdX, fwdZ)
                local candidates = {}
                local function addAngle(a)
                    for _, existing in ipairs(candidates) do
                        if math.abs(wrapPi(a - existing)) < 0.12 then
                            return
                        end
                    end
                    table.insert(candidates, a)
                end
                for _, deg in ipairs(DECK_HULL_ANGLES) do
                    addAngle(hullA + math.rad(deg))
                end
                for _, deg in ipairs(DECK_AIM_ANGLES) do
                    addAngle(base + math.rad(deg))
                end
                local why = {}
                local vehicleBlocked = false
                local vehList = Vehicles.List()
                for _, angle in ipairs(candidates) do
                    local dx, dz = math.sin(angle), math.cos(angle)
                    local along = math.abs(dx * fwdX + dz * fwdZ)
                    local side = math.abs(dx * (-fwdZ) + dz * fwdX)
                    -- True hull clearance ellipse: ~4.5 m bow/stern, ~3.57 m diagonal, ~2.2 m abeam.
                    local startOff = math.sqrt((4.0 * along) ^ 2 + (1.7 * side) ^ 2) + 0.5
                    local prevReach, curY = startOff, position.y
                    local reason = "deck to 52 m"
                    -- Check for another vehicle queued directly ahead along this bearing (even inside startOff).
                    local queuedVeh = false
                    for _, other in ipairs(vehList) do
                        if other.id ~= d.vehicleId and other.position and math.abs(other.position.y - position.y) < 3.0 then
                            local ox, oz = other.position.x - position.x, other.position.z - position.z
                            local alongO = ox * dx + oz * dz
                            local latO = math.abs(ox * (-dz) + oz * dx)
                            if alongO > 2.5 and alongO < 12.0 and latO < 2.6 then
                                queuedVeh = true
                                vehicleBlocked = true
                                reason = string.format("vehicle at %.0f m", alongO)
                                break
                            end
                        end
                    end
                    for _, reach in ipairs(DECK_PROBE_REACHES) do
                        if queuedVeh then
                            break
                        end
                        if reach > startOff + 0.8 then
                            local px, pz = position.x + dx * prevReach, position.z + dz * prevReach
                            local x, z = position.x + dx * reach, position.z + dz * reach
                            -- Start downward deck probe at curY + 1.35 m (below ~2.2 m LST overhead bow gantries,
                            -- while still catching any real > 0.65 m wall/step ahead).
                            local deck = RaycastManager:Raycast(vector.create(x, curY + 1.35, z),
                                vector.create(x, surface - 1.5, z), PROBE_FLAGS, 0.98)
                            local offDeck = not deck or deck.position.y < surface + 0.5
                            if deck and not offDeck and deck.position.y - curY > 0.65 then
                                if hitIsVehicle(deck.position, d.vehicleId, vehList) then
                                    vehicleBlocked = true
                                    reason = string.format("vehicle at %.0f m", reach)
                                else
                                    reason = string.format("step at %.0f m", reach)
                                end
                                break
                            end
                            local segEndY = offDeck and curY or deck.position.y
                            local lowFrom = vector.create(px, curY + 0.55, pz)
                            local lowTo = vector.create(x, segEndY + 0.55, z)
                            local highFrom = vector.create(px, curY + 1.25, pz)
                            local highTo = vector.create(x, segEndY + 1.25, z)
                            local wall = nil
                            if RaycastManager.RaycastHits then
                                local lowHit, highHit = RaycastManager:RaycastHits(PROBE_FLAGS,
                                    lowFrom, lowTo, highFrom, highTo, 0.98)
                                if lowHit then
                                    wall = RaycastManager:Raycast(lowFrom, lowTo, PROBE_FLAGS, 0.98)
                                end
                                if not wall and (highHit or highHit == nil) then
                                    wall = RaycastManager:Raycast(highFrom, highTo, PROBE_FLAGS, 0.98)
                                end
                            else
                                wall = RaycastManager:Raycast(lowFrom, lowTo, PROBE_FLAGS, 0.98)
                                    or RaycastManager:Raycast(highFrom, highTo, PROBE_FLAGS, 0.98)
                            end
                            if wall then
                                local dist = prevReach + flat(lowFrom, wall.position)
                                if hitIsVehicle(wall.position, d.vehicleId, vehList) then
                                    vehicleBlocked = true
                                    reason = string.format("vehicle at %.0f m", dist)
                                else
                                    reason = string.format("wall at %.0f m", dist)
                                end
                                break
                            end
                            if offDeck then
                                edge = { dx = dx, dz = dz, reach = reach,
                                    off = math.deg(wrapPi(angle - base)),
                                    hullOff = math.deg(wrapPi(angle - hullA)) }
                                break
                            end
                            prevReach, curY = reach, deck.position.y
                        end
                    end
                    if edge then
                        break
                    end
                    if #why < 8 then
                        table.insert(why, string.format("%+.0f: %s", math.deg(wrapPi(angle - hullA)), reason))
                    end
                end
                if not edge and vehicleBlocked and (d.edgeWaitTotal or 0.0) < 18.0 then
                    -- Another amphibian is queued in front of us on the ramp: wait briefly and re-probe once it launches.
                    d.edgeRetryAt = Clock.now + 2.5
                    d.stuckTimer, d.progressTimer, d.progressMark = 0.0, 0.0, position
                    bot.move.forward, bot.move.turn = 0.0, 0.0
                    Log.Limited("deck edge wait", string.format("%s's %s waiting on deck for vehicle ahead to clear ramp (%s)",
                        bot.name, d.typeName, table.concat(why, ", ")))
                    clearTurnHistory(d)
                    return true, true
                end
                if not edge then
                    -- (Walled in: left after 5 s, not 35.)
                    d.noEdge = true
                    -- (Only logged, not learned: a vehicle on land near water can read as walled by mistake.)
                    Log.Limited("deck edge", string.format("%s's %s at [%.1f, %.1f, %.1f]: no deck edge found (%s)", bot.name, d.typeName,
                        position.x, position.y, position.z, table.concat(why, ", ")))
                    if not Driving.Walled(position) then
                        -- Not a known walled deck: back to its route on land, not left. Keep d.sailed = false so
                        -- canReswim / ship-deck trap exemption stay intact while canDeckSail gates retries via
                        -- DECK_FAIL_COOLDOWN (vehicle-blocked ramp) or DECK_FAIL_MOVE_DIST (static inland spot).
                        Log.Info(string.format("walled deck spot? check it, then add to Driving's walled list: vector.create(%.1f, 0, %.1f) (%s) - driving its route instead",
                            position.x, position.z, d.typeName))
                        d.sailed = false
                        if vehicleBlocked then
                            d.deckFailedAt, d.deckFailedPos, d.edgeWaitTotal = Clock.now, nil, 0.0
                            d.deckFailStreak = math.min((d.deckFailStreak or 0) + 1, DECK_FAIL_MAX_STREAK)
                        else
                            d.deckFailedAt, d.deckFailedPos, d.deckFailStreak = nil, position, 0
                        end
                        d.forceSail, d.ashore, d.surfReswim, d.noEdge, d.deckPath, d.exitPoint = false, true, false, false, nil, nil
                        d.exitAstern, d.exitDrop = false, false
                        clearLandingState(d)
                        clearTurnHistory(d)
                        return false, true
                    end
                end
                if edge then
                    d.exitAstern, d.deckPath, d.exitDrop, d.deckFailStreak = false, nil, true, 0
                    d.exitPoint = vector.create(position.x + edge.dx * (edge.reach + 20), position.y, position.z + edge.dz * (edge.reach + 20))
                    Stats.Add("amphibianDeckDrops")
                end
            end
            voyageStarts[d.vehicleId] = { from = position, at = Clock.now }
            Stats.Add(d.exitAstern and "boatExitsAstern" or "boatExitsAhead")
            Log.Limited("boat exit", string.format("%s's %s leaving its ship %s (free %.0f m ahead, %.0f m astern), then %.0f m to the landing",
                bot.name, d.typeName, edge and string.format("off the deck's edge %.0f m away, %.0f deg off the landing (hull %+.0f deg)", edge.reach, edge.off, edge.hullOff or 0)
                or d.exitAstern and "astern" or "ahead", ahead, astern, d.landing and flat(position, d.landing) or 0))
            Stats.Add("boatDepartures")
    end
    -- (An edge drop runs until it floats - its edge can be 50 m off; avoid clearing exitPoint into a ship
    -- bulkhead at 30 s while the hull is still >2 m above water on the upper/well deck.)
    local dropSurf = d.exitDrop and Water.Surface(position) or nil
    local dropTimedOut = Clock.now - d.sailStart > 30 and (not dropSurf or position.y <= dropSurf + 2.0)
    if d.exitPoint and (d.exitDrop and (afloat(position) or dropTimedOut)
        or not d.exitDrop and (flat(position, d.sailFrom) > 28 or Clock.now - d.sailStart > 12)) then
        local wasDrop = d.exitDrop
        d.exitDrop = false
        d.exitPoint, d.exitAstern = nil, false
        d.progressTimer, d.progressMark, d.stuckTimer = 0.0, position, 0.0
        -- After leaving a ship bay (either astern or ahead parallel to a 150 m carrier/LST hull), check if
        -- the mothership lies between us and the beach; if so, swing ~44 m abeam (inside bounds) before turning shoreward.
        if not wasDrop and d.sailFrom and d.landing and flat(position, d.landing) > 65.0 then
            local bx, bz = d.landing.x - position.x, d.landing.z - position.z
            local bl = math.sqrt(bx * bx + bz * bz)
            if bl > 1.0 then
                bx, bz = bx / bl, bz / bl
                local surfY = math.max(position.y, Water.Surface(position) or position.y) + 1.8
                local startOff = (d.watercraft and not d.amphibious) and 8.5 or 5.0
                -- Check if straight line toward beach is blocked by a ship hull within 55 m.
                if rayClearDist(position.x + bx * startOff, surfY, position.z + bz * startOff, bx, bz, 55.0) < 52.0 then
                    local lx, lz = -bz, bx -- left beam perpendicular
                    local rx, rz = bz, -bx -- right beam perpendicular
                    local freeL = rayClearDist(position.x + lx * startOff, surfY, position.z + lz * startOff, lx, lz, 48.0)
                    local freeR = rayClearDist(position.x + rx * startOff, surfY, position.z + rz * startOff, rx, rz, 48.0)
                    local sx, sz = (freeL >= freeR) and lx or rx, (freeL >= freeR) and lz or rz
                    local cand = vector.create(position.x + sx * 44.0 + bx * 22.0, position.y, position.z + sz * 44.0 + bz * 22.0)
                    if Bounds.IsOutside(cand, bot.player.teamId) then
                        local alt = vector.create(position.x - sx * 44.0 + bx * 22.0, position.y, position.z - sz * 44.0 + bz * 22.0)
                        cand = not Bounds.IsOutside(alt, bot.player.teamId) and alt or nil
                    end
                    if cand then
                        d.shipClearPoint = cand
                        d.shipClearUntil = Clock.now + 14.0
                    end
                end
            end
        end
    end
    if d.shipClearPoint and (flat(position, d.shipClearPoint) < 16.0 or Clock.now > (d.shipClearUntil or 0)) then
        d.shipClearPoint = nil
    end
    if d.exitAstern then
        -- Straight astern out of the ship (no back-off counting meanwhile).
        bot.move.forward, bot.move.turn = -1.0, 0.0
        d.stuckTimer, d.progressTimer, d.progressMark, d.reverseCount = 0.0, 0.0, position, 0
        applySteering(bot, d, v, deltaTime)
        clearTurnHistory(d)
        return true, true
    end
    if d.forceSail and d.sailStart and Clock.now - d.sailStart > (d.noEdge and 5 or 35) and not afloat(position)
        and flat(position, d.sailFrom) < 40 then
        -- Ban genuinely deck-bound amphibians (crew/riders out, never taken again this level, without setting boatLandedAt)
        -- so bots do not cycle endlessly on a blocked ramp or get stranded on the ship for LANDED_KEEP s.
        deckBound[d.vehicleId] = Clock.now
        bot.avoidVehicleId = d.vehicleId
        Stats.Add("amphibiansDeckBound")
        Log.Limited("boat deck bound", string.format("%s's %s still on its deck at [%.1f, %.1f, %.1f] after %.0f s - left there, not taken again",
            bot.name, d.typeName, position.x, position.y, position.z, Clock.now - d.sailStart))
        release(bot, nil)
        return true, true
    end
    d.sailTrace = (d.sailTrace or 0) - deltaTime
    if d.sailTrace <= 0 then
        d.sailTrace = 3.0
        local surface = Water.Surface(position)
        Log.Limited("boat trace", string.format("%s's %s sailing at [%.1f, %.1f, %.1f] (%s the water), %.1f m/s, %.0f m to the landing, %.0f s out, %d failed back-off(s); hull %.0f deg, course %.0f deg, off by %.0f deg, leaving the ship %d",
            bot.name, d.typeName, position.x, position.y, position.z,
            surface and string.format("%+.1f m on", position.y - surface) or "no", d.speed or 0, d.landing and flat(position, d.landing) or 0,
            Clock.now - d.sailStart, d.reverseCount, math.deg(math.atan2(v.forward.x, v.forward.z)),
            math.deg(math.atan2(v.velocityX, v.velocityZ)), math.deg(d.sailError or 0), d.exitPoint and 1 or 0))
    end
    local toLanding = d.landing and flat(position, d.landing) or math.huge
    local awayFromShip
    if d.surfReswim == true then
        awayFromShip = (d.sailFrom ~= nil and flat(position, d.sailFrom) >= SURF_RESWIM_MIN_DIST)
            or (d.sailStart ~= nil and Clock.now - d.sailStart >= SURF_RESWIM_MIN_TIME)
    else
        awayFromShip = d.sailFrom ~= nil
            and flat(position, d.sailFrom) > math.min(SWIM_SHIP_RANGE, math.max(25.0, flat(d.sailFrom, d.landing or d.sailFrom) * 0.6))
    end
    local waterSurf = Water.Surface(position)
    local waterDepth = waterSurf and Water.Depth(position.x, waterSurf, position.z) or 0.0
    local landed, ashore, boatAtPoint
    if d.amphibious then
        local onDryLand = ((not waterSurf or waterDepth < 0.7) and (Water.OnLand(position) and true or false)
            or nearDryMesh(position, waterSurf, DRIVE_OPT.BOAT_HULL_SNAP_MAX, teamId)) and true or false
        local shallowOrLand = (not waterSurf) or waterDepth < 1.2
        local landingUsable = d.landing ~= nil and d.landingValid ~= false and not outsideCombatArea(d.landing, teamId)
        ashore = d.sailed and not floating and awayFromShip and shallowOrLand and (not waterSurf or position.y >= waterSurf - 0.5)
        local dryOnMesh = isDryOnMesh(position, waterSurf, waterDepth, onDryLand)
        local aground = d.reverseCount >= 1 and (dryOnMesh or (landingUsable and toLanding < 45 and (not waterSurf or waterDepth < 2.2)))
        landed = d.sailed and awayFromShip and (ashore or (dryOnMesh and toLanding < LANDED) or (aground and (dryOnMesh or waterDepth < 0.7)))
    else
        landed, ashore, boatAtPoint = boatCanUnload(position, fwdX, fwdZ, d.landing, toLanding, waterSurf, waterDepth, d, awayFromShip, floating, teamId)
    end
    if landed and not d.amphibious then
        local aboard = 0
        for seat = 0, d.vehicle.entryCount - 1 do
            if d.vehicle:GetPlayerInEntry(seat) then
                aboard += 1
            end
        end
        unloads[d.vehicleId] = Clock.now
        voyageStarts[d.vehicleId] = nil
        abandoned[d.vehicleId] = { at = Clock.now, position = position }
        bot.avoidVehicleId, bot.boatLandedAt = d.vehicleId, Clock.now
        Stats.Add("boatLandings")
        Stats.Add("boatLandedSoldiers", aboard)
        Log.Limited("boat landed", string.format("%s's %s landed at [%.1f, %.1f, %.1f] (%s), %.0f m from its landing point, %.0f s after leaving - %d aboard get out",
            bot.name, d.typeName, position.x, position.y, position.z, ashore and "out of the water" or boatAtPoint and "at the point"
            or "aground", toLanding, Clock.now - (d.sailStart or Clock.now), aboard))
        release(bot, nil)
        return true, true
    end
    if landed then
        voyageStarts[d.vehicleId] = nil
        d.ashore, d.ashoreAt, d.forceSail, d.surfReswim, d.repathTimer, d.reverseCount, d.stuckTimer = true, Clock.now, false, false, 0.0, 0, 0.0
        d.waterProgGrace = false
        d.shipClearPoint = nil
        clearLandingState(d)
        clearTurnHistory(d)
        sailing = false
        Stats.Add("amphibiousAshore")
        Log.Limited("boat landed", string.format("%s's %s ashore at [%.1f, %.1f, %.1f] after %.0f s afloat (%s) - on along the navmesh",
            bot.name, d.typeName, position.x, position.y, position.z, Clock.now - (d.sailStart or Clock.now),
            ashore and "out of the water" or toLanding < LANDED and "at the point" or "aground"))
    end
    return sailing, false
end

local function isOnShipDeckArea(d, position)
    if not (d.amphibious and not d.sailed and d.ashoreAt == nil and not d.forceSail) then
        return false, nil
    end
    if d.deckFailedPos ~= nil then
        local dx = position.x - d.deckFailedPos.x
        local dz = position.z - d.deckFailedPos.z
        if (dx * dx + dz * dz) < DECK_FAIL_MOVE_DIST * DECK_FAIL_MOVE_DIST then
            return false, nil
        end
        d.deckFailedPos = nil
    end
    if not d.startPosition or flat(position, d.startPosition) >= DRIVE_OPT.SHIP_DECK_START_RANGE then
        return false, nil
    end
    local deckSurf = Water.Surface(position)
    if deckSurf == nil or position.y - deckSurf >= DRIVE_OPT.SHIP_DECK_MAX_HEIGHT then
        return false, nil
    end
    return true, deckSurf
end

local function isShipDeckBlockedArea(d, position, blockPos)
    if Driving.Walled(position, DRIVE_OPT.SHIP_DECK_WALLED_RANGE)
        or (blockPos and Driving.Walled(blockPos, DRIVE_OPT.SHIP_DECK_WALLED_RANGE)) then
        return true
    end
    return isOnShipDeckArea(d, position)
end

-- The driver: a vehicle-layer path to the goal, followed with the learned steering axis and throttle, plus stuck handling.
local function drive(bot, deltaTime, alive)
    local d = bot.drive
    local v = Vehicles.Find(d.vehicleId)
    d.inTime += deltaTime
    -- An armoured vehicle's main gun (Combat/TankGun): with a target the tank stands and fights (not counted as stuck).
    if v and v.armour and d.vehicle and d.vehicle.isValid and bot.player.inVehicle then
        local onLandArmour = not (d.watercraft and not d.ashore)
        local outsideBounds = bot.bounds and bot.bounds.outside
        local holdFire = onLandArmour and not outsideBounds and VehicleRepair.WantsHoldFire(v.id,
            bot.tankGun and bot.tankGun.lastHullTurnNeeded, bot.tankGun and bot.tankGun.lastCloseThreat)
        local gunStart = Perf.Start()
        local stop, turn, target = TankGun.Update(bot, v, alive, deltaTime, false, false, holdFire)
        Perf.Stop("tankGun", gunStart) -- (TEST PERF: inside "driving")
        -- Outside the combat area the gun fires on the move: stopping there to fight gets the crew killed as deserters.
        if outsideBounds then
            stop, target = false, nil
        end
        if bot.tankGun.bailOut then
            -- A fixed gun that couldn't be laid for 10 s: out, to fight on foot.
            bot.avoidVehicleId, bot.wantsVehicle = d.vehicleId, false
            release(bot, "its fixed gun couldn't be laid on a target for 10 s - fighting on foot")
            return
        end
        -- A fight is progress (the stuck timer and the failed reverses start over) - until the gun has had no shot at
        -- its target for DRIVE_ON_AFTER s (blocked sightline, elevation, or teammates in line); then the tank drives on.
        d.fighting = target ~= nil and bot.tankGun.fightBlocked <= DRIVE_ON_AFTER
        if d.fighting then
            d.stuckTimer, d.reverseCount = 0.0, 0
            d.progressTimer, d.progressMark = 0.0, v.position -- (no back-off either)
        end
        -- Vehicle self-repair & defensive smoke/quick-repair (land armour only, never while swimming offshore).
        -- Defer or abort self-repair when a fixed gun needs hull rotation or an enemy is close / armoured.
        local hullTurnNeeded = stop == true and math.abs(turn or 0.0) > DRIVE_OPT.HULL_TURN_BUSY_THRESHOLD
        if bot.tankGun then
            bot.tankGun.lastHullTurnNeeded = hullTurnNeeded
        end
        local closeThreat = target ~= nil and (target.vehicle or (target.d or math.huge) <= DRIVE_OPT.REPAIR_CLOSE_THREAT_RANGE)
        if bot.tankGun then
            bot.tankGun.lastCloseThreat = closeThreat
        end
        if onLandArmour and VehicleRepair.UpdateGround(bot, v, d, deltaTime, hullTurnNeeded, outsideBounds, closeThreat) then
            if bot.action.selfRepair then
                d.calPhase = 0
                bot.move.forward = 0.0
                bot.move.turn = 0.0
                bot.move.strafe = 0.0
            elseif VehicleRepair.IsRepairing(v.id) then
                -- Pre-repair braking: preserve VehicleRepair's counter-throttle forward input while keeping steering zeroed.
                d.calPhase = 0
                bot.move.turn = 0.0
                bot.move.strafe = 0.0
            else
                applySteering(bot, d, v, deltaTime)
            end
            clearTurnHistory(d)
            return
        end
        -- Stopped for a near target; the hull turns to it only when the gun can't reach it in elevation.
        -- (Not while reversing out of a wedge.)
        if stop and d.reverseTimer <= 0 then
            bot.move.forward, bot.move.turn = 0, turn
            applySteering(bot, d, v, deltaTime, true)
            clearTurnHistory(d)
            return
        end
    else
        d.fighting = false
        if bot.tankGun then
            bot.tankGun.lastHullTurnNeeded, bot.tankGun.lastCloseThreat = false, false
        end
    end
    -- (A deployed vehicle shows in Vehicles' list on its next refresh - Vehicles.Track - so a moment without it is fine.)
    if not d.vehicle or not d.vehicle.isValid or (not v and d.inTime > 2) or (not bot.player.inVehicle and d.inTime > 1.5) then
        release(bot, "out of the vehicle")
        return
    end
    if not v then
        clearTurnHistory(d)
        return
    end
    local bounds = bot.bounds
    local outsideBounds = bounds ~= nil and bounds.outside == true
    local outsideReturn = outsideBounds and bounds.lastInside ~= nil
    -- A crew holding still after getting stuck (20 s as a gun position, then it drives again).
    -- Never hold motionless outside bounds: fall through to drive back inside before the 5 s OOB eject.
    if d.holdTimer > 0 then
        d.holdTimer -= deltaTime
        if d.holdTimer <= 0 then
            d.repathTimer = 0.0
        end
        if not outsideBounds then
            clearTurnHistory(d)
            return
        end
    end
    if not d.goal then
        if not outsideReturn then
            clearTurnHistory(d)
            return
        end
        d.goal = bounds.returnTo or bounds.lastInside
    end
    local position = v.position
    -- Within 8 m of the goal the vehicle stands and everyone stays in: vehicles fight, so nobody gets out on arrival.
    -- (Never park a watercraft still on its ship or at sea, or a vehicle outside the combat area.)
    if not outsideBounds and not (d.watercraft and not d.ashore) and flat(position, d.goal) < ARRIVE then
        if not d.arrived then
            d.arrived = true
            Stats.Add("driveArrived")
            Log.Limited("drive arrived", string.format("%s's %s at its goal (%.0f m) - holding there", bot.name, d.typeName,
                flat(position, d.goal)))
        end
        d.stuckTimer, d.progressTimer, d.reverseCount = 0.0, 0.0, 0
        clearTurnHistory(d)
        return
    end
    d.arrived = false
    -- Use live 30 Hz entity forward while sailing so boats do not steer on 0.25 s stale Vehicles.Find snapshots.
    local liveTf = (d.watercraft and not d.ashore and d.vehicle and d.vehicle.isValid) and d.vehicle.transform or nil
    local liveForward = liveTf ~= nil and liveTf.forward ~= nil
    local forward = liveForward and liveTf.forward or v.forward
    local fwdLength = math.sqrt(forward.x ^ 2 + forward.z ^ 2)
    local fwdX, fwdZ = forward.x / math.max(fwdLength, 1e-3), forward.z / math.max(fwdLength, 1e-3)
    -- Ground speed (smoothed).
    if d.lastPosition and deltaTime > 1e-4 then
        local step = flat(position, d.lastPosition)
        if step < 20 then
            d.speed = (d.speed or 0) + (step / deltaTime - (d.speed or 0)) * 0.2
        end
    end
    d.lastPosition = position
    -- Afloat, a watercraft has no navmesh route: after BOARD_WAIT s for riders, straight for its landing point. Landed
    -- (near the point, out of the water, or aground): a boat is left with everyone out, an amphibian drives on.
    local sailing = false
    if d.watercraft and not d.ashore then
        local sailDone
        sailing, sailDone = updateSailing(bot, d, v, position, fwdX, fwdZ, deltaTime)
        if sailDone then
            return
        end
    end
    -- Macro multi-vehicle lane spreading: when another lower-ID friendly vehicle is already advancing or fighting
    -- along the same narrow corridor to the same objective, route trailing vehicles through a +/-26 m lateral flank
    -- staging point so 3-4 vehicles fan out into a pincer instead of piling nose-to-tail into one choke.
    if not sailing then
        local claim = laneClaims[d.vehicleId]
        if not claim then
            claim = {}
            laneClaims[d.vehicleId] = claim
        end
        claim.team = bot.player.teamId
        claim.pos = position
        claim.goal = d.goal
        claim.fighting = d.fighting
        claim.at = Clock.now
        if d.laneFlank and (outsideReturn or Clock.now >= (d.laneFlankUntil or 0) or flat(position, d.laneFlank) < 18.0
            or (d.laneFlankGoal and flat(d.goal, d.laneFlankGoal) > 25.0)) then
            d.laneFlank, d.laneFlankGoal, d.laneFlankUntil = nil, nil, nil
            d.repathTimer = 0.0
        end
    else
        d.laneFlank = nil
        d.holdingClosest = false
    end
    -- The route: re-planned every 8 s or when the goal moved 15 m+; a vehicle-sized search first, a soldier-sized one
    -- once after a vehicle-sized one found nothing (a tight spawn bay); five failures in a row count as stuck.
    d.repathTimer -= deltaTime
    local goalMoved = not d.pathGoal or flat(d.goal, d.pathGoal) > 15
    if goalMoved then
        d.holdingClosest = false
        d.pathFailures = 0
        d.narrowNext = false
        d.routeStuck = false
        if d.request ~= 0 then
            if NavMesh and NavMesh.CancelPath then
                NavMesh:CancelPath(d.request)
            end
            d.request = 0
            d.requestGoal = nil
        end
    end
    if not sailing and d.request == 0 and (d.repathTimer <= 0 or goalMoved) then
        if not outsideReturn and not d.laneFlank and flat(position, d.goal) > 52.0 then
            local gdx, gdz = d.goal.x - position.x, d.goal.z - position.z
            local gDist = math.sqrt(gdx * gdx + gdz * gdz)
            local ux, uz = gdx / gDist, gdz / gDist
            local rx, rz = uz, -ux
            local congested = false
            for oid, claim in pairs(laneClaims) do
                if (Clock.now - claim.at) >= 4.5 then
                    laneClaims[oid] = nil
                elseif oid < d.vehicleId and claim.team == bot.player.teamId
                    and claim.goal and flat(claim.goal, d.goal) < 35.0 then
                    local ox, oz = claim.pos.x - position.x, claim.pos.z - position.z
                    local ahead = ox * ux + oz * uz
                    local lat = math.abs(ox * rx + oz * rz)
                    if (ahead > 8.0 and ahead < 95.0 and lat < 18.0) or (claim.fighting and ahead > -5.0 and ahead < 75.0 and lat < 20.0) then
                        congested = true
                        break
                    end
                end
            end
            if congested and NavMesh and NavMesh.IsAvailable and NavMesh:IsAvailable() and NavMesh.Snap then
                local fwdStep = math.clamp(gDist * 0.48, 28.0, 55.0)
                local prefSide = (d.vehicleId % 2 == 0) and 1.0 or -1.0
                for pass = 1, 2 do
                    local side = (pass == 1) and prefSide or -prefSide
                    local raw = vector.create(
                        position.x + ux * fwdStep + rx * (side * 26.0),
                        position.y + 1.0,
                        position.z + uz * fwdStep + rz * (side * 26.0)
                    )
                    local snapped = NavMesh:Snap(raw)
                    if snapped and flat(snapped, raw) < 14.0 and math.abs(snapped.y - position.y) < 9.0
                        and not Bounds.IsOutside(snapped, bot.player.teamId) and not Water.IsDeep(snapped) then
                        local flankOk = true
                        if NavMesh and NavMesh.IsReachable ~= nil then
                            local r1, m1 = NavMesh:IsReachable(position, snapped)
                            if m1 == true and not r1 then
                                flankOk = false
                            else
                                local r2, m2 = NavMesh:IsReachable(snapped, d.goal)
                                if m2 == true and not r2 then
                                    flankOk = false
                                end
                            end
                        end
                        if flankOk then
                            d.laneFlank, d.laneFlankGoal, d.laneFlankUntil = snapped, d.goal, Clock.now + 20.0
                            Stats.Add("driveLaneSpreads")
                            Log.Limited("drive lane", string.format("%s's %s spreading onto %s flank [%.0f, %.0f] around congested corridor",
                                bot.name, d.typeName, side > 0 and "right" or "left", snapped.x, snapped.z))
                            break
                        end
                    end
                end
            end
        end
        local routeGoal = d.laneFlank or d.goal
        local holdAtClosest = false
        local keepActivePath = false
        if NavMesh and NavMesh.IsReachable ~= nil and NavMesh.GetClosestReachable ~= nil then
            local reachable, goalOnMesh = NavMesh:IsReachable(position, routeGoal)
            if goalOnMesh == true and not reachable then
                local closest = NavMesh:GetClosestReachable(routeGoal, position)
                if closest and math.abs(closest.y - routeGoal.y) <= DRIVE_OPT.VEH_REACHABLE_MAX_DY
                    and flat(closest, routeGoal) <= DRIVE_OPT.VEH_REACHABLE_MAX_GOAL_DIST
                    and not Bounds.IsOutside(closest, bot.player.teamId) and not Water.IsDeep(closest) then
                    local activePath = not goalMoved and (d.reverseCount or 0) == 0 and not d.areaCut
                        and d.path ~= nil and d.waypoint <= #d.path
                        and flat(d.path[#d.path], closest) <= WAYPOINT_REACHED
                    if flat(closest, position) > WAYPOINT_REACHED or outsideBounds then
                        routeGoal = closest
                        Stats.Add("driveClosestReachableRedirects")
                    elseif activePath then
                        keepActivePath = true
                    elseif (d.pathFailures or 0) >= 1 or d.holdingClosest == true then
                        holdAtClosest = true
                    elseif goalMoved then
                        d.path = nil
                        d.routeStuck = false
                    end
                end
            end
        end
        if keepActivePath then
            d.holdingClosest = false
            d.narrowNext = false
            d.pathGoal = d.goal
            d.repathTimer = 8.0
        elseif holdAtClosest then
            d.path = nil
            d.pathFailures = 0
            d.routeStuck = false
            d.holdingClosest = true
            d.narrowNext = false
            d.pathGoal = d.goal
            d.repathTimer = 8.0
        else
            d.holdingClosest = false
            d.requestWide = not d.narrowNext
            d.narrowNext = false
            d.request = NavMesh:RequestPath(position, routeGoal, math.random(1, 1000000), d.requestWide, true)
            d.requestGoal = d.goal
            d.pathGoal = d.goal
            d.repathTimer = 8.0
        end
    end
    if d.request ~= 0 then
        local state, points = NavMesh:TakePath(d.request)
        if state ~= "pending" then
            local staleRequest = d.requestGoal ~= nil and flat(d.goal, d.requestGoal) > 15
            d.request = 0
            d.requestGoal = nil
            local switchedToSail = staleRequest
            if staleRequest then
                d.repathTimer = 0.0
            elseif d.amphibious and d.ashore and not d.forceSail then
                -- An amphibian in deeper surf/water (not already on dry/shallow beach NavMesh) with no NavMesh route
                -- sails straight onto dry beach after SURF_RESWIM_COOLDOWN; on a ship deck or shoreline with a cross-water
                -- goal, enters forceSail deck drop.
                local surfHere = Water.Surface(position)
                local surfDepth = surfHere and Water.Depth(position.x, surfHere, position.z) or 0.0
                local driveTeam = bot.player and bot.player.teamId
                local dryLandHere = ((not surfHere or surfDepth < 0.7) and (Water.OnLand(position) and true or false)
                    or nearDryMesh(position, surfHere, DRIVE_OPT.BOAT_HULL_SNAP_MAX, driveTeam)) and true or false
                local dryBeach = isDryOnMesh(position, surfHere, surfDepth, dryLandHere)
                local waterHull = inWaterHull(position, 0.7)
                local inSurf = waterHull and not dryBeach
                local reswimReady = (d.ashoreAt == nil or (Clock.now - d.ashoreAt >= SURF_RESWIM_COOLDOWN))
                    and canSurfReswimRetry(d, position)
                local noOrShortRoute = state == "failed"
                    or (state == "partial" and points and (#points < 2 or (#points > 0 and flat(points[#points], d.goal) > 50)))
                local canReswim = (inSurf and reswimReady) or (not d.sailed)
                    or (d.ashoreAt ~= nil and Clock.now - d.ashoreAt > 15.0 and flat(position, d.goal) > 80.0)
                if canReswim and noOrShortRoute then
                    if inSurf and reswimReady then
                        d.surfReswimTries = (d.surfReswimTries or 0) + 1
                        d.surfReswimOrigin = d.surfReswimOrigin or position
                        d.ashore, d.sailed, d.forceSail, d.surfReswim = false, true, false, true
                        d.exitAstern, d.exitPoint, d.exitDrop = false, nil, false
                        clearLandingState(d)
                        d.sailFrom, d.sailStart = position, Clock.now
                        d.pathFailures, d.routeStuck, d.stuckTimer, d.reverseCount, d.path, d.lastTry = 0, false, 0.0, 0, nil, false
                        switchedToSail = true
                        Stats.Add("amphibiansSurfReswim")
                        Log.Limited("boat course", string.format("%s's %s in surf at [%.1f, %.1f, %.1f] has no route (%s) - driving ashore",
                            bot.name, d.typeName, position.x, position.y, position.z, state))
                    elseif canDeckSail(d, position) and surfHere and not waterHull and position.y - surfHere < DRIVE_OPT.SHIP_DECK_MAX_HEIGHT then
                        d.forceSail, d.ashore, d.sailed, d.surfReswim, d.inTime = true, false, false, false, BOARD_WAIT
                        clearLandingState(d)
                        d.pathFailures, d.routeStuck, d.stuckTimer, d.reverseCount, d.path = 0, false, 0.0, 0, nil
                        -- The partial route ends at the deck's ramp / edge, the way off: driven to its end first.
                        if state == "partial" and points and #points > 0 then
                            d.deckPath, d.deckWaypoint = points, 1
                        end
                        switchedToSail = true
                        Stats.Add("amphibiansOffDeck")
                        Log.Limited("boat course", string.format("%s's %s on a deck at [%.1f, %.1f, %.1f] (%.1f m over the water) has no route (%s) - sailing",
                            bot.name, d.typeName, position.x, position.y, position.z, position.y - surfHere, state))
                    end
                end
            end
            if not switchedToSail then
            if state == "failed" then
                Stats.Add("drivePathsFailed")
                d.pathFailures = (d.pathFailures or 0) + 1
                if d.pathFailures >= 5 then
                    d.pathFailures, d.routeStuck, d.stuckTimer = 0, true, 26.0
                    Log.Limited("drive no route", string.format("%s in the %s - no vehicle route for 5 tries, treating it as stuck", bot.name, d.typeName))
                end
            end
            if d.requestWide and (state == "failed" or (state == "partial" and (not points or #points < 2))) then
                d.narrowNext, d.repathTimer = true, 0.0
            end
            if (state == "ready" or state == "partial") and points then
                d.pathFailures, d.routeStuck, d.areaCut = 0, false, false
                -- Planned from where the vehicle WAS: start at the waypoint nearest it now, then skip any local
                -- behind-us waypoints (capped to 12 m so legitimate turnaround/detour legs are preserved); planned from
                -- too far back (12 m+), a fresh one at once.
                local start, best = 1, math.huge
                for i, point in ipairs(points) do
                    local dist = flat(position, point)
                    if dist < best then
                        start, best = i, dist
                    end
                end
                local gx, gz = d.goal.x - position.x, d.goal.z - position.z
                while start < #points and flat(position, points[start]) <= 12.0
                    and (points[start].x - position.x) * gx + (points[start].z - position.z) * gz < 0 do
                    start += 1
                end
                d.path, d.waypoint, d.markWaypoint = points, start, start
                if best > 12 then
                    d.repathTimer = 0.0
                end
                Stats.Add("drivePaths")
                -- The route against the combat area, as Navigator's checkArea: where it leaves, the spot is blocked and
                -- the route asked again, up to 3 times a goal; then, or for a goal outside, cut short of the line.
                -- Already outside: only the part after the way back in is checked; a route that never comes back in is
                -- swapped for the last spot inside.
                local checkFrom, checkFirst = position, start
                if Bounds.IsOutside(position, bot.player.teamId) then
                    local k = start
                    while k <= #points and Bounds.IsOutside(points[k], bot.player.teamId) do
                        k += 1
                    end
                    local back = bot.bounds and (bot.bounds.returnTo or bot.bounds.lastInside)
                    if k > #points and back then
                        table.clear(points)
                        table.insert(points, back)
                        d.waypoint, d.markWaypoint, start = 1, 1, 1
                        k = 2
                        Stats.Add("drivePathsBackInside")
                    end
                    checkFrom, checkFirst = points[math.min(k, #points)], k + 1
                end
                local areaReplan = false
                local outside, lastInside = Bounds.FirstOutside(points, checkFirst, checkFrom, bot.player.teamId, 6.0, 500.0)
                if outside then
                    local sameGoal = d.areaGoal and flat(d.areaGoal, d.goal) < 10
                    d.areaReplans = sameGoal and (d.areaReplans or 0) or 0
                    d.areaGoal = d.goal
                    if d.areaReplans >= 3 or Bounds.IsOutside(d.goal, bot.player.teamId) then
                        for j = #points, math.max(lastInside, start - 1) + 1, -1 do
                            table.remove(points, j)
                        end
                        -- And AREA_MARGIN m short of the line: vehicles roll past their last waypoint.
                        while #points >= start and flat(points[#points], outside) < AREA_MARGIN do
                            table.remove(points, #points)
                        end
                        d.areaCut = true
                        Stats.Add("drivePathsCutAtArea")
                        Log.Limited("drive area cut", string.format("%s in the %s: its route leaves the combat area at [%.0f, %.0f] - cut at the line",
                            bot.name, d.typeName, outside.x, outside.z))
                    else
                        areaReplan = true
                        d.areaReplans += 1
                        NavMesh:MarkBlocked(outside, 12.0, 300)
                        d.repathTimer = 0.0
                        Stats.Add("drivePathsOutOfArea")
                        Log.Limited("drive area", string.format("%s in the %s: its route leaves the combat area at [%.0f, %.0f] - blocked, asking again",
                            bot.name, d.typeName, outside.x, outside.z))
                    end
                end
                local amphibInSurf = d.amphibious and inWaterHull(position, 0.4)
                if not areaReplan and not sailing and not amphibInSurf and #points >= start then
                    -- Detect steep infantry-only shortcuts without placing long-lived NavMesh:MarkBlocked cells
                    -- that would poison infantry routing; route around the slope via a lateral contour staging point.
                    local steepSpot, steepGrad = findSteepPathSpot(points, start, position, d.tracked)
                    if steepSpot then
                        local sameGoal = d.slopeGoal and flat(d.slopeGoal, d.goal) < 10
                        d.slopeReplans = sameGoal and (d.slopeReplans or 0) or 0
                        d.slopeGoal = d.goal
                        if d.slopeReplans < 2 and not d.laneFlank then
                            d.slopeReplans += 1
                            local sdx, sdz = steepSpot.x - position.x, steepSpot.z - position.z
                            local sd = math.sqrt(sdx * sdx + sdz * sdz)
                            local goalDist = flat(position, d.goal)
                            local bestBypass, bestDy = nil, math.huge
                            if sd > 1.0 and goalDist > 45.0 then
                                local ux, uz = sdx / sd, sdz / sd
                                local rx, rz = uz, -ux
                                local pref = ((d.vehicleId or 0) % 2 == 0) and 1.0 or -1.0
                                for pass = 1, 2 do
                                    local side = (pass == 1) and pref or -pref
                                    local qx = position.x + ux * math.min(sd * 0.5, 18.0) + rx * (22.0 * side)
                                    local qz = position.z + uz * math.min(sd * 0.5, 18.0) + rz * (22.0 * side)
                                    local snap = NavMesh:Snap(vector.create(qx, position.y + 1.0, qz))
                                    if snap and not Water.IsDeep(snap) and not Bounds.IsOutside(snap, bot.player.teamId) then
                                        local dy = math.abs(snap.y - position.y)
                                        if dy <= 2.5 and dy < bestDy and flat(snap, position) >= 12.0
                                            and flat(snap, d.goal) < goalDist + 8.0
                                            and NavMesh:CanGoStraight(position, snap) then
                                            bestBypass, bestDy = snap, dy
                                        end
                                    end
                                end
                            end
                            if bestBypass then
                                d.laneFlank = bestBypass
                                d.laneFlankGoal = d.goal
                                d.laneFlankUntil = Clock.now + 14.0
                                d.repathTimer = 0.0
                            else
                                d.slopeReplans = 2 -- no open same-side contour bypass: keep route without spamming replans
                            end
                            Stats.Add("drivePathsSteepSlope")
                            Log.Limited("drive steep", string.format("%s in the %s: route climbs steep %.0f deg slope at [%.0f, %.0f] - %s",
                                bot.name, d.typeName, math.deg(math.atan(math.abs(steepGrad))), steepSpot.x, steepSpot.z,
                                bestBypass and "contour bypass" or "no flat bypass"))
                        end
                    end
                end
            end
            end
        end
    end
    local target = d.goal
    if d.path then
        while d.waypoint <= #d.path and flat(position, d.path[d.waypoint]) < WAYPOINT_REACHED do
            d.waypoint += 1
        end
        if d.waypoint <= #d.path then
            target = d.path[d.waypoint]
        end
    end
    -- Route used up, or none at all: park there (fight from the turret) instead of driving blind at the goal.
    local parked = not d.path or d.waypoint > #d.path
    if sailing then
        -- (A deck amphibian: its partial route to the deck's end first, until it floats.)
        if d.deckPath then
            while d.deckWaypoint <= #d.deckPath and flat(position, d.deckPath[d.deckWaypoint]) < 4 do
                d.deckWaypoint += 1
            end
            if d.deckWaypoint > #d.deckPath or afloat(position) then
                d.deckPath = nil
                Log.Limited("boat course", string.format("%s's %s off the deck at [%.1f, %.1f, %.1f] - on for the landing", bot.name,
                    d.typeName, position.x, position.y, position.z))
            end
        end
        local sailTarget = d.deckPath and d.deckPath[d.deckWaypoint] or d.exitPoint or d.shipClearPoint or d.landing
        target, parked = sailTarget or position, sailTarget == nil
    end
    -- The driver outside the combat area: straight back in, to Bounds' walk-back spot (Bounds only walks soldiers on foot).
    -- (A boat too, once out of its ship: they drift over the line on their way to the landing.)
    if outsideReturn and not (sailing and (d.exitPoint or d.deckPath)) then
        target, parked = bounds.returnTo or bounds.lastInside, false
        Stats.Add(sailing and "boatBoundsReturnTicks" or "driveBoundsReturnTicks")
    end
    local move = bot.move

    -- Every PROG_PERIOD s (3.5 s while sailing, AMPHIB_WATER_PROG_PERIOD for an amphibian floating in clear water):
    -- under 1.5 m from the last mark (or creeping with no progress) -> back off.
    -- Pause progress timing during an active reverse/pivot so the hull always gets a full forward window afterward.
    local goalDistance = flat(position, d.goal)
    if d.progressTimer <= 0.0 then
        d.waterProgGrace = false
    end
    d.progressTimer += deltaTime
    if parked or d.reverseTimer > 0 or d.pivotTimer > 0 or (d.calPhase or 0) > 0 then
        d.progressTimer, d.progressMark, d.waterProgGrace = 0.0, position, false
        if parked or d.reverseTimer > 0 or d.pivotTimer > 0 then
            d.convoyBackTimer, d.convoyBackId, d.convoyBackTurn = 0.0, nil, nil
            d.convoyWaitTimer, d.convoyWaitId, d.convoyWaitSwaps, d.convoyWaitMark = 0.0, nil, 0, nil
            d.convoyEscalate, d.convoyEscalateId, d.convoyEscalateMark = false, nil, nil
        end
    end
    local progPeriod = sailing and 3.5 or PROG_PERIOD
    local convoyForced = false
    if d.convoyEscalate then
        local escId = d.convoyEscalateId
        local escMark = d.convoyEscalateMark
        d.convoyEscalate, d.convoyEscalateId, d.convoyEscalateMark = false, nil, nil
        local forwardFromWait = escMark
            and ((position.x - escMark.x) * fwdX + (position.z - escMark.z) * fwdZ) or 0.0
        local sameStillBlocking = false
        if not parked and not sailing and fwdLength > 1e-3 and forwardFromWait < DRIVE_OPT.CONVOY_PROGRESS_DIST then
            local _, _, curBlocker = nearbyVehicleAvoidance(v, fwdX, fwdZ, bot.player.teamId)
            local multiStagnant = (d.convoyWaitSwaps or 0) >= DRIVE_OPT.CONVOY_STAGNANT_SWAPS
            sameStillBlocking = curBlocker ~= nil
                and curBlocker.friendly
                and (curBlocker.id == escId or multiStagnant)
                and (curBlocker.stationary or curBlocker.headOn or curBlocker.otherBacking)
                and curBlocker.gap < math.max(curBlocker.safeGap, DRIVE_OPT.CONVOY_CLEAR_GAP + 3.5)
        end
        if sameStillBlocking then
            convoyForced = true
            d.waterProgGrace = false
        else
            d.progressTimer, d.progressMark, d.blockedWait, d.waterProgGrace = 0.0, position, 0.0, false
            d.convoyWaitTimer, d.convoyWaitId, d.convoyWaitSwaps, d.convoyWaitMark = 0.0, nil, 0, nil
        end
    end
    -- Steep-slope traction-stall detector: if pitched past climbable grade (>17.5 deg wheeled / >19.9 deg tracked)
    -- with speed below SLOPE_STALL_SPEED for SLOPE_STALL_WAIT s, trigger a contour-aligned K-turn instead of grinding.
    local fwdPitchY = forward.y / math.max(fwdLength, 1e-3)
    local stallPitchLimit = d.tracked and DRIVE_OPT.SLOPE_STALL_TRACKED_PITCH or DRIVE_OPT.SLOPE_STALL_WHEELED_PITCH
    local slopeSpeed = (v.velocityX ~= nil or v.velocityZ ~= nil)
        and ((v.velocityX or 0.0) * fwdX + (v.velocityZ or 0.0) * fwdZ)
        or (d.speed or 0.0)
    local slopeStallTriggered = false
    if not sailing and not parked and d.reverseTimer <= 0 and d.pivotTimer <= 0 and (d.calPhase or 0) == 0
        and (d.convoyWaitTimer or 0.0) <= 0.0 and (d.convoyBackTimer or 0.0) <= 0.0
        and (d.lastThrottle or 1.0) > DRIVE_OPT.SLOPE_STALL_MIN_THROTTLE
        and fwdPitchY > stallPitchLimit and slopeSpeed < DRIVE_OPT.SLOPE_STALL_SPEED and (outsideReturn or goalDistance > 8)
        and not crewedVehicleAhead(v) then
        d.slopeStallTimer = (d.slopeStallTimer or 0.0) + deltaTime
        if d.slopeStallTimer >= DRIVE_OPT.SLOPE_STALL_WAIT then
            d.slopeStallTimer = 0.0
            d.progressMark = position
            slopeStallTriggered = true
        end
    else
        d.slopeStallTimer = 0.0
    end
    local inWaterGrace = d.waterProgGrace == true
    local effectiveProgPeriod = inWaterGrace and DRIVE_OPT.AMPHIB_WATER_PROG_PERIOD or progPeriod
    if d.progressTimer > effectiveProgPeriod or slopeStallTriggered then
        local moved = flat(position, d.progressMark)
        local waterMode = sailing or inWaterGrace
        local resetMoved = waterMode and 1.5 or 2.0
        local creepStuck = not (waterMode and moved >= DRIVE_OPT.AMPHIB_WATER_CREEP_MOVED)
            and d.stuckTimer > (waterMode and DRIVE_OPT.AMPHIB_WATER_CREEP_TIME or 8) * ((d.creepReverses or 0) + 1)
            and (d.creepReverses or 0) < 2
        local deferredWaterGrace = false
        if moved < 1.5 and d.blockedWait < DRIVE_OPT.BLOCKED_WAIT_MAX and crewedVehicleAhead(v) then
            if d.blockedWait == 0 then
                Stats.Add("driveBlockedWaits")
            end
            d.blockedWait += d.progressTimer
        elseif (moved < 1.5 or creepStuck)
            and d.reverseTimer <= 0 and d.pivotTimer <= 0 and (sailing or outsideReturn or goalDistance > 8) then
            -- Probe ahead once before committing to a backoff: an amphibious hull floating in clear open water
            -- (no obstacle hit, low pitch, no steep step) uses the longer water progress window and water creep
            -- thresholds so slow water acceleration does not trigger false reverses.
            local pitchThresh = d.tracked and DRIVE_OPT.STEEP_TRACKED_PITCH or DRIVE_OPT.STEEP_WHEELED_PITCH
            local steepStall = fwdPitchY > pitchThresh
            local low, high, step, kind
            if fwdLength > 1e-3 then
                local diagOff = math.max(2.5, hullProbeSpec(d))
                local lowDist = rayClearDist(position.x + fwdX * diagOff, position.y + 0.4, position.z + fwdZ * diagOff, fwdX, fwdZ, 5.0)
                local highDist = rayClearDist(position.x + fwdX * diagOff, position.y + 2.0, position.z + fwdZ * diagOff, fwdX, fwdZ, 5.0)
                low = lowDist < 4.95 and lowDist or nil
                high = highDist < 4.95 and highDist or nil
                local groundOff = math.max(4.0, diagOff + 1.5)
                local top = vector.create(position.x + fwdX * groundOff, position.y + 4, position.z + fwdZ * groundOff)
                local ground = RaycastManager:Raycast(top, vector.create(top.x, top.y - 8, top.z), PROBE_FLAGS)
                step = ground and ground.position.y - position.y or nil
                if step and (step > (d.tracked and 2.1 or 1.65) or (not high and step > (d.tracked and DRIVE_OPT.STEEP_TRACKED_STEP or DRIVE_OPT.STEEP_WHEELED_STEP))) then
                    steepStall = true
                end
                kind = high and "wall" or low and "low" or step and step > 1 and "step" or step and step < -2 and "drop" or "clear"
            end
            local amphibOpenWater = d.amphibious
                and not slopeStallTriggered
                and not convoyForced
                and fwdLength > 1e-3
                and math.abs(fwdPitchY) <= DRIVE_OPT.AMPHIB_WATER_MAX_PITCH
                and not low and not high
                and (not step or step <= DRIVE_OPT.AMPHIB_WATER_MAX_STEP)
                and not crewedVehicleAhead(v)
                and inWaterHull(position, DRIVE_OPT.AMPHIB_WATER_DEPTH)
            local waterCreepStuck = amphibOpenWater
                and not (moved >= DRIVE_OPT.AMPHIB_WATER_CREEP_MOVED)
                and d.stuckTimer > DRIVE_OPT.AMPHIB_WATER_CREEP_TIME * ((d.creepReverses or 0) + 1)
                and (d.creepReverses or 0) < 2
            if amphibOpenWater and moved >= 1.5 and not waterCreepStuck then
                d.reverseCount, d.blockedWait = 0, 0.0
                Stats.Add("amphibiansWaterGrace")
            elseif amphibOpenWater and not inWaterGrace and d.progressTimer < DRIVE_OPT.AMPHIB_WATER_PROG_PERIOD then
                d.waterProgGrace = true
                deferredWaterGrace = true
                Stats.Add("amphibiansWaterGrace")
            else
                if moved >= 1.5 then
                    d.creepReverses = (d.creepReverses or 0) + 1
                end
                d.blockedWait = 0.0
                if fwdLength > 1e-3 then
                    d.lastBlock = string.format("%s (low %s, high %s, ground %s m, pitch %.0f deg, %.1f m moved, %s)", kind,
                        low and string.format("%.1f m", low) or "-", high and string.format("%.1f m", high) or "-",
                        step and string.format("%+.1f", step) or "-", math.deg(math.asin(math.clamp(forward.y, -1, 1))), moved,
                        d.lastMode or "forward")
                    Stats.Add("driveBlock_" .. kind)
                    Log.Limited("drive block", string.format("%s's %s at [%.1f, %.1f, %.1f] backs off: %s", bot.name, d.typeName,
                        position.x, position.y, position.z, d.lastBlock))
                end
                -- Probe open room left vs right so every hull executes an informed K-turn arc into the open lane.
                -- Watercraft start probes past the 11 m bow and 1.5 m up (clearing waves and own ramp).
                local prevReverseTurn = d.reverseTurn
                local chosenTurn = math.random() < 0.5 and -1.0 or 1.0
                if fwdLength > 1e-3 then
                    local c, s = math.cos(0.58), math.sin(0.58)
                    -- +turn swings nose LEFT (-angle in atan2(x,z)); in XZ, left of (fwdX,fwdZ) is (-fwdZ, fwdX).
                    local ldx, ldz = fwdX * c - fwdZ * s, fwdX * s + fwdZ * c
                    local rdx, rdz = fwdX * c + fwdZ * s, -fwdX * s + fwdZ * c
                    local probeOff, _, probeH = hullProbeSpec(d)
                    local py = position.y + (sailing and 1.5 or probeH)
                    local leftRoom = rayClearDist(position.x + ldx * probeOff, py, position.z + ldz * probeOff, ldx, ldz, 14.0)
                    local rightRoom = rayClearDist(position.x + rdx * probeOff, py, position.z + rdz * probeOff, rdx, rdz, 14.0)
                    local tx, tz = target.x - position.x, target.z - position.z
                    local wpErr = math.atan2(fwdX * tz - fwdZ * tx, fwdX * tx + fwdZ * tz)
                    local scoreL = leftRoom + (wpErr > 0 and 2.5 or 0.0)
                    local scoreR = rightRoom + (wpErr < 0 and 2.5 or 0.0)
                    if math.abs(scoreL - scoreR) > 0.8 then
                        chosenTurn = scoreL >= scoreR and 1.0 or -1.0
                        Stats.Add("drivePivotsProbed")
                    end
                    -- On a steep hillside stall, bias the escape turn toward the LOWER/gentler lateral side so we align
                    -- along the contour onto a road instead of backing off and climbing straight back up the cliff.
                    if steepStall and not sailing then
                        local gL = RaycastManager:Raycast(
                            vector.create(position.x - fwdZ * 6.0, position.y + 4.0, position.z + fwdX * 6.0),
                            vector.create(position.x - fwdZ * 6.0, position.y - 6.0, position.z + fwdX * 6.0), PROBE_FLAGS)
                        local gR = RaycastManager:Raycast(
                            vector.create(position.x + fwdZ * 6.0, position.y + 4.0, position.z - fwdX * 6.0),
                            vector.create(position.x + fwdZ * 6.0, position.y - 6.0, position.z - fwdX * 6.0), PROBE_FLAGS)
                        if gL and gR and math.abs(gL.position.y - gR.position.y) > 0.55 then
                            chosenTurn = (gL.position.y < gR.position.y) and 1.0 or -1.0
                        end
                    end
                    if d.reverseCount >= 1 and not steepStall and math.abs(scoreL - scoreR) < 4.5
                        and prevReverseTurn and prevReverseTurn ~= 0 then
                        chosenTurn = -prevReverseTurn -- alternate against the previous attempt when the opposite side isn't tightly blocked
                    end
                elseif d.reverseCount >= 1 and prevReverseTurn and prevReverseTurn ~= 0 then
                    chosenTurn = -prevReverseTurn
                end
                d.reverseTurn = chosenTurn
                if sailing then
                    d.reverseTimer = 2.5 + math.min(d.reverseCount, 2)
                    -- Set a lateral bypass waypoint toward the probed open side so after backing off a warship/reef
                    -- (when still >45 m offshore), the boat arcs cleanly around it instead of ramming the same spot.
                    if not d.exitPoint and not d.deckPath and d.landing and flat(position, d.landing) > 45.0 and fwdLength > 1e-3 then
                        -- Left of (fwdX, fwdZ) is (-fwdZ, fwdX); +reverseTurn = left, -reverseTurn = right.
                        local sx, sz = -fwdZ * d.reverseTurn, fwdX * d.reverseTurn
                        local cand = vector.create(position.x + sx * 38.0 + fwdX * 18.0, position.y, position.z + sz * 38.0 + fwdZ * 18.0)
                        if not Bounds.IsOutside(cand, bot.player.teamId) then
                            d.shipClearPoint = cand
                            d.shipClearUntil = Clock.now + d.reverseTimer + 10.0
                        end
                    end
                    if d.tracked and d.reverseCount % 2 == 1 and not d.exitDrop then
                        -- Tracked amphibian on a tight ship deck: pivot in place instead of backing into the rear bulkhead
                        -- (skipped during a straight bow-ramp drop so an 8 m LVT never wedges 90 deg across the LST).
                        d.reverseTimer = 0.0
                        d.pivotTimer = 2.5
                        d.pivotStartDur = 2.5
                    elseif d.exitDrop then
                        -- On a narrow bow-ramp launch: back straight up gently instead of spinning sideways into bulkheads.
                        d.reverseTimer = 1.4
                        d.reverseTurn = 0.0
                    end
                else
                    d.reverseTimer = (steepStall and 2.6 or 1.6) + math.min(d.reverseCount, 2) * 0.6
                    -- Tracked hulls on land: back up 1.0 s first to pull front corners clear of walls/bollards, then pivot.
                    if d.tracked and d.reverseCount % 2 == 1 and not steepStall then
                        d.reverseTimer = 1.0
                        d.pivotTimer = 1.6
                        d.pivotStartDur = 1.6
                    end
                end
                d.smoothAvoid = 0.0
                d.convoyBackTimer, d.convoyBackId, d.convoyBackTurn = 0.0, nil, nil
                d.convoyWaitTimer, d.convoyWaitSwaps, d.convoyWaitMark = 0.0, 0, position
                d.convoyEscalate, d.convoyEscalateId, d.convoyEscalateMark = false, nil, nil
                d.reverseCount += 1
                if not sailing and fwdLength > 1e-3 then
                    if steepStall then
                        d.slopeReplans = 0
                    end
                    if not convoyForced and not crewedVehicleAhead(v, 6.0) then
                        local blockPos = vector.create(position.x + fwdX * 4, position.y, position.z + fwdZ * 4)
                        if not isShipDeckBlockedArea(d, position, blockPos) then
                            NavMesh:MarkBlocked(blockPos, 3.0, 60)
                        end
                    end
                end
                d.repathTimer = 0.0 -- (a new route round it once it has backed off)
                Stats.Add("driveReverses")
            end
        elseif moved >= resetMoved and d.reverseTimer <= 0 and d.pivotTimer <= 0 then
            d.reverseCount, d.blockedWait = 0, 0.0
        end
        if not deferredWaterGrace then
            d.progressMark, d.progressTimer, d.waterProgGrace = position, 0.0, false
        end
    end
    local heading = math.atan2(fwdX, fwdZ)
    local fwdSlopeY = math.clamp(forward.y / math.max(fwdLength, 1e-3), -0.05, 0.48)
    local backSlopeY = math.clamp(-forward.y / math.max(fwdLength, 1e-3), -0.05, 0.48)
    if d.reverseTimer > 0 then
        d.reverseTimer -= deltaTime
        -- Rear-wall safety probe: end reverse immediately if backed within 1.2 m of a rear wall so we execute a crisp
        -- K-turn forward/pivot instead of grinding backwards into the opposite building.
        if not sailing and fwdLength > 1e-3 and sampleRearClearance(d, position, fwdX, fwdZ, backSlopeY) < 1.2 then
            d.reverseTimer = 0.0
            d.convoyBackTimer, d.convoyBackId, d.convoyBackTurn = 0.0, nil, nil
            d.convoyWaitTimer, d.convoyWaitSwaps, d.convoyWaitMark = 0.0, 0, position
            d.convoyEscalate, d.convoyEscalateId, d.convoyEscalateMark = false, nil, nil
            if d.tracked and d.pivotTimer <= 0 then
                -- Tracked hull pinched front-and-rear (wall or tailgating tank): pivot in place instead of slamming
                -- straight forward back into the front wall and bailing.
                d.pivotTimer = 1.8
                d.pivotStartDur = 1.8
            end
            if d.pivotTimer > 0 then
                move.forward = 0.0
                move.turn = d.reverseTurn
            end
        else
            -- K-turn reverse arc (constant reverse steering polarity).
            move.forward, move.turn = -0.88, -d.reverseTurn * 0.95
        end
    elseif d.pivotTimer > 0 then
        d.pivotTimer -= deltaTime
        move.forward, move.turn = 0.0, d.reverseTurn -- track-pivot after pulling clear
        -- Early-exit pivot: once rotated at least 0.45 s and the swept front corridor opens >= 4.5 m, drive out.
        if not sailing and fwdLength > 1e-3 and d.pivotTimer < ((d.pivotStartDur or 1.6) - 0.45) then
            local pL, pM, pR = sampleBumperClearance(d, position, fwdX, fwdZ, heading, 6.0, fwdSlopeY)
            if math.min(pL, math.min(pM, pR)) >= 4.5 then
                d.pivotTimer = 0.0
            end
        end
    end

    -- Pure-Pursuit lookahead + cached 3-bumper obstacle avoidance + PD yaw-rate steering (ground driving).
    local aim = target
    if not sailing and not parked and not outsideReturn and d.path and d.waypoint <= #d.path then
        local lookDist = math.clamp(DRIVE_OPT.LOOK_BASE + math.max(d.speed or 0, 0) * DRIVE_OPT.LOOK_SPEED_GAIN, DRIVE_OPT.LOOK_BASE, DRIVE_OPT.LOOK_MAX)
        aim = purePursuitTarget(d.path, d.waypoint, position, lookDist) or target
    end

    local error = 0.0
    local gx, gz = aim.x - position.x, aim.z - position.z
    local aimDistance = math.sqrt(gx * gx + gz * gz)
    -- Gate yaw-rate sampling on v.at when using 4 Hz Vehicles.Find snapshots so a 0.25 s heading step is not divided
    -- by a 30 Hz deltaTime (7.5x magnification); live 30 Hz transform.forward or mocks without v.at sample per tick.
    if not liveForward and v.at ~= nil then
        if d.yawAt == nil or d.yawHeading == nil then
            d.yawHeading, d.yawAt, d.smoothYawRate = heading, v.at, 0.0
        elseif v.at > d.yawAt + 1e-4 then
            local sampleDt = v.at - d.yawAt
            local rawYaw = math.clamp(wrapPi(heading - d.yawHeading) / sampleDt, -DRIVE_OPT.YAW_RATE_CAP, DRIVE_OPT.YAW_RATE_CAP)
            d.smoothYawRate = (d.smoothYawRate or 0.0) + (rawYaw - (d.smoothYawRate or 0.0)) * 0.5
            d.yawHeading, d.yawAt = heading, v.at
        end
    else
        local rawYaw = (d.yawHeading and deltaTime > 1e-4)
            and math.clamp(wrapPi(heading - d.yawHeading) / deltaTime, -DRIVE_OPT.YAW_RATE_CAP, DRIVE_OPT.YAW_RATE_CAP)
            or 0.0
        d.smoothYawRate = (d.smoothYawRate or 0.0) + (rawYaw - (d.smoothYawRate or 0.0)) * 0.4
        d.yawHeading, d.yawAt = heading, Clock.now
    end

    local vehBlocker = nil
    local convoyYieldBacking = false
    local convoyYieldTurn = nil
    if d.reverseTimer > 0 or d.pivotTimer > 0 then
        -- (reversing / pivoting K-turn set above)
        d.sailTurn = 0.0
    elseif parked then
        -- Parked or waiting for a route: braked (throttle against the roll), not coasting - a coasting vehicle can roll
        -- out of the combat area.
        d.sailTurn = 0.0
        local along = v.velocityX * fwdX + v.velocityZ * fwdZ
        move.forward, move.turn = along > 1 and -1.0 or along < -1 and 1.0 or 0.0, 0.0
        if move.forward ~= 0 then
            Stats.Add("driveParkBrakeTicks")
        end
    elseif (sailing or outsideReturn or goalDistance > 8) and fwdLength > 1e-3 and aimDistance > 0.5 then
        local dirX, dirZ = gx / aimDistance, gz / aimDistance
        -- A boat under way blends hull heading with forward velocity course (pure velocity lags hull yaw by 15-30 deg
        -- at planing speed and induces S-curve weaving, while blending keeps steady cross-drift correction).
        local hx, hz = fwdX, fwdZ
        local overGround = math.sqrt(v.velocityX ^ 2 + v.velocityZ ^ 2)
        local fwdSpeed = v.velocityX * fwdX + v.velocityZ * fwdZ
        if sailing and fwdSpeed > 3 and overGround > 3 then
            local vx, vz = v.velocityX / overGround, v.velocityZ / overGround
            local w = DRIVE_OPT.SAIL_HULL_WEIGHT
            local bx, bz = fwdX * w + vx * (1.0 - w), fwdZ * w + vz * (1.0 - w)
            local bl = math.sqrt(bx * bx + bz * bz)
            if bl > 1e-3 then
                hx, hz = bx / bl, bz / bl
            end
        end
        error = math.atan2(hx * dirZ - hz * dirX, hx * dirX + hz * dirZ)

        local smoothAvoid = d.smoothAvoid or 0.0
        local minClear = DRIVE_OPT.PROBE_MAX_LEN
        local centerClear = DRIVE_OPT.PROBE_MAX_LEN
        local leftClear = DRIVE_OPT.PROBE_MAX_LEN
        local rightClear = DRIVE_OPT.PROBE_MAX_LEN
        local obsHit = false
        if not sailing then
            local probeLen = math.clamp(DRIVE_OPT.PROBE_MIN_LEN + math.max(d.speed or 0, 0) * 0.45, DRIVE_OPT.PROBE_MIN_LEN, DRIVE_OPT.PROBE_MAX_LEN)
            local pL, pM, pR, widePref = sampleBumperClearance(d, position, fwdX, fwdZ, heading, probeLen, fwdSlopeY)
            centerClear = pM
            leftClear = pL
            rightClear = pR
            minClear = math.min(pM, math.min(pL, pR))
            local vehBias, vehGap, blocker = nearbyVehicleAvoidance(v, fwdX, fwdZ, bot.player.teamId)
            vehBlocker = blocker
            if vehGap < minClear then
                minClear = vehGap
                if vehGap < centerClear then
                    centerClear = vehGap
                end
            end
            obsHit = minClear < probeLen * 0.96 or vehGap < 8.5
            -- Stationary vehicle blocking our lane for 3.5 s -> request a fresh route without poisoning infantry NavMesh.
            if vehBlocker and vehBlocker.stationary and vehBlocker.gap < 8.5 then
                d.vehBlockedTimer = (d.vehBlockedTimer or 0.0) + deltaTime
                if d.vehBlockedTimer >= 3.5 then
                    d.vehBlockedTimer = 0.0
                    d.repathTimer = 0.0
                    Stats.Add("driveVehicleDetours")
                end
            else
                d.vehBlockedTimer = 0.0
            end
            if minClear < probeLen * 0.95 or math.abs(vehBias) > 0.05 then
                local diff = (pL - pR) / probeLen
                if pM < probeLen * 0.90 and math.abs(diff) < 0.20 then
                    -- Dead-center bollard/obstacle: break symmetry cleanly using cached wide probe.
                    local prefSign = math.abs(smoothAvoid) > 0.18 and (smoothAvoid > 0 and 1.0 or -1.0)
                        or (widePref ~= 0 and widePref or (error >= 0 and 1.0 or -1.0))
                    diff = prefSign * 0.95
                end
                local urgency = math.max(0, (probeLen - minClear) / probeLen)
                local instAvoid = math.clamp(diff * AVOID_GAIN * (0.70 + urgency * 1.1) + vehBias, -1.20, 1.20)
                if math.abs(smoothAvoid) < 0.15 and math.abs(instAvoid) >= 0.25 then
                    Stats.Add("driveSwerves")
                end
                smoothAvoid += (instAvoid - smoothAvoid) * 0.65
            else
                -- Hysteresis decay (~0.55 s) so the 5-8 m hull finishes passing bollards/corners before pulling back.
                smoothAvoid *= (1.0 - math.clamp(deltaTime / 0.55, 0, 1))
            end
            d.smoothAvoid = smoothAvoid
        elseif not d.exitPoint and not d.deckPath then
            -- Open-sea / harbor obstacle avoidance (~4 Hz cached): steer smoothly around mothership hulls, warships,
            -- reefs, and friendly boats without ramming them — disabled on final 48 m beaching run-in and OOB return!
            local toLanding = d.landing and flat(position, d.landing) or math.huge
            local onFinalBeachRun = ((not d.shipClearPoint) and toLanding < 48.0) or (bounds ~= nil and bounds.outside == true)
            local wL, wM, wR = 28.0, 28.0, 28.0
            if not onFinalBeachRun then
                wL, wM, wR = sampleWaterClearance(d, position, fwdX, fwdZ, heading)
            end
            local vehBias, vehDist = nearbyVehicleAvoidance(v, fwdX, fwdZ, bot.player.teamId)
            local wMin = math.min(wM, math.min(wL, wR))
            if (not onFinalBeachRun and wMin < 24.0) or math.abs(vehBias) > 0.05 then
                local diff = onFinalBeachRun and 0.0 or ((wL - wR) / 28.0)
                if not onFinalBeachRun and wM < 22.0 and math.abs(diff) < 0.18 then
                    local prefSign = math.abs(smoothAvoid) > 0.18 and (smoothAvoid > 0 and 1.0 or -1.0)
                        or (error >= 0 and 1.0 or -1.0)
                    diff = prefSign * 0.95
                end
                local urgency = onFinalBeachRun and 0.0 or math.max(0, (24.0 - wMin) / 24.0)
                local instAvoid = math.clamp(diff * 1.35 * (0.65 + urgency) + vehBias * 0.8, -1.10, 1.10)
                smoothAvoid += (instAvoid - smoothAvoid) * 0.55
            else
                -- Longer 1.2 s hysteresis on water so an 11 m Higgins clears a 100 m ship/reef before turning back.
                smoothAvoid *= (1.0 - math.clamp(deltaTime / (onFinalBeachRun and 0.25 or 1.20), 0, 1))
            end
            d.smoothAvoid = smoothAvoid
            minClear = math.min(wMin, vehDist)
        end

        local activeAvoid = (not sailing or (not d.exitPoint and not d.deckPath)) and smoothAvoid or 0.0
        local errScale = 1.0
        local absErr = math.abs(error)
        if sailing then
            if absErr > 1.20 then
                -- Past ~69 deg off course, fade avoidance out to zero by 95 deg and restore full heading authority
                -- so a boat can NEVER lock into an equilibrium sailing away from the beach!
                activeAvoid *= math.clamp((1.65 - absErr) / 0.45, 0.0, 1.0)
                errScale = 1.0
            elseif math.abs(activeAvoid) > 0.35 then
                errScale = 0.28
            end
        else
            if (d.tracked and absErr > 1.20) or absErr > 1.50 then
                -- Never let bumper avoidance oppose a tracked in-place pivot (freezes at throttle=0, turn=0!)
                -- or cancel a >86 deg heading error on land!
                activeAvoid = 0.0
                errScale = 1.0
            elseif absErr > 1.05 then
                activeAvoid *= math.clamp((1.50 - absErr) / 0.45, 0.0, 1.0)
                errScale = 1.0
            elseif math.abs(activeAvoid) > 0.35 then
                errScale = 0.45
            end
        end
        local steerKp
        if sailing then
            local speedFrac = math.clamp((overGround - DRIVE_OPT.SAIL_KP_SPEED_LOW) / DRIVE_OPT.SAIL_KP_SPEED_SPAN, 0.0, 1.0)
            steerKp = DRIVE_OPT.SAIL_STEER_KP_LOW
                + (DRIVE_OPT.SAIL_STEER_KP_HIGH - DRIVE_OPT.SAIL_STEER_KP_LOW) * speedFrac
        else
            steerKp = STEER_KP
        end
        local ctrlErr = error
        if sailing and not d.exitPoint and not d.deckPath and math.abs(activeAvoid) <= DRIVE_OPT.SAIL_DEADBAND_AVOID then
            if absErr < DRIVE_OPT.SAIL_DEADBAND then
                ctrlErr = 0.0
            elseif error > 0 then
                ctrlErr = error - DRIVE_OPT.SAIL_DEADBAND
            else
                ctrlErr = error + DRIVE_OPT.SAIL_DEADBAND
            end
        end
        local steerKd = sailing and DRIVE_OPT.SAIL_STEER_KD or STEER_KD
        local pdTurn = ctrlErr * steerKp * errScale + d.smoothYawRate * steerKd + activeAvoid
        local targetTurn = math.clamp(pdTurn, -1, 1)
        if sailing and not d.exitPoint and not d.deckPath and absErr < DRIVE_OPT.SAIL_SLEW_MAX_ERR
            and math.abs(activeAvoid) <= DRIVE_OPT.SAIL_SLEW_MAX_AVOID then
            local prevTurn = d.sailTurn or 0.0
            local maxStep = DRIVE_OPT.SAIL_TURN_RATE * deltaTime
            targetTurn = prevTurn + math.clamp(targetTurn - prevTurn, -maxStep, maxStep)
        end
        d.sailTurn = sailing and targetTurn or 0.0
        move.turn = targetTurn
        -- Preserve tracked hill-climbing torque on open moderate climbs (differential braking cuts torque above 0.60 turn).
        if not sailing and d.tracked and fwdSlopeY > 0.10 and absErr < 0.95 and minClear >= 4.0 and not vehBlocker then
            move.turn = math.clamp(move.turn, -DRIVE_OPT.SLOPE_TURN_CAP, DRIVE_OPT.SLOPE_TURN_CAP)
        end
        if sailing then
            d.sailError = error
        end

        local throttle = sailing
            and (math.abs(error) < 0.70 and 1.0 or 0.75)
            or (math.abs(error) < 0.32 and 1.0 or math.abs(error) < 0.85 and 0.62 or 0.35)
        if not sailing then
            if d.tracked and math.abs(error) > 1.30 then
                local onSlope = math.abs(forward.y / math.max(fwdLength, 1e-3)) > 0.16
                throttle = (onSlope and not (obsHit and centerClear < 2.2)) and DRIVE_OPT.SLOPE_PIVOT_MIN_THROTTLE or 0.0
            elseif obsHit and (centerClear < 2.8 or minClear < 1.5) then
                throttle = math.min(throttle, d.tracked and 0.24 or 0.34)
            elseif obsHit and (centerClear < 5.0 or minClear < 3.2) then
                throttle = math.min(throttle, 0.65)
            elseif obsHit and minClear < 7.2 then
                throttle = math.min(throttle, 0.85)
            elseif fwdSlopeY > 0.16 then
                -- Keep enough climbing torque when turning mid-hill (>9 deg) on open terrain.
                throttle = math.max(throttle, 0.68)
            end
        end
        if d.path and d.waypoint < #d.path and flat(position, d.path[d.waypoint]) < 18 then
            local a, b = d.path[d.waypoint], d.path[d.waypoint + 1]
            local lx, lz = b.x - a.x, b.z - a.z
            local ll = math.sqrt(lx * lx + lz * lz)
            if ll > 0.5 then
                local segDot = (dirX * lx + dirZ * lz) / ll
                if segDot < 0.65 then -- upcoming bend > ~50 degrees: brake BEFORE the apex
                    throttle = math.min(throttle, (d.speed or 0) > 6 and 0.30 or 0.58)
                end
            end
        end
        -- Preserve climbing torque ONLY on climbable uphill grades (8-21 deg wheeled, 8-26 deg tracked) through bends;
        -- never slam throttle into an un-climbable cliff where the fast steep-stall escape should take over!
        local maxTorqueSlope = d.tracked and 0.44 or 0.36
        if not sailing and fwdSlopeY > 0.14 and fwdSlopeY <= maxTorqueSlope and (d.speed or 0) < 6.5
            and not (obsHit and centerClear < 2.8) and not (d.tracked and math.abs(error) > 1.30) then
            throttle = math.max(throttle, d.tracked and 0.82 or 0.88)
        end
        if forward.y / math.max(fwdLength, 1e-3) < -0.25 then -- nose down more than ~14 degrees
            throttle = math.min(throttle, (d.speed or 0) > 5 and 0.0 or 0.85)
        end
        if (d.speed or 0) > 13 and math.abs(error) > 0.22 then
            throttle = math.min(throttle, 0.32)
        end
        -- Tire/track lateral-grip corner speed controller using stable overGround speed and signed fwdSpeed.
        local absTurn = math.abs(move.turn)
        if not sailing and fwdSpeed > 4.4 and overGround > 4.4 and absTurn > 0.25 and absErr > 0.12 then
            local estYaw = d.tracked and (absTurn * 0.95)
                or math.min(1.5, (overGround / 3.4) * math.tan(absTurn * 0.55))
            local estLatAcc = overGround * estYaw
            local gripLimit = d.tracked and DRIVE_OPT.CORNER_GRIP_TRACKED or DRIVE_OPT.CORNER_GRIP_WHEELED
            if estLatAcc > gripLimit then
                if estLatAcc > gripLimit * 1.15 then
                    throttle = math.min(throttle, -0.35)
                    if not obsHit and not vehBlocker and absErr < 0.85 then
                        local turnCap = math.min(absTurn, math.max(DRIVE_OPT.CORNER_TURN_FLOOR, absTurn * (gripLimit / estLatAcc)))
                        move.turn = move.turn >= 0 and turnCap or -turnCap
                    end
                else
                    local excess = (estLatAcc / gripLimit - 1.0) / 0.15
                    throttle = math.min(throttle, math.clamp(0.45 - excess * 0.40, 0.05, 0.45))
                end
            end
        end
        -- Friendly convoy anti-tailgate, TTC closing-speed braking, hysteretic backoff, and hull-aware overtaking.
        if not sailing then
            local backingThisTick = false
            if vehBlocker and vehBlocker.friendly then
                if d.convoyWaitId ~= vehBlocker.id then
                    local stagnantBlock = d.convoyWaitMark ~= nil
                        and (vehBlocker.stationary or vehBlocker.headOn or vehBlocker.otherBacking)
                        and flat(position, d.convoyWaitMark) < DRIVE_OPT.CONVOY_PROGRESS_DIST
                    local swaps = (stagnantBlock and d.convoyWaitId ~= nil) and ((d.convoyWaitSwaps or 0) + 1) or 0
                    d.convoyWaitId = vehBlocker.id
                    d.convoyWaitSwaps = swaps
                    if swaps < DRIVE_OPT.CONVOY_STAGNANT_SWAPS then
                        d.convoyWaitTimer = 0.0
                        d.convoyWaitMark = position
                    end
                    d.convoyEscalate = false
                elseif not d.convoyWaitMark then
                    d.convoyWaitMark = position
                elseif (d.convoyBackTimer or 0.0) <= 0.0
                    and flat(position, d.convoyWaitMark) >= DRIVE_OPT.CONVOY_PROGRESS_DIST
                    and ((position.x - d.convoyWaitMark.x) * fwdX + (position.z - d.convoyWaitMark.z) * fwdZ) >= DRIVE_OPT.CONVOY_PROGRESS_DIST * 0.5 then
                    d.convoyWaitTimer = 0.0
                    d.convoyWaitSwaps = 0
                    d.convoyWaitMark = position
                    d.convoyEscalate = false
                end
            elseif (d.convoyBackTimer or 0.0) <= 0.0 then
                d.convoyWaitTimer = 0.0
                d.convoyWaitId = nil
                d.convoyWaitSwaps = 0
                d.convoyWaitMark = nil
                d.convoyEscalate = false
            end
            local convoyBudgetLeft = (d.convoyWaitTimer or 0.0) < DRIVE_OPT.CONVOY_WAIT_MAX
            if vehBlocker and vehBlocker.friendly and vehBlocker.yieldBack and convoyBudgetLeft
                and (d.convoyBackTimer or 0.0) <= 0.0
                and sampleRearClearance(d, position, fwdX, fwdZ, backSlopeY) >= 1.6 then
                d.convoyBackTimer = DRIVE_OPT.CONVOY_BACK_DURATION
                d.convoyBackTurn = vehBlocker.turnAway
                d.convoyBackId = vehBlocker.id
            end
            if (d.convoyBackTimer or 0.0) > 0.0 then
                d.convoyBackTimer -= deltaTime
                local friendlyBlocked = vehBlocker ~= nil and vehBlocker.friendly
                    and (vehBlocker.stationary or vehBlocker.headOn or vehBlocker.otherBacking or vehBlocker.yieldBack)
                local sameStillAhead = friendlyBlocked
                    and (d.convoyBackId == nil or vehBlocker.id == d.convoyBackId)
                local stillBlocked = sameStillAhead
                    and vehBlocker.gap < DRIVE_OPT.CONVOY_CLEAR_GAP
                if (not stillBlocked) or sampleRearClearance(d, position, fwdX, fwdZ, backSlopeY) < 1.3 then
                    d.convoyBackTimer = 0.0
                    d.convoyBackId = nil
                    d.convoyBackTurn = nil
                    local stagnantSwap = friendlyBlocked and (d.convoyWaitSwaps or 0) > 0
                        and d.convoyWaitMark ~= nil
                        and flat(position, d.convoyWaitMark) < DRIVE_OPT.CONVOY_PROGRESS_DIST
                    if not sameStillAhead and not stagnantSwap then
                        d.convoyWaitTimer = 0.0
                        d.convoyWaitId = nil
                        d.convoyWaitSwaps = 0
                        d.convoyWaitMark = nil
                        d.convoyEscalate = false
                    end
                else
                    backingThisTick = true
                    convoyYieldBacking = true
                    convoyYieldTurn = d.convoyBackTurn or (vehBlocker and vehBlocker.turnAway)
                    throttle = -0.75
                    move.turn = -(d.convoyBackTurn or 1.0) * 0.85
                    d.convoyWaitTimer = (d.convoyWaitTimer or 0.0) + deltaTime
                    if d.convoyWaitTimer < DRIVE_OPT.CONVOY_WAIT_MAX then
                        d.progressTimer, d.progressMark = 0.0, position
                    else
                        d.convoyBackTimer = 0.0
                        d.convoyBackId = nil
                        d.convoyBackTurn = nil
                        d.convoyEscalate = true
                        d.convoyEscalateId = vehBlocker.id
                        d.convoyEscalateMark = d.convoyWaitMark or position
                        d.convoyWaitTimer = 0.0
                        d.convoyWaitMark = position
                        d.blockedWait = DRIVE_OPT.BLOCKED_WAIT_MAX
                        d.progressTimer = progPeriod + 0.1
                        d.progressMark = position
                    end
                    Stats.Add("driveConvoyYields")
                end
            end
            if not backingThisTick and (d.convoyBackTimer or 0.0) <= 0.0 and vehBlocker then
                if vehBlocker.friendly then
                    if vehBlocker.stationary or vehBlocker.headOn or vehBlocker.otherBacking then
                        -- Pick the clearer open lane around a stopped friendly, preferring the side away from its hull on ties.
                        local awaySign = vehBlocker.turnAway or 1.0
                        local awayClear = awaySign > 0 and leftClear or rightClear
                        local openSide = math.max(leftClear, rightClear)
                        local passSign = nil
                        if not vehBlocker.headOn and vehBlocker.gap >= DRIVE_OPT.CONVOY_OVERTAKE_GAP
                            and openSide >= DRIVE_OPT.CONVOY_OVERTAKE_SIDE then
                            if awayClear >= DRIVE_OPT.CONVOY_OVERTAKE_SIDE and awayClear >= openSide - 1.5 then
                                passSign = awaySign
                            else
                                passSign = leftClear >= rightClear and 1.0 or -1.0
                            end
                        end
                        if passSign and throttle > 0 and (d.convoyWaitTimer or 0.0) < DRIVE_OPT.CONVOY_WAIT_MAX then
                            move.turn = math.clamp(passSign * 0.92, -1, 1)
                            throttle = math.min(throttle, 0.48)
                            d.convoyWaitTimer = (d.convoyWaitTimer or 0.0) + deltaTime
                            Stats.Add("driveConvoyOvertakes")
                        elseif vehBlocker.gap < vehBlocker.safeGap then
                            if fwdSpeed > 0.8 then
                                throttle = -math.clamp(0.35 + vehBlocker.closingSpd * 0.18, 0.35, 1.0)
                            else
                                throttle = 0.0
                            end
                            d.convoyWaitTimer = (d.convoyWaitTimer or 0.0) + deltaTime
                            if d.convoyWaitTimer < DRIVE_OPT.CONVOY_WAIT_MAX then
                                d.progressTimer, d.progressMark = 0.0, position
                            else
                                d.convoyEscalate = true
                                d.convoyEscalateId = vehBlocker.id
                                d.convoyEscalateMark = d.convoyWaitMark or position
                                d.convoyWaitTimer = 0.0
                                d.convoyWaitMark = position
                                d.blockedWait = DRIVE_OPT.BLOCKED_WAIT_MAX
                                d.progressTimer = progPeriod + 0.1
                                d.progressMark = position
                            end
                        elseif vehBlocker.gap > DRIVE_OPT.CONVOY_CLEAR_GAP + 2.5 then
                            d.convoyWaitTimer = 0.0
                            d.convoyWaitSwaps = 0
                            d.convoyWaitMark = position
                        end
                    elseif vehBlocker.gap < vehBlocker.safeGap then
                        if vehBlocker.closingSpd > 0.8 and (vehBlocker.gap < 4.5 or fwdSpeed > 2.5) then
                            throttle = -math.clamp(vehBlocker.closingSpd * 0.16, 0.25, 0.85)
                        else
                            throttle = math.min(throttle, math.clamp((vehBlocker.gap - 4.0) / 5.5, 0.0, 0.55))
                        end
                        d.convoyWaitTimer = 0.0
                        d.convoyWaitSwaps = 0
                        d.convoyWaitMark = position
                    else
                        d.convoyWaitTimer = 0.0
                        d.convoyWaitSwaps = 0
                        d.convoyWaitMark = position
                    end
                else
                    d.convoyWaitTimer = 0.0
                    d.convoyWaitId = nil
                    d.convoyWaitSwaps = 0
                    d.convoyWaitMark = nil
                    d.convoyEscalate = false
                    if vehBlocker.gap < 3.6 and fwdSpeed > 1.2 then
                        throttle = -math.clamp(0.35 + vehBlocker.closingSpd * 0.18, 0.35, 0.90)
                        move.turn = math.clamp(move.turn + vehBlocker.turnAway * 0.75, -1, 1)
                    end
                end
            elseif not backingThisTick and not vehBlocker and (d.convoyBackTimer or 0.0) <= 0.0 then
                d.convoyWaitTimer = 0.0
                d.convoyWaitId = nil
                d.convoyWaitSwaps = 0
                d.convoyWaitMark = nil
                d.convoyEscalate = false
            end
        else
            d.convoyWaitTimer = 0.0
            d.convoyWaitId = nil
            d.convoyWaitSwaps = 0
            d.convoyWaitMark = nil
            d.convoyBackTimer = 0.0
            d.convoyBackId = nil
            d.convoyBackTurn = nil
            d.convoyEscalate = false
        end
        move.forward = throttle
    else
        d.sailTurn = 0.0
    end
    d.lastThrottle = move.forward or 0.0
    -- (Diagnostics: whether the hull's nose actually swings toward the requested direction, forward and in reverse.)
    local intent = move.turn
    applySteering(bot, d, v, deltaTime)
    local nowHeading = math.atan2(fwdX, fwdZ)
    if d.lastIntent and math.abs(d.lastIntent) > 0.5 and d.lastHeading and not d.watercraft then
        local turned = wrapPi(nowHeading - d.lastHeading)
        if math.abs(turned) > 0.003 then
            local mode = d.lastMode or "forward"
            local kind = d.typeName:find("UniversalCarrier", 1, true) and "carrier" or d.tracked and "tracked" or "wheeled"
            local expectedNeg
            if mode == "reverse" and d.lastReverseGoal then
                expectedNeg = d.lastReverseGoal > 0
            else
                expectedNeg = (mode == "reverse") and (d.lastIntent < 0) or (d.lastIntent > 0)
            end
            local agreed = ((turned < 0) == expectedNeg)
            Stats.Add((agreed and "steerAgree_" or "steerAgainst_") .. kind .. "_" .. mode)
        end
    end
    d.lastIntent, d.lastHeading = intent, nowHeading
    local yieldBacking = d.reverseTimer <= 0 and convoyYieldBacking
    d.lastMode = (d.reverseTimer > 0 or yieldBacking) and "reverse" or d.pivotTimer > 0 and "pivot" or "forward"
    d.lastReverseGoal = d.reverseTimer > 0 and d.reverseTurn
        or (yieldBacking and convoyYieldTurn) or nil

    -- Progress for the stuck exit: route used up, 3 m closer to the goal than ever, within 15 m of it, 2+ waypoints and
    -- 6 m since the last mark, or (a crew) 6 m driven. A new goal resets the best; fighting from a stop doesn't count.
    if not d.fighting then
        d.stuckTimer += deltaTime
    end
    local movedFromMark = d.stuckMark and flat(position, d.stuckMark) or 0
    if not d.goalMark or flat(d.goal, d.goalMark) > 10 then
        d.goalMark, d.bestGoal = d.goal, goalDistance
        -- Don't reset stuckTimer when a moving enemy tank shifts the hunt goal while our hull hasn't moved at all!
        if movedFromMark >= 1.5 or d.reverseCount == 0 then
            d.stuckTimer = 0.0
        end
    end
    local routeDone = (d.path ~= nil and d.waypoint > #d.path and (#d.path > 0 or d.areaCut == true))
        or (d.holdingClosest == true and not outsideBounds)
    -- Require actual hull displacement (> 2.5 m) before crediting `closer` (prevents an approaching enemy tank from
    -- endlessly resetting `d.holds = 0` on a physically wedged tank in a trench!).
    local closer = movedFromMark > 2.5 and (goalDistance < d.bestGoal - 3 or goalDistance < 15)
    if closer or not d.stuckMark then
        d.bestGoal = goalDistance
    end
    local routeAdvanced = d.waypoint > d.markWaypoint + 1 and movedFromMark > 6
    local deckMoving = sailing and (d.deckPath ~= nil or d.exitPoint ~= nil or d.shipClearPoint ~= nil) and movedFromMark > 4
    if not d.routeStuck and (routeDone or not d.stuckMark or closer or routeAdvanced or deckMoving or (d.crew and movedFromMark > 6)) then
        d.markWaypoint, d.creepReverses = d.waypoint, 0
        if d.stuckMark and not routeDone then
            d.holds = 0 -- drove on: free again
            d.lastTry = false
        end
        d.stuckMark, d.stuckTimer = position, 0.0
    end

    -- A trace of drivers in trouble (a failed reverse, or 8 s without progress), every 2 s.
    d.traceTimer -= deltaTime
    if d.traceTimer <= 0 and (d.reverseCount > 0 or d.stuckTimer > 8) then
        d.traceTimer = 2.0
        local ax = steerAxes[v.id or bot.name]
        local effTurn = (ax and ax.known and ax.strafe) and move.strafe or move.turn
        local axTag = (ax and ax.known and ax.strafe) and "(S)" or ""
        Log.Limited("drive trace", string.format("%s driving the %s at [%.1f, %.1f]: %.1f m/s, heading %.0f deg, off by %.0f deg, throttle %.1f, turn %.2f%s, waypoint %d/%d %.0f m away, goal %.0f m (best %.0f), %.0f s without progress, %d failed reverse(s)%s",
            bot.name, d.typeName, position.x, position.z, math.sqrt(v.velocityX ^ 2 + v.velocityZ ^ 2), math.deg(heading), math.deg(error),
            move.forward, effTurn, axTag, d.waypoint, d.path and #d.path or 0, flat(position, target), goalDistance, d.bestGoal, d.stuckTimer,
            d.reverseCount, d.reverseTimer > 0 and ", reversing" or d.pivotTimer > 0 and ", pivoting" or ""))
    end

    -- Out when a 4th reverse in a row is due (3 failed) or after 25 s without progress; the vehicle is left alone for 5 minutes.
    if d.reverseCount >= 4 or d.stuckTimer > 25 then
        -- A crew holds still for 20 s instead (a stuck tank as a gun position), twice; a third time it gets out.
        -- Never hold motionless on water while sailing (watercraft have no stationary tank turret mission offshore).
        if d.crew and not sailing and d.holds < 2 then
            d.holds += 1
            d.holdTimer, d.stuckTimer, d.reverseCount, d.reverseTimer, d.pivotTimer, d.progressTimer = 20.0, 0.0, 0, 0.0, 0.0, 0.0
            d.convoyBackTimer, d.convoyBackId, d.convoyBackTurn = 0.0, nil, nil
            d.convoyWaitTimer, d.convoyWaitId, d.convoyWaitSwaps, d.convoyWaitMark = 0.0, nil, 0, nil
            d.convoyEscalate, d.convoyEscalateId, d.convoyEscalateMark = false, nil, nil
            move.forward, move.turn = 0, 0
            Stats.Add("crewHolds")
            Log.Limited("crew hold", string.format("%s's %s stuck at [%.1f, %.1f] - holding 20 s (%d/2)", bot.name, d.typeName,
                position.x, position.z, d.holds))
            return
        end
        -- The spot is a trap (VehicleTraps: kept per map, blocked for later routes). The first time: one more go round it
        -- - backed out, the trap blocked, a new route - before the crew gets out.
        local onShipDeck, deckSurf = isOnShipDeckArea(d, position)
        if not sailing and not onShipDeck then -- (spots on water or HQ ship decks are not land route traps)
            VehicleTraps.Note(position, d.typeName)
        end
        if not d.lastTry then
            d.lastTry = true
            d.stuckTimer, d.reverseCount, d.progressTimer, d.repathTimer = 0.0, 0, 0.0, 0.0
            d.convoyBackTimer, d.convoyBackId, d.convoyBackTurn = 0.0, nil, nil
            d.convoyWaitTimer, d.convoyWaitId, d.convoyWaitSwaps, d.convoyWaitMark = 0.0, nil, 0, nil
            d.convoyEscalate, d.convoyEscalateId, d.convoyEscalateMark = false, nil, nil
            d.path = nil
            Stats.Add("driveLastTries")
            Log.Limited("drive last try", string.format("%s's %s stuck at [%.1f, %.1f] - a new route round it before getting out", bot.name,
                d.typeName, position.x, position.z))
            return
        end
        -- Never abandon an amphibious tank in deep surf on the first attempts: switch back to water sailing onto dry beach.
        if d.amphibious and not sailing and inWaterHull(position, 0.7) and canSurfReswimRetry(d, position) then
            local bailSurf = Water.Surface(position)
            local bailDepth = bailSurf and Water.Depth(position.x, bailSurf, position.z) or 0.0
            local bailTeam = bot.player and bot.player.teamId
            local bailDry = ((not bailSurf or bailDepth < 0.7) and (Water.OnLand(position) and true or false)
                or nearDryMesh(position, bailSurf, DRIVE_OPT.BOAT_HULL_SNAP_MAX, bailTeam)) and true or false
            if not isDryOnMesh(position, bailSurf, bailDepth, bailDry) then
                d.surfReswimTries = (d.surfReswimTries or 0) + 1
                d.surfReswimOrigin = d.surfReswimOrigin or position
                d.ashore, d.sailed, d.forceSail, d.surfReswim = false, true, false, true
                d.exitAstern, d.exitPoint, d.exitDrop = false, nil, false
                clearLandingState(d)
                d.sailFrom, d.sailStart = position, Clock.now
                d.pathFailures, d.routeStuck, d.stuckTimer, d.reverseCount, d.path, d.lastTry, d.holds = 0, false, 0.0, 0, nil, false, 0
                Stats.Add("amphibiansWaterBailSaved")
                Log.Limited("boat course", string.format("%s's %s stuck in water at [%.1f, %.1f, %.1f] - sailing ashore instead of bailing",
                    bot.name, d.typeName, position.x, position.y, position.z))
                return
            end
        end
        -- An amphibian still on its ship's deck (within 8 m over the water): off the deck's edge instead of bailing (a
        -- "ready" route there can run into the rail). During DECK_FAIL_COOLDOWN after a blocked ramp, wait for cooldown.
        if onShipDeck then
            if canDeckSail(d, position) then
                d.forceSail, d.ashore, d.surfReswim, d.inTime = true, false, false, BOARD_WAIT
                clearLandingState(d)
                d.pathFailures, d.routeStuck, d.stuckTimer, d.reverseCount, d.path, d.lastTry = 0, false, 0.0, 0, nil, false
                Stats.Add("amphibiansOffDeckWhenStuck")
                Log.Limited("boat course", string.format("%s's %s stuck on a deck at [%.1f, %.1f, %.1f] (%.1f m over the water) - sailing off its edge",
                    bot.name, d.typeName, position.x, position.y, position.z, position.y - deckSurf))
            else
                d.stuckTimer, d.reverseCount, d.progressTimer, d.lastTry = 0.0, 0, 0.0, false
            end
            return
        end
        Stats.Add("driveBailed")
        -- Left where it stands: passed over while it stays there (wedged), not taken again by this bot, and the bot plays
        -- on foot for the rest of this life.
        abandoned[d.vehicleId] = { at = Clock.now, position = position }
        bot.avoidVehicleId, bot.wantsVehicle = d.vehicleId, false
        release(bot, string.format("the %s is stuck at [%.1f, %.1f] (%d failed reverse(s), %.0f s without progress, %.0f m driven, goal %.0f m (best %.0f), waypoint %d of %d, last block %s) - bailing",
            d.typeName, position.x, position.z, d.reverseCount, d.stuckTimer, flat(position, d.startPosition), goalDistance, d.bestGoal,
            d.waypoint, d.path and #d.path or 0, d.lastBlock or "none"))
    end
end

-- A gun post's gunner: TankGun's gunner-seat logic each tick; out when the gun is gone, the flag is lost, or after
-- POST_IDLE s with no target. True while it mans it.
function man(bot, deltaTime, alive)
    local d = bot.drive
    local v = Vehicles.Find(d.vehicleId)
    d.inTime += deltaTime
    local flag = Points.Get(d.postFlag)
    local why = (not v or not d.vehicle or not d.vehicle.isValid) and "the gun post is gone"
        or (not bot.player.inVehicle and d.inTime > 1.5) and "not on the gun post any more"
        or (flag and not Points.Secured(flag, bot.player.teamId)) and "its flag is lost"
        or nil
    if not why and bot.player.inVehicle then
        local gunStart = Perf.Start()
        local isCannon = TankGun.IsCannonEmplacement(v.type)
        local _, _, target = TankGun.Update(bot, v, alive, deltaTime, not isCannon, true)
        -- (A gunner on a built emplacement can read kilometres from the gun and die as a deserter: log the jump.)
        local soldier = bot.player.soldier
        local at = soldier and soldier.worldTransform and soldier.worldTransform.trans
        local g = bot.tankGun
        if at and flat(at, v.position) > 50 then
            -- Off the gun before the out-of-area timer kills it, and the post left alone a while (an engine fault on
            -- built emplacements, not ours to fix).
            why = string.format("its soldier reads %.0f m from the %s", flat(at, v.position), d.typeName)
            postBarred[d.vehicleId] = Clock.now + 120
            Stats.Add("gunPostFarReleases")
            if not d.postJumpLogged then
                d.postJumpLogged = true
                local seat = bot.player.seatTransform
                Stats.Add("gunPostFarSoldier")
                Log.Limited("gun post far", string.format("%s on the %s at [%.0f, %.0f, %.0f]: soldier at [%.0f, %.0f, %.0f], seat at %s, %.1f s on it, aim sent %s / %s (before %s / %s), target %s",
                    bot.name, d.typeName, v.position.x, v.position.y, v.position.z, at.x, at.y, at.z,
                    seat and string.format("[%.0f, %.0f, %.0f]", seat.trans.x, seat.trans.y, seat.trans.z) or "none", d.inTime,
                    tostring(g and g.sentYaw), tostring(g and g.sentPitch), tostring(d.lastSentYaw), tostring(d.lastSentPitch),
                    tostring(target and target.name)))
            end
        elseif g then
            d.lastSentYaw, d.lastSentPitch = g.sentYaw, g.sentPitch
        end
        if isCannon then
            Stats.Add(target and (target.vehicle and "towableArmourTicks" or "towableSoldierTicks") or "towableIdleTicks")
        end
        Perf.Stop("tankGun", gunStart)
        d.idle = target and 0.0 or (d.idle or 0.0) + deltaTime
        Stats.Add(target and "gunPostFightTicks" or "gunPostTicks")
        if d.idle > POST_IDLE then
            why = string.format("nothing to shoot at from the %s for %.0f s", d.typeName, POST_IDLE)
            postBarred[d.vehicleId] = Clock.now + 30
        end
    end
    if why then
        release(bot, why)
        return false
    end
    return true
end

-- A passenger: sits until the driver is out, the goal is near, or the vehicle is gone.
local function ride(bot, deltaTime, alive)
    local d = bot.drive
    local v = Vehicles.Find(d.vehicleId)
    local valid = d.vehicle ~= nil and d.vehicle.isValid
    local driver = v and valid and d.vehicle:GetPlayerInEntry(0)
    d.inTime += deltaTime
    -- A rider works its seat's gun if it has one (a halftrack's MG, a tank's top gun).
    -- (A plane's gunner seat: Flying's air gunner - enemy planes, not soldiers on foot.)
    local plane = d.typeName:find("VEH_Airplane_", 1, true) ~= nil
    if v and valid and bot.player.inVehicle then
        local gunStart = Perf.Start()
        if plane then
            Flying.Gunner(bot, d.vehicle, deltaTime)
        else
            TankGun.Update(bot, v, alive, deltaTime, true)
        end
        Perf.Stop("tankGun", gunStart) -- (TEST PERF: inside "driving")
    end
    -- (inVehicle can read false for a moment after EnterVehicle, and always for a Higgins' passengers: the seat counts.)
    local aboard = bot.player.inVehicle or (v ~= nil and valid and d.vehicle:GetPlayerInEntry(d.seat) == bot.player)
    if not aboard and d.watercraft and d.inTime > 1.5 and not d.loggedOut then
        d.loggedOut = true
        Log.Limited("boat rider out", string.format("%s: out of seat %d of the %s after %.1f s (inVehicle %s, the seat holds %s)", bot.name,
            d.seat, d.typeName, d.inTime, tostring(bot.player.inVehicle), tostring(v ~= nil and valid and d.vehicle:GetPlayerInEntry(d.seat) ~= nil)))
    end
    local boatLanded = unloads[d.vehicleId] ~= nil
    local boatDeckBound = deckBound[d.vehicleId] ~= nil
    local why = (not v or not valid) and "the vehicle is gone"
        or not aboard and d.inTime > 1.5 and "not in the vehicle any more"
        or boatLanded and "the boat landed"
        or boatDeckBound and "the amphibian is deck-bound"
    if boatLanded or boatDeckBound then
        bot.avoidVehicleId = d.vehicleId -- (not back into the beached boat or deck-bound amphibian)
        if boatLanded then
            bot.boatLandedAt = Clock.now
        end
    end
    -- The driver's seat empty for 2 s: take the wheel - unless the driver just left it stuck (the last 60 s) or the seat
    -- is refused; then out too.
    -- (Not in a plane: a gunner can't fly it - it rides it down.)
    if not why and not plane then
        -- (A boat's driver still walking to it counts: riders board first and mustn't take its wheel.)
        local claimer = d.watercraft and claims[seatKey(d.vehicleId, 0)]
        local coming = claimer and claimer ~= bot and claimer.drive and claimer.drive.vehicleId == d.vehicleId
        d.driverless = (driver or coming) and 0.0 or (d.driverless or 0.0) + deltaTime
        if d.driverless > 2 then
            d.driverless = 0.0
            local left = abandoned[d.vehicleId]
            local stuck = left ~= nil and Clock.now - left.at < 60
            if not stuck and valid and bot.player:EnterVehicle(d.vehicle, 0) then
                Log.Limited("drive in", string.format("%s moved from seat %d to the driver seat of the %s", bot.name, d.seat, d.typeName))
                d.seat, d.phase, d.repathTimer = 0, "driving", 0.0
                d.progressMark, d.startPosition = v.position, v.position
                claims[seatKey(d.vehicleId, 0)] = bot
                Stats.Add("rideTookWheel")
                return
            end
            why = stuck and "the driver left it stuck" or "the driver got out and its seat was refused"
        end
    end
    if why then
        Stats.Add("rideEnded")
        release(bot, string.format("ride in the %s over - %s (seat %s)", d.typeName, why, tostring(bot.player.controlledEntryId)))
    end
end

-- Swimming ashore (SWIM_AFTER): facing the landing point and swimming at it - Steering's walk would hold the bot back at
-- the water's edge - jumping every second while it makes no headway on the deck (the rail). Out once it has been in the
-- water and stands on land, within 6 m of the point, or after SWIM_GIVE_UP s. True while it owns the move.
local function swim(bot, transform, deltaTime)
    local d = bot.drive
    local feet = transform.trans
    d.wet = d.wet or Water.InWater(feet.x, feet.y, feet.z)
    local toLanding = flat(feet, d.landing)
    -- (Ashore only away from the ship - its flooded well deck has navmesh - and near the landing, past any islet.)
    local ashore = d.wet and flat(feet, d.from) > SWIM_SHIP_RANGE and toLanding < 40 and onLand(feet)
        and not Water.InWater(feet.x, feet.y, feet.z)
    if ashore or toLanding < 6 or Clock.now - d.start > SWIM_GIVE_UP then
        Stats.Add(ashore and "swimsLanded" or toLanding < 6 and "swimsAtPoint" or "swimsGivenUp")
        Log.Limited("swim landed", string.format("%s: swim over after %.0f s at [%.1f, %.1f, %.1f] - %s, %.0f m from the landing point",
            bot.name, Clock.now - d.start, feet.x, feet.y, feet.z, ashore and "ashore" or toLanding < 6 and "at the point" or "given up",
            toLanding))
        bot.boatLandedAt = Clock.now -- (not back to a boat at once, as a boat's riders)
        bot.drive = nil
        return false
    end
    d.traceTimer = (d.traceTimer or 0) - deltaTime
    if d.traceTimer <= 0 then
        d.traceTimer = 10.0
        Log.Limited("swim trace", string.format("%s swimming at [%.1f, %.1f, %.1f] (%s), %.0f m to the landing point, %.0f s in, %.0f m from the ship",
            bot.name, feet.x, feet.y, feet.z, d.wet and "in the water" or "still dry", toLanding, Clock.now - d.start, flat(feet, d.from)))
    end
    -- Still on deck with no headway for 3 s (the line to the landing runs into the ship): 4 s toward the first bearing
    -- with 8 m clear (else the clearest), then on for the landing.
    local fx, fz = d.landing.x - feet.x, d.landing.z - feet.z
    if d.escape and Clock.now < d.escape.untilTime then
        fx, fz = d.escape.dx, d.escape.dz
    else
        d.escape = nil
    end
    Steering.Face(bot, transform, fx, fz, deltaTime)
    bot.move.forward = 1.0
    -- Over the rail: no headway (under 0.5 m in a second) while still dry - a jump.
    d.jumpTimer -= deltaTime
    if d.jumpTimer <= 0 then
        d.jumpTimer = 1.0
        local stuck = not d.wet and flat(feet, d.lastFeet) < 0.5
        d.dryStill = stuck and (d.dryStill or 0) + 1 or 0
        if stuck then
            bot.move.jump = true
            Stats.Add("swimJumps")
        end
        if d.dryStill >= 3 and not d.escape then
            local base = math.atan2(d.landing.x - feet.x, d.landing.z - feet.z)
            local chest = vector.create(feet.x, feet.y + 1.2, feet.z)
            local best, bestFree = nil, -1
            for _, k in ipairs({ 0, 1, -1, 2, -2, 3, -3, 4 }) do
                local angle = base + k * math.pi / 4
                local dx, dz = math.sin(angle), math.cos(angle)
                local hit = RaycastManager:Raycast(chest, vector.create(chest.x + dx * 12, chest.y, chest.z + dz * 12), PROBE_FLAGS, 0.98)
                local free = hit and flat(chest, hit.position) or 12.0
                if free >= 8 then
                    best, bestFree = { dx = dx, dz = dz }, free
                    break
                elseif free > bestFree then
                    best, bestFree = { dx = dx, dz = dz }, free
                end
            end
            if best then
                best.untilTime = Clock.now + 4.0
                d.escape, d.dryStill = best, 0
                Stats.Add("swimDeckDetours")
                Log.Limited("swim detour", string.format("%s: no way to the water at [%.1f, %.1f, %.1f] for 3 s - 4 s toward open deck (%.0f m clear, %.0f deg off the landing)",
                    bot.name, feet.x, feet.y, feet.z, bestFree, math.deg(math.atan2(best.dx, best.dz) - base)))
            end
        end
        d.lastFeet = feet
    end
    return true
end

local HUNT_RANGE = 300.0
local HUNT_KEEP_HYSTERESIS = 15.0 -- m distance advantage kept by the current eligible hunt target to avoid repath thrash

-- The nearest crewed enemy armour within HUNT_RANGE of the crew's vehicle: { position, id, type, d } or nil.
local function nearestEnemyArmour(bot, d)
    local own = Vehicles.Find(d.vehicleId)
    if not own then
        return nil
    end
    local team = bot.player.teamId
    local landOnly = not d.amphibious
    local curId = d.huntId
    local best, bestD, bestRank = nil, HUNT_RANGE, math.huge
    for _, v in ipairs(Vehicles.List()) do
        if v.id ~= own.id and v.armour and (v.crewTeam == 1 or v.crewTeam == 2) and v.crewTeam ~= team then
            -- (Distance first: this runs every tick for each armour crew without a target.)
            local dist = flat(own.position, v.position)
            if dist < HUNT_RANGE then
                local rank = curId == v.id and (dist - HUNT_KEEP_HYSTERESIS) or dist
                if rank < bestRank and not Bounds.IsOutside(v.position, team)
                    and not (landOnly and (Water.IsDeep(v.position) or inWaterHull(v.position, 0.8))) then
                    best, bestD, bestRank = v, dist, rank
                end
            end
        end
    end
    return best and { position = best.position, id = best.id, type = best.type, d = bestD } or nil
end

-- Nearest secured friendly non-HQ flag inside the combat area, for AA tanks holding rear cover when no planes are active.
local function nearestFriendlyFlag(from, team)
    local best, bestD = nil, math.huge
    for _, p in ipairs(Points.List()) do
        if not Points.IsBase(p) and Points.Secured(p, team) and p.position and not Bounds.IsOutside(p.position, team) then
            local dist = flat(from, p.position)
            if dist < bestD then
                best, bestD = p.position, dist
            end
        end
    end
    return best
end

-- Each think, before the bot's on-foot movement: the trip under way. True when it owns the move this tick.
-- goal: where the order sends the bot now (it follows a changing goal).
function Driving.Update(bot, transform, goal, deltaTime, alive)
    local d = bot.drive
    if not d then
        return false
    end
    if d.phase == "swimming" then
        return swim(bot, transform, deltaTime)
    end
    if goal then
        d.goal = goal
    end
    -- An armour driver with nothing in its sights drives at enemy armour within HUNT_RANGE, not to the objective.
    -- (Not in Rush with an objective: the MCOM comes first; never overwrite a sailing amphibian's crossing goal.
    -- AA tanks never hunt heavy armour; without planes they hold near a friendly flag or their deploy area.)
    local own = (d.phase == "driving" or d.typeName == "?") and Vehicles.Find(d.vehicleId) or nil
    if d.typeName == "?" then
        syncTripType(d, own)
    end
    if d.phase ~= "driving" then
        own = nil
    end
    local rushGoal = GameMode.IsRush() and goal ~= nil
    local sailingAmphib = d.watercraft and not d.ashore
    if own and own.armour and TankGun.IsAAGun(own.type) then
        d.huntId = nil
        if not hasEnemyPlane(bot.player.teamId) then
            local fallback = d.startPosition and not Bounds.IsOutside(d.startPosition, bot.player.teamId) and d.startPosition or nil
            local hold = nearestFriendlyFlag(own.position, bot.player.teamId) or fallback
            if hold then
                d.goal = hold
            end
        end
    elseif own and own.armour and not sailingAmphib and not rushGoal and not (bot.tankGun and bot.tankGun.target) then
        local hunt = nearestEnemyArmour(bot, d)
        if hunt then
            d.goal = hunt.position
            if d.huntId ~= hunt.id then
                d.huntId = hunt.id
                Stats.Add("crewHunts")
                Log.Limited("crew hunt", string.format("%s's %s hunting enemy %s %.0f m away", bot.name, d.typeName,
                    (hunt.type or "?"):match("[^/]+$") or "?", hunt.d))
            end
        else
            d.huntId = nil
        end
    end
    if d.phase == "walking" then
        return walk(bot, transform, deltaTime)
    elseif d.phase == "manning" then
        return man(bot, deltaTime, alive or {})
    elseif d.phase == "driving" then
        drive(bot, deltaTime, alive or {})
        return true
    else
        ride(bot, deltaTime, alive or {})
        return bot.drive ~= nil
    end
end

-- The bot died or respawned: its claim and trip end.
function Driving.Forget(bot)
    if bot.drive then
        local d = bot.drive
        cancelRoute(d)
        if claims[seatKey(d.vehicleId, d.seat)] == bot then
            claims[seatKey(d.vehicleId, d.seat)] = nil
        end
        bot.drive = nil
    end
    TankGun.Forget(bot)
end

return Driving
