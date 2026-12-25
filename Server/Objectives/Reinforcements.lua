-- Squad call-ins (TONGA SquadManager API): bot squad leaders spend requisition points on
-- supply drops, smoke barrages, sector artillery, reinforcement vehicles, and V-1 / JB-2 rockets.
-- Guarded by `if not SquadManager` so the plugin remains compatible on builds without SquadManager.
-- Limited to bot-led squads (player.onlineId == 0) so human squad requisition points are untouched.

local Config = require('../../Shared/Config')
local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Points = require('Points')
local Water = require('../Movement/Water')
local Perception = require('../Combat/Perception')

local Reinforcements = {}

local CHECK_PERIOD = 8.0 -- seconds for a full sweep across bot squad leaders
local STEP_PERIOD = 0.6 -- minimum seconds between staggered leader evaluation steps
local SQUAD_COOLDOWN = 45.0 -- minimum seconds between consecutive call-ins by the same bot squad
local FAIL_COOLDOWN = 20.0 -- backoff seconds after a refused call-in
local INITIAL_TIMER = 2.0 -- initial delay seconds after level load
local INITIAL_STATUS_LOG_TIMER = 15.0 -- initial delay seconds before first status summary
local STATUS_LOG_PERIOD = 45.0 -- seconds between periodic status summaries
local MAX_SQUAD_ID = 64

local SKY_START_OFFSET = 1.5 -- meters above ground for sky clearance ray origin
local SKY_CHECK_HEIGHT = 45.0 -- meters upward to confirm open sky
local WALK_LINE_HEIGHT = 1.15 -- chest-height meters for supply reachability ray
local PROBE_REACH = 0.98 -- raycast fraction threshold
local DEEP_WATER_DEPTH = 1.2 -- meters of water depth treated as impassable
local SNAP_UP_OFFSET = 1.0 -- meters above query point for initial navmesh snap
local SNAP_MAX_FLAT = 12.0 -- max horizontal drift in meters accepted from navmesh snap
local SNAP_SCAN_STEP = 4.0 -- downward scan increment in meters for elevated flag markers
local SNAP_SCAN_MAX = 12.0 -- max downward scan depth in meters
local GROUND_SUPPORT_DEPTH = 2.5 -- max downward distance in meters to confirm local ground contact when navmesh snap misses
local SNAP_DROP_PROBES_SHORT = 2 -- max NavMesh:Snap calls when allowDropScan is false (primary plus one downward step)

local ARTILLERY_COST_SPLIT = 12000 -- cost threshold separating smoke from sector artillery
local HEAVY_VEHICLE_COST_SPLIT = 15000 -- cost threshold separating light from heavy vehicles
local ROCKET_BLAST_RADIUS = 30.0 -- meters
local ARTILLERY_BLAST_RADIUS = 24.0 -- meters
local ROCKET_FRIENDLY_CLEAR = 36.0 -- meters (includes arrival-delay safety margin)
local ARTILLERY_FRIENDLY_CLEAR = 31.0 -- meters (includes arrival-delay safety margin)
local ROCKET_MIN_ENEMIES = 3
local ARTILLERY_MIN_ENEMIES = 2

local SMOKE_MIN_RANGE = 22.0 -- meters
local SMOKE_CLUSTER_MAX_RANGE = 95.0 -- meters
local SMOKE_CONTACT_MAX_RANGE = 85.0 -- meters
local SMOKE_FLAG_MIN_RANGE = 25.0 -- meters
local SMOKE_FLAG_MAX_RANGE = 220.0 -- meters
local SMOKE_CLUSTER_RADIUS = 18.0 -- meters
local SMOKE_CONTACT_FRAC = 0.58 -- interpolation fraction toward lone enemy contact

local SUPPLY_MAX_DY = 2.2 -- max vertical delta in meters from leader
local SUPPLY_MAX_DIST = 16.0 -- max horizontal distance in meters from leader
local SUPPLY_ENEMY_CLEAR = 20.0 -- min enemy clearance in meters for immediate drop
local SUPPLY_ENEMY_NEAR = 30.0 -- enemy proximity penalty radius in meters
local SUPPLY_MATE_RADIUS = 25.0 -- teammate bonus radius in meters
local SUPPLY_FLAG_ENEMY_CLEAR = 28.0 -- min enemy clearance in meters at fallback held flag
local VEHICLE_NEAR_OFFSET = 12.0 -- meters from leader for fallback vehicle spot

-- Item states from TONGA's SquadManager: 0 Disabled, 1 Idle, 2 Reserved, 3 InUse, 4 CoolDown (ready = idle and affordable).
local STATE_DISABLED = 0
local STATE_IDLE = 1
local ARTILLERY_PROMOTE_FRAC = 0.75 -- fraction of artillery cost that promotes a smoke goal to artillery
local ARTILLERY_DEFAULT_COST = 17750
local FALLBACK_MIN_COST_FRAC = 0.40 -- min cost ratio for fallback when desired item is cooling or capped

local MANUAL_STRIKE_DIST = 45.0 -- meters ahead of requester for manual artillery or rocket
local MANUAL_NEAR_DIST = 20.0 -- meters ahead of requester for manual supply, smoke, or vehicle
local MAX_STATUS_LINES = 6
local MAX_COMMAND_SEARCHES = 3 -- max tactical pickTarget() attempts in one dead-requester Command() call
local MAX_TARGET_SEARCHES_PER_TICK = 1 -- max leaders running pickTarget() ray/snap searches in one tick
local MAX_SEARCH_SNAPS = 24 -- max NavMesh:Snap calls per pickTarget() search
local MAX_SEARCH_RAYS = 32 -- max RaycastManager:Raycast calls per pickTarget() search
local VEHICLE_LEADER_RESERVE_SNAPS = 12 -- snaps reserved for leader-nearby fallback (five 2-snap centers plus one 2-snap offset)
local VEHICLE_LEADER_RESERVE_RAYS = 12 -- rays reserved for leader-nearby fallback in vehicle targeting
local CLUSTER_FLAG_RESERVE_SNAPS = 8 -- snaps reserved for enemy-flag fallback so cluster misses cannot starve flag cursors (two 4-snap drop scans)
local CLUSTER_FLAG_RESERVE_RAYS = 8 -- rays reserved for enemy-flag fallback so cluster misses cannot starve no-navmesh flag cursors (four 2-ray slots)
local MAX_CLUSTER_CANDIDATES = 4 -- max top enemy clusters validated with sky/ground probes in findEnemyCluster
local MAX_CLUSTER_SEED_TRIES = 2 -- max sky probes per cluster neighborhood before advancing to another cluster
local CLUSTER_DEDUP_RADIUS_FRAC = 0.5 -- fraction of blastRadius used to group nearby cluster seeds

local SKY_FLAGS = bit32.bor(
    RayCastFlags.CheckDetailMesh,
    RayCastFlags.DontCheckWater,
    RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter,
    RayCastFlags.DontCheckPhantoms
)

local OPEN_SKY_OFFSETS = {
    { 2.5, 0.0 },
    { -2.5, 0.0 },
    { 0.0, 2.5 },
    { 0.0, -2.5 },
    { 6.0, 0.0 },
    { -6.0, 0.0 },
    { 0.0, 6.0 },
    { 0.0, -6.0 },
    { 9.0, 9.0 },
    { -9.0, -9.0 },
}

local ROLE_CYCLE = {
    supplydrop = "smoke",
    smoke = "artillery",
    vehicle_light = "artillery",
    artillery = "vehicle_heavy",
    vehicle_heavy = "rocket",
    rocket = "artillery",
}

local INITIAL_GOAL_ORDERS = {
    { "rocket", "artillery", "vehicle_heavy", "smoke", "supplydrop" }, -- mod 0: rocket saver
    { "supplydrop", "smoke", "artillery", "vehicle_light" }, -- mod 1: early supply then smoke
    { "artillery", "smoke", "vehicle_light", "supplydrop" }, -- mod 2: sector artillery
    { "vehicle_heavy", "vehicle_light", "artillery", "smoke", "supplydrop" }, -- mod 3: heavy vehicle
    { "smoke", "artillery", "supplydrop" }, -- mod 4: smoke screen
    { "supplydrop", "vehicle_light", "smoke", "artillery" }, -- mod 5: early supply then light vehicle
}

local SMOKE_ENEMY_FRACS = { 0.58, 0.45, 0.72 }
local SMOKE_FLAG_FRACS = { 0.65, 0.50, 0.78 }
local SMOKE_SEARCH_PHASES = #SMOKE_ENEMY_FRACS + #SMOKE_FLAG_FRACS + 1 -- enemy fracs, flag fracs, lone contact

local SUPPLY_OFFSETS = {
    { -6.0, 0.0 },
    { -8.0, 0.0 },
    { -8.0, 4.5 },
    { -8.0, -4.5 },
    { -4.0, 6.0 },
    { -4.0, -6.0 },
    { -11.0, 4.0 },
    { -11.0, -4.0 },
    { 3.5, 6.0 },
    { 3.5, -6.0 },
}

local VEHICLE_NEAR_ANGLES = { 3.14, 2.2, -2.2, 0.0 }
local FALLBACK_ROLES = { "artillery", "vehicle_heavy", "vehicle_light", "smoke" }

-- Combined-arms live operation timings and tactical surge thresholds (packed in one table for LuaJIT upvalue budget).
local OP_CFG = {
    MAX_OPS = 24,
    DEDUP_WINDOW = 2.0,
    HUMAN_POLL_PERIOD = 1.0,
    HUMAN_PREV_MAX_AGE = 3.0, -- s; discard stale human requisition snapshot when leader left or was absent
    HUMAN_AIM_MIN_DIST = 12.0, -- m; min distance from human leader to aim-cone flag
    HUMAN_AIM_MIN_DOT = 0.45,
    HUMAN_AIM_MAX_DIST = 260.0,
    HUMAN_AIM_DIST_PENALTY = 0.0015, -- score penalty per meter in human forward aim cone
    HUMAN_AIM_CONTESTED_BONUS = 0.08, -- tie-break bonus for contested flag in human aim cone
    HUMAN_NEAR_FLAG_DIST = 140.0,
    HUMAN_FALLBACK_AHEAD = 45.0,
    HUMAN_SMOKE_AHEAD_FRAC = 0.7, -- fraction of HUMAN_FALLBACK_AHEAD when inferring off-flag human smoke
    HUMAN_MIN_DROP_FRAC = 0.85,
    HUMAN_STATE_MIN_DROP_FRAC = 0.80, -- slight floor extension for score gain when an untainted catalog transition confirms the item
    HUMAN_MAX_DROP_FRAC = 1.0,
    HUMAN_STATE_CUE_BONUS = 0.20, -- tie-break bonus for an untainted catalog state/inUse transition
    STATE_RESERVED = 2,
    STATE_INUSE = 3,
    STATE_COOLDOWN = 4,
    SAME_SQUAD_PUSH_BONUS = 0.4, -- PushSignal rank boost for the calling squad's own op
    ARTY_CALLER_SAFE = 28.0, -- m; outside 24 m blast radius for caller self-safety (BFV friendly arty deals 0 HP to teammates)
    ROCKET_CALLER_SAFE = 35.0, -- m; outside 30 m blast radius for caller self-safety on V-1 / JB-2
    ARTY_CORE_RADIUS = 12.0, -- m; avoid wasting arty on a flag already overrun by friendlies
    STAGE_MIN_DIST = 15.0, -- m; friendlies in [15, 110] m are staged to surge with the barrage
    STAGE_MAX_DIST = 110.0,
    ROCKET_STAGE_RING = 28.0, -- m; non-caller V-1 incoming staging ring before t = surgeStart
    ROCKET_INSIDE_EXEMPT = 24.0, -- m; teammates already inside this radius keep fighting instead of freezing
    STAGE_HYST = 3.0, -- m; hysteresis outside stageRing to prevent 30 Hz sprint/hold oscillation
    CALLER_RETREAT_MARGIN = 4.0, -- m; extra clearance beyond stageRing when backing caller out of blast core
    RETREAT_EXIT_PAD = 1.0, -- m; extra clearance past stageRing before exiting blast retreat hysteresis
    RETREAT_REPICK_COOLDOWN = 0.75, -- s; throttle between caller blast-retreat fan repicks on stuck/cornered
    RETREAT_TOL = 2.0, -- m; target drift, arrival, and snap-accept slack for caller blast retreat
    RETREAT_MIN_GAIN = 1.0, -- m; minimum outward distance gain required for fallback retreat candidate
    P0_FLAG_MAX_SNAPS = 8, -- max NavMesh:Snap calls Priority 0 assault-flag probing may consume so findEnemyCluster keeps budget
    P0_FLAG_MAX_RAYS = 12, -- max RaycastManager:Raycast calls Priority 0 assault-flag probing may consume
    CLUSTER_MIN_PROBES = 4, -- minimum snaps and rays retained for findEnemyCluster when reserving fallback flag probes
    SMOKE_DEFENDER_ANCHOR_DIST = 65.0, -- m; max distance from target flag to anchor defender-line smoke to the flag
    P0_ENEMY_W = 90.0,
    P0_ASSIGNED_W = 120.0,
    P0_CONTESTED_W = 60.0,
    P0_STAGING_W = 25.0,
    P0_STAGING_CAP = 6,
    P0_STACKED_PEN = 200.0,
    P0_DIST_W = 0.15,
    P0_MAX_CANDS = 2,
    FB_ENEMY_W = 100.0,
    FB_ASSIGNED_W = 110.0,
    FB_CONTESTED_W = 50.0,
    FB_STAGING_W = 20.0,
    FB_STAGING_CAP = 6,
    FB_STACKED_PEN = 180.0,
    FB_DIST_W = 0.10,
    SMOKE_ASSIGNED_W = 160.0,
    SMOKE_STRIKE_W = 140.0,
    SMOKE_CONTESTED_W = 45.0,
    SMOKE_PHASE_FLAG_OFFSET = 100, -- cursor key offset separating useFlagFirst=true vs false smoke phases
    ROLES = {
        smoke = {
            priority = 1,
            surgeStart = 1.5, activeEnd = 24.0, exploitEnd = 27.0,
            attachDist = 115.0,
            wIncoming = 0.80, wActive = 1.00, wExploit = 0.55,
        },
        artillery = {
            priority = 2,
            surgeStart = 2.5, activeEnd = 18.0, exploitEnd = 28.0,
            attachDist = 65.0,
            wIncoming = 0.85, wActive = 1.20, wExploit = 1.00,
        },
        rocket = {
            priority = 3,
            surgeStart = 7.0, activeEnd = 10.5, exploitEnd = 25.0,
            attachDist = 70.0,
            wIncoming = 0.95, wActive = 1.35, wExploit = 1.35,
        },
    },
}

-- Combined-arms live operation registry and human call-in detector state (cleared on Reset).
local ops = {
    list = {},
    humanPrev = {},
    humanPrevKeyById = {},
    teamCalls = {},
    callSeq = 0,
    humanDrops = {},
    humanClaimed = {},
    humanTouched = {},
    humanTimer = 0.0,
    prunedAt = -1.0,
    pushOut = {},
}

local timer = INITIAL_TIMER
local leaderCursor = 1
local statusLogTimer = INITIAL_STATUS_LOG_TIMER
local sweepCatalogSeen = 0
local sweepTopPts = -1
local sweepTopInfo = "none"
local lastCatalogSeen = 0
local lastTopPts = -1
local lastTopInfo = "none"
local squadGoals = {} -- "team:squad" -> desired role string
local squadNextTry = {} -- "team:squad" -> Clock.now timestamp
local loggedCatalog = {} -- teamId -> true once faction items have been logged
local vehicleFlagProbe = {} -- teamId -> { index, key, offset } for resumable vehicle flag probing
local vehicleNearCursor = {} -- "team:squad" -> 0-based offset cursor for leader-nearby vehicle probing
local searchCursors = {} -- "team:squad:role" -> { flagIdx, flagKey, offIdx } for resumable pickTarget flag/offset sweeps
local airVehicleCache = {} -- controllableType -> boolean cache for airplane detection
local lastBots = nil -- latest bots list passed to Reinforcements.Update, used by Command()
local searchBudget = { snaps = 0, rays = 0 } -- reused per-search probe budget in pickTarget()

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

local function isValidTeam(teamId)
    return teamId == 1 or teamId == 2
end

local function squadKey(teamId, squadId)
    return tostring(teamId) .. ":" .. tostring(squadId)
end

local function searchCursorKey(teamId, squadId, role)
    return tostring(teamId) .. ":" .. tostring(squadId or 0) .. ":" .. tostring(role)
end

local function getSearchCursor(teamId, squadId, role)
    local key = searchCursorKey(teamId, squadId, role)
    local cur = searchCursors[key]
    if not cur then
        cur = { flagIdx = 0, flagKey = nil, offIdx = 0 }
        searchCursors[key] = cur
    end
    return cur
end

local function resetSearchCursor(cur)
    if cur then
        cur.flagIdx = 0
        cur.flagKey = nil
        cur.offIdx = 0
    end
end

local function clearSearchCursor(teamId, squadId, role)
    resetSearchCursor(searchCursors[searchCursorKey(teamId, squadId, role)])
end

local function byCostAsc(a, b)
    return (a.cost or 0) < (b.cost or 0)
end

local function byPtsDesc(a, b)
    return a.pts > b.pts
end

local function byClusterCountDesc(a, b)
    return a.count > b.count
end

local function byScoreDesc(a, b)
    return a.score > b.score
end

local kindLowerCache = {}

local function normalizeKind(raw)
    if type(raw) ~= "string" or raw == "" then
        return ""
    end
    local cached = kindLowerCache[raw]
    if cached ~= nil then
        return cached
    end
    cached = string.lower(raw)
    kindLowerCache[raw] = cached
    return cached
end

function Reinforcements.Reset()
    timer = INITIAL_TIMER
    leaderCursor = 1
    statusLogTimer = INITIAL_STATUS_LOG_TIMER
    sweepCatalogSeen = 0
    sweepTopPts = -1
    sweepTopInfo = "none"
    lastCatalogSeen = 0
    lastTopPts = -1
    table.clear(kindLowerCache)
    lastTopInfo = "none"
    squadGoals = {}
    squadNextTry = {}
    loggedCatalog = {}
    vehicleFlagProbe = {}
    vehicleNearCursor = {}
    searchCursors = {}
    airVehicleCache = {}
    lastBots = nil
    ops.list = {}
    ops.humanPrev = {}
    ops.humanPrevKeyById = {}
    ops.teamCalls = {}
    ops.callSeq = 0
    ops.humanDrops = {}
    ops.humanClaimed = {}
    ops.humanTouched = {}
    ops.humanTimer = 0.0
    ops.prunedAt = -1.0
    ops.pushOut = {}
end

local function opPhase(op, now)
    if now < op.calledAt - 1.0 or now >= op.endAt then
        return nil
    end
    if now < op.surgeAt then
        return "incoming"
    end
    if now < op.activeEndAt then
        return "active"
    end
    return "exploit"
end

local function pruneOps(now)
    if ops.prunedAt == now then
        return
    end
    ops.prunedAt = now
    local list = ops.list
    for i = #list, 1, -1 do
        local op = list[i]
        if now >= op.endAt or now < op.calledAt - 1.0 then
            table.remove(list, i)
        end
    end
end

local function findPointByKey(flagKey)
    if flagKey == nil then
        return nil
    end
    if Points.Get then
        return Points.Get(flagKey)
    end
    local pts = Points.List and Points.List() or {}
    for i = 1, #pts do
        if pts[i].key == flagKey then
            return pts[i]
        end
    end
    return nil
end

local function attachFlagKey(role, teamId, target, preferredFlagKey)
    local cfg = OP_CFG.ROLES[role]
    if not cfg or not target then
        return nil
    end
    local maxD = cfg.attachDist
    if preferredFlagKey ~= nil then
        local pref = findPointByKey(preferredFlagKey)
        if pref and Points.IsCapturable(pref) and not Points.IsBase(pref)
            and (not Points.Secured(pref, teamId) or pref.contested)
            and pref.position and flat(pref.position, target) <= maxD then
            return pref.key
        end
    end
    local pts = Points.List and Points.List() or {}
    local bestKey, bestDist = nil, math.huge
    for i = 1, #pts do
        local p = pts[i]
        if p and p.key ~= nil and p.position and Points.IsCapturable(p) and not Points.IsBase(p)
            and (not Points.Secured(p, teamId) or p.contested) then
            local d = flat(p.position, target)
            if d <= maxD and d < bestDist then
                bestDist = d
                bestKey = p.key
            end
        end
    end
    return bestKey
end

local function registerOp(role, teamId, squadId, callerId, isHuman, target, preferredFlagKey)
    local cfg = OP_CFG.ROLES[role]
    if not cfg or not isValidTeam(teamId) or not target then
        return
    end
    local now = Clock.now
    pruneOps(now)
    local list = ops.list
    for i = 1, #list do
        local existing = list[i]
        if existing.teamId == teamId and existing.squadId == squadId and existing.role == role
            and (now - existing.calledAt) < OP_CFG.DEDUP_WINDOW then
            return
        end
    end
    if #list >= OP_CFG.MAX_OPS then
        table.remove(list, 1)
    end
    local flagKey = attachFlagKey(role, teamId, target, preferredFlagKey)
    local op = {
        role = role,
        teamId = teamId,
        squadId = squadId or 0,
        callerId = callerId,
        isHuman = isHuman == true,
        flagKey = flagKey,
        target = target,
        calledAt = now,
        surgeAt = now + cfg.surgeStart,
        activeEndAt = now + cfg.activeEnd,
        endAt = now + cfg.exploitEnd,
        attachDist = cfg.attachDist,
    }
    list[#list + 1] = op
    Stats.Add("reinfOpsRegistered")
    if isHuman then
        Stats.Add("reinfOpsHuman")
    end
end

local function hasActiveOpOnFlag(teamId, flagKey, roleFilter)
    if flagKey == nil or #ops.list == 0 then
        return false
    end
    local now = Clock.now
    local list = ops.list
    for i = 1, #list do
        local op = list[i]
        if op.teamId == teamId and op.flagKey == flagKey and opPhase(op, now) ~= nil then
            if roleFilter == nil or op.role == roleFilter
                or (roleFilter == "strike" and (op.role == "artillery" or op.role == "rocket")) then
                return true
            end
        end
    end
    return false
end

local function isNearActiveSmoke(teamId, pos)
    if pos == nil or #ops.list == 0 then
        return false
    end
    local now = Clock.now
    local list = ops.list
    for i = 1, #list do
        local op = list[i]
        if op.teamId == teamId and op.role == "smoke" and op.target ~= nil and opPhase(op, now) ~= nil
            and flat(pos, op.target) <= OP_CFG.SMOKE_DEFENDER_ANCHOR_DIST then
            return true
        end
    end
    return false
end

-- Zero-allocation 30 Hz check used by Conquest.Choose: returns `(hasSupport, isCallerSquad)` for `flagKey`.
function Reinforcements.HasFlagSupport(teamId, flagKey, squadId)
    if flagKey == nil or #ops.list == 0 or not isValidTeam(teamId) then
        return false, false
    end
    local now = Clock.now
    local list = ops.list
    local hasSup = false
    for i = 1, #list do
        local op = list[i]
        if op.teamId == teamId and op.flagKey == flagKey and opPhase(op, now) ~= nil then
            hasSup = true
            if squadId ~= nil and squadId > 0 and op.squadId == squadId then
                return true, true
            end
        end
    end
    return hasSup, false
end

-- Returns stable combined-arms summary for `flagKey` (constant role precedence rocket > artillery > smoke and full
-- callerSquads set so overlapping smoke + artillery combos never drop a caller or oscillate mid-barrage).
function Reinforcements.FlagSupport(teamId, flagKey)
    if flagKey == nil or #ops.list == 0 or not isValidTeam(teamId) then
        return nil
    end
    local now = Clock.now
    pruneOps(now)
    local bestOp = nil
    local bestPri = 0
    local hasSmoke, hasStrike, anyHuman = false, false, false
    local callerSquads = nil
    local list = ops.list
    for i = 1, #list do
        local op = list[i]
        if op.teamId == teamId and op.flagKey == flagKey then
            if op.role == "smoke" then
                hasSmoke = true
            elseif op.role == "artillery" or op.role == "rocket" then
                hasStrike = true
            end
            if op.isHuman then
                anyHuman = true
            end
            if op.squadId > 0 then
                if not callerSquads then
                    callerSquads = {}
                end
                callerSquads[op.squadId] = true
            end
            local pri = OP_CFG.ROLES[op.role].priority
            if pri > bestPri then
                bestOp = op
                bestPri = pri
            end
        end
    end
    if not bestOp then
        return nil
    end
    return {
        role = bestOp.role,
        combo = hasSmoke and hasStrike,
        callerSquads = callerSquads,
        isHuman = anyHuman,
    }
end

-- Returns the most recent active offensive support operation called by `(teamId, squadId)`, preferring an active
-- unsecured/contested flag op so a later off-flag or quickly-secured op does not shadow a live objective strike.
function Reinforcements.ActiveSquadOp(teamId, squadId)
    if #ops.list == 0 or not isValidTeam(teamId) or not squadId or squadId <= 0 then
        return nil
    end
    local now = Clock.now
    pruneOps(now)
    local list = ops.list
    local fallback = nil
    for i = #list, 1, -1 do
        local op = list[i]
        if op.teamId == teamId and op.squadId == squadId then
            if fallback == nil then
                fallback = op
            end
            if op.flagKey ~= nil then
                local pt = findPointByKey(op.flagKey)
                if pt and Points.IsCapturable(pt) and not Points.IsBase(pt)
                    and (not Points.Secured(pt, teamId) or pt.contested) then
                    return op
                end
            end
        end
    end
    return fallback
end

-- Fast per-bot combined-arms infantry execution signal consumed by Conquest.Move (reuses one output table).
-- Evaluates danger/staging across all active team ops so smoke, another squad's op, flag capture mid-barrage,
-- or a different active flag never hides an incoming V-1 or a caller's own artillery/V-1 self-safety perimeter.
function Reinforcements.PushSignal(bot, feet, flagKey)
    if #ops.list == 0 or not bot or not bot.player or not feet then
        return nil
    end
    local teamId = bot.player.teamId
    if not isValidTeam(teamId) then
        return nil
    end
    local now = Clock.now
    pruneOps(now)
    if #ops.list == 0 then
        return nil
    end
    local flagSecured = false
    local pt = nil
    if flagKey ~= nil then
        pt = findPointByKey(flagKey)
        if pt and Points.Secured(pt, teamId) and not pt.contested then
            flagSecured = true
        end
    end
    local objFlag = bot.objective and bot.objective.flag or nil
    local retreating = objFlag ~= nil and objFlag.reinfRetreating == true
    local stagingOnFlag = objFlag ~= nil and flagKey ~= nil and objFlag.reinfStaging == flagKey
    local dest = (objFlag and objFlag.goal) or (pt and pt.position) or nil
    local bestOp, bestPhase, bestRank = nil, nil, -1.0
    local stageRing = nil
    local dangerTarget = nil
    local dangerRole = nil
    local dangerIsCaller = false
    local dangerTier = -1
    local dangerMargin = math.huge
    local retreatDist = nil
    local botId = bot.player.id
    local botSq = bot.player.squadId
    local list = ops.list
    for i = 1, #list do
        local op = list[i]
        if op.teamId == teamId then
            local ph = opPhase(op, now)
            local opIsCaller = (op.callerId ~= nil and botId == op.callerId)
            if not flagSecured then
                local matches = (flagKey ~= nil and op.flagKey == flagKey)
                    or (op.flagKey == nil and op.target ~= nil and flat(feet, op.target) <= op.attachDist)
                if matches then
                    local cfg = OP_CFG.ROLES[op.role]
                    local rank = (ph == "incoming" and cfg.wIncoming or (ph == "active" and cfg.wActive or cfg.wExploit))
                        + ((botSq == op.squadId and op.squadId > 0) and OP_CFG.SAME_SQUAD_PUSH_BONUS or 0.0)
                    if rank > bestRank then
                        bestOp, bestPhase, bestRank = op, ph, rank
                    end
                end
            end
            if op.target ~= nil then
                local opDist = flat(feet, op.target)
                local needRing, needRetreat = nil, nil
                if op.role == "rocket" then
                    if opIsCaller and now < op.activeEndAt
                        and opDist <= OP_CFG.ROCKET_CALLER_SAFE + OP_CFG.STAGE_HYST then
                        needRing = OP_CFG.ROCKET_CALLER_SAFE
                        needRetreat = ROCKET_BLAST_RADIUS
                    elseif ph == "incoming" and opDist > OP_CFG.ROCKET_INSIDE_EXEMPT
                        and opDist <= OP_CFG.ROCKET_STAGE_RING + OP_CFG.STAGE_HYST then
                        needRing = OP_CFG.ROCKET_STAGE_RING
                    end
                elseif op.role == "artillery" then
                    -- Friendly artillery deals 0 HP to teammates in BFV; only keep the calling leader outside its own shell core.
                    if opIsCaller and now < op.activeEndAt
                        and opDist <= OP_CFG.ARTY_CALLER_SAFE + OP_CFG.STAGE_HYST then
                        needRing = OP_CFG.ARTY_CALLER_SAFE
                        needRetreat = ARTILLERY_BLAST_RADIUS
                    end
                end
                if needRing ~= nil then
                    local urgentRetreat = opIsCaller and needRetreat ~= nil
                        and (opDist < needRetreat or (retreating and opDist < needRing + OP_CFG.RETREAT_EXIT_PAD))
                    local actionTier = 0
                    if urgentRetreat then
                        actionTier = 3
                    else
                        local holdLimit = (stagingOnFlag or retreating) and (needRing + OP_CFG.STAGE_HYST) or needRing
                        local willStage = false
                        if opDist <= holdLimit then
                            if dest == nil then
                                willStage = true
                            else
                                local dxD, dzD = dest.x - feet.x, dest.z - feet.z
                                local dxT, dzT = op.target.x - feet.x, op.target.z - feet.z
                                willStage = flat(dest, op.target) <= holdLimit or (dxD * dxT + dzD * dzT) > 0.0
                            end
                        end
                        if willStage then
                            actionTier = opIsCaller and 2 or 1
                        end
                    end
                    local margin = opDist - needRing
                    local better = (stageRing == nil)
                        or (actionTier > dangerTier)
                        or (actionTier == dangerTier and (
                            margin < dangerMargin - 1e-3
                            or (math.abs(margin - dangerMargin) <= 1e-3 and needRing > stageRing)
                        ))
                    if better then
                        stageRing = needRing
                        dangerTarget = op.target
                        dangerRole = op.role
                        dangerIsCaller = opIsCaller
                        dangerTier = actionTier
                        dangerMargin = margin
                        retreatDist = needRetreat
                    end
                end
            end
        end
    end
    if not bestOp and stageRing == nil then
        return nil
    end
    local out = ops.pushOut
    out.surge = (bestOp ~= nil)
    out.surgeRole = bestOp and bestOp.role or nil
    out.role = dangerRole or out.surgeRole
    out.target = dangerTarget or bestOp.target
    out.isCaller = dangerIsCaller
    out.bypassSupportHold = (bestOp ~= nil) and (stageRing == nil) and ((bestPhase ~= "incoming") or (bestOp.role == "smoke"))
    out.stageRing = stageRing
    out.stageHyst = OP_CFG.STAGE_HYST
    out.retreatDist = retreatDist
    out.retreatMargin = OP_CFG.CALLER_RETREAT_MARGIN
    out.retreatExitPad = OP_CFG.RETREAT_EXIT_PAD
    out.retreatCooldown = OP_CFG.RETREAT_REPICK_COOLDOWN
    out.retreatTol = OP_CFG.RETREAT_TOL
    out.retreatMinGain = OP_CFG.RETREAT_MIN_GAIN
    return out
end

local function isLivingSoldier(soldier, bot)
    if soldier == nil or soldier.isValid == false or soldier.isAlive ~= true or soldier.isInteractiveManDown then
        return false
    end
    if bot and bot.killedSoldier == soldier and Clock.now < (bot.killedGuardUntil or 0.0) then
        return false
    end
    return true
end

-- True when `player` is alive on foot or seated in a valid vehicle (direct vehicle spawns can omit `player.soldier`,
-- while a dead/downed soldier handle still returns false).
local function isLivingLeader(player, bot)
    if not player or player.isValid == false then
        return false
    end
    local sol = player.soldier
    if isLivingSoldier(sol, bot) then
        return true
    end
    if player.inVehicle == true and (sol == nil or sol.isValid == false) then
        local veh = player.vehicle
        return veh ~= nil and veh.isValid ~= false and veh.transform ~= nil
    end
    return false
end

local function findBotForPlayer(player)
    if not lastBots or not player or player.isValid == false then
        return nil
    end
    for _, bot in ipairs(lastBots) do
        local bp = bot and bot.player
        if bp and bp.isValid ~= false and (bp == player or (player.id ~= nil and bp.id == player.id)) then
            return bot
        end
    end
    return nil
end

local function isAirVehicleType(controllableType)
    if type(controllableType) ~= "string" or controllableType == "" or controllableType == "?" then
        return false
    end
    local cached = airVehicleCache[controllableType]
    if cached ~= nil then
        return cached
    end
    local lower = controllableType:lower()
    local isAir = lower:find("airplane", 1, true) ~= nil
        or lower:find("/veh_air_", 1, true) ~= nil
        or lower:find("_paraspawn", 1, true) ~= nil
    airVehicleCache[controllableType] = isAir
    return isAir
end

-- Airborne leaders (pilots, plane gunners/passengers, paratroop planes, or actively falling/parachuting bots) must
-- not call reinforcements from mid-air where leader-relative targets fall back to high-altitude sky coordinates.
local function isAirborneLeader(bot, player)
    if player and player.inVehicle == true then
        local veh = player.vehicle
        local vType = veh and veh.isValid ~= false and veh.controllableType or nil
        if type(vType) == "string" and vType ~= "" and vType ~= "?" then
            return isAirVehicleType(vType)
        end
    end
    if bot then
        if bot.flight ~= nil or bot.airborne ~= nil or bot.wasInAirVehicle == true then
            return true
        end
        local fall = bot.fall
        if fall and ((fall.time or 0) > 0 or (fall.press or 0) > 0 or fall.tried == true or fall.airborneExit == true) then
            return true
        end
    end
    return false
end

-- Broadcast a concise status line to human players when DebugLog is enabled so normal play stays quiet.
local function notifyHumans(msg)
    if not Config or not Config.DebugLog or not PlayerManager or not PlayerManager.GetPlayers then
        return
    end
    for _, p in ipairs(PlayerManager:GetPlayers()) do
        if p and p.isValid and p.onlineId ~= 0 and p.SendMessage then
            p:SendMessage("[SquadCallIn] " .. msg)
        end
    end
end

-- True when sky overhead is unobstructed so crates, strikes, and smoke do not land on roofs.
local function hasClearSky(pos, budget)
    if not RaycastManager or not RaycastManager.Raycast then
        return true, false
    end
    if budget then
        if budget.rays <= 0 then
            return false, true
        end
        budget.rays -= 1
    end
    local from = vector.create(pos.x, pos.y + SKY_START_OFFSET, pos.z)
    local to = vector.create(pos.x, pos.y + SKY_CHECK_HEIGHT, pos.z)
    return RaycastManager:Raycast(from, to, SKY_FLAGS, PROBE_REACH) == nil, false
end

-- True when no solid wall blocks chest-height line of sight between leader and drop spot.
local function hasWalkLine(fromPos, toPos, budget)
    if not RaycastManager or not RaycastManager.Raycast then
        return true
    end
    if budget then
        if budget.rays <= 0 then
            return false
        end
        budget.rays -= 1
    end
    local a = vector.create(fromPos.x, fromPos.y + WALK_LINE_HEIGHT, fromPos.z)
    local b = vector.create(toPos.x, toPos.y + WALK_LINE_HEIGHT, toPos.z)
    return RaycastManager:Raycast(a, b, SKY_FLAGS, PROBE_REACH) == nil
end

local function inCombatArea(pos, teamId)
    if Game and Game.IsOutsideCombatArea then
        return not Game:IsOutsideCombatArea(pos, teamId)
    end
    return true
end

local function isDeepWater(pos)
    if Water and Water.IsDeep and Water.IsDeep(pos) then
        return true
    end
    if Water and Water.Surface then
        local surf = Water.Surface(pos)
        if surf and (surf - pos.y) >= DEEP_WATER_DEPTH then
            return true
        end
    end
    return false
end

local function isDryOpenGround(pos, teamId, budget)
    if pos == nil or not inCombatArea(pos, teamId) or isDeepWater(pos) then
        return false, false
    end
    return hasClearSky(pos, budget)
end

local function hasGroundSupport(pos, budget, maxDepth)
    if not RaycastManager or not RaycastManager.RaycastHits then
        return true, false
    end
    if budget then
        if budget.rays <= 0 then
            return false, true
        end
        budget.rays -= 1
    end
    local depth = maxDepth or GROUND_SUPPORT_DEPTH
    local from = vector.create(pos.x, pos.y + SNAP_UP_OFFSET, pos.z)
    local to = vector.create(pos.x, pos.y - depth, pos.z)
    return RaycastManager:RaycastHits(SKY_FLAGS, from, to, PROBE_REACH) ~= false, false
end

local function snapGround(pos, budget, allowDropScan)
    local navAvailable = NavMesh and NavMesh.IsAvailable and NavMesh:IsAvailable() and NavMesh.Snap
    if navAvailable then
        if budget then
            if budget.snaps <= 0 then
                return nil, true
            end
            budget.snaps -= 1
        end
        local snapped = NavMesh:Snap(vector.create(pos.x, pos.y + SNAP_UP_OFFSET, pos.z))
        if snapped and flat(snapped, pos) < SNAP_MAX_FLAT then
            return snapped, false
        end
        -- Flag markers often float 5-11 m above the capture floor; scan downward if the first snap missed.
        local maxDrop = allowDropScan == false and SNAP_SCAN_STEP or SNAP_SCAN_MAX
        for drop = SNAP_SCAN_STEP, maxDrop, SNAP_SCAN_STEP do
            if budget then
                if budget.snaps <= 0 then
                    return nil, true
                end
                budget.snaps -= 1
            end
            local low = NavMesh:Snap(vector.create(pos.x, pos.y - drop, pos.z))
            if low and flat(low, pos) < SNAP_MAX_FLAT then
                return low, false
            end
        end
    end
    if (not budget or (not navAvailable and allowDropScan ~= false))
        and RaycastManager and RaycastManager.Raycast then
        if budget then
            if budget.rays <= 0 then
                return nil, true
            end
            budget.rays -= 1
        end
        local scanDepth = allowDropScan == false and GROUND_SUPPORT_DEPTH or SNAP_SCAN_MAX
        local from = vector.create(pos.x, pos.y + SNAP_UP_OFFSET, pos.z)
        local to = vector.create(pos.x, pos.y - scanDepth, pos.z)
        local hit = RaycastManager:Raycast(from, to, SKY_FLAGS, PROBE_REACH)
        if hit and hit.position then
            return hit.position, false
        end
        if budget then
            -- Budgeted no-navmesh drop scan already checked [y+1, y-12]; avoid a redundant RaycastHits sub-probe.
            return nil, false
        end
    end
    local supported, exhausted = hasGroundSupport(pos, budget, GROUND_SUPPORT_DEPTH)
    if not supported then
        return nil, exhausted
    end
    return pos, false
end

local function findOpenSkyOffsets(pos, teamId, budget, allowDropScan)
    for _, off in ipairs(OPEN_SKY_OFFSETS) do
        if budget and (budget.snaps <= 0 or budget.rays <= 0) then
            return nil
        end
        local cand = snapGround(vector.create(pos.x + off[1], pos.y, pos.z + off[2]), budget, allowDropScan)
        if isDryOpenGround(cand, teamId, budget) then
            return cand
        end
    end
    return nil
end

-- Nudges a covered point into the nearest adjacent open-sky dry navmesh spot.
local function findOpenSkySpot(pos, teamId, budget, allowDropScan)
    if budget and (budget.snaps <= 0 or budget.rays <= 0) then
        return nil
    end
    local base = snapGround(pos, budget, allowDropScan)
    if isDryOpenGround(base, teamId, budget) then
        return base
    end
    return findOpenSkyOffsets(pos, teamId, budget, allowDropScan)
end

-- Resumable variant of findOpenSkySpot: starts at `startSlot` (0 = center, 1..#OPEN_SKY_OFFSETS)
-- and returns `(spot, foundSlot)` on success, `(nil, resumeSlot)` when budget runs out, or `(nil, nil)`
-- when every remaining slot for `pos` was checked and rejected.
local function findOpenSkySpotResumable(pos, teamId, budget, allowDropScan, startSlot)
    local totalSlots = 1 + #OPEN_SKY_OFFSETS
    local firstSlot = math.max(0, math.min(startSlot or 0, totalSlots - 1))
    for slot = firstSlot, totalSlots - 1 do
        if budget and (budget.snaps <= 0 or budget.rays <= 0) then
            return nil, slot
        end
        local query = pos
        if slot > 0 then
            local off = OPEN_SKY_OFFSETS[slot]
            query = vector.create(pos.x + off[1], pos.y, pos.z + off[2])
        end
        local cand, exhausted = snapGround(query, budget, allowDropScan)
        if exhausted then
            return nil, slot
        end
        local ok, rayExhausted = isDryOpenGround(cand, teamId, budget)
        if rayExhausted then
            return nil, slot
        end
        if ok then
            return cand, slot
        end
    end
    return nil, nil
end

-- Classifies items returned by SquadManager:GetReinforcements into tactical roles without hard-coding faction ids.
local function classifyItems(items)
    local byRole = {}
    local arties = {}
    local vehs = {}
    for _, item in ipairs(items) do
        local kind = normalizeKind(item.kind)
        if kind == "rocket" then
            byRole.rocket = item
        elseif kind == "supplydrop" then
            byRole.supplydrop = item
        elseif kind == "artillery" then
            table.insert(arties, item)
        elseif kind == "vehicle" or kind == "vehicledrop" then
            table.insert(vehs, item)
        end
    end
    if #arties == 1 then
        if (arties[1].cost or 0) >= ARTILLERY_COST_SPLIT then
            byRole.artillery = arties[1]
        else
            byRole.smoke = arties[1]
        end
    elseif #arties >= 2 then
        table.sort(arties, byCostAsc)
        byRole.smoke = arties[1]
        byRole.artillery = arties[#arties]
    end
    if #vehs == 1 then
        if (vehs[1].cost or 0) >= HEAVY_VEHICLE_COST_SPLIT then
            byRole.vehicle_heavy = vehs[1]
        else
            byRole.vehicle_light = vehs[1]
        end
    elseif #vehs >= 2 then
        table.sort(vehs, byCostAsc)
        byRole.vehicle_light = vehs[1]
        byRole.vehicle_heavy = vehs[#vehs]
    end
    return byRole
end

local function isEnabledItem(item)
    return item ~= nil and item.state ~= STATE_DISABLED
end

local function pickInitialGoal(squadId, byRole)
    local list = INITIAL_GOAL_ORDERS[(squadId % #INITIAL_GOAL_ORDERS) + 1]
    for _, role in ipairs(list) do
        if isEnabledItem(byRole[role]) then
            return role
        end
    end
    for role, item in pairs(byRole) do
        if isEnabledItem(item) then
            return role
        end
    end
    return nil
end

local function logCatalogOnce(teamId, items)
    if loggedCatalog[teamId] or #items == 0 then
        return
    end
    loggedCatalog[teamId] = true
    local parts = {}
    for _, it in ipairs(items) do
        table.insert(parts, string.format(
            "%s(id=%d,cost=%d,max=%d,state=%d)",
            tostring(it.kind), it.id or -1, it.cost or 0, it.maxPerTeam or 0, it.state or -1
        ))
    end
    Log.Info(string.format("squad reinforcements team %d catalog: %s", teamId, table.concat(parts, ", ")))
end

-- Finds the densest cluster of outdoor living enemies clear of friendlies.
-- Runs pure-math clustering and friendly clearance first, then validates the densest candidates within `budget`.
local function findEnemyCluster(teamId, alive, blastRadius, minEnemies, friendlyClear, budget, leaderPos, callerSafeR)
    if not alive or #alive == 0 or not isValidTeam(teamId) then
        return nil, 0
    end
    local enemyTeam = 3 - teamId
    local r2 = blastRadius * blastRadius
    local fr2 = friendlyClear * friendlyClear
    local candidates = {}
    for i = 1, #alive do
        local e = alive[i]
        if e.team == enemyTeam and e.position and inCombatArea(e.position, teamId) then
            local ex, ez = e.position.x, e.position.z
            local count = 0
            local sx, sy, sz = 0.0, 0.0, 0.0
            local safe = true
            for j = 1, #alive do
                local o = alive[j]
                if o.position then
                    local dx, dz = o.position.x - ex, o.position.z - ez
                    local d2 = dx * dx + dz * dz
                    if o.team == teamId then
                        if d2 < fr2 then
                            safe = false
                            break
                        end
                    elseif o.team == enemyTeam and d2 <= r2 then
                        count += 1
                        sx += o.position.x
                        sy += o.position.y
                        sz += o.position.z
                    end
                end
            end
            if safe and count >= minEnemies then
                local raw = vector.create(sx / count, sy / count, sz / count)
                -- Ground-vehicle leaders are absent from Perception.Alive(); reject clusters inside caller self-safety.
                if leaderPos == nil or callerSafeR == nil or flat(leaderPos, raw) >= callerSafeR then
                    table.insert(candidates, {
                        count = count,
                        seed = e.position,
                        raw = raw,
                    })
                end
            end
        end
    end
    if #candidates == 0 then
        return nil, 0
    end
    table.sort(candidates, byClusterCountDesc)
    local sep = blastRadius * CLUSTER_DEDUP_RADIUS_FRAC
    local sep2 = sep * sep
    local testedCenters = {}
    local validatedClusters = 0
    for idx = 1, #candidates do
        if validatedClusters >= MAX_CLUSTER_CANDIDATES or (budget and (budget.snaps <= 0 or budget.rays <= 0)) then
            break
        end
        local c = candidates[idx]
        -- Cap repeated sky checks within the same covered cluster so an indoor blob cannot starve an outdoor cluster.
        local group = nil
        for g = 1, #testedCenters do
            local tc = testedCenters[g]
            local dx, dz = c.raw.x - tc.x, c.raw.z - tc.z
            if dx * dx + dz * dz <= sep2 then
                group = tc
                break
            end
        end
        if not group or group.tries < MAX_CLUSTER_SEED_TRIES then
            if not group then
                group = { x = c.raw.x, z = c.raw.z, tries = 0 }
                table.insert(testedCenters, group)
            end
            group.tries += 1
            if hasClearSky(c.seed, budget) then
                validatedClusters += 1
                local cand = findOpenSkySpot(c.raw, teamId, budget, false)
                if cand and (leaderPos == nil or callerSafeR == nil or flat(leaderPos, cand) >= callerSafeR) then
                    -- Re-verify friendly clearance around the final grounded centroid for strike travel time.
                    local fNear = 0
                    for j = 1, #alive do
                        local o = alive[j]
                        if o.team == teamId and o.position then
                            local dx, dz = o.position.x - cand.x, o.position.z - cand.z
                            if dx * dx + dz * dz < fr2 then
                                fNear += 1
                                break
                            end
                        end
                    end
                    if fNear == 0 then
                        return cand, c.count
                    end
                end
            end
        end
    end
    return nil, 0
end

local function countNear(pos, alive, teamId, radius)
    if not alive then
        return 0
    end
    local r2 = radius * radius
    local n = 0
    for i = 1, #alive do
        local o = alive[i]
        if o.team == teamId and o.position then
            local dx, dz = o.position.x - pos.x, o.position.z - pos.z
            if dx * dx + dz * dz <= r2 then
                n += 1
            end
        end
    end
    return n
end

-- Reinforcement vehicles deploy from base/deploy screen; pass an open dry outdoor friendly ground point.
-- Reserves snaps and rays for the leader-nearby fallback and keeps resumable per-phase offset cursors so
-- elevated flags and laterally offset leader spots are found without raising the per-search probe cap.
local function pickVehicleTarget(teamId, squadId, pos, fx, fz, budget)
    local reserveSnaps = math.min(VEHICLE_LEADER_RESERVE_SNAPS, budget.snaps)
    local reserveRays = math.min(VEHICLE_LEADER_RESERVE_RAYS, budget.rays)
    budget.snaps -= reserveSnaps
    budget.rays -= reserveRays

    local points = Points.List()
    local nPoints = #points
    if nPoints > 0 then
        local probe = vehicleFlagProbe[teamId]
        if not probe then
            probe = { index = 0, key = nil, offset = 0 }
            vehicleFlagProbe[teamId] = probe
        end
        local startIdx = probe.index % nPoints
        for step = 0, nPoints - 1 do
            if budget.snaps <= 0 or budget.rays <= 0 then
                break
            end
            local idx = ((startIdx + step) % nPoints) + 1
            local p = points[idx]
            if Points.IsCapturable(p) and Points.Secured(p, teamId) and inCombatArea(p.position, teamId) then
                local flagId = p.key ~= nil and p.key or (p.name ~= nil and p.name or idx)
                local startSlot = (step == 0 and flagId == probe.key) and probe.offset or 0
                local cand, slot = findOpenSkySpotResumable(p.position, teamId, budget, true, startSlot)
                if cand then
                    probe.index = idx - 1
                    probe.key = flagId
                    probe.offset = slot or 0
                    return cand, "held flag " .. tostring(p.name)
                end
                if slot ~= nil then
                    -- Budget exhausted mid-flag: resume from this unfinished offset on the next sweep.
                    probe.index = idx - 1
                    probe.key = flagId
                    probe.offset = slot
                    break
                end
                -- All remaining slots on this flag were checked and blocked: advance to the next flag.
                probe.index = idx % nPoints
                probe.key = nil
                probe.offset = 0
            end
        end
    end

    budget.snaps += reserveSnaps
    budget.rays += reserveRays

    -- Pass 1: fast cardinal centers around the leader, then leader position itself.
    for _, ang in ipairs(VEHICLE_NEAR_ANGLES) do
        if budget.snaps <= 0 or budget.rays <= 0 then
            break
        end
        local c, s = math.cos(ang), math.sin(ang)
        local dx, dz = fx * c - fz * s, fx * s + fz * c
        local cand = snapGround(
            vector.create(pos.x + dx * VEHICLE_NEAR_OFFSET, pos.y, pos.z + dz * VEHICLE_NEAR_OFFSET),
            budget, false
        )
        if isDryOpenGround(cand, teamId, budget) then
            return cand, "near leader (clear sky)"
        end
    end
    if budget.snaps > 0 and budget.rays > 0 then
        local selfCand = snapGround(pos, budget, false)
        if isDryOpenGround(selfCand, teamId, budget) then
            return selfCand, "leader position"
        end
    end

    -- Pass 2: resumable lateral offsets interleaved offset-major across self and cardinal anchors.
    if budget.snaps >= SNAP_DROP_PROBES_SHORT and budget.rays > 0 then
        local nearKey = squadKey(teamId, squadId or 0)
        local nAngles = #VEHICLE_NEAR_ANGLES
        local nAnchors = nAngles + 1
        local nNearOff = #OPEN_SKY_OFFSETS
        local totalNearSlots = nAnchors * nNearOff
        local nearStart = (vehicleNearCursor[nearKey] or 0) % totalNearSlots
        local nextNear = nearStart
        for step = 0, totalNearSlots - 1 do
            local slot = (nearStart + step) % totalNearSlots
            if budget.snaps < SNAP_DROP_PROBES_SHORT or budget.rays <= 0 then
                nextNear = slot
                break
            end
            local offIdx = math.floor(slot / nAnchors) + 1
            local anchorIdx = (slot % nAnchors) + 1
            local off = OPEN_SKY_OFFSETS[offIdx]
            local ax, az = pos.x, pos.z
            local label = "leader position"
            if anchorIdx > 1 then
                local ang = VEHICLE_NEAR_ANGLES[anchorIdx - 1]
                local c, s = math.cos(ang), math.sin(ang)
                ax = pos.x + (fx * c - fz * s) * VEHICLE_NEAR_OFFSET
                az = pos.z + (fx * s + fz * c) * VEHICLE_NEAR_OFFSET
                label = "near leader (clear sky)"
            end
            local cand, exhausted = snapGround(vector.create(ax + off[1], pos.y, az + off[2]), budget, false)
            if exhausted then
                nextNear = slot
                break
            end
            local ok, rayExhausted = isDryOpenGround(cand, teamId, budget)
            if rayExhausted then
                nextNear = slot
                break
            end
            if ok then
                vehicleNearCursor[nearKey] = slot
                return cand, label
            end
            nextNear = (slot + 1) % totalNearSlots
        end
        vehicleNearCursor[nearKey] = nextNear
    end
    return nil, "no vehicle target"
end

-- Picks a grounded, in-bounds world target appropriate for `role`.
-- Returns `(target, reasonLabel, flagKey)`.
local function pickTarget(role, leader, leaderTf, alive, bot)
    local teamId = leader.teamId
    if not isValidTeam(teamId) or not leaderTf or not leaderTf.trans or not leaderTf.forward then
        return nil, "invalid leader transform or team", nil
    end
    searchBudget.snaps = MAX_SEARCH_SNAPS
    searchBudget.rays = MAX_SEARCH_RAYS
    local budget = searchBudget
    local enemyTeam = 3 - teamId
    local pos = leaderTf.trans
    local fwd = leaderTf.forward
    local fl = math.sqrt(fwd.x * fwd.x + fwd.z * fwd.z)
    local fx = fl > 1e-3 and (fwd.x / fl) or 0.0
    local fz = fl > 1e-3 and (fwd.z / fl) or 1.0
    local o = bot and bot.objective or nil
    local assignedFlagKey = o and (o.directorKey or (o.flag and o.flag.key) or (o.point and o.point.key)) or nil

    if role == "rocket" or role == "artillery" then
        local blastR = role == "rocket" and ROCKET_BLAST_RADIUS or ARTILLERY_BLAST_RADIUS
        local clearR = role == "rocket" and ROCKET_FRIENDLY_CLEAR or ARTILLERY_FRIENDLY_CLEAR
        local minEnemies = role == "rocket" and ROCKET_MIN_ENEMIES or ARTILLERY_MIN_ENEMIES
        local callerSafeR = role == "rocket" and OP_CFG.ROCKET_CALLER_SAFE or OP_CFG.ARTY_CALLER_SAFE
        local points = Points.List()
        local nPoints = #points
        local hasEnemyFlag = false
        for i = 1, nPoints do
            local p = points[i]
            if Points.IsCapturable(p) and not Points.IsBase(p) and not Points.Secured(p, teamId)
                and inCombatArea(p.position, teamId) then
                hasEnemyFlag = true
                break
            end
        end

        -- Priority 0 (Combined-arms assault strike): drop artillery (or high-value clean V-1) onto an enemy-held or
        -- contested flag, bounded to P0_FLAG_MAX_* probes so indoor flags never starve findEnemyCluster.
        if hasEnemyFlag then
            local flagCands = {}
            for i = 1, nPoints do
                local p = points[i]
                if Points.IsCapturable(p) and not Points.IsBase(p) and not Points.Secured(p, teamId)
                    and inCombatArea(p.position, teamId) and flat(pos, p.position) >= callerSafeR then
                    local enemies = countNear(p.position, alive, enemyTeam, blastR)
                    local friendTotal = countNear(p.position, alive, teamId, OP_CFG.STAGE_MAX_DIST)
                    local friendNear = countNear(p.position, alive, teamId, OP_CFG.STAGE_MIN_DIST)
                    local staging = math.max(0, friendTotal - friendNear)
                    local isAssigned = (assignedFlagKey ~= nil and p.key == assignedFlagKey)
                    local minFlagEnemies = (role == "rocket") and ROCKET_MIN_ENEMIES or 1
                    local clearOk
                    if role == "artillery" then
                        clearOk = countNear(p.position, alive, teamId, OP_CFG.ARTY_CORE_RADIUS) <= enemies + 1
                    else
                        clearOk = countNear(p.position, alive, teamId, clearR) == 0
                    end
                    if enemies >= minFlagEnemies and clearOk then
                        local stacked = hasActiveOpOnFlag(teamId, p.key, "strike")
                        local score = enemies * OP_CFG.P0_ENEMY_W
                            + (isAssigned and OP_CFG.P0_ASSIGNED_W or 0.0)
                            + (p.contested and OP_CFG.P0_CONTESTED_W or 0.0)
                            + math.min(staging, OP_CFG.P0_STAGING_CAP) * OP_CFG.P0_STAGING_W
                            - (stacked and OP_CFG.P0_STACKED_PEN or 0.0)
                            - flat(pos, p.position) * OP_CFG.P0_DIST_W
                        flagCands[#flagCands + 1] = { p = p, score = score, minReq = minFlagEnemies, staging = staging }
                    end
                end
            end
            if #flagCands > 0 then
                table.sort(flagCands, byScoreDesc)
                local p0Snaps = math.min(OP_CFG.P0_FLAG_MAX_SNAPS, budget.snaps)
                local p0Rays = math.min(OP_CFG.P0_FLAG_MAX_RAYS, budget.rays)
                local reserveSnaps = budget.snaps - p0Snaps
                local reserveRays = budget.rays - p0Rays
                budget.snaps = p0Snaps
                budget.rays = p0Rays
                for ci = 1, math.min(#flagCands, OP_CFG.P0_MAX_CANDS) do
                    if budget.snaps <= 0 or budget.rays <= 0 then
                        break
                    end
                    local fc = flagCands[ci]
                    local cand = findOpenSkySpotResumable(fc.p.position, teamId, budget, true, 0)
                    if cand and flat(pos, cand) >= callerSafeR then
                        local candEnemies = countNear(cand, alive, enemyTeam, blastR)
                        local candClearOk
                        if role == "artillery" then
                            candClearOk = countNear(cand, alive, teamId, OP_CFG.ARTY_CORE_RADIUS) <= candEnemies + 1
                        else
                            candClearOk = countNear(cand, alive, teamId, clearR) == 0
                        end
                        if candEnemies >= fc.minReq and candClearOk then
                            clearSearchCursor(teamId, leader.squadId, role)
                            return cand, string.format("assault flag %s (%d enemies, %d staging)",
                                tostring(fc.p.name), candEnemies, fc.staging), fc.p.key
                        end
                    end
                end
                budget.snaps += reserveSnaps
                budget.rays += reserveRays
            end
        end

        local reserveSnaps = hasEnemyFlag and math.min(CLUSTER_FLAG_RESERVE_SNAPS, math.max(0, budget.snaps - OP_CFG.CLUSTER_MIN_PROBES)) or 0
        local reserveRays = hasEnemyFlag and math.min(CLUSTER_FLAG_RESERVE_RAYS, math.max(0, budget.rays - OP_CFG.CLUSTER_MIN_PROBES)) or 0
        budget.snaps -= reserveSnaps
        budget.rays -= reserveRays
        local cluster, count = findEnemyCluster(teamId, alive, blastR, minEnemies, clearR, budget, pos, callerSafeR)
        budget.snaps += reserveSnaps
        budget.rays += reserveRays
        if cluster then
            clearSearchCursor(teamId, leader.squadId, role)
            return cluster, string.format("enemy cluster (%d)", count), nil
        end
        -- Fallback: contested or enemy-held open-sky capturable flag (preparatory creeping barrage for artillery).
        local bestSpot, bestName, bestFlagKey, bestScore = nil, nil, nil, -1e9
        if nPoints > 0 then
            local cur = getSearchCursor(teamId, leader.squadId, role)
            local startIdx = cur.flagIdx % nPoints
            local exhausted = false
            for step = 0, nPoints - 1 do
                local idx = ((startIdx + step) % nPoints) + 1
                local p = points[idx]
                local flagId = p.key ~= nil and p.key or (p.name ~= nil and p.name or idx)
                local startSlot = (step == 0 and flagId == cur.flagKey) and cur.offIdx or 0
                if budget.snaps <= 0 or budget.rays <= 0 then
                    cur.flagIdx = idx - 1
                    cur.flagKey = flagId
                    cur.offIdx = startSlot
                    exhausted = true
                    break
                end
                if Points.IsCapturable(p) and not Points.IsBase(p) and not Points.Secured(p, teamId)
                    and inCombatArea(p.position, teamId) then
                    local cand, slot = findOpenSkySpotResumable(p.position, teamId, budget, true, startSlot)
                    if cand then
                        local friendStage = math.max(0, countNear(cand, alive, teamId, OP_CFG.STAGE_MAX_DIST)
                            - countNear(cand, alive, teamId, OP_CFG.STAGE_MIN_DIST))
                        local enemies = countNear(cand, alive, enemyTeam, blastR)
                        local callerSafe = flat(pos, cand) >= callerSafeR
                        local okClear
                        if role == "artillery" then
                            local maxCoreFriendlies = enemies > 0 and (enemies + 1) or 0
                            okClear = callerSafe and countNear(cand, alive, teamId, OP_CFG.ARTY_CORE_RADIUS) <= maxCoreFriendlies
                        else
                            okClear = callerSafe and countNear(cand, alive, teamId, clearR) == 0
                        end
                        if okClear and (role == "artillery" or enemies >= minEnemies) then
                            local isAssigned = (assignedFlagKey ~= nil and p.key == assignedFlagKey)
                            local stacked = hasActiveOpOnFlag(teamId, p.key, "strike")
                            local score = enemies * OP_CFG.FB_ENEMY_W
                                + (isAssigned and OP_CFG.FB_ASSIGNED_W or 0.0)
                                + (p.contested and OP_CFG.FB_CONTESTED_W or 0.0)
                                + math.min(friendStage, OP_CFG.FB_STAGING_CAP) * OP_CFG.FB_STAGING_W
                                - (stacked and OP_CFG.FB_STACKED_PEN or 0.0)
                                - flat(pos, cand) * OP_CFG.FB_DIST_W
                            if score > bestScore then
                                bestSpot, bestName, bestFlagKey, bestScore = cand, p.name, p.key, score
                            end
                        end
                    elseif slot ~= nil then
                        cur.flagIdx = idx - 1
                        cur.flagKey = flagId
                        cur.offIdx = slot
                        exhausted = true
                        break
                    end
                end
            end
            if bestSpot then
                resetSearchCursor(cur)
                return bestSpot, "flag " .. tostring(bestName), bestFlagKey
            end
            if not exhausted then
                resetSearchCursor(cur)
            end
        else
            clearSearchCursor(teamId, leader.squadId, role)
        end
        return nil, "no safe open-sky strike target", nil
    elseif role == "smoke" then
        -- Priority 0: screen the assault corridor to the squad's assigned hostile flag or an artillery-struck flag
        -- (smoke + artillery combo), skipping objectives that already have active friendly smoke.
        local bestFlag, bestFlagScore = nil, -1e9
        local bestFlagHasStrike = false
        for _, p in ipairs(Points.List()) do
            if Points.IsCapturable(p) and not Points.IsBase(p) and (not Points.Secured(p, teamId) or p.contested)
                and not hasActiveOpOnFlag(teamId, p.key, "smoke") then
                local d = flat(pos, p.position)
                if d > SMOKE_FLAG_MIN_RANGE and d < SMOKE_FLAG_MAX_RANGE then
                    local isAssigned = (assignedFlagKey ~= nil and p.key == assignedFlagKey)
                    local hasArty = hasActiveOpOnFlag(teamId, p.key, "strike")
                    local sc = (isAssigned and OP_CFG.SMOKE_ASSIGNED_W or 0.0)
                        + (hasArty and OP_CFG.SMOKE_STRIKE_W or 0.0)
                        + (p.contested and OP_CFG.SMOKE_CONTESTED_W or 0.0)
                        - d
                    if sc > bestFlagScore then
                        bestFlag, bestFlagScore = p, sc
                        bestFlagHasStrike = hasArty
                    end
                end
            end
        end
        local prioritizeFlagSmoke = bestFlag ~= nil
            and ((assignedFlagKey ~= nil and bestFlag.key == assignedFlagKey) or bestFlagHasStrike)
        -- Priority 1: blind an active enemy firing cluster within engagement range (skip already-smoked positions).
        local bestEnemyPos, bestEnemyScore = nil, 0
        if alive then
            for i = 1, #alive do
                local e = alive[i]
                if e.team == enemyTeam and e.position and not isNearActiveSmoke(teamId, e.position) then
                    local d = flat(pos, e.position)
                    if d >= SMOKE_MIN_RANGE and d <= SMOKE_CLUSTER_MAX_RANGE then
                        local mates = countNear(e.position, alive, enemyTeam, SMOKE_CLUSTER_RADIUS)
                        local score = mates * 20.0 - d * 0.2
                        if mates >= 2 and score > bestEnemyScore then
                            bestEnemyPos, bestEnemyScore = e.position, score
                        end
                    end
                end
            end
        end
        -- Priority 3: lone enemy contact pinning the squad; avoid blind smoke far behind the frontline or double-smoking.
        local nearEnemy, nearD = nil, SMOKE_CONTACT_MAX_RANGE
        if alive then
            for i = 1, #alive do
                local e = alive[i]
                if e.team == enemyTeam and e.position and not isNearActiveSmoke(teamId, e.position) then
                    local d = flat(pos, e.position)
                    if d >= SMOKE_MIN_RANGE and d < nearD then
                        nearEnemy, nearD = e.position, d
                    end
                end
            end
        end
        local cur = getSearchCursor(teamId, leader.squadId, role)
        local nEnemyFracs = #SMOKE_ENEMY_FRACS
        local nFlagFracs = #SMOKE_FLAG_FRACS
        local startPhase = cur.flagIdx % SMOKE_SEARCH_PHASES
        local exhausted = false
        -- If an enemy firing cluster is defending the target flag within OP_CFG.SMOKE_DEFENDER_ANCHOR_DIST, screen
        -- in front of those defenders while anchoring the smoke op to the flag for combined cover and push timing.
        local enemyNearBestFlag = bestEnemyPos ~= nil and bestFlag ~= nil
            and flat(bestEnemyPos, bestFlag.position) <= OP_CFG.SMOKE_DEFENDER_ANCHOR_DIST
        local useFlagFirst = prioritizeFlagSmoke and not enemyNearBestFlag
        for step = 0, SMOKE_SEARCH_PHASES - 1 do
            local phase = (startPhase + step) % SMOKE_SEARCH_PHASES
            local phaseKey = (useFlagFirst and OP_CFG.SMOKE_PHASE_FLAG_OFFSET or 0) + phase
            local startSlot = (step == 0 and cur.flagKey == phaseKey) and cur.offIdx or 0
            local targetPos, frac, label, targetFlagKey = nil, nil, nil, nil
            if (useFlagFirst and phase < nFlagFracs) or (not useFlagFirst and phase >= nEnemyFracs and phase < nEnemyFracs + nFlagFracs) then
                if bestFlag then
                    local fi = useFlagFirst and (phase + 1) or (phase - nEnemyFracs + 1)
                    targetPos = bestFlag.position
                    frac = SMOKE_FLAG_FRACS[fi]
                    label = "screen toward " .. tostring(bestFlag.name)
                    targetFlagKey = bestFlag.key
                end
            elseif (useFlagFirst and phase >= nFlagFracs and phase < nFlagFracs + nEnemyFracs) or (not useFlagFirst and phase < nEnemyFracs) then
                if bestEnemyPos then
                    local ei = useFlagFirst and (phase - nFlagFracs + 1) or (phase + 1)
                    targetPos = bestEnemyPos
                    frac = SMOKE_ENEMY_FRACS[ei]
                    label = enemyNearBestFlag and ("screen defenders at " .. tostring(bestFlag.name)) or "screen enemy line"
                    targetFlagKey = enemyNearBestFlag and bestFlag.key or nil
                end
            elseif nearEnemy then
                targetPos = nearEnemy
                frac = SMOKE_CONTACT_FRAC
                label = "screen enemy contact"
            end
            if targetPos then
                if budget.snaps <= 0 or budget.rays <= 0 then
                    cur.flagIdx = phase
                    cur.flagKey = phaseKey
                    cur.offIdx = startSlot
                    exhausted = true
                    break
                end
                local raw = vector.create(
                    pos.x + (targetPos.x - pos.x) * frac,
                    (pos.y + targetPos.y) * 0.5,
                    pos.z + (targetPos.z - pos.z) * frac
                )
                local grounded, slot = findOpenSkySpotResumable(raw, teamId, budget, false, startSlot)
                if grounded then
                    resetSearchCursor(cur)
                    return grounded, label, targetFlagKey
                elseif slot ~= nil then
                    cur.flagIdx = phase
                    cur.flagKey = phaseKey
                    cur.offIdx = slot
                    exhausted = true
                    break
                end
            end
        end
        if not exhausted then
            resetSearchCursor(cur)
        end
        return nil, "no frontline smoke target", nil
    elseif role == "supplydrop" then
        -- Drop supply crates behind or beside the advancing squad on reachable dry open-sky ground.
        local bestSpot, bestLabel, bestScore = nil, nil, -1e9
        local rx, rz = fz, -fx
        for _, off in ipairs(SUPPLY_OFFSETS) do
            if budget.snaps <= 0 or budget.rays <= 0 then
                break
            end
            local raw = vector.create(
                pos.x + fx * off[1] + rx * off[2],
                pos.y,
                pos.z + fz * off[1] + rz * off[2]
            )
            local cand = snapGround(raw, budget, false)
            if cand and math.abs(cand.y - pos.y) <= SUPPLY_MAX_DY and flat(cand, pos) <= SUPPLY_MAX_DIST
                and inCombatArea(cand, teamId) and not isDeepWater(cand) then
                local enemiesRightHere = countNear(cand, alive, enemyTeam, SUPPLY_ENEMY_CLEAR)
                if enemiesRightHere == 0 and hasClearSky(cand, budget) and hasWalkLine(pos, cand, budget) then
                    local enemiesMid = countNear(cand, alive, enemyTeam, SUPPLY_ENEMY_NEAR)
                    local matesNear = countNear(cand, alive, teamId, SUPPLY_MATE_RADIUS)
                    local score = matesNear * 12.0 - enemiesMid * 30.0
                        - (off[1] > 0 and 15.0 or 0.0) - flat(cand, pos) * 0.4
                    if score > bestScore then
                        bestSpot = cand
                        bestLabel = string.format("behind squad (%d mates, %d nearby)", matesNear, enemiesMid)
                        bestScore = score
                    end
                end
            end
        end
        if bestSpot then
            clearSearchCursor(teamId, leader.squadId, role)
            return bestSpot, bestLabel
        end
        -- Fallback: held friendly flag outdoors with no enemies nearby.
        local points = Points.List()
        local nPoints = #points
        if nPoints > 0 then
            local cur = getSearchCursor(teamId, leader.squadId, role)
            local startIdx = cur.flagIdx % nPoints
            local exhausted = false
            for step = 0, nPoints - 1 do
                local idx = ((startIdx + step) % nPoints) + 1
                local p = points[idx]
                local flagId = p.key ~= nil and p.key or (p.name ~= nil and p.name or idx)
                local startSlot = (step == 0 and flagId == cur.flagKey) and cur.offIdx or 0
                if budget.snaps <= 0 or budget.rays <= 0 then
                    cur.flagIdx = idx - 1
                    cur.flagKey = flagId
                    cur.offIdx = startSlot
                    exhausted = true
                    break
                end
                if Points.IsCapturable(p) and Points.Secured(p, teamId) and inCombatArea(p.position, teamId) then
                    local cand, slot = findOpenSkySpotResumable(p.position, teamId, budget, true, startSlot)
                    if cand then
                        if countNear(cand, alive, enemyTeam, SUPPLY_FLAG_ENEMY_CLEAR) == 0 then
                            resetSearchCursor(cur)
                            return cand, "safe held flag " .. tostring(p.name)
                        end
                    elseif slot ~= nil then
                        cur.flagIdx = idx - 1
                        cur.flagKey = flagId
                        cur.offIdx = slot
                        exhausted = true
                        break
                    end
                end
            end
            if not exhausted then
                resetSearchCursor(cur)
            end
        else
            clearSearchCursor(teamId, leader.squadId, role)
        end
        return nil, "no safe clear-sky supply spot"
    elseif role == "vehicle_light" or role == "vehicle_heavy" then
        return pickVehicleTarget(teamId, leader.squadId, pos, fx, fz, budget)
    end
    return nil, "unknown role"
end

-- A squad with a real player in it is the human's to spend, even before the lead passes to them.
local function squadHasHuman(teamId, squadId)
    for _, mate in ipairs(PlayerManager:GetPlayersBySquad(teamId, squadId)) do
        if mate.onlineId ~= 0 then
            return true
        end
    end
    return false
end

local function recordTeamCall(teamId, itemId, squadId)
    if itemId == nil then
        return
    end
    local teamCalls = ops.teamCalls[teamId]
    if not teamCalls then
        teamCalls = {}
        ops.teamCalls[teamId] = teamCalls
    end
    local entries = teamCalls[itemId]
    if not entries then
        entries = {}
        teamCalls[itemId] = entries
    end
    local keepWindow = OP_CFG.HUMAN_PREV_MAX_AGE + OP_CFG.HUMAN_POLL_PERIOD
    local w = 0
    for i = 1, #entries do
        local e = entries[i]
        if Clock.now >= e.at and (Clock.now - e.at) <= keepWindow then
            w += 1
            entries[w] = e
        end
    end
    for i = w + 1, #entries do
        entries[i] = nil
    end
    ops.callSeq += 1
    entries[w + 1] = { seq = ops.callSeq, at = Clock.now, squadId = squadId }
end

-- Executes a reinforcement call for `botLeader` and records stats, live combined-arms op, and optional debug notice.
local function executeCall(botLeader, role, item, target, reasonLabel, byRole, targetFlagKey)
    local teamId, squadId = botLeader.teamId, botLeader.squadId
    local ptsBefore = SquadManager:GetRequisitionPoints(teamId, squadId) or 0
    local ok, why = SquadManager:CallReinforcement(botLeader, item.id, target)
    local ptsAfter = SquadManager:GetRequisitionPoints(teamId, squadId) or 0
    local key = squadKey(teamId, squadId)
    if ok then
        Stats.Add("reinforcementsCalled")
        Stats.Add("reinforcements_" .. role)
        recordTeamCall(teamId, item.id, squadId)
        ops.humanPrev[key] = nil
        registerOp(role, teamId, squadId, botLeader.id, botLeader.onlineId ~= 0, target, targetFlagKey)
        squadNextTry[key] = Clock.now + SQUAD_COOLDOWN
        local nextRole = ROLE_CYCLE[role]
        if nextRole and byRole then
            local seen = { [role] = true }
            while nextRole and not isEnabledItem(byRole[nextRole]) and not seen[nextRole] do
                seen[nextRole] = true
                nextRole = ROLE_CYCLE[nextRole]
            end
            if nextRole and not isEnabledItem(byRole[nextRole]) then
                nextRole = nil
            end
        end
        squadGoals[key] = nextRole
        local line = string.format(
            "T%d S%d (%s) called %s (id=%d, cost=%d, pts %d->%d) at [%.0f, %.0f, %.0f] (%s) -> %s",
            teamId, squadId, tostring(botLeader.name), role, item.id, item.cost or 0, ptsBefore, ptsAfter,
            target.x, target.y, target.z, reasonLabel or "?", tostring(why)
        )
        Log.Limited("reinforcement call", "reinforcement: " .. line)
        notifyHumans(line)
    else
        Stats.Add("reinforcementsRefused")
        Stats.Add("reinforcementsRefused_" .. tostring(why))
        squadNextTry[key] = Clock.now + FAIL_COOLDOWN
        Log.Limited("reinforcement fail", string.format(
            "T%d S%d (%s) %s (id=%d, cost=%d, pts=%d) refused: %s",
            teamId, squadId, tostring(botLeader.name), role, item.id, item.cost or 0, ptsBefore, tostring(why)
        ))
    end
    return ok, why
end

-- Live world transform for a squad leader: prefer vehicle.transform while seated (a seated soldier's
-- worldTransform can stay at the boarding spot), else soldier.worldTransform.
local function leaderTransform(player)
    if not player then
        return nil
    end
    if player.inVehicle == true then
        local veh = player.vehicle
        if veh and veh.isValid ~= false and veh.transform then
            return veh.transform
        end
    end
    local sol = player.soldier
    if sol and sol.isValid ~= false then
        return sol.worldTransform
    end
    return nil
end

-- Infers the tactical objective of a human squad leader's smoke/artillery/V-1 call-in with zero raycasts:
-- ordered flag first, then hostile/contested flag in the leader's forward aim cone, then nearest hostile flag.
local function inferHumanTarget(player, role, squadLead)
    local teamId, squadId = player.teamId, player.squadId
    if squadLead and squadLead.OrderedFlagForSquad then
        local ordered = squadLead.OrderedFlagForSquad(teamId, squadId)
        if ordered and ordered.position and (not Points.Secured(ordered, teamId) or ordered.contested) then
            return ordered.position, ordered.key
        end
    end
    local tf = leaderTransform(player)
    local pos = tf and tf.trans or nil
    local fwd = tf and tf.forward or nil
    local pts = Points.List and Points.List() or {}
    if pos and fwd then
        local fl = math.sqrt(fwd.x * fwd.x + fwd.z * fwd.z)
        if fl > 1e-3 then
            local fx, fz = fwd.x / fl, fwd.z / fl
            local bestP, bestScore = nil, -1e9
            for i = 1, #pts do
                local p = pts[i]
                if p and p.position and Points.IsCapturable(p) and not Points.IsBase(p)
                    and (not Points.Secured(p, teamId) or p.contested) then
                    local dx, dz = p.position.x - pos.x, p.position.z - pos.z
                    local d = math.sqrt(dx * dx + dz * dz)
                    if d >= OP_CFG.HUMAN_AIM_MIN_DIST and d <= OP_CFG.HUMAN_AIM_MAX_DIST then
                        local dot = (dx * fx + dz * fz) / d
                        if dot >= OP_CFG.HUMAN_AIM_MIN_DOT then
                            local sc = dot - d * OP_CFG.HUMAN_AIM_DIST_PENALTY
                                + (p.contested and OP_CFG.HUMAN_AIM_CONTESTED_BONUS or 0.0)
                            if sc > bestScore then
                                bestScore = sc
                                bestP = p
                            end
                        end
                    end
                end
            end
            if bestP then
                return bestP.position, bestP.key
            end
        end
    end
    if pos then
        local bestP, bestD = nil, OP_CFG.HUMAN_NEAR_FLAG_DIST
        for i = 1, #pts do
            local p = pts[i]
            if p and p.position and Points.IsCapturable(p) and not Points.IsBase(p)
                and (not Points.Secured(p, teamId) or p.contested) then
                local d = flat(pos, p.position)
                if d < bestD then
                    bestD = d
                    bestP = p
                end
            end
        end
        if bestP then
            return bestP.position, bestP.key
        end
        if fwd then
            local fl = math.sqrt(fwd.x * fwd.x + fwd.z * fwd.z)
            local fx = fl > 1e-3 and (fwd.x / fl) or 0.0
            local fz = fl > 1e-3 and (fwd.z / fl) or 1.0
            local ahead = role == "smoke" and (OP_CFG.HUMAN_FALLBACK_AHEAD * OP_CFG.HUMAN_SMOKE_AHEAD_FRAC)
                or OP_CFG.HUMAN_FALLBACK_AHEAD
            return vector.create(pos.x + fx * ahead, pos.y, pos.z + fz * ahead), nil
        end
    end
    return nil, nil
end

local function countOtherTeamCalls(teamCalls, itemId, afterSeq, squadId)
    local entries = teamCalls and itemId ~= nil and teamCalls[itemId] or nil
    if not entries then
        return 0
    end
    local count = 0
    for i = 1, #entries do
        local e = entries[i]
        if e.seq > afterSeq and e.squadId ~= squadId then
            count += 1
        end
    end
    return count
end

local function countAllTeamCalls(teamCalls, itemId, afterSeq)
    local entries = teamCalls and itemId ~= nil and teamCalls[itemId] or nil
    if not entries then
        return 0
    end
    local now = Clock.now
    local keepWindow = OP_CFG.HUMAN_PREV_MAX_AGE + OP_CFG.HUMAN_POLL_PERIOD
    local count = 0
    for i = 1, #entries do
        local e = entries[i]
        if e.seq > afterSeq and now >= e.at and (now - e.at) <= keepWindow then
            count += 1
        end
    end
    return count
end

local function itemRawCues(it, prev)
    local prevState = prev.states[it.id]
    local reservedActivated = 0
    if prevState == OP_CFG.STATE_RESERVED then
        reservedActivated = prev.reservedPendingInUse[it.id] or 0
    end
    local deltaInUse = math.max(0, (it.inUse or 0) - (prev.inUse[it.id] or 0) - reservedActivated)
    local ownedAt = prev.reservedOwned[it.id]
    local reservedBlocked = ownedAt ~= nil
        and (prev.hasInUse[it.id] == true or (Clock.now >= ownedAt and (Clock.now - ownedAt) <= OP_CFG.HUMAN_PREV_MAX_AGE))
    local stateJump = 0
    if (prevState == STATE_IDLE and it.state ~= STATE_IDLE and it.state ~= STATE_DISABLED)
        or (prevState == OP_CFG.STATE_COOLDOWN
            and (it.state == OP_CFG.STATE_RESERVED or it.state == OP_CFG.STATE_INUSE))
        or (prevState == OP_CFG.STATE_INUSE and it.state == OP_CFG.STATE_RESERVED)
        or (prevState == OP_CFG.STATE_RESERVED and not reservedBlocked
            and (it.state == OP_CFG.STATE_INUSE or it.state == OP_CFG.STATE_COOLDOWN)) then
        stateJump = 1
    end
    return math.max(deltaInUse, stateJump)
end

local function snapshotHumanItems(prev, items, resetPrev, startSeq)
    if resetPrev then
        prev.callSeq = startSeq
        prev.wasReset = true
        for k in pairs(prev.states) do
            prev.states[k] = nil
        end
        for k in pairs(prev.inUse) do
            prev.inUse[k] = nil
        end
        for k in pairs(prev.hasInUse) do
            prev.hasInUse[k] = nil
        end
        for k in pairs(prev.reservedPendingInUse) do
            prev.reservedPendingInUse[k] = nil
        end
        for k in pairs(prev.reservedOwned) do
            prev.reservedOwned[k] = nil
        end
    end
    local now = Clock.now
    for j = 1, #items do
        local it = items[j]
        if it and it.id ~= nil then
            local oldInUse = prev.inUse[it.id]
            local hasInUse = it.inUse ~= nil
            local newInUse = it.inUse or 0
            prev.hasInUse[it.id] = hasInUse
            if it.state == OP_CFG.STATE_RESERVED then
                local prevPending = prev.reservedPendingInUse[it.id] or 0
                if hasInUse then
                    local bump = oldInUse ~= nil and math.max(0, newInUse - oldInUse) or 0
                    if prevPending > 0 and bump >= prevPending then
                        prev.reservedOwned[it.id] = nil
                    end
                    prev.reservedPendingInUse[it.id] = math.max(0, prevPending - bump)
                else
                    local ownedAt = prev.reservedOwned[it.id]
                    if ownedAt ~= nil and (now < ownedAt or (now - ownedAt) > OP_CFG.HUMAN_PREV_MAX_AGE) then
                        prev.reservedOwned[it.id] = nil
                        prev.reservedPendingInUse[it.id] = nil
                    end
                end
            else
                prev.reservedPendingInUse[it.id] = nil
                prev.reservedOwned[it.id] = nil
            end
            prev.states[it.id] = it.state
            prev.inUse[it.id] = newInUse
        end
    end
end

-- Lightweight 1 Hz detector for human squad leader call-ins (0 raycasts, never spends human points).
-- Watches requisition point drops + catalog state/inUse transitions so bots immediately surge on human support.
local function pollHumanCallIns(deltaTime, squadLead)
    if not PlayerManager or not PlayerManager.GetPlayers then
        return
    end
    ops.humanTimer -= deltaTime
    if ops.humanTimer > 0 then
        return
    end
    ops.humanTimer = OP_CFG.HUMAN_POLL_PERIOD
    local players = PlayerManager:GetPlayers()
    if not players then
        return
    end
    local now = Clock.now
    local startSeq = ops.callSeq
    local drops = ops.humanDrops
    local nDrops = 0
    local touched = ops.humanTouched
    local nTouched = 0
    local claimed = ops.humanClaimed
    for k in pairs(claimed) do
        claimed[k] = nil
    end
    for i = 1, #players do
        local p = players[i]
        if p and p.isValid and p.onlineId ~= 0 then
            local isActiveLeader = p.isSquadLeader
                and isValidTeam(p.teamId) and p.squadId and p.squadId >= 1 and p.squadId <= MAX_SQUAD_ID
            local curKey = isActiveLeader and squadKey(p.teamId, p.squadId) or nil
            local oldKey = ops.humanPrevKeyById[p.id]
            if oldKey ~= nil and oldKey ~= curKey then
                local oldPrev = ops.humanPrev[oldKey]
                if oldPrev and oldPrev.playerId == p.id then
                    ops.humanPrev[oldKey] = nil
                end
                ops.humanPrevKeyById[p.id] = nil
            end
            if isActiveLeader then
                local teamId, squadId = p.teamId, p.squadId
                local key = curKey
                local pts = SquadManager:GetRequisitionPoints(teamId, squadId)
                local items = SquadManager:GetReinforcements(teamId, squadId)
                if pts ~= nil and items and #items > 0 then
                    local prev = ops.humanPrev[key]
                    local sameLeaderFresh = prev ~= nil
                        and prev.playerId == p.id
                        and prev.at ~= nil
                        and now >= prev.at
                        and (now - prev.at) <= OP_CFG.HUMAN_PREV_MAX_AGE
                    local aliveLeader = isLivingLeader(p, nil)
                    local wasAlive = prev ~= nil and prev.wasAlive == true
                    if (aliveLeader or wasAlive) and sameLeaderFresh and prev.pts ~= nil and prev.pts > pts then
                        local drop = prev.pts - pts
                        local teamCalls = ops.teamCalls[teamId]
                        local prevSeq = prev.callSeq or 0
                        local bestCueDiff = 2.0
                        for j = 1, #items do
                            local it = items[j]
                            local prevState = it and prev.states[it.id] or nil
                            if it and (it.cost or 0) > 0
                                and (it.state ~= STATE_DISABLED or (prevState ~= nil and prevState ~= STATE_DISABLED)) then
                                local cost = it.cost
                                local rawCues = itemRawCues(it, prev)
                                local otherExec = countOtherTeamCalls(teamCalls, it.id, prevSeq, squadId)
                                if rawCues > otherExec
                                    and drop >= cost * OP_CFG.HUMAN_STATE_MIN_DROP_FRAC
                                    and drop <= cost * OP_CFG.HUMAN_MAX_DROP_FRAC then
                                    local d = math.abs(drop - cost) / cost
                                    if d < bestCueDiff then
                                        bestCueDiff = d
                                    end
                                end
                            end
                        end
                        nDrops += 1
                        local entry = drops[nDrops]
                        if not entry then
                            entry = {}
                            drops[nDrops] = entry
                        end
                        entry.p = p
                        entry.teamId = teamId
                        entry.squadId = squadId
                        entry.pts = pts
                        entry.prev = prev
                        entry.items = items
                        entry.drop = drop
                        entry.bestCueDiff = bestCueDiff
                        entry.aliveLeader = aliveLeader
                        entry.matchedItemId = nil
                        ops.humanPrevKeyById[p.id] = key
                    else
                        local resetPrev = false
                        if not prev then
                            prev = {
                                pts = pts,
                                playerId = p.id,
                                teamId = teamId,
                                at = now,
                                callSeq = startSeq,
                                wasReset = true,
                                wasAlive = aliveLeader,
                                states = {},
                                inUse = {},
                                hasInUse = {},
                                reservedPendingInUse = {},
                                reservedOwned = {},
                            }
                            ops.humanPrev[key] = prev
                        else
                            prev.pts = pts
                            prev.playerId = p.id
                            prev.teamId = teamId
                            prev.at = now
                            prev.wasAlive = aliveLeader
                            resetPrev = not sameLeaderFresh
                        end
                        ops.humanPrevKeyById[p.id] = key
                        nTouched += 1
                        touched[nTouched] = prev
                        snapshotHumanItems(prev, items, resetPrev, startSeq)
                    end
                end
            end
        end
    end
    for i = 2, nDrops do
        local cur = drops[i]
        local k = i - 1
        while k >= 1 and (drops[k].bestCueDiff > cur.bestCueDiff
            or (drops[k].bestCueDiff == cur.bestCueDiff and drops[k].squadId > cur.squadId)) do
            drops[k + 1] = drops[k]
            k -= 1
        end
        drops[k + 1] = cur
    end
    for i = 1, nDrops do
        local d = drops[i]
        local p, teamId, squadId, pts, prev, items, drop = d.p, d.teamId, d.squadId, d.pts, d.prev, d.items, d.drop
        -- Evaluate every raw catalog item (including 3+ vehicles and supply drops) with drop <= cost so
        -- a human tank or supply spend overlapping with squad score gain is never misclassified as artillery.
        -- Team-shared state/inUse cues are decremented by prior executeCall/human records after prev.callSeq
        -- and same-poll closer human claims.
        local matchedItem, matchedScore, matchedUsedCue = nil, -1e9, false
        local teamCalls = ops.teamCalls[teamId]
        local prevSeq = prev.callSeq or 0
        for j = 1, #items do
            local it = items[j]
            local prevState = it and prev.states[it.id] or nil
            if it and (it.cost or 0) > 0
                and (it.state ~= STATE_DISABLED or (prevState ~= nil and prevState ~= STATE_DISABLED)) then
                local cost = it.cost
                local rawCues = itemRawCues(it, prev)
                local otherExec = countOtherTeamCalls(teamCalls, it.id, prevSeq, squadId)
                local claimKey = it.id ~= nil and squadKey(teamId, it.id) or nil
                local priorClaimed = claimKey and (claimed[claimKey] or 0) or 0
                local stateCue = rawCues > (otherExec + priorClaimed)
                local minFrac = stateCue and OP_CFG.HUMAN_STATE_MIN_DROP_FRAC or OP_CFG.HUMAN_MIN_DROP_FRAC
                if drop >= cost * minFrac and drop <= cost * OP_CFG.HUMAN_MAX_DROP_FRAC then
                    local diff = math.abs(drop - cost) / cost
                    local sc = (stateCue and OP_CFG.HUMAN_STATE_CUE_BONUS or 0.0) - diff
                    if sc > matchedScore then
                        matchedScore = sc
                        matchedItem = it
                        matchedUsedCue = stateCue
                    end
                end
            end
        end
        if matchedItem and matchedUsedCue and matchedItem.id ~= nil then
            local claimKey = squadKey(teamId, matchedItem.id)
            claimed[claimKey] = (claimed[claimKey] or 0) + 1
            d.matchedItemId = matchedItem.id
        end
        local matchedRole = nil
        -- Require an untainted state/inUse transition for offensive human call-ins so team-shared InUse/CoolDown
        -- states cannot turn a solo-squad disband+reform point drop into a false smoke/artillery/V-1 op.
        if matchedItem and matchedUsedCue then
            local kind = normalizeKind(matchedItem.kind)
            if kind == "rocket" then
                matchedRole = "rocket"
            elseif kind == "artillery" then
                matchedRole = (matchedItem.cost or 0) >= ARTILLERY_COST_SPLIT and "artillery" or "smoke"
            end
        end
        if matchedRole and OP_CFG.ROLES[matchedRole] then
            local tgt, fk = inferHumanTarget(p, matchedRole, squadLead)
            if tgt then
                registerOp(matchedRole, teamId, squadId, p.id, true, tgt, fk)
                Log.Limited("human reinforcement", string.format(
                    "human T%d S%d (%s) detected %s call-in (pts %d->%d, flag=%s)",
                    teamId, squadId, tostring(p.name), matchedRole, prev.pts, pts, tostring(fk or "?")
                ))
            end
        end
        prev.pts = pts
        prev.playerId = p.id
        prev.teamId = teamId
        prev.at = now
        prev.wasAlive = d.aliveLeader
        nTouched += 1
        touched[nTouched] = prev
        snapshotHumanItems(prev, items, false, startSeq)
        d.p = nil
        d.prev = nil
        d.items = nil
    end
    for i = 1, nDrops do
        local d = drops[i]
        if d.matchedItemId ~= nil then
            recordTeamCall(d.teamId, d.matchedItemId, d.squadId)
            d.matchedItemId = nil
        end
    end
    local endSeq = ops.callSeq
    for i = 1, nTouched do
        local tp = touched[i]
        local oldSeq = tp.callSeq or 0
        local tc = ops.teamCalls[tp.teamId]
        local wasReset = tp.wasReset == true
        tp.wasReset = false
        for id, pending in pairs(tp.reservedPendingInUse) do
            local added = countAllTeamCalls(tc, id, oldSeq)
            local priorCalls = 0
            local priorPending = 0
            if wasReset then
                priorCalls = countAllTeamCalls(tc, id, 0) - added
                if priorCalls > 0 then
                    priorPending = math.max(0, priorCalls - (tp.inUse[id] or 0))
                end
            end
            local total = pending + priorPending + added
            if total > 0 then
                tp.reservedPendingInUse[id] = total
            else
                tp.reservedPendingInUse[id] = nil
            end
            if added > 0 or priorCalls > 0 then
                tp.reservedOwned[id] = now
            end
        end
        tp.callSeq = endSeq
        touched[i] = nil
    end
end

-- Periodic server tick: spreads bot squad leader evaluations across CHECK_PERIOD to avoid raycast spikes.
function Reinforcements.Update(bots, deltaTime, alive, squadLead)
    lastBots = bots
    if not SquadManager then
        return
    end
    pruneOps(Clock.now)
    pollHumanCallIns(deltaTime, squadLead)
    statusLogTimer -= deltaTime
    timer -= deltaTime
    if timer > 0 then
        return
    end

    local leaders = {}
    local leaderBots = {}
    for _, bot in ipairs(bots) do
        local player = bot and bot.player
        if player and player.isValid and player.onlineId == 0 and player.isSquadLeader
            and isValidTeam(player.teamId)
            and player.squadId and player.squadId >= 1 and player.squadId <= MAX_SQUAD_ID
            and not squadHasHuman(player.teamId, player.squadId) then
            local idx = #leaders + 1
            leaders[idx] = player
            leaderBots[idx] = bot
        end
    end
    local nLeaders = #leaders
    if nLeaders == 0 then
        timer = CHECK_PERIOD
        return
    end
    local batchSize = math.max(1, math.ceil(nLeaders * STEP_PERIOD / CHECK_PERIOD))
    timer = math.min(CHECK_PERIOD, math.max(STEP_PERIOD, CHECK_PERIOD * batchSize / nLeaders))

    local function finishSweep()
        lastCatalogSeen = sweepCatalogSeen
        lastTopPts = sweepTopPts
        lastTopInfo = sweepTopInfo
        sweepCatalogSeen = 0
        sweepTopPts = -1
        sweepTopInfo = "none"
    end

    local evaluated = 0
    local searches = 0
    while evaluated < batchSize and evaluated < nLeaders do
        if leaderCursor > nLeaders then
            if sweepTopPts >= 0 or sweepCatalogSeen > 0 then
                finishSweep()
            end
            leaderCursor = 1
        end
        local idx = leaderCursor
        local player = leaders[idx]
        local bot = leaderBots[idx]
        leaderCursor += 1
        evaluated += 1

        local teamId, squadId = player.teamId, player.squadId
        local key = squadKey(teamId, squadId)
        local pts = SquadManager:GetRequisitionPoints(teamId, squadId)
        local items = SquadManager:GetReinforcements(teamId, squadId)
        if items and #items > 0 then
            sweepCatalogSeen += 1
            logCatalogOnce(teamId, items)
        end
        if pts and pts > sweepTopPts then
            sweepTopPts = pts
            sweepTopInfo = string.format(
                "T%d S%d %s=%d pts (goal=%s, items=%d)",
                teamId, squadId, tostring(player.name), pts,
                tostring(squadGoals[key] or "-"),
                items and #items or 0
            )
        end
        if isLivingLeader(player, bot) and not isAirborneLeader(bot, player) and items and #items > 0 then
            if Clock.now >= (squadNextTry[key] or 0) then
                local byRole = classifyItems(items)
                local goal = squadGoals[key]
                if not goal or not isEnabledItem(byRole[goal]) then
                    goal = pickInitialGoal(squadId, byRole)
                    squadGoals[key] = goal
                end
                -- Promote a smoke squad to sector artillery once it has saved most of artillery's cost,
                -- leaving supply-drop squads unaffected so early ammo crates remain frequent.
                if goal == "smoke" and byRole.artillery and byRole.artillery.state ~= STATE_DISABLED
                    and (pts or 0) >= math.floor((byRole.artillery.cost or ARTILLERY_DEFAULT_COST) * ARTILLERY_PROMOTE_FRAC) then
                    goal = "artillery"
                    squadGoals[key] = goal
                end
                local item = goal and byRole[goal]
                -- When the desired item is cooling or capped (not idle, i.e. not just saving for points), allow a
                -- comparable-cost fallback.
                if item and not item.ready and item.state ~= STATE_IDLE then
                    local minFbCost = (item.cost or 0) * FALLBACK_MIN_COST_FRAC
                    for _, fb in ipairs(FALLBACK_ROLES) do
                        local fbItem = byRole[fb]
                        if fbItem and fbItem.ready and (fbItem.cost or 0) >= minFbCost then
                            goal, item = fb, fbItem
                            break
                        end
                    end
                end
                if item and item.ready then
                    local tf = leaderTransform(player)
                    if tf and tf.trans and tf.forward then
                        if searches >= MAX_TARGET_SEARCHES_PER_TICK then
                            leaderCursor -= 1
                            if items and #items > 0 then
                                sweepCatalogSeen -= 1
                            end
                            timer = math.min(timer, STEP_PERIOD)
                            break
                        end
                        searches += 1
                        local target, whyTarget, targetFlagKey = pickTarget(goal, player, tf, alive, bot)
                        if target then
                            executeCall(player, goal, item, target, whyTarget, byRole, targetFlagKey)
                        else
                            -- (No target: back off instead of repeating the sky search every sweep.)
                            squadNextTry[key] = Clock.now + FAIL_COOLDOWN
                        end
                    end
                end
            end
        end
        if leaderCursor > nLeaders then
            finishSweep()
            leaderCursor = 1
        end
    end
    if statusLogTimer <= 0 then
        statusLogTimer = STATUS_LOG_PERIOD
        local reportCatalog = lastTopPts >= 0 and lastCatalogSeen or sweepCatalogSeen
        local reportTop = lastTopPts >= 0 and lastTopInfo or sweepTopInfo
        Log.Limited("reinforcement status", string.format(
            "squad reinforcements status: SquadManager=active, botLeaders=%d, withCatalog=%d, top=%s",
            nLeaders, reportCatalog, reportTop
        ))
    end
end

-- Chat inspection and manual test helper (`!bots callin`, `!bots callin <role>`, `!bots callin self <role>`).
-- Automatic calls and default `!bots callin <role>` target bot-led squads; `self <role>` calls on the
-- requesting human squad leader's own squad for live verification.
function Reinforcements.Command(requester, args)
    if not SquadManager then
        return "SquadManager API is not available in this TONGA build."
    end
    if requester ~= nil and requester.isValid == false then
        return "requester is no longer valid."
    end
    local w1, w2 = (args or ""):match("^%s*(%S*)%s*(%S*)")
    w1, w2 = (w1 or ""):lower(), (w2 or ""):lower()
    local useSelf = (w1 == "self")
    local wantRole = useSelf and w2 or w1
    if wantRole == "v1" or wantRole == "jb2" then
        wantRole = "rocket"
    elseif wantRole == "supply" or wantRole == "crate" then
        wantRole = "supplydrop"
    elseif wantRole == "arty" then
        wantRole = "artillery"
    elseif wantRole == "tank" or wantRole == "heavy" then
        wantRole = "vehicle_heavy"
    elseif wantRole == "car" or wantRole == "light" then
        wantRole = "vehicle_light"
    end

    local validRequester = requester ~= nil
    local reqTeam = validRequester and requester.teamId or nil
    local players = PlayerManager and PlayerManager.GetPlayers and PlayerManager:GetPlayers() or {}
    if wantRole == "" or wantRole == "status" then
        local lines = {}
        for _, p in ipairs(players) do
            if p and p.isValid and p.isSquadLeader
                and p.squadId and p.squadId >= 1 and p.squadId <= MAX_SQUAD_ID
                and (not reqTeam or p.teamId == reqTeam) then
                local pts = SquadManager:GetRequisitionPoints(p.teamId, p.squadId)
                local items = SquadManager:GetReinforcements(p.teamId, p.squadId) or {}
                local readyList = {}
                local byRole = classifyItems(items)
                for r, it in pairs(byRole) do
                    if it.ready then
                        table.insert(readyList, r .. "(" .. tostring(it.cost) .. ")")
                    end
                end
                table.sort(readyList)
                local key = squadKey(p.teamId, p.squadId)
                local tag = (p.onlineId == 0) and "" or "[HUMAN]"
                table.insert(lines, {
                    pts = pts or -1,
                    text = string.format(
                        "T%d S%d %s%s: %s pts (items=%d, goal=%s, ready=%s)",
                        p.teamId, p.squadId, tag, tostring(p.name), tostring(pts), #items,
                        tostring(squadGoals[key] or "-"), #readyList > 0 and table.concat(readyList, ",") or "none"
                    ),
                })
            end
        end
        table.sort(lines, byPtsDesc)
        if #lines == 0 then
            return "no squad leaders found (SquadManager=active)."
        end
        local out = {}
        for i = 1, math.min(MAX_STATUS_LINES, #lines) do
            table.insert(out, lines[i].text)
        end
        return table.concat(out, " | ")
    end

    -- Place manual calls ahead of the requester so the drop or strike is immediately visible.
    local reqBot = validRequester and findBotForPlayer(requester) or nil
    local reqLiving = validRequester and isLivingLeader(requester, reqBot)
    local reqAirborne = validRequester and isAirborneLeader(reqBot, requester)
    if useSelf and reqAirborne then
        return "cannot call '" .. wantRole .. "' for self while airborne."
    end
    local reqTf = not reqAirborne and reqLiving and leaderTransform(requester) or nil
    local manualTarget = nil
    local manualTargetMissing = false
    if reqTf and reqTf.trans and reqTf.forward then
        local fl = math.sqrt(reqTf.forward.x ^ 2 + reqTf.forward.z ^ 2)
        local fx = fl > 1e-3 and (reqTf.forward.x / fl) or 0.0
        local fz = fl > 1e-3 and (reqTf.forward.z / fl) or 1.0
        local dist = (wantRole == "rocket" or wantRole == "artillery") and MANUAL_STRIKE_DIST or MANUAL_NEAR_DIST
        manualTarget = snapGround(vector.create(reqTf.trans.x + fx * dist, reqTf.trans.y, reqTf.trans.z + fz * dist))
        if manualTarget == nil then
            manualTargetMissing = true
        end
    end
    if useSelf and manualTargetMissing then
        return "no valid ground target found for '" .. wantRole .. "'."
    end

    local candidates = useSelf and { requester } or players
    local noTargetRole = nil
    local commandSearches = 0
    for _, p in ipairs(candidates) do
        local bot = findBotForPlayer(p)
        local elig = p and p.isValid and p.isSquadLeader
            and isValidTeam(p.teamId)
            and p.squadId and p.squadId >= 1 and p.squadId <= MAX_SQUAD_ID
            and (not reqTeam or p.teamId == reqTeam)
            and (useSelf or p.onlineId == 0) and isLivingLeader(p, bot)
            and (manualTarget ~= nil or not isAirborneLeader(bot, p))
        if elig then
            local items = SquadManager:GetReinforcements(p.teamId, p.squadId) or {}
            local byRole = classifyItems(items)
            local roleToCall = wantRole
            local item = byRole[wantRole]
            if not item and wantRole == "vehicle" then
                if byRole.vehicle_heavy and byRole.vehicle_heavy.ready then
                    roleToCall, item = "vehicle_heavy", byRole.vehicle_heavy
                elseif byRole.vehicle_light and byRole.vehicle_light.ready then
                    roleToCall, item = "vehicle_light", byRole.vehicle_light
                elseif useSelf then
                    if isEnabledItem(byRole.vehicle_heavy) then
                        roleToCall, item = "vehicle_heavy", byRole.vehicle_heavy
                    elseif isEnabledItem(byRole.vehicle_light) then
                        roleToCall, item = "vehicle_light", byRole.vehicle_light
                    end
                end
            end
            if item and (item.ready or useSelf) then
                local target = manualTarget
                local whyTarget = useSelf and "manual !bots callin self" or "manual !bots callin"
                local targetFlagKey = nil
                if not target then
                    if commandSearches >= MAX_COMMAND_SEARCHES then
                        noTargetRole = noTargetRole or roleToCall
                        break
                    end
                    -- Requester is dead or unspawned: fall back to tactical targeting instead of the bot's own feet.
                    local tf = leaderTransform(p)
                    if tf and tf.trans and tf.forward then
                        commandSearches += 1
                        local aliveList = Perception and Perception.Alive and Perception.Alive() or {}
                        target, whyTarget, targetFlagKey = pickTarget(roleToCall, p, tf, aliveList, bot)
                    end
                end
                if target then
                    local ok, why = executeCall(p, roleToCall, item, target, whyTarget, byRole, targetFlagKey)
                    return string.format(
                        "%s T%d S%d (%s) at [%.0f, %.0f, %.0f] -> %s (%s)",
                        roleToCall, p.teamId, p.squadId, tostring(p.name), target.x, target.y, target.z,
                        ok and "OK" or "FAILED", tostring(why)
                    )
                end
                noTargetRole = noTargetRole or roleToCall
            end
        end
    end
    if noTargetRole then
        if reqLiving then
            return "no valid target found for '" .. noTargetRole .. "'."
        end
        return "no valid target found for '" .. noTargetRole .. "' while dead/unspawned."
    end
    return "no eligible squad has '" .. wantRole .. "' ready (use '!bots callin' to see squad points)."
end

return Reinforcements
