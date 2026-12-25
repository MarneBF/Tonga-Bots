-- The team director, once a second: which flag each bot goes for, so a team spreads over the flags, defends held
-- flags according to the active sector mode, and keeps attackers on a flag while they make progress. Applied via
-- Conquest.Choose. In 2-flag sectors (e.g. Breakthrough), uses an order-independent 1D dynamic-programming squad
-- allocator across attack (0 held), guard-vs-assault (1 held), and patrol (2 held) phases to keep squads and vehicle
-- crews intact.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Points = require('Points')
local GameMode = require('GameMode')
local SquadLead = require('SquadLead')
local Perception = require('../Combat/Perception')
local Vehicles = require('../Vehicles')

local Director = {}
local activeReinf = nil
local activeAnchorFn = nil

local PERIOD = 1.0
local FIRST_PERIOD = 0.85 -- phase-offsets Director after tick 1 away from Points (0.5/1.0), Fortify (0.65), and Revive (0.25)
local LOG_PERIOD = 30.0

-- Tunable commander parameters (packed in one table to stay well below LuaJIT's 60-upvalue limit).
local CFG = {
    -- 2-flag sector DP tuning (Breakthrough / 2-flag Conquest)
    FRESH_SPAWN_REUNITE_DIST = 36.5, -- m; fresh respawn beyond this distance may reunite with its squad
    W_SPLIT = 1500.0, -- penalty for splitting a squad across two flags
    W_SWITCH = 300.0, -- per-member hysteresis against switching an active attack/patrol flag
    W_ROLE_SWITCH = 350.0, -- per-member hysteresis against switching between guard and assault
    LAMBDA_BAL = 40.0, -- quadratic balance penalty weight on (nA - targetA)^2
    RELEASE_MIN_DIST = 45.0, -- m; minimum distance from flag before releasing an over-cap squad
    ASSAULT_RETAIN_DIST = 140.0, -- m; max distance to retain an active assault lock on the lone hostile flag
    GUARD_RETAIN_DIST = 90.0, -- m; max distance to retain an active guard lock on the held flag
    PROGRESS_WINDOW = 45.0, -- s; progress window before an attacker lock expires
    STALL_PROGRESS_WINDOW = 18.0, -- s; shortened lock window when nav reports path failure or no floor
    PROGRESS_STEP = 10.0, -- m; distance improvement required to refresh progress
    BT_CONTESTED_GUARD_BONUS = 140.0, -- per-member priority boost to guard a contested held flag in 2-flag held==1
    TIMEOUT_REDIRECT_PENALTY = 2000.0, -- per-member redirect penalty on a timed-out attacker's previous flag when the other hostile flag has no attackers

    -- NavMesh reachability and path-stall synergy
    DISCONNECTED_PENALTY = 2000.0, -- per-member penalty when NavMesh:IsReachable returns (false, true) without links
    PATH_STALL_PENALTY = 185.0, -- per-stalled-member penalty when nav.failed >= 2 or flag has no reachable floor

    -- Multi-flag whole-squad Conquest commander (nf >= 3)
    CQ_GUARD_FRAC = 0.24, -- baseline fraction of team allocated to defend held flags
    CQ_W_SWITCH = 320.0, -- per-member hysteresis against switching active Conquest objective
    CQ_ROLE_SWITCH = 420.0, -- per-member hysteresis against pulling an active attacking squad onto garrison
    CQ_W_SPLIT_KEEP = 950.0, -- cohesion bonus for joining locked/capturing squadmates on the same flag
    CQ_OVERLOAD = 95.0, -- quadratic overload penalty weight per unit above flag target share
    CQ_UNCOV_BONUS = 445.0, -- per-member urgency bonus to cover an uncovered hostile flag
    CQ_CONTESTED_DEF_BONUS = 380.0, -- per-member priority to defend a contested held flag with a whole squad
    CQ_FRONT_DEF_BONUS = 190.0, -- per-member priority to guard the frontline held flag nearest hostile
    CQ_GUARD_SPREAD_PENALTY = 450.0, -- per-member penalty to spread additional guards across held flags before stacking
    CQ_CONTESTED_ATK_BONUS = 195.0, -- per-member priority to reinforce a contested hostile flag
    CQ_RETAKE_BONUS = 370.0, -- per-member priority to retake a recently lost flag
    CQ_NEUTRAL_BONUS = 195.0, -- per-member priority to capture an unowned neutral flag
    CQ_ARMOUR_FRONT_BONUS = 420.0, -- per-member priority for armored vehicles on contested/frontline hostile flags
    CQ_MAX_GUARD_DIST = 155.0, -- m; max travel distance to guard frontline held flags
    CQ_CONTESTED_EXTRA_DIST = 85.0, -- m; extra travel radius to defend contested held flags beyond CQ_MAX_GUARD_DIST
    CQ_QUIET_GUARD_DIST = 75.0, -- m; max travel distance to guard quiet non-frontline rear flags
    CQ_GUARD_RETAIN_HYST = 30.0, -- m; extra retention hysteresis above dispatch distance to prevent boundary oscillation
    CQ_SINGLE_HOSTILE_GUARD_DIST = 220.0, -- m; max travel distance to guard frontline held flag when hostile == 1
    CQ_CONTESTED_FALLBACK_DIST = 420.0, -- m; fallback max travel distance to rescue an unguarded contested held flag
    CQ_REFINE_PASSES = 2, -- exact best-response whole-squad refinement passes
    CQ_REFINE_MARGIN = 45.0, -- minimum per-member net cost improvement required for a refinement move

    -- Combined-arms squad reinforcement synergy (smoke barrage / sector artillery / V-1 crater surge)
    REINF_SMOKE_BONUS = 145.0, -- per-member attack priority for nearby/uncommitted squads on a friendly-smoked hostile flag
    REINF_ARTY_BONUS = 240.0, -- per-member attack priority for nearby/uncommitted squads on a friendly-bombarded hostile flag
    REINF_ROCKET_BONUS = 300.0, -- per-member attack priority for nearby/uncommitted squads on a friendly V-1 / JB-2 struck hostile flag
    REINF_CALLER_BONUS = 420.0, -- extra per-member cohesion bonus for the calling squad to follow its own support
    REINF_HUMAN_BONUS = 160.0, -- extra per-member priority when a human squad leader called the support
    REINF_ARMOUR_BONUS = 110.0, -- extra per-member spearhead bonus for nearby armor pushing a supported hostile flag
    REINF_FOCUS_DIST = 150.0, -- m; smooth ramp cutoff for non-calling squads to surge onto a supported flag
    REINF_TARGET_SHIFT = 3.0, -- 2-flag DP target shift toward a supported hostile flag (preserves minA/minB >= 1)
    REINF_COMBO_MULT = 1.25, -- multiplier when smoke and artillery/V-1 overlap on the same hostile flag
    REINF_SHIFT_MIN_DIFF = 0.05, -- minimum weight asymmetry before shifting 2-flag DP target
    REINF_GUARD_SHIFT_FRAC = 0.75, -- fraction of REINF_TARGET_SHIFT drawn from quiet held-flag guards in 2-flag 1-held
    REINF_CQ_WEIGHT_BOOST = 0.08, -- subtle multi-flag Conquest target weight boost (avoids global reshuffle on op expiry)

    -- Dynamic frontline pressure & adaptive guard allocation (eliminates rigid 4/6/8 guard caps and flag seesaw)
    DYN_W_CONTESTED = 0.65, -- pressure contribution while a held flag is actively contested
    DYN_W_CONSOLIDATE = 0.35, -- decaying pressure while consolidating a freshly captured or recently contested flag
    DYN_W_COMBAT = 0.10, -- pressure per friendly defender actively in combat near the held flag (capped at 4)
    DYN_W_SPOTTED = 0.25, -- pressure when a team-spotted enemy is detected near the held flag
    DYN_W_SEESAW = 0.18, -- pressure per rolling ownership flip (stabilizes ping-ponging flags)
    DYN_CONSOLIDATE_SEC = 22.0, -- s; post-capture consolidation hold before draining defenders
    DYN_POST_CONTEST_SEC = 20.0, -- s; post-contest mop-up hold before draining defenders
    DYN_SEESAW_TAU = 90.0, -- s; exponential decay time constant for rolling flag flip heat
    DYN_PRESSURE_DECAY = 0.05, -- pressure units/s slow release rate (fast rise, slow decay prevents thrash)
    DYN_HOT_PRESSURE = 0.30, -- pressure turn-on threshold treating a held flag as active/consolidating frontline
    DYN_HOT_OFF_PRESSURE = 0.15, -- Schmitt-trigger turn-off threshold (prevents hot/quiet boundary flicker)
    DYN_COMBAT_RADIUS = 55.0, -- m; radius around a held flag for friendly defender InCombat pressure
    DYN_SPOTTED_RADIUS = 65.0, -- m; radius around a held flag for team-spotted enemy intel
    DYN_SPOTTED_AGE = 12.0, -- s; max age for team-spotted enemy intel
    DYN_BT_ATK_BASE_FRAC = 0.39, -- 2-flag 1-held baseline guard fraction for attackers / symmetric teams (~40-43% at n=28)
    DYN_BT_ATK_SUP_FLOOR_FRAC = 0.35, -- floor on 2-flag attacker guard fraction during calm combined-arms surge (never drains to 5-7 bots)
    DYN_BT_DEF_BASE_FRAC = 0.56, -- 2-flag 1-held baseline guard fraction for Breakthrough defending team (caps counter-attack <= 44%)
    DYN_BT_PRESSURE_FRAC = 0.16, -- extra 2-flag guard fraction per unit of held-flag pressure
    DYN_BT_MAX_GUARD_FRAC = 0.68, -- upper cap on 2-flag 1-held guard fraction (keeps defender counter-attack bounded to ~9-12 bots)
    DYN_CQ_HOLD_SCALE = 0.38, -- extra Conquest guard fraction per unit of hold ratio above 0.40 (locks down a lead)
    DYN_CQ_PRESSURE_FRAC = 0.11, -- extra Conquest team guard fraction per unit of total held-flag pressure
    DYN_CQ_MAX_PRESSURE_FRAC = 0.24, -- cap on pressure-driven Conquest guard budget expansion
    DYN_CQ_MAX_GUARD_FRAC = 0.56, -- hard upper cap on Conquest team guard fraction
    DYN_CQ_CAP_PER_PRESSURE = 6.0, -- extra per-flag guard slots per unit of flag pressure (replaces fixed 4/6/8 caps)
    DYN_CQ_PRESSURE_BONUS = 220.0, -- per-member dispatch priority scaling with flag pressure
    DYN_STATE_TTL = 300.0, -- s; eviction age for inactive per-flag defense memory entries
    DYN_STATE_MAX = 64, -- max per-team per-flag defense memory entries
    DYN_SEESAW_EPS = 0.01, -- floor below which decaying flip heat snaps to zero
    DYN_SEESAW_MAX = 3.0, -- upper cap on stored rolling ownership flip heat
    DYN_SEESAW_PRESSURE_CAP = 2.5, -- cap on flip heat contributing to flag threat pressure
    DYN_COMBAT_CAP = 4, -- max nearby in-combat friendly defenders counted toward flag pressure
    DYN_MAX_PRESSURE = 1.50, -- upper clamp on raw per-flag threat pressure
    DYN_PRESSURE_RISE = 0.70, -- smoothing factor for non-contested upward pressure steps
    DYN_BT_MIN_ASSAULT_N = 12, -- team size threshold for reserving 4 attackers in 2-flag held==1
    DYN_BT_MIN_ASSAULT = 4, -- minimum attackers reserved in 2-flag held==1 for teams >= DYN_BT_MIN_ASSAULT_N
    DYN_CQ_MAX_FLAG_CAP = 16, -- upper cap on dynamic per-flag guard slots in Conquest
    DYN_CQ_MIN_FLAG_CAP = 8, -- lower bound on the dynamic per-flag guard ceiling in Conquest
    DYN_CQ_FLAG_CAP_FRAC = 0.45, -- team-size fraction scaling dynamic per-flag guard ceiling
    DYN_CQ_HOLD_BASE = 0.40, -- hold-ratio threshold above which Conquest guard posture scales up
    DYN_CQ_MIN_ATK_N = 8, -- team size threshold for reserving 4 attackers in Conquest
    DYN_CQ_MIN_ATK = 4, -- minimum attackers reserved in Conquest for teams >= DYN_CQ_MIN_ATK_N
    DYN_CQ_RETAIN_HEADROOM = 4, -- extra guard retention headroom above dispatch budget to prevent flicker
    DYN_BT_CALLER_PROTECT_BAL_FRAC = 0.5, -- cap 2-flag held==1 caller discount when defending/consolidating (< 1 squad balance step)
    DYN_BT_CALLER_CALM_BAL_FRAC = 1.5, -- cap 2-flag held==1 caller discount when held flag is calm (allows caller release, never drains below 2 squads)
}

local REACH_CELL_XZ = 8.0 -- m; horizontal quantization cell size for reachability cache
local REACH_CELL_Y = 3.0 -- m; vertical quantization cell size for reachability cache
local REACH_CACHE_TTL = 5.0 -- s; short-lived reachability cache TTL
local REACH_CACHE_STALE_MAX = 30.0 -- s; max staleness to reuse an expired cell entry under query budget cap
local REACH_LAST_TTL = 15.0 -- s; per-group fallback memory when moving across cells under query budget cap
local REACH_LAST_MAX = 128 -- max per-leadId fallback entries retained in ring buffer
local REACH_LAST_BASE_MOVE = 12.0 -- m; base flat displacement allowance for per-leadId fallback memory
local REACH_LAST_SPEED_ALLOW = 12.0 -- m/s; kinematic flat speed allowance per elapsed second
local REACH_LAST_MAX_MOVE = 180.0 -- m; upper flat displacement cap invalidating per-leadId fallback memory
local REACH_LAST_BASE_DY = 4.0 -- m; base vertical displacement allowance for per-leadId fallback memory
local REACH_LAST_DY_SPEED = 2.0 -- m/s; kinematic vertical speed allowance per elapsed second
local REACH_LAST_MAX_DY = 24.0 -- m; upper vertical displacement cap invalidating per-leadId fallback memory
local REACH_CACHE_MAX = 256 -- max cached (flag, quantized cell) entries across all flags
local LINK_CACHE_TTL = 5.0 -- s; refresh interval for NavMesh:GetLinks() when NavMesh:HasLinks() is absent
local FLOOR_DROP_PROBE_DY = 6.0 -- m; downward snap probe when raw flag.position fails reachability on multi-floor flags
local FLOOR_DROP_MIN_DY = 2.0 -- m; minimum drop below raw flag.position to confirm a distinct lower capture floor
local ANCHOR_SHIFT_DY = 1.5 -- m; vertical shift in resolved flag anchor that invalidates cached reachability
local MAX_REACH_CACHE_COORD = 1e5 -- m; skip quantized 8 m cell cache beyond this radius to prevent double-precision key collisions
local MAX_REACH_CHECKS_PER_TEAM = 12 -- hard per-team NavMesh:IsReachable query cap per 1 Hz Director update
local LOCK_REACH_CHECKS_PER_TEAM = 6 -- per-team NavMesh:IsReachable share for 2-flag lock verification when free groups exist
local MAX_REACH_CHECKS_PER_TICK = 24 -- hard per-tick NavMesh:IsReachable query cap across both teams

local MAX_FLAT_DIST = 1e6 -- m; clamp extreme/non-finite flat distances below DP_INF
local DP_INF = 1e18
local DP_INIT_CAP = 64
local DP_EPS = 1e-6
local DP_ONE_SIDED_DISC_PENALTY = 1e6 -- per-member override so balance never pulls disconnected groups past reachable flags

local dpCap = DP_INIT_CAP
local dpStride = DP_INIT_CAP + 1
local timer = 0.0
local logTimer = 0.0
local now = 0.0
local firstUpdate = true
local sortEpoch = 1

-- Per-team sector epoch for canonical tie-breaking (cleared on Reset).
local teamSector = { [1] = nil, [2] = nil }

-- Per-team per-flag dynamic defense pressure & seesaw memory (cleared on Reset, bounded per team).
local defState = { [1] = {}, [2] = {} }

-- Quantized cell reachability cache and per-tick/per-team query budget state (cleared on Reset).
local reach = {
    hasLinks = false,
    linksAt = -1e9,
    tickChecks = 0,
    teamChecks = 0,
    missedCap = false,
    lastUncertain = false,
    teamCursor = { [1] = 0, [2] = 0 },
    lockCursor = { [1] = 0, [2] = 0 },
    val = {},
    exp = {},
    anchorY = {},
    lastVal = {},
    lastExp = {},
    lastX = {},
    lastY = {},
    lastZ = {},
    lastAt = {},
    lastSlot = {},
    lastRingId = {},
    lastRingHead = 0,
    lastFree = {},
    lastFreeTop = 0,
    ringFlag = {},
    ringCell = {},
    ringHead = 0,
}

-- Reusable module-level scratch buffers and object pools to minimize 1 Hz GC churn.
local scr = {
    objectives = {},
    units = {},
    unitPool = {},
    counts = {},
    guards = {},
    sigBuf = {},
    sortObjectives = nil,
    ordIdx = {},
    keyToIdx = {},
    isHeld = {},
    isContested = {},
    isRetake = {},
    isNeutral = {},
    isFrontHeld = {},
    isFrontHostile = {},
    flagAllDisc = {},
    guardCap = {},
    attackGroups = {},
    flagWeight = {},
    flagSup = {},
    flagPressure = {},
    flagHot = {},
    targetAtt = {},
    vehBuckets = {},
    vehList = {},
    vehPool = {},
    footList = {},
    footBySq = {},
    footSqOrder = {},
    sqPool = {},
    groups = {},
    groupPool = {},
    lockSqFlag = {},
    lockSqPool = {},
    lockSqUsed = 0,
    deadIds = {},
    lockCand = {},
    lockCandPool = {},
    lockFootBySqA = {},
    lockFootBySqB = {},
}

-- Pre-allocated flat DP buffers (initial capacity 64, expanded on demand if freeTotal > dpCap).
local dpCostPrev = {}
local dpCostCurr = {}
local dpSwPrev = {}
local dpSwCurr = {}
local dpTakeA = {}
local dpTakeMap = {}
for i = 0, DP_INIT_CAP do
    dpCostPrev[i] = DP_INF
    dpCostCurr[i] = DP_INF
    dpSwPrev[i] = 0
    dpSwCurr[i] = 0
end

local function clearArray(t)
    for i = #t, 1, -1 do
        t[i] = nil
    end
end

local function clearMap(t)
    for k in pairs(t) do
        t[k] = nil
    end
end

local function isFinite(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function isValidPos(p)
    local tp = type(p)
    return (tp == "table" or tp == "userdata" or tp == "vector") and isFinite(p.x) and isFinite(p.z)
end

local function isValidFlag(p)
    return p ~= nil
        and p.key ~= nil
        and not (type(p.key) == "number" and p.key ~= p.key)
        and isValidPos(p.position)
end

local function safeId(id)
    return isFinite(id) and id or 0
end

local function safeSquad(sq)
    return (isFinite(sq) and sq > 0) and sq or 0
end

local function sanitizeMaxCapture(rawCap)
    if isFinite(rawCap) and rawCap > 0 then
        return math.floor(rawCap)
    end
    return 6
end

local function sanitizeProgress(o)
    local best = o.directorBest
    if best == nil or not isFinite(best) then
        best = math.huge
        if o.directorBest ~= nil and o.directorBest ~= math.huge then
            o.directorBest = math.huge
        end
    end
    local progAt = o.directorProgressAt
    local clockBack = false
    if progAt ~= nil and (not isFinite(progAt) or now < progAt) then
        progAt = now
        o.directorProgressAt = now
        clockBack = true
    elseif progAt == nil then
        progAt = now - CFG.PROGRESS_WINDOW - 1.0
    end
    return best, progAt, clockBack
end

local function ensureDpCapacity(need)
    if need <= dpCap then
        return
    end
    local oldCap = dpCap
    local newCap = dpCap
    while newCap < need do
        newCap *= 2
    end
    for i = oldCap + 1, newCap do
        dpCostPrev[i] = DP_INF
        dpCostCurr[i] = DP_INF
        dpSwPrev[i] = 0
        dpSwCurr[i] = 0
    end
    dpCap = newCap
    dpStride = newCap + 1
end

function Director.Reset()
    timer = 0.0
    logTimer = 0.0
    now = 0.0
    firstUpdate = true
    sortEpoch = 1
    teamSector[1] = nil
    teamSector[2] = nil
    clearMap(defState[1])
    clearMap(defState[2])
    reach.hasLinks = false
    reach.linksAt = -1e9
    reach.tickChecks = 0
    reach.teamChecks = 0
    reach.missedCap = false
    reach.lastUncertain = false
    reach.teamCursor[1] = 0
    reach.teamCursor[2] = 0
    reach.lockCursor[1] = 0
    reach.lockCursor[2] = 0
    reach.val = {}
    reach.exp = {}
    reach.anchorY = {}
    reach.lastVal = {}
    reach.lastExp = {}
    reach.lastX = {}
    reach.lastY = {}
    reach.lastZ = {}
    reach.lastAt = {}
    reach.lastSlot = {}
    reach.lastRingId = {}
    reach.lastRingHead = 0
    reach.lastFree = {}
    reach.lastFreeTop = 0
    reach.ringFlag = {}
    reach.ringCell = {}
    reach.ringHead = 0
    clearArray(scr.objectives)
    clearArray(scr.units)
    clearArray(scr.unitPool)
    clearArray(scr.vehList)
    clearArray(scr.vehPool)
    clearArray(scr.footList)
    clearArray(scr.groups)
    clearArray(scr.groupPool)
    clearArray(scr.sqPool)
    clearArray(scr.lockSqPool)
    clearArray(scr.deadIds)
    clearArray(scr.lockCand)
    clearArray(scr.lockCandPool)
    clearMap(scr.vehBuckets)
    clearMap(scr.footBySq)
    clearMap(scr.lockSqFlag)
    clearMap(scr.lockFootBySqA)
    clearMap(scr.lockFootBySqB)
    clearMap(scr.flagSup)
    clearMap(scr.flagPressure)
    clearMap(scr.flagHot)
    scr.lockSqUsed = 0
    scr.sortObjectives = nil
    activeReinf = nil
    activeAnchorFn = nil
end

local function flat(a, b)
    local dx = a.x - b.x
    local dz = a.z - b.z
    local d = math.sqrt(dx * dx + dz * dz)
    if not isFinite(d) or d >= MAX_FLAT_DIST then
        return MAX_FLAT_DIST
    end
    return d
end

-- Compute 1 Hz order-independent per-flag threat pressure using only fair battlefield signals:
-- active contestation, post-capture / post-contest consolidation timers, friendly InCombat defenders,
-- team-spotted enemy intel, and rolling ownership flip (seesaw) heat. Fast rise, slow decay.
local function updateFlagDefenseState(team, objectives, units)
    local teamMem = defState[team]
    local flagPressure = scr.flagPressure
    local flagHot = scr.flagHot
    local nf = #objectives
    local memCount = 0
    for fk, st in pairs(teamMem) do
        if st.lastAt ~= nil and now < st.lastAt then
            st.lastAt = now
            memCount += 1
        elseif st.lastAt ~= nil and (now - st.lastAt) > CFG.DYN_STATE_TTL then
            teamMem[fk] = nil
        else
            memCount += 1
        end
    end
    local combatR2 = CFG.DYN_COMBAT_RADIUS * CFG.DYN_COMBAT_RADIUS
    local hasInCombat = Perception ~= nil and Perception.InCombat ~= nil
    local hasSpotted = Perception ~= nil and Perception.NearestSpotted ~= nil
    for f = 1, nf do
        local obj = objectives[f]
        local fk = obj.key
        local held = Points.Secured(obj, team)
        local st = teamMem[fk]
        if not st then
            if memCount < CFG.DYN_STATE_MAX then
                st = {
                    seen = false,
                    wasHeld = held,
                    capturedAt = -1e9,
                    lastContestedAt = -1e9,
                    lastAt = now,
                    flipHeat = 0.0,
                    pressure = 0.0,
                    hot = false,
                }
                teamMem[fk] = st
                memCount += 1
            end
        end
        local pressure = 0.0
        if st then
            local dtEff = now >= st.lastAt and math.min(CFG.DYN_STATE_TTL, now - st.lastAt) or 0.0
            if now < st.capturedAt then
                st.capturedAt = -1e9
            end
            if now < st.lastContestedAt then
                st.lastContestedAt = -1e9
            end
            if dtEff > 0.0 and st.flipHeat > 0.0 then
                st.flipHeat = st.flipHeat * math.exp(-dtEff / CFG.DYN_SEESAW_TAU)
                if st.flipHeat < CFG.DYN_SEESAW_EPS then
                    st.flipHeat = 0.0
                end
            end
            if not st.seen then
                st.seen = true
                st.wasHeld = held
            elseif held ~= st.wasHeld then
                st.flipHeat = math.min(CFG.DYN_SEESAW_MAX, st.flipHeat + 1.0)
                if held then
                    st.capturedAt = now
                    st.lastContestedAt = -1e9
                end
                st.wasHeld = held
            end
            local rawP = 0.0
            if held then
                if obj.contested then
                    st.lastContestedAt = now
                    rawP += CFG.DYN_W_CONTESTED
                end
                local postContestRem = CFG.DYN_POST_CONTEST_SEC - (now - st.lastContestedAt)
                local postCapRem = CFG.DYN_CONSOLIDATE_SEC - (now - st.capturedAt)
                local postContestFrac = postContestRem > 0.0 and (postContestRem / CFG.DYN_POST_CONTEST_SEC) or 0.0
                local postCapFrac = postCapRem > 0.0 and (postCapRem / CFG.DYN_CONSOLIDATE_SEC) or 0.0
                local consolFrac = math.max(postContestFrac, postCapFrac)
                if consolFrac > 0.0 then
                    rawP += CFG.DYN_W_CONSOLIDATE * consolFrac
                end
                if hasInCombat then
                    local combatNear = 0
                    local ox, oz = obj.position.x, obj.position.z
                    for i = 1, #units do
                        local u = units[i]
                        local dx = u.position.x - ox
                        local dz = u.position.z - oz
                        if dx * dx + dz * dz <= combatR2 and Perception.InCombat(u.bot.player.id) then
                            combatNear += 1
                            if combatNear >= CFG.DYN_COMBAT_CAP then
                                break
                            end
                        end
                    end
                    rawP += combatNear * CFG.DYN_W_COMBAT
                end
                if hasSpotted and Perception.NearestSpotted(team, obj.position, CFG.DYN_SPOTTED_AGE, CFG.DYN_SPOTTED_RADIUS) ~= nil then
                    rawP += CFG.DYN_W_SPOTTED
                end
                if st.flipHeat > 0.0 then
                    rawP += math.min(st.flipHeat, CFG.DYN_SEESAW_PRESSURE_CAP) * CFG.DYN_W_SEESAW
                end
                if rawP > CFG.DYN_MAX_PRESSURE then
                    rawP = CFG.DYN_MAX_PRESSURE
                end
            end
            if rawP >= st.pressure then
                if obj.contested then
                    st.pressure = rawP
                else
                    st.pressure = st.pressure + (rawP - st.pressure) * CFG.DYN_PRESSURE_RISE
                end
            else
                local decay = dtEff > 0.0 and (CFG.DYN_PRESSURE_DECAY * dtEff) or 0.0
                st.pressure = math.max(rawP, st.pressure - decay)
            end
            st.lastAt = now
            pressure = held and st.pressure or 0.0
            if not held then
                st.hot = false
            elseif obj.contested == true or pressure >= CFG.DYN_HOT_PRESSURE then
                st.hot = true
            elseif pressure < CFG.DYN_HOT_OFF_PRESSURE then
                st.hot = false
            end
        end
        flagPressure[f] = pressure
        flagHot[f] = held and (obj.contested == true or (st ~= nil and st.hot == true))
    end
end

local function flagSupportFor(team, flagKey)
    if activeReinf and activeReinf.FlagSupport and flagKey ~= nil then
        return activeReinf.FlagSupport(team, flagKey)
    end
    return nil
end

local function isCallerSquadFor(sup, sq)
    return sup ~= nil and sq ~= nil and sq > 0 and sup.callerSquads ~= nil and sup.callerSquads[sq] == true
end

local function groupMatchesCaller(g, sup)
    if not sup or not g then
        return false
    end
    if isCallerSquadFor(sup, g.sq) then
        return true
    end
    if g.hasMultiSq and g.sqs then
        for sq in pairs(g.sqs) do
            if isCallerSquadFor(sup, sq) then
                return true
            end
        end
    end
    return false
end

-- Per-group combined-arms cost discount (positive value subtracted from flag attack cost) when friendly
-- smoke, sector artillery, or V-1/JB-2 support is active on the target hostile flag.
-- Uses constant role weights (zero mid-barrage phase oscillation), continuous distance decay, and never yanks
-- non-calling squads that are already mid-assault on another flag (preventing A->B->A ping-pong on expiry).
local function reinfGroupBonus(g, sup, avgDist, committedElsewhere)
    if not sup then
        return 0.0
    end
    local isCallerSq = groupMatchesCaller(g, sup)
    local scale = 1.0
    if not isCallerSq then
        if committedElsewhere then
            return 0.0
        end
        if avgDist ~= nil then
            local maxD = CFG.REINF_FOCUS_DIST
            if avgDist >= maxD then
                return 0.0
            end
            scale = 1.0 - (avgDist / maxD)
        end
    end
    local base = CFG.REINF_SMOKE_BONUS
    if sup.role == "rocket" then
        base = CFG.REINF_ROCKET_BONUS
    elseif sup.role == "artillery" then
        base = CFG.REINF_ARTY_BONUS
    end
    local comboMult = sup.combo and CFG.REINF_COMBO_MULT or 1.0
    local perBot = base * comboMult * scale
    if isCallerSq then
        perBot = perBot + CFG.REINF_CALLER_BONUS
    end
    if sup.isHuman then
        perBot = perBot + CFG.REINF_HUMAN_BONUS * scale
    end
    if g.armour then
        perBot = perBot + CFG.REINF_ARMOUR_BONUS * scale
    end
    return perBot * g.size
end

-- Detect whether a bot is actively stalled or failing pathing on `flagKey` (aligned with Conquest.lua flag fields).
local function isUnitPathStalled(u, flagKey)
    local bot = u.bot
    local o = bot.objective
    if not o then
        return false
    end
    local fl = o.flag
    local navBelongsToFlag = (fl ~= nil and fl.key == flagKey)
        or (o.directorKey == flagKey and (fl == nil or fl.key == nil))
    if navBelongsToFlag then
        local nav = bot.nav
        if nav and isFinite(nav.failed) and nav.failed >= 2 then
            local owner = nav.goalOwner
            if owner == nil or owner == fl or (fl ~= nil and owner == fl.supportOwner) then
                return true
            end
        end
    end
    if fl then
        if fl.key == flagKey and fl.localNoFloor == true then
            return true
        end
        local flFail = fl.failedLocal and fl.failedLocal[flagKey]
        if flFail ~= nil and isFinite(flFail.untilAt) and flFail.untilAt > now then
            return true
        end
    end
    return false
end

local function isLastReachDisplaced(slot, leadPos)
    local lastAt = reach.lastAt[slot]
    if lastAt == nil or now < lastAt then
        return true
    end
    local lx = reach.lastX[slot]
    local ly = reach.lastY[slot] or 0.0
    local lz = reach.lastZ[slot]
    local posY = isFinite(leadPos.y) and leadPos.y or 0.0
    local dx = leadPos.x - (lx or leadPos.x)
    local dz = leadPos.z - (lz or leadPos.z)
    local dy = math.abs(posY - ly)
    local elapsed = math.max(1.0, now - lastAt)
    local maxFlat = math.min(REACH_LAST_MAX_MOVE, REACH_LAST_BASE_MOVE + REACH_LAST_SPEED_ALLOW * elapsed)
    local maxDy = math.min(REACH_LAST_MAX_DY, REACH_LAST_BASE_DY + REACH_LAST_DY_SPEED * elapsed)
    return dx * dx + dz * dz > maxFlat * maxFlat or dy > maxDy
end

local function clearLastReach(leadId)
    if not isFinite(leadId) or leadId <= 0 then
        return
    end
    local slot = reach.lastSlot[leadId]
    if slot ~= nil then
        reach.lastSlot[leadId] = nil
        if reach.lastRingId[slot] == leadId then
            reach.lastRingId[slot] = nil
            local lv = reach.lastVal[slot]
            if lv then
                clearMap(lv)
            end
            local le = reach.lastExp[slot]
            if le then
                clearMap(le)
            end
            reach.lastVal[slot] = nil
            reach.lastExp[slot] = nil
            reach.lastX[slot] = nil
            reach.lastY[slot] = nil
            reach.lastZ[slot] = nil
            reach.lastAt[slot] = nil
            local top = reach.lastFreeTop + 1
            reach.lastFreeTop = top
            reach.lastFree[top] = slot
        end
    end
end

local function recordLastReach(leadId, fk, disconnected, leadPos)
    if not isFinite(leadId) or leadId <= 0 then
        return
    end
    local slot = reach.lastSlot[leadId]
    local lv = slot and reach.lastVal[slot] or nil
    local le = slot and reach.lastExp[slot] or nil
    if not slot or not lv then
        if reach.lastFreeTop > 0 then
            local top = reach.lastFreeTop
            slot = reach.lastFree[top]
            reach.lastFree[top] = nil
            reach.lastFreeTop = top - 1
        else
            slot = (reach.lastRingHead % REACH_LAST_MAX) + 1
            reach.lastRingHead = slot
        end
        local oldId = reach.lastRingId[slot]
        if oldId ~= nil and oldId ~= leadId then
            reach.lastSlot[oldId] = nil
        end
        lv = reach.lastVal[slot]
        le = reach.lastExp[slot]
        if lv then
            clearMap(lv)
        else
            lv = {}
            reach.lastVal[slot] = lv
        end
        if le then
            clearMap(le)
        else
            le = {}
            reach.lastExp[slot] = le
        end
        reach.lastSlot[leadId] = slot
        reach.lastRingId[slot] = leadId
    elseif isLastReachDisplaced(slot, leadPos) then
        clearMap(lv)
        clearMap(le)
    end
    lv[fk] = disconnected
    le[fk] = now + REACH_LAST_TTL
    reach.lastX[slot] = leadPos.x
    reach.lastY[slot] = isFinite(leadPos.y) and leadPos.y or 0.0
    reach.lastZ[slot] = leadPos.z
    reach.lastAt[slot] = now
end

local function refreshHasLinks()
    if not NavMesh then
        reach.hasLinks = false
        return
    end
    if NavMesh.HasLinks ~= nil then
        reach.hasLinks = NavMesh:HasLinks() == true
        return
    end
    if NavMesh.GetLinks ~= nil then
        if reach.linksAt < 0 or now < reach.linksAt or (now - reach.linksAt) >= LINK_CACHE_TTL then
            local links = NavMesh:GetLinks()
            reach.hasLinks = links ~= nil and #links > 0
            reach.linksAt = now
        end
        return
    end
    reach.hasLinks = false
end

-- Check whether `leadPos` is navmesh-disconnected from `flag`, using a quantized 8 m / 3 m grid cache and hard query cap.
-- Optional `teamCap` overrides MAX_REACH_CHECKS_PER_TEAM for budget-partitioned lock checks.
local function isFlagDisconnected(leadPos, flag, leadId, teamCap)
    reach.lastUncertain = false
    if reach.hasLinks or not NavMesh or not NavMesh.IsReachable then
        return false
    end
    if not isValidPos(leadPos) or not isValidFlag(flag) then
        return false
    end
    local fk = flag.key
    local probePos = flag.position
    local usedRawMarker = true
    if activeAnchorFn ~= nil then
        local resolved, roofBad = activeAnchorFn(flag)
        if roofBad or not isValidPos(resolved) then
            return false
        end
        usedRawMarker = resolved == flag.position
        probePos = resolved
    end
    local prevAnchorY = reach.anchorY[fk]
    local probeY = isFinite(probePos.y) and probePos.y or 0.0
    if prevAnchorY ~= nil and math.abs(probeY - prevAnchorY) > ANCHOR_SHIFT_DY then
        reach.val[fk] = nil
        reach.exp[fk] = nil
    end
    reach.anchorY[fk] = probeY
    local useCellCache = math.abs(leadPos.x) <= MAX_REACH_CACHE_COORD
        and math.abs(leadPos.z) <= MAX_REACH_CACHE_COORD
    local cellKey = nil
    local expMap = nil
    local hasCached = false
    local cachedVal = false
    if useCellCache then
        local ly = isFinite(leadPos.y) and leadPos.y or 0.0
        local cx = math.floor(leadPos.x / REACH_CELL_XZ)
        local cy = math.max(-1024, math.min(1023, math.floor(ly / REACH_CELL_Y)))
        local cz = math.floor(leadPos.z / REACH_CELL_XZ)
        cellKey = ((cx + 32768) * 2048 + (cy + 1024)) * 65536 + (cz + 32768)
        expMap = reach.exp[fk]
        if expMap then
            local expAt = expMap[cellKey]
            if expAt ~= nil then
                if now >= expAt - REACH_CACHE_TTL and now <= expAt + REACH_CACHE_STALE_MAX then
                    hasCached = true
                    cachedVal = reach.val[fk][cellKey] == true
                    if now < expAt then
                        recordLastReach(leadId, fk, cachedVal, leadPos)
                        return cachedVal
                    end
                else
                    expMap[cellKey] = nil
                    reach.val[fk][cellKey] = nil
                end
            end
        end
    end
    local cap = teamCap ~= nil and teamCap or MAX_REACH_CHECKS_PER_TEAM
    if reach.teamChecks >= cap or reach.tickChecks >= MAX_REACH_CHECKS_PER_TICK then
        reach.missedCap = true
        if hasCached then
            return cachedVal
        end
        if isFinite(leadId) and leadId > 0 then
            local slot = reach.lastSlot[leadId]
            local le = slot and reach.lastExp[slot] or nil
            if le then
                if isLastReachDisplaced(slot, leadPos) then
                    clearLastReach(leadId)
                else
                    local lExpAt = le[fk]
                    if lExpAt ~= nil and now < lExpAt and now >= lExpAt - REACH_LAST_TTL then
                        return reach.lastVal[slot][fk] == true
                    end
                end
            end
        end
        reach.lastUncertain = true
        return false
    end
    reach.teamChecks += 1
    reach.tickChecks += 1
    local ok, bothOnMesh = NavMesh:IsReachable(leadPos, probePos)
    if not ok and bothOnMesh == true and usedRawMarker and NavMesh.Snap ~= nil then
        -- Raw CapturePointEntity markers on multi-floor buildings can snap to an unreachable roof before Conquest
        -- populates floorCache; probe one floor down so ground-capturable flags are never falsely excluded.
        local lower = NavMesh:Snap(vector.create(probePos.x, probeY - FLOOR_DROP_PROBE_DY, probePos.z))
        if lower and isFinite(lower.y) and lower.y < probeY - FLOOR_DROP_MIN_DY then
            local lowOk, lowBoth = NavMesh:IsReachable(leadPos, lower)
            if lowOk or lowBoth ~= true then
                return false
            end
        end
    end
    if bothOnMesh ~= true then
        if useCellCache and expMap and expMap[cellKey] ~= nil then
            expMap[cellKey] = nil
            reach.val[fk][cellKey] = nil
        end
        if isFinite(leadId) and leadId > 0 then
            local slot = reach.lastSlot[leadId]
            if slot then
                reach.lastVal[slot][fk] = nil
                reach.lastExp[slot][fk] = nil
            end
        end
        return false
    end
    local disconnected = not ok
    if useCellCache then
        local valMap = reach.val[fk]
        if not valMap then
            valMap = {}
            reach.val[fk] = valMap
            expMap = {}
            reach.exp[fk] = expMap
        end
        local isNew = expMap[cellKey] == nil
        valMap[cellKey] = disconnected
        expMap[cellKey] = now + REACH_CACHE_TTL
        if isNew then
            local head = (reach.ringHead % REACH_CACHE_MAX) + 1
            reach.ringHead = head
            local oldFlag = reach.ringFlag[head]
            if oldFlag ~= nil then
                local oldCell = reach.ringCell[head]
                if oldFlag ~= fk or oldCell ~= cellKey then
                    if reach.val[oldFlag] then
                        reach.val[oldFlag][oldCell] = nil
                        reach.exp[oldFlag][oldCell] = nil
                    end
                end
            end
            reach.ringFlag[head] = fk
            reach.ringCell[head] = cellKey
        end
    end
    recordLastReach(leadId, fk, disconnected, leadPos)
    return disconnected
end

-- Lightweight reachability and path-stall penalty for routing around disconnected or blocked flags.
local function groupNavPenalty(members, sz, leadPos, flag, skipReach, leadId)
    if sz == 0 then
        return 0.0
    end
    local penalty = 0.0
    if CFG.PATH_STALL_PENALTY > 0.0 then
        local fk = flag.key
        for m = 1, sz do
            if isUnitPathStalled(members[m], fk) then
                penalty += CFG.PATH_STALL_PENALTY
            end
        end
    end
    if not skipReach and CFG.DISCONNECTED_PENALTY > 0.0 then
        if isFlagDisconnected(leadPos, flag, leadId) then
            penalty += CFG.DISCONNECTED_PENALTY * sz
        end
    end
    return penalty
end

local function clearAll(bots)
    for _, bot in ipairs(bots) do
        if bot.objective then
            bot.objective.directorKey = nil
        end
    end
end

-- Deterministic order-independent tie-break hash rotating across sector epochs.
local function stableKey(squadId, epoch)
    local s = isFinite(squadId) and (squadId % 65521) or 0
    return (s * 2654435 + (epoch or 1) * 40503) % 65521
end

local function compareGroups(a, b)
    local ha = stableKey(a.sq, sortEpoch)
    local hb = stableKey(b.sq, sortEpoch)
    if ha ~= hb then
        return ha < hb
    end
    if a.sq ~= b.sq then
        return a.sq < b.sq
    end
    return a.minId < b.minId
end

local function compareLockCand(a, b)
    if a.minId ~= b.minId then
        return a.minId < b.minId
    end
    if a.sq ~= b.sq then
        return a.sq < b.sq
    end
    return a.side < b.side
end

local function acquireLockCand(idx)
    local pool = scr.lockCandPool
    local c = pool[idx]
    if not c then
        c = { members = {} }
        pool[idx] = c
    else
        clearArray(c.members)
    end
    c.vb = nil
    return c
end

local function compareOrd(a, b)
    local objs = scr.sortObjectives
    return tostring(objs[a].key) < tostring(objs[b].key)
end

local function canonicalTwoFlags(objectives)
    if tostring(objectives[1].key) > tostring(objectives[2].key) then
        return 2, 1
    end
    return 1, 2
end

local function sectorEpochFor(team, objectives, ordIdx, nf)
    local sig
    if nf == 2 then
        local idxA, idxB = canonicalTwoFlags(objectives)
        sig = tostring(objectives[idxA].key) .. "|" .. tostring(objectives[idxB].key)
    else
        local sigBuf = scr.sigBuf
        for oi = 1, nf do
            sigBuf[oi] = tostring(objectives[ordIdx[oi]].key)
        end
        sig = table.concat(sigBuf, "|", 1, nf)
    end
    local st = teamSector[team]
    if not st then
        st = {
            sectorSig = sig,
            sectorEpoch = 1,
        }
        teamSector[team] = st
    elseif st.sectorSig ~= sig then
        st.sectorSig = sig
        st.sectorEpoch += 1
    end
    return st.sectorEpoch
end

local function crewVehicleId(bot)
    local d = bot.drive
    if d and (d.phase == "driving" or d.phase == "riding" or d.phase == "manning") then
        local vid = d.vehicleId
        if vid == nil or (type(vid) == "number" and vid ~= vid) then
            return nil
        end
        if Vehicles.Find(vid) then
            return vid
        end
    end
    return nil
end

local function refreshProgress(u, targetFlag, d)
    local o = u.bot.objective
    if o.directorKey == targetFlag.key then
        local best = sanitizeProgress(o)
        if d < best - CFG.PROGRESS_STEP then
            o.directorBest = d
            o.directorProgressAt = now
        end
    end
end

local function assignUnit(u, targetFlag, role)
    local key = targetFlag.key
    local o = u.bot.objective
    local d = flat(targetFlag.position, u.position)
    if o.directorKey ~= key or (o.directorRole ~= nil and o.directorRole ~= role) then
        o.directorKey = key
        o.directorRole = role
        o.directorBest = d
        o.directorProgressAt = now
        Stats.Add("directorAssignments")
    else
        if o.directorRole == nil then
            o.directorRole = role
        end
        if not isFinite(o.directorBest) then
            o.directorBest = d
            o.directorProgressAt = now
        elseif not isFinite(o.directorProgressAt) or now < o.directorProgressAt then
            o.directorProgressAt = now
        end
    end
    u.used = true
end

local function assignGroup(members, sz, targetFlag, role)
    for i = 1, sz do
        assignUnit(members[i], targetFlag, role)
    end
end

-- Partition units into indivisible vehicle crew buckets and foot units using pooled scratch buffers.
local function collectCrewsAndFoot(units, needArmour)
    local vehBuckets = scr.vehBuckets
    local vehList = scr.vehList
    local vehPool = scr.vehPool
    local footList = scr.footList
    clearMap(vehBuckets)
    clearArray(vehList)
    clearArray(footList)
    local vehCount = 0
    local footCount = 0
    for i = 1, #units do
        local u = units[i]
        if not u.used then
            local vid = crewVehicleId(u.bot)
            if vid then
                local vb = vehBuckets[vid]
                if not vb then
                    local armour = false
                    if needArmour then
                        local v = Vehicles.Find(vid)
                        armour = v ~= nil and v.armour == true
                    end
                    vehCount += 1
                    vb = vehPool[vehCount]
                    if not vb then
                        vb = { members = {} }
                        vehPool[vehCount] = vb
                    else
                        clearArray(vb.members)
                    end
                    vb.armour = armour
                    vb.driverUnit = nil
                    vb.leadUnit = u
                    vb.minId = safeId(u.bot.player.id)
                    vb.size = 0
                    vb.locked = false
                    vb.prevSide = nil
                    vb.prevGuard = false
                    vb.prevAssault = false
                    vb.freshFar = false
                    vb.stalledTimedOut = false
                    vb.timedOut = false
                    vehBuckets[vid] = vb
                    vehList[vehCount] = vb
                end
                vb.size += 1
                vb.members[vb.size] = u
                local pid = safeId(u.bot.player.id)
                if pid < vb.minId then
                    vb.minId = pid
                    vb.leadUnit = u
                end
                if u.bot.drive and u.bot.drive.phase == "driving" then
                    vb.driverUnit = u
                end
            else
                footCount += 1
                footList[footCount] = u
            end
        end
    end
    for i = 1, vehCount do
        local vb = vehList[i]
        local lead = vb.driverUnit or vb.leadUnit
        vb.leadUnit = lead
        vb.position = lead.position
    end
    return vehList, footList
end

-- Pick one whole locked foot squad or solo unit to release to the DP pool.
-- Prefers squads that already have locked teammates on the opposite side (reuniting reduces splits), then farthest average distance.
local function pickExcessSquad(srcList, otherLockSq, minDistReq, epoch)
    local sqGroups = {}
    local candidates = {}
    for i = 1, #srcList do
        local u = srcList[i]
        local sq = safeSquad(u.bot.player.squadId)
        local pid = safeId(u.bot.player.id)
        if sq > 0 then
            local sg = sqGroups[sq]
            if not sg then
                sg = {
                    sq = sq,
                    minId = pid,
                    members = {},
                    eligible = true,
                    reunites = (otherLockSq[sq] or 0) > 0,
                    sumDist = 0.0,
                }
                sqGroups[sq] = sg
                candidates[#candidates + 1] = sg
            end
            sg.members[#sg.members + 1] = u
            sg.sumDist += u._distLocked or 0.0
            if pid < sg.minId then
                sg.minId = pid
            end
            if u._insideLocked or (u._distLocked or 0.0) < minDistReq then
                sg.eligible = false
            end
        else
            local dist = u._distLocked or 0.0
            candidates[#candidates + 1] = {
                sq = 0,
                minId = pid,
                members = { u },
                eligible = not u._insideLocked and dist >= minDistReq,
                reunites = false,
                sumDist = dist,
            }
        end
    end

    local bestSq = nil
    local bestReunites = false
    local bestAvgD = -1.0
    local bestHash = 1e9
    local bestSqId = 1e9
    local bestMinId = 1e9
    for i = 1, #candidates do
        local sg = candidates[i]
        if sg.eligible then
            local avgD = sg.sumDist / #sg.members
            local h = stableKey(sg.sq, epoch)
            local better = false
            if sg.reunites ~= bestReunites then
                better = sg.reunites
            elseif avgD > bestAvgD + 1e-3 then
                better = true
            elseif math.abs(avgD - bestAvgD) <= 1e-3 then
                if h < bestHash then
                    better = true
                elseif h == bestHash then
                    if sg.sq < bestSqId then
                        better = true
                    elseif sg.sq == bestSqId and sg.minId < bestMinId then
                        better = true
                    end
                end
            end
            if better then
                bestSq = sg
                bestReunites = sg.reunites
                bestAvgD = avgD
                bestHash = h
                bestSqId = sg.sq
                bestMinId = sg.minId
            end
        end
    end
    return bestSq
end

local function removeSquadFromList(srcList, members)
    local chosenSet = {}
    for i = 1, #members do
        chosenSet[members[i]] = true
    end
    local kept = {}
    for i = 1, #srcList do
        if not chosenSet[srcList[i]] then
            kept[#kept + 1] = srcList[i]
        end
    end
    return kept
end

-- Run exact 1D DP over canonically sorted `groups` with lexicographic (cost, switches) tie-break.
-- Enforces hard coverage bounds [minA, minB] whenever any covered whole-group state exists.
-- Optional `sideABonus` rewards filling side A up to `targetA` (capped so contested guard bonus does not over-guard).
-- When `preferMinB` is true and [minA, minB] is jointly infeasible, prefers states satisfying nB >= minB over unconstrained fallback.
local function solveTwoFlagDP(groups, groupCount, lockedA, lockedB, targetA, minA, minB, sideABonus, preferMinB)
    local freeTotal = 0
    for i = 1, groupCount do
        freeTotal += groups[i].size
    end
    if freeTotal == 0 then
        return (lockedA >= minA and lockedB >= minB), dpTakeMap
    end
    ensureDpCapacity(freeTotal)
    local capK = freeTotal
    local stride = dpStride
    local bonusA = sideABonus or 0.0

    for k = 0, capK do
        dpCostPrev[k] = DP_INF
        dpSwPrev[k] = 0
    end
    dpCostPrev[0] = 0.0

    for i = 1, groupCount do
        local g = groups[i]
        local w = g.size
        local cA = g.costA
        local cB = g.costB
        local sA = g.swA
        local sB = g.swB
        local rowOff = i * stride
        for k = 0, capK do
            local bestC = DP_INF
            local bestS = 0
            local pickA = false

            -- Option B: 0 members added to A.
            local pC = dpCostPrev[k]
            if pC < DP_INF then
                bestC = pC + cB
                bestS = dpSwPrev[k] + sB
            end

            -- Option A: w members added to A.
            if k >= w then
                local pCA = dpCostPrev[k - w]
                if pCA < DP_INF then
                    local candC = pCA + cA
                    local candS = dpSwPrev[k - w] + sA
                    if candC < bestC - DP_EPS or (math.abs(candC - bestC) <= DP_EPS and candS < bestS) then
                        bestC = candC
                        bestS = candS
                        pickA = true
                    end
                end
            end

            dpCostCurr[k] = bestC
            dpSwCurr[k] = bestS
            dpTakeA[rowOff + k] = pickA
        end
        dpCostPrev, dpCostCurr = dpCostCurr, dpCostPrev
        dpSwPrev, dpSwCurr = dpSwCurr, dpSwPrev
    end

    -- Prefer states satisfying [minA, minB]; when `preferMinB`, next prefer nB >= minB; fall back to unconstrained only when infeasible.
    local bestK = nil
    local bestObj = DP_INF
    local bestSw = 1e9
    local fbBK = nil
    local fbBObj = DP_INF
    local fbBSw = 1e9
    local fbK = nil
    local fbObj = DP_INF
    local fbSw = 1e9
    for k = 0, capK do
        local baseC = dpCostPrev[k]
        if baseC < DP_INF then
            local nA = lockedA + k
            local nB = lockedB + (freeTotal - k)
            local diff = nA - targetA
            local obj = baseC + CFG.LAMBDA_BAL * diff * diff
            if bonusA > 0.0 then
                obj -= bonusA * math.min(nA, targetA)
            end
            local sw = dpSwPrev[k]
            if nA >= minA and nB >= minB then
                if obj < bestObj - DP_EPS or (math.abs(obj - bestObj) <= DP_EPS and sw < bestSw) then
                    bestK = k
                    bestObj = obj
                    bestSw = sw
                end
            elseif preferMinB and nB >= minB then
                if obj < fbBObj - DP_EPS or (math.abs(obj - fbBObj) <= DP_EPS and sw < fbBSw) then
                    fbBK = k
                    fbBObj = obj
                    fbBSw = sw
                end
            elseif obj < fbObj - DP_EPS or (math.abs(obj - fbObj) <= DP_EPS and sw < fbSw) then
                fbK = k
                fbObj = obj
                fbSw = sw
            end
        end
    end

    local chosenK = bestK or fbBK or fbK
    for i = 1, groupCount do
        dpTakeMap[i] = false
    end
    if chosenK ~= nil then
        local curK = chosenK
        for i = groupCount, 1, -1 do
            local pickA = dpTakeA[i * stride + curK] == true
            dpTakeMap[i] = pickA
            if pickA then
                curK -= groups[i].size
            end
        end
    end
    return bestK ~= nil, dpTakeMap
end

local function acquireGroup(idx)
    local pool = scr.groupPool
    local g = pool[idx]
    if not g then
        g = {
            soloMembers = { nil },
            members = nil,
            dists = {},
            navPen = {},
            prev1 = {},
            prev2 = {},
            prev3 = {},
            prog = {},
            stalledExpired = {},
            sqs = {},
        }
        pool[idx] = g
    end
    g.armour = false
    g.hasMultiSq = false
    clearMap(g.sqs)
    return g
end

-- Capture-keep lookup for 2-flag 0-held assault (role 1), aligned with Conquest.Choose and capturingFlagIdx.
-- Checks o.flag.key first, then o.directorKey, then either capturable flag when o.flag.key is unset.
local function capturingTwoFlagSide(u, objA, objB, keyA, keyB, capA, capB)
    local o = u.bot.objective
    local player = u.bot.player
    local flKey = o.flag and o.flag.key or nil
    if flKey == keyA and capA and Points.IsInside(objA, player) then
        return 1
    end
    if flKey == keyB and capB and Points.IsInside(objB, player) then
        return 2
    end
    local dk = o.directorKey
    if dk ~= nil and dk ~= flKey then
        if dk == keyA and capA and Points.IsInside(objA, player) then
            return 1
        end
        if dk == keyB and capB and Points.IsInside(objB, player) then
            return 2
        end
    end
    if flKey == nil then
        if capA and Points.IsInside(objA, player) then
            return 1
        end
        if capB and Points.IsInside(objB, player) then
            return 2
        end
    end
    return nil
end

-- Exact 2-flag squad allocation for 0-held attacker phase (role 1) and 2-held patrol phase (role 3).
local function updateTwoFlagSameRole(team, units, objectives, counts, assignRole)
    local idxA, idxB = canonicalTwoFlags(objectives)
    local objA = objectives[idxA]
    local objB = objectives[idxB]
    local keyA = objA.key
    local keyB = objB.key
    local posA = objA.position
    local posB = objB.position
    local capA = assignRole == 1 and Points.IsCapturable(objA) or false
    local capB = assignRole == 1 and Points.IsCapturable(objB) or false
    local supA = assignRole == 1 and flagSupportFor(team, keyA) or nil
    local supB = assignRole == 1 and flagSupportFor(team, keyB) or nil
    local epoch = sectorEpochFor(team, objectives, nil, 2)

    local vehList, footList = collectCrewsAndFoot(units, assignRole == 1)
    local totalAtt = #footList
    for i = 1, #vehList do
        totalAtt += vehList[i].size
    end
    if totalAtt == 0 then
        return
    end

    local lockedA = 0
    local lockedB = 0
    local lockSqA = {}
    local lockSqB = {}
    local lockedFootA = {}
    local lockedFootB = {}
    local freeFoot = {}
    local freeVehs = {}
    local lockCand = scr.lockCand
    local lockFootBySqA = scr.lockFootBySqA
    local lockFootBySqB = scr.lockFootBySqB
    clearArray(lockCand)
    clearMap(lockFootBySqA)
    clearMap(lockFootBySqB)
    local lcCount = 0

    for i = 1, #vehList do
        local vb = vehList[i]
        local lead = vb.leadUnit
        local o = lead.bot.objective
        local roleMatch = (o.directorRole == assignRole) or (assignRole == 1 and o.directorRole == nil)
        local prevSide = nil
        if roleMatch and o.directorKey == keyA then
            prevSide = 1
        elseif roleMatch and o.directorKey == keyB then
            prevSide = 2
        end
        local lockedSide = nil
        local candSide = nil
        local insideCount = 0
        local isFreshFar = false
        local stalledTimedOut = false
        local isTimedOut = false
        if assignRole == 1 then
            local capSide = capturingTwoFlagSide(lead, objA, objB, keyA, keyB, capA, capB)
            if not capSide then
                local bestPid = math.huge
                for m = 1, vb.size do
                    local mu = vb.members[m]
                    if mu ~= lead then
                        local cs = capturingTwoFlagSide(mu, objA, objB, keyA, keyB, capA, capB)
                        if cs then
                            local pid = safeId(mu.bot.player.id)
                            if pid < bestPid then
                                bestPid = pid
                                capSide = cs
                            end
                        end
                    end
                end
            end
            if capSide then
                lockedSide = capSide
                local targetObj = capSide == 1 and objA or objB
                for m = 1, vb.size do
                    local mu = vb.members[m]
                    refreshProgress(mu, targetObj, flat(targetObj.position, mu.position))
                    if Points.IsInside(targetObj, mu.bot.player) then
                        insideCount += 1
                    end
                end
            end
        end
        if not lockedSide and prevSide then
            local targetObj = prevSide == 1 and objA or objB
            local d = flat(targetObj.position, vb.position)
            local best, progressAt, clockBack = sanitizeProgress(o)
            isFreshFar = best == math.huge and d > CFG.FRESH_SPAWN_REUNITE_DIST
            if not isFreshFar then
                for m = 1, vb.size do
                    local mu = vb.members[m]
                    refreshProgress(mu, targetObj, flat(targetObj.position, mu.position))
                end
                if isFinite(o.directorBest) and o.directorBest < best then
                    clockBack = false
                end
                if isFinite(o.directorProgressAt) then
                    progressAt = o.directorProgressAt
                end
            end
            for m = 1, vb.size do
                if Points.IsInside(targetObj, vb.members[m].bot.player) then
                    insideCount += 1
                end
            end
            local stalled = isUnitPathStalled(lead, targetObj.key)
            local win = stalled and CFG.STALL_PROGRESS_WINDOW or CFG.PROGRESS_WINDOW
            local progressing = not isFreshFar and not (clockBack and stalled) and (now - progressAt < win)
            if insideCount > 0 then
                lockedSide = prevSide
            elseif progressing then
                if assignRole == 1 then
                    local otherSup = nil
                    if prevSide == 1 then
                        otherSup = supB
                    else
                        otherSup = supA
                    end
                    local callingOther = false
                    if otherSup ~= nil then
                        for m = 1, vb.size do
                            if isCallerSquadFor(otherSup, safeSquad(vb.members[m].bot.player.squadId)) then
                                callingOther = true
                                break
                            end
                        end
                    end
                    if not callingOther then
                        candSide = prevSide
                    end
                else
                    lockedSide = prevSide
                end
            else
                stalledTimedOut = stalled and not isFreshFar
                isTimedOut = not isFreshFar
            end
        end
        if lockedSide then
            local targetObj = lockedSide == 1 and objA or objB
            assignGroup(vb.members, vb.size, targetObj, assignRole)
            local isCapTarget = lockedSide == 1 and capA or capB
            if assignRole == 1 and insideCount > 0 and isCapTarget then
                for _ = 1, insideCount do
                    Stats.Add("directorCaptureKeeps")
                end
            end
            for m = 1, vb.size do
                local sq = safeSquad(vb.members[m].bot.player.squadId)
                if lockedSide == 1 then
                    lockedA += 1
                    if sq > 0 then
                        lockSqA[sq] = (lockSqA[sq] or 0) + 1
                    end
                else
                    lockedB += 1
                    if sq > 0 then
                        lockSqB[sq] = (lockSqB[sq] or 0) + 1
                    end
                end
            end
        elseif candSide then
            local repSq = 0
            for m = 1, vb.size do
                local sq = safeSquad(vb.members[m].bot.player.squadId)
                if sq > 0 and (repSq == 0 or sq < repSq) then
                    repSq = sq
                end
            end
            lcCount += 1
            local c = acquireLockCand(lcCount)
            c.vb = vb
            c.side = candSide
            c.sq = repSq
            c.minId = vb.minId
            c.leadPos = vb.position
            c.size = vb.size
            lockCand[lcCount] = c
        else
            vb.prevSide = prevSide
            vb.freshFar = isFreshFar
            vb.stalledTimedOut = stalledTimedOut
            vb.timedOut = isTimedOut
            freeVehs[#freeVehs + 1] = vb
        end
    end

    for i = 1, #footList do
        local u = footList[i]
        local o = u.bot.objective
        local roleMatch = (o.directorRole == assignRole) or (assignRole == 1 and o.directorRole == nil)
        local prevSide = nil
        if roleMatch and o.directorKey == keyA then
            prevSide = 1
        elseif roleMatch and o.directorKey == keyB then
            prevSide = 2
        end
        local lockedSide = nil
        local candSide = nil
        local isFreshFar = false
        local isStalledTimedOut = false
        local isTimedOut = false
        if assignRole == 1 then
            local capSide = capturingTwoFlagSide(u, objA, objB, keyA, keyB, capA, capB)
            if capSide then
                local targetObj = capSide == 1 and objA or objB
                local d = flat(targetObj.position, u.position)
                refreshProgress(u, targetObj, d)
                lockedSide = capSide
                u._insideLocked = true
                u._distLocked = d
                Stats.Add("directorCaptureKeeps")
            end
        end
        if not lockedSide and prevSide then
            local targetObj = prevSide == 1 and objA or objB
            local d = flat(targetObj.position, u.position)
            local best, progressAt, clockBack = sanitizeProgress(o)
            isFreshFar = best == math.huge and d > CFG.FRESH_SPAWN_REUNITE_DIST
            if not isFreshFar and d < best - CFG.PROGRESS_STEP then
                o.directorBest = d
                o.directorProgressAt = now
                progressAt = now
                clockBack = false
            end
            local inside = Points.IsInside(targetObj, u.bot.player)
            local stalled = isUnitPathStalled(u, targetObj.key)
            local win = stalled and CFG.STALL_PROGRESS_WINDOW or CFG.PROGRESS_WINDOW
            local progressing = not isFreshFar and not (clockBack and stalled) and (now - progressAt < win)
            if inside then
                lockedSide = prevSide
                u._insideLocked = assignRole == 1
                u._distLocked = d
            elseif progressing then
                u._insideLocked = false
                u._distLocked = d
                if assignRole == 1 then
                    local sq = safeSquad(u.bot.player.squadId)
                    local callingOther = (prevSide == 1 and isCallerSquadFor(supB, sq))
                        or (prevSide == 2 and isCallerSquadFor(supA, sq))
                    if not callingOther then
                        candSide = prevSide
                    end
                else
                    lockedSide = prevSide
                end
            else
                isTimedOut = not isFreshFar
                isStalledTimedOut = stalled and not isFreshFar
            end
        end
        if lockedSide then
            local sq = safeSquad(u.bot.player.squadId)
            if lockedSide == 1 then
                lockedA += 1
                if sq > 0 then
                    lockSqA[sq] = (lockSqA[sq] or 0) + 1
                end
                lockedFootA[#lockedFootA + 1] = u
            else
                lockedB += 1
                if sq > 0 then
                    lockSqB[sq] = (lockSqB[sq] or 0) + 1
                end
                lockedFootB[#lockedFootB + 1] = u
            end
        elseif candSide then
            local sq = safeSquad(u.bot.player.squadId)
            local pid = safeId(u.bot.player.id)
            if sq > 0 then
                local bySq = candSide == 1 and lockFootBySqA or lockFootBySqB
                local c = bySq[sq]
                if not c then
                    lcCount += 1
                    c = acquireLockCand(lcCount)
                    c.side = candSide
                    c.sq = sq
                    c.minId = pid
                    c.leadPos = u.position
                    c.size = 0
                    bySq[sq] = c
                    lockCand[lcCount] = c
                end
                c.size += 1
                c.members[c.size] = u
                if pid < c.minId then
                    c.minId = pid
                    c.leadPos = u.position
                end
            else
                lcCount += 1
                local c = acquireLockCand(lcCount)
                c.side = candSide
                c.sq = 0
                c.minId = pid
                c.leadPos = u.position
                c.size = 1
                c.members[1] = u
                lockCand[lcCount] = c
            end
        else
            u._prevSide = prevSide
            u._freshFar = isFreshFar
            u._stalledTimedOut = isStalledTimedOut
            u._timedOut = isTimedOut
            freeFoot[#freeFoot + 1] = u
        end
    end

    -- Verify non-inside progressing attack locks in rotating canonical minId order with budget share reserved for free groups.
    if lcCount > 0 then
        if lcCount > 1 then
            table.sort(lockCand, compareLockCand)
        end
        local hasFree = #freeFoot > 0 or #freeVehs > 0
        local lockLimit = hasFree
            and math.min(MAX_REACH_CHECKS_PER_TEAM, reach.teamChecks + LOCK_REACH_CHECKS_PER_TEAM)
            or MAX_REACH_CHECKS_PER_TEAM
        local startIdx = ((reach.lockCursor[team] or 0) % lcCount) + 1
        local nextLockCursor = nil
        for step = 0, lcCount - 1 do
            local idx = ((startIdx - 1 + step) % lcCount) + 1
            local c = lockCand[idx]
            local targetObj = c.side == 1 and objA or objB
            local otherObj = c.side == 1 and objB or objA
            local capForThis = nextLockCursor == nil and lockLimit or 0
            local hadBudget = capForThis > 0
                and reach.teamChecks < capForThis
                and reach.tickChecks < MAX_REACH_CHECKS_PER_TICK
            reach.missedCap = false
            local targetDisc = isFlagDisconnected(c.leadPos, targetObj, c.minId, capForThis)
            local rejectLock = false
            if targetDisc then
                local otherDisc = isFlagDisconnected(c.leadPos, otherObj, c.minId, capForThis)
                rejectLock = not otherDisc and not reach.lastUncertain
            end
            if nextLockCursor == nil
                and (reach.missedCap or (hadBudget and (reach.teamChecks >= lockLimit or reach.tickChecks >= MAX_REACH_CHECKS_PER_TICK)))
            then
                nextLockCursor = idx % lcCount
            end
            if rejectLock then
                local vb = c.vb
                if vb ~= nil then
                    vb.prevSide = nil
                    vb.freshFar = false
                    vb.stalledTimedOut = false
                    vb.timedOut = false
                    freeVehs[#freeVehs + 1] = vb
                else
                    for m = 1, c.size do
                        local u = c.members[m]
                        u._prevSide = nil
                        u._freshFar = false
                        u._stalledTimedOut = false
                        u._timedOut = false
                        freeFoot[#freeFoot + 1] = u
                    end
                end
            else
                local vb = c.vb
                if vb ~= nil then
                    assignGroup(vb.members, vb.size, targetObj, assignRole)
                    for m = 1, vb.size do
                        local sq = safeSquad(vb.members[m].bot.player.squadId)
                        if c.side == 1 then
                            lockedA += 1
                            if sq > 0 then
                                lockSqA[sq] = (lockSqA[sq] or 0) + 1
                            end
                        else
                            lockedB += 1
                            if sq > 0 then
                                lockSqB[sq] = (lockSqB[sq] or 0) + 1
                            end
                        end
                    end
                else
                    for m = 1, c.size do
                        local u = c.members[m]
                        local sq = safeSquad(u.bot.player.squadId)
                        if c.side == 1 then
                            lockedA += 1
                            if sq > 0 then
                                lockSqA[sq] = (lockSqA[sq] or 0) + 1
                            end
                            lockedFootA[#lockedFootA + 1] = u
                        else
                            lockedB += 1
                            if sq > 0 then
                                lockSqB[sq] = (lockSqB[sq] or 0) + 1
                            end
                            lockedFootB[#lockedFootB + 1] = u
                        end
                    end
                end
            end
        end
        reach.lockCursor[team] = nextLockCursor ~= nil and nextLockCursor or (startIdx % lcCount)
    end

    local minA = totalAtt >= 2 and 1 or 0
    local minB = totalAtt >= 2 and 1 or 0
    local targetA = math.floor(totalAtt * 0.5 + 0.5)
    if supA ~= nil or supB ~= nil then
        local wA = supA and (supA.combo and CFG.REINF_COMBO_MULT or 1.0) or 0.0
        local wB = supB and (supB.combo and CFG.REINF_COMBO_MULT or 1.0) or 0.0
        if math.abs(wA - wB) > CFG.REINF_SHIFT_MIN_DIFF then
            local shift = math.floor(CFG.REINF_TARGET_SHIFT * math.abs(wA - wB) + 0.5)
            if wA > wB then
                targetA = math.min(totalAtt - minB, targetA + shift)
            else
                targetA = math.max(minA, targetA - shift)
            end
        end
    end
    local targetB = totalAtt - targetA

    -- Coverage rescue (empty flag with 0 free units) or over-cap retention release (far whole squad/solo).
    local freeCount = totalAtt - (lockedA + lockedB)
    local wantFromSide = nil
    local minDistReq = CFG.RELEASE_MIN_DIST
    if lockedB == 0 and minB > 0 and freeCount == 0 then
        wantFromSide = 1
        minDistReq = 0.0
    elseif lockedA == 0 and minA > 0 and freeCount == 0 then
        wantFromSide = 2
        minDistReq = 0.0
    elseif lockedA > targetA + 3 and (lockedB + freeCount) < targetB then
        wantFromSide = 1
    elseif lockedB > targetB + 3 and (lockedA + freeCount) < targetA then
        wantFromSide = 2
    end
    if wantFromSide ~= nil then
        local srcList = wantFromSide == 1 and lockedFootA or lockedFootB
        local otherLockSq = wantFromSide == 1 and lockSqB or lockSqA
        local bestSq = pickExcessSquad(srcList, otherLockSq, minDistReq, epoch)
        if bestSq then
            local kept = removeSquadFromList(srcList, bestSq.members)
            if wantFromSide == 1 then
                lockedFootA = kept
                lockedA -= #bestSq.members
                if bestSq.sq > 0 then
                    lockSqA[bestSq.sq] = (lockSqA[bestSq.sq] or #bestSq.members) - #bestSq.members
                end
            else
                lockedFootB = kept
                lockedB -= #bestSq.members
                if bestSq.sq > 0 then
                    lockSqB[bestSq.sq] = (lockSqB[bestSq.sq] or #bestSq.members) - #bestSq.members
                end
            end
            for i = 1, #bestSq.members do
                local u = bestSq.members[i]
                u._prevSide = nil
                u._freshFar = false
                u._stalledTimedOut = false
                u._timedOut = false
                freeFoot[#freeFoot + 1] = u
            end
        end
    end

    assignGroup(lockedFootA, #lockedFootA, objA, assignRole)
    assignGroup(lockedFootB, #lockedFootB, objB, assignRole)

    local anyPrevA = lockedA > 0
    local anyPrevB = lockedB > 0
    for i = 1, #freeVehs do
        if freeVehs[i].prevSide == 1 then
            anyPrevA = true
        elseif freeVehs[i].prevSide == 2 then
            anyPrevB = true
        end
    end
    for i = 1, #freeFoot do
        if freeFoot[i]._prevSide == 1 then
            anyPrevA = true
        elseif freeFoot[i]._prevSide == 2 then
            anyPrevB = true
        end
    end

    -- Build canonical atomic DP groups from free vehicles and free foot bots, then evaluate nav penalties in sorted order.
    local function buildGroups(splitTargetSquad)
        local groups = scr.groups
        clearArray(groups)
        local ng = 0
        for i = 1, #freeVehs do
            local vb = freeVehs[i]
            local sz = vb.size
            local dA = flat(posA, vb.position) * sz
            local dB = flat(posB, vb.position) * sz
            local seenSq = {}
            local splitA = 0.0
            local splitB = 0.0
            local repSq = 0
            for m = 1, sz do
                local sq = safeSquad(vb.members[m].bot.player.squadId)
                if sq > 0 and not seenSq[sq] then
                    seenSq[sq] = true
                    if repSq == 0 or sq < repSq then
                        repSq = sq
                    end
                    if (lockSqB[sq] or 0) > 0 then
                        splitA += CFG.W_SPLIT
                    end
                    if (lockSqA[sq] or 0) > 0 then
                        splitB += CFG.W_SPLIT
                    end
                end
            end
            local timedOut = assignRole == 1 and vb.timedOut
            local suppressSwitch = vb.freshFar or vb.stalledTimedOut or timedOut
            local redirectA = (timedOut and vb.prevSide == 1 and not anyPrevB and splitB == 0.0)
                and (CFG.TIMEOUT_REDIRECT_PENALTY * sz) or 0.0
            local redirectB = (timedOut and vb.prevSide == 2 and not anyPrevA and splitA == 0.0)
                and (CFG.TIMEOUT_REDIRECT_PENALTY * sz) or 0.0
            local swA = (not suppressSwitch and vb.prevSide == 2) and sz or 0
            local swB = (not suppressSwitch and vb.prevSide == 1) and sz or 0
            ng += 1
            local g = acquireGroup(ng)
            g.members = vb.members
            g.size = sz
            g.sq = repSq
            g.armour = vb.armour == true
            for sq in pairs(seenSq) do
                g.sqs[sq] = true
                if sq ~= repSq then
                    g.hasMultiSq = true
                end
            end
            g.indivisible = true
            g.minId = vb.minId
            g.leadPos = vb.position
            g.costA = dA + splitA + swA * CFG.W_SWITCH + redirectA
            g.costB = dB + splitB + swB * CFG.W_SWITCH + redirectB
            g.swA = swA
            g.swB = swB
            g.midGap = math.abs(dA - dB)
            groups[ng] = g
        end

        local footBySq = scr.footBySq
        local footSqOrder = scr.footSqOrder
        local sqPool = scr.sqPool
        clearMap(footBySq)
        clearArray(footSqOrder)
        local sqPoolIdx = 0
        for i = 1, #freeFoot do
            local u = freeFoot[i]
            local sq = safeSquad(u.bot.player.squadId)
            local pid = safeId(u.bot.player.id)
            if sq > 0 and sq ~= splitTargetSquad then
                local sg = footBySq[sq]
                if not sg then
                    sqPoolIdx += 1
                    sg = sqPool[sqPoolIdx]
                    if not sg then
                        sg = { members = {} }
                        sqPool[sqPoolIdx] = sg
                    else
                        clearArray(sg.members)
                    end
                    sg.sq = sq
                    sg.minId = pid
                    sg.leadPos = u.position
                    sg.size = 0
                    footBySq[sq] = sg
                    footSqOrder[sqPoolIdx] = sq
                end
                sg.size += 1
                sg.members[sg.size] = u
                if pid < sg.minId then
                    sg.minId = pid
                    sg.leadPos = u.position
                end
            else
                local dA = flat(posA, u.position)
                local dB = flat(posB, u.position)
                local splitA = (sq > 0 and (lockSqB[sq] or 0) > 0) and CFG.W_SPLIT or 0.0
                local splitB = (sq > 0 and (lockSqA[sq] or 0) > 0) and CFG.W_SPLIT or 0.0
                local redirectA = 0.0
                local redirectB = 0.0
                local timedOut = assignRole == 1 and u._timedOut
                local suppressSwitch = u._freshFar or u._stalledTimedOut or timedOut
                if timedOut then
                    if u._prevSide == 1 and not anyPrevB and splitB == 0.0 then
                        redirectA = CFG.TIMEOUT_REDIRECT_PENALTY
                    elseif u._prevSide == 2 and not anyPrevA and splitA == 0.0 then
                        redirectB = CFG.TIMEOUT_REDIRECT_PENALTY
                    end
                end
                local swA = (not suppressSwitch and u._prevSide == 2) and 1 or 0
                local swB = (not suppressSwitch and u._prevSide == 1) and 1 or 0
                ng += 1
                local g = acquireGroup(ng)
                g.soloMembers[1] = u
                g.members = g.soloMembers
                g.size = 1
                g.sq = sq
                g.indivisible = false
                g.minId = pid
                g.leadPos = u.position
                g.costA = dA + splitA + swA * CFG.W_SWITCH + redirectA
                g.costB = dB + splitB + swB * CFG.W_SWITCH + redirectB
                g.swA = swA
                g.swB = swB
                g.midGap = math.abs(dA - dB)
                groups[ng] = g
            end
        end
        for i = 1, sqPoolIdx do
            local sg = footBySq[footSqOrder[i]]
            local sz = sg.size
            local dA = 0.0
            local dB = 0.0
            local swA = 0
            local swB = 0
            local allTimedOut = assignRole == 1
            local commonPrev = 0
            for m = 1, sz do
                local u = sg.members[m]
                dA += flat(posA, u.position)
                dB += flat(posB, u.position)
                local uTimedOut = assignRole == 1 and u._timedOut
                if not uTimedOut then
                    allTimedOut = false
                end
                if u._prevSide == 1 or u._prevSide == 2 then
                    if commonPrev == 0 then
                        commonPrev = u._prevSide
                    elseif commonPrev ~= u._prevSide then
                        commonPrev = -1
                    end
                else
                    commonPrev = -1
                end
                if not u._freshFar and not u._stalledTimedOut and not uTimedOut then
                    if u._prevSide == 2 then
                        swA += 1
                    elseif u._prevSide == 1 then
                        swB += 1
                    end
                end
            end
            local splitA = (lockSqB[sg.sq] or 0) > 0 and CFG.W_SPLIT or 0.0
            local splitB = (lockSqA[sg.sq] or 0) > 0 and CFG.W_SPLIT or 0.0
            local redirectA = (allTimedOut and commonPrev == 1 and not anyPrevB and splitB == 0.0)
                and (CFG.TIMEOUT_REDIRECT_PENALTY * sz) or 0.0
            local redirectB = (allTimedOut and commonPrev == 2 and not anyPrevA and splitA == 0.0)
                and (CFG.TIMEOUT_REDIRECT_PENALTY * sz) or 0.0
            ng += 1
            local g = acquireGroup(ng)
            g.members = sg.members
            g.size = sz
            g.sq = sg.sq
            g.indivisible = false
            g.minId = sg.minId
            g.leadPos = sg.leadPos
            g.costA = dA + splitA + swA * CFG.W_SWITCH + redirectA
            g.costB = dB + splitB + swB * CFG.W_SWITCH + redirectB
            g.swA = swA
            g.swB = swB
            g.midGap = math.abs(dA - dB)
            groups[ng] = g
        end

        sortEpoch = epoch
        table.sort(groups, compareGroups)
        if ng > 0 then
            local startIdx = (reach.teamCursor[team] % ng) + 1
            local nextCursor = nil
            for step = 0, ng - 1 do
                local gi = ((startIdx - 1 + step) % ng) + 1
                local g = groups[gi]
                reach.missedCap = false
                local navA = groupNavPenalty(g.members, g.size, g.leadPos, objA, false, g.minId)
                local uncertainA = reach.lastUncertain
                local navB = groupNavPenalty(g.members, g.size, g.leadPos, objB, false, g.minId)
                local uncertainB = reach.lastUncertain
                local discThresh = CFG.DISCONNECTED_PENALTY * g.size * 0.5
                g.discA = navA >= discThresh
                g.discB = navB >= discThresh
                g.costA += navA + ((g.discA and not g.discB and not uncertainB) and (DP_ONE_SIDED_DISC_PENALTY * g.size) or 0.0)
                g.costB += navB + ((g.discB and not g.discA and not uncertainA) and (DP_ONE_SIDED_DISC_PENALTY * g.size) or 0.0)
                if supA and not g.discA then
                    g.costA -= reinfGroupBonus(g, supA, flat(posA, g.leadPos), g.swA > 0)
                end
                if supB and not g.discB then
                    g.costB -= reinfGroupBonus(g, supB, flat(posB, g.leadPos), g.swB > 0)
                end
                if nextCursor == nil and reach.missedCap then
                    nextCursor = step == 0 and (gi % ng) or (gi - 1)
                end
            end
            if splitTargetSquad == nil then
                reach.teamCursor[team] = nextCursor ~= nil and nextCursor or (startIdx % ng)
            end
        end
        return groups, ng
    end

    local groups, ng = buildGroups(nil)
    local effMinA = minA
    local effMinB = minB
    local effTargetA = targetA
    if ng > 0 then
        local anyFreeReachA = false
        local anyFreeReachB = false
        for i = 1, ng do
            if not groups[i].discA then
                anyFreeReachA = true
            end
            if not groups[i].discB then
                anyFreeReachB = true
            end
        end
        if not anyFreeReachA and anyFreeReachB then
            effMinA = lockedA > 0 and 1 or 0
            effTargetA = lockedA
        elseif not anyFreeReachB and anyFreeReachA then
            effMinB = lockedB > 0 and 1 or 0
            effTargetA = totalAtt - lockedB
        end
    end
    local feasible, takeMap = solveTwoFlagDP(groups, ng, lockedA, lockedB, effTargetA, effMinA, effMinB)

    -- Fallback split only when strict 2-flag coverage is impossible with whole groups and a splittable foot squad exists.
    if not feasible and totalAtt >= 2 and effMinA > 0 and effMinB > 0 then
        local splitSq = nil
        local bestGap = math.huge
        for i = 1, ng do
            local g = groups[i]
            if not g.indivisible and g.size >= 2 and g.sq > 0 and g.midGap < bestGap then
                bestGap = g.midGap
                splitSq = g.sq
            end
        end
        if splitSq then
            groups, ng = buildGroups(splitSq)
            local _, retryTakeMap = solveTwoFlagDP(groups, ng, lockedA, lockedB, effTargetA, effMinA, effMinB)
            takeMap = retryTakeMap
        end
    end

    local assignedA = lockedA
    local assignedB = lockedB
    for i = 1, ng do
        local g = groups[i]
        if takeMap[i] then
            assignGroup(g.members, g.size, objA, assignRole)
            assignedA += g.size
        else
            assignGroup(g.members, g.size, objB, assignRole)
            assignedB += g.size
        end
    end
    counts[idxA] += assignedA
    counts[idxB] += assignedB
end

-- Exact whole-squad Guard vs Assault 1D DP for 2-flag sectors with 1 held flag and 1 hostile flag.
-- Keeps whole squads together across Garrison (role 2) and Assault (role 1) while locking armor onto Assault.
local function updateTwoFlagGuardAssault(team, units, objectives, heldIdx, hostileIdx, counts, guards)
    local heldObj = objectives[heldIdx]
    local hostObj = objectives[hostileIdx]
    local heldKey = heldObj.key
    local hostKey = hostObj.key
    local heldPos = heldObj.position
    local hostPos = hostObj.position
    local n = #units
    if n == 0 then
        return
    end

    local epoch = sectorEpochFor(team, objectives, nil, 2)
    local supHost = flagSupportFor(team, hostKey)
    local pHeld = scr.flagPressure[heldIdx] or 0.0
    local heldHot = heldObj.contested == true or scr.flagHot[heldIdx] == true
    local isFrontlines = GameMode ~= nil and GameMode.IsFrontlines ~= nil
        and Game ~= nil and Game.GetGameMode ~= nil and GameMode.IsFrontlines() == true
    local isDefTeam = not isFrontlines and Points.DefenderTeam ~= nil and Points.DefenderTeam() == team
    local targetGuard
    if n < 6 then
        targetGuard = math.min(math.floor(n / 3), n - 1)
    else
        local baseFrac = isDefTeam and CFG.DYN_BT_DEF_BASE_FRAC or CFG.DYN_BT_ATK_BASE_FRAC
        local dynFrac = math.min(CFG.DYN_BT_MAX_GUARD_FRAC, baseFrac + pHeld * CFG.DYN_BT_PRESSURE_FRAC)
        local minKeepAssault = n >= CFG.DYN_BT_MIN_ASSAULT_N and CFG.DYN_BT_MIN_ASSAULT or 1
        targetGuard = math.min(n - minKeepAssault, math.max(1, math.floor(n * dynFrac + 0.5)))
    end
    local minGuard = (n >= 6 and targetGuard > 0) and 1 or 0
    -- Only borrow quiet held-flag guards for combined-arms surge when the held flag is calm & consolidated,
    -- and never drain below the attacker guard floor or drain Breakthrough defenders' last sector flag.
    if supHost and not heldHot and not isDefTeam and targetGuard > minGuard then
        local shiftMult = supHost.combo and CFG.REINF_COMBO_MULT or 1.0
        local shift = math.floor(CFG.REINF_TARGET_SHIFT * CFG.REINF_GUARD_SHIFT_FRAC * shiftMult + 0.5)
        local supFloor = n >= CFG.DYN_BT_MIN_ASSAULT_N
            and math.max(minGuard, math.floor(n * CFG.DYN_BT_ATK_SUP_FLOOR_FRAC + 0.5)) or minGuard
        targetGuard = math.max(supFloor, targetGuard - shift)
    end
    local minAssault = 1

    local vehList, footList = collectCrewsAndFoot(units, true)

    local lockedGuard = 0
    local lockedAssault = 0
    local lockSqG = {}
    local lockSqA = {}
    local lockedGuardFoot = {}
    local lockedAssaultFoot = {}
    local freeVehs = {}
    local freeFoot = {}
    local lockCand = scr.lockCand
    local lockFootBySqA = scr.lockFootBySqA
    local lockFootBySqB = scr.lockFootBySqB
    clearArray(lockCand)
    clearMap(lockFootBySqA)
    clearMap(lockFootBySqB)
    local lcCount = 0

    for i = 1, #vehList do
        local vb = vehList[i]
        local insideHostCount = 0
        for m = 1, vb.size do
            if Points.IsInside(hostObj, vb.members[m].bot.player) then
                insideHostCount += 1
            end
        end
        if vb.armour or insideHostCount > 0 then
            for m = 1, vb.size do
                local mu = vb.members[m]
                refreshProgress(mu, hostObj, flat(hostPos, mu.position))
            end
            assignGroup(vb.members, vb.size, hostObj, 1)
            if insideHostCount > 0 and Points.IsCapturable(hostObj) then
                for _ = 1, insideHostCount do
                    Stats.Add("directorCaptureKeeps")
                end
            end
            for m = 1, vb.size do
                local sq = safeSquad(vb.members[m].bot.player.squadId)
                lockedAssault += 1
                if sq > 0 then
                    lockSqA[sq] = (lockSqA[sq] or 0) + 1
                end
            end
        else
            local lead = vb.leadUnit
            local o = lead.bot.objective
            vb.prevGuard = o.directorKey == heldKey and o.directorRole == 2
            vb.prevAssault = o.directorKey == hostKey and (o.directorRole == 1 or o.directorRole == nil)
            local targetObj = vb.prevAssault and hostObj or (vb.prevGuard and heldObj or nil)
            local best, progressAt, clockBack = sanitizeProgress(o)
            if targetObj then
                local freshFar = best == math.huge and flat(targetObj.position, vb.position) > CFG.FRESH_SPAWN_REUNITE_DIST
                if not freshFar then
                    for m = 1, vb.size do
                        local mu = vb.members[m]
                        refreshProgress(mu, targetObj, flat(targetObj.position, mu.position))
                    end
                    if isFinite(o.directorBest) and o.directorBest < best then
                        clockBack = false
                    end
                    if isFinite(o.directorProgressAt) then
                        progressAt = o.directorProgressAt
                    end
                end
            end
            local stalled = (vb.prevAssault and isUnitPathStalled(lead, hostKey))
                or (vb.prevGuard and isUnitPathStalled(lead, heldKey))
            vb.stalledTimedOut = stalled and (clockBack or now - progressAt >= CFG.STALL_PROGRESS_WINDOW)
            freeVehs[#freeVehs + 1] = vb
        end
    end

    for i = 1, #footList do
        local u = footList[i]
        local o = u.bot.objective
        local inHost = Points.IsInside(hostObj, u.bot.player)
        local inHeld = Points.IsInside(heldObj, u.bot.player)
        local dHost = flat(hostPos, u.position)
        local dHeld = flat(heldPos, u.position)
        local best, progressAt, clockBack = sanitizeProgress(o)
        local fresh = best == math.huge
        local prevGuard = o.directorKey == heldKey and o.directorRole == 2
        local prevAssault = o.directorKey == hostKey and (o.directorRole == 1 or o.directorRole == nil)
        local freshFarA = fresh and dHost > CFG.FRESH_SPAWN_REUNITE_DIST
        local freshFarG = fresh and dHeld > CFG.FRESH_SPAWN_REUNITE_DIST
        local freshFar = (prevAssault and freshFarA) or (prevGuard and freshFarG) or (not prevAssault and not prevGuard and fresh)
        if prevAssault and not freshFarA and dHost < best - CFG.PROGRESS_STEP then
            o.directorBest = dHost
            o.directorProgressAt = now
            progressAt = now
            clockBack = false
        elseif prevGuard and not freshFarG and dHeld < best - CFG.PROGRESS_STEP then
            o.directorBest = dHeld
            o.directorProgressAt = now
            progressAt = now
            clockBack = false
        end
        local stalled = (prevAssault and isUnitPathStalled(u, hostKey)) or (prevGuard and isUnitPathStalled(u, heldKey))
        local win = stalled and CFG.STALL_PROGRESS_WINDOW or CFG.PROGRESS_WINDOW
        local progressing = not freshFar and not (clockBack and stalled) and (now - progressAt < win)
        u._dHeld = dHeld
        u._dHost = dHost
        u._prevGuard = prevGuard
        u._prevAssault = prevAssault
        u._freshFar = freshFar
        u._stalledTimedOut = stalled and not freshFar and not progressing
        local candSide = nil
        if inHost then
            u._insideLocked = true
            u._distLocked = dHost
            if Points.IsCapturable(hostObj) then
                Stats.Add("directorCaptureKeeps")
            end
            local sq = safeSquad(u.bot.player.squadId)
            lockedAssault += 1
            if sq > 0 then
                lockSqA[sq] = (lockSqA[sq] or 0) + 1
            end
            lockedAssaultFoot[#lockedAssaultFoot + 1] = u
        elseif prevAssault and progressing and dHost < CFG.ASSAULT_RETAIN_DIST then
            u._insideLocked = false
            u._distLocked = dHost
            candSide = 2
        elseif prevGuard and inHeld then
            local sq = safeSquad(u.bot.player.squadId)
            if not heldHot and not isDefTeam and isCallerSquadFor(supHost, sq) then
                freeFoot[#freeFoot + 1] = u
            else
                u._insideLocked = false
                u._distLocked = dHeld
                lockedGuard += 1
                if sq > 0 then
                    lockSqG[sq] = (lockSqG[sq] or 0) + 1
                end
                lockedGuardFoot[#lockedGuardFoot + 1] = u
            end
        elseif prevGuard and progressing and dHeld < CFG.GUARD_RETAIN_DIST then
            local sq = safeSquad(u.bot.player.squadId)
            if not heldHot and not isDefTeam and isCallerSquadFor(supHost, sq) then
                freeFoot[#freeFoot + 1] = u
            else
                u._insideLocked = false
                u._distLocked = dHeld
                candSide = 1
            end
        else
            freeFoot[#freeFoot + 1] = u
        end
        if candSide then
            local sq = safeSquad(u.bot.player.squadId)
            local pid = safeId(u.bot.player.id)
            if sq > 0 then
                local bySq = candSide == 1 and lockFootBySqA or lockFootBySqB
                local c = bySq[sq]
                if not c then
                    lcCount += 1
                    c = acquireLockCand(lcCount)
                    c.side = candSide
                    c.sq = sq
                    c.minId = pid
                    c.leadPos = u.position
                    c.size = 0
                    bySq[sq] = c
                    lockCand[lcCount] = c
                end
                c.size += 1
                c.members[c.size] = u
                if pid < c.minId then
                    c.minId = pid
                    c.leadPos = u.position
                end
            else
                lcCount += 1
                local c = acquireLockCand(lcCount)
                c.side = candSide
                c.sq = 0
                c.minId = pid
                c.leadPos = u.position
                c.size = 1
                c.members[1] = u
                lockCand[lcCount] = c
            end
        end
    end

    -- Verify non-inside progressing locks in rotating canonical minId order with budget share reserved for free groups.
    if lcCount > 0 then
        if lcCount > 1 then
            table.sort(lockCand, compareLockCand)
        end
        local hasFree = #freeFoot > 0 or #freeVehs > 0
        local lockLimit = hasFree
            and math.min(MAX_REACH_CHECKS_PER_TEAM, reach.teamChecks + LOCK_REACH_CHECKS_PER_TEAM)
            or MAX_REACH_CHECKS_PER_TEAM
        local startIdx = ((reach.lockCursor[team] or 0) % lcCount) + 1
        local nextLockCursor = nil
        for step = 0, lcCount - 1 do
            local idx = ((startIdx - 1 + step) % lcCount) + 1
            local c = lockCand[idx]
            local targetObj = c.side == 1 and heldObj or hostObj
            local otherObj = c.side == 1 and hostObj or heldObj
            local capForThis = nextLockCursor == nil and lockLimit or 0
            local hadBudget = capForThis > 0
                and reach.teamChecks < capForThis
                and reach.tickChecks < MAX_REACH_CHECKS_PER_TICK
            reach.missedCap = false
            local targetDisc = isFlagDisconnected(c.leadPos, targetObj, c.minId, capForThis)
            local rejectLock = false
            if targetDisc then
                local otherDisc = isFlagDisconnected(c.leadPos, otherObj, c.minId, capForThis)
                rejectLock = not otherDisc and not reach.lastUncertain
            end
            if nextLockCursor == nil
                and (reach.missedCap or (hadBudget and (reach.teamChecks >= lockLimit or reach.tickChecks >= MAX_REACH_CHECKS_PER_TICK)))
            then
                nextLockCursor = idx % lcCount
            end
            if rejectLock then
                for m = 1, c.size do
                    local u = c.members[m]
                    u._prevGuard = false
                    u._prevAssault = false
                    freeFoot[#freeFoot + 1] = u
                end
            else
                for m = 1, c.size do
                    local u = c.members[m]
                    local sq = safeSquad(u.bot.player.squadId)
                    if c.side == 1 then
                        lockedGuard += 1
                        if sq > 0 then
                            lockSqG[sq] = (lockSqG[sq] or 0) + 1
                        end
                        lockedGuardFoot[#lockedGuardFoot + 1] = u
                    else
                        lockedAssault += 1
                        if sq > 0 then
                            lockSqA[sq] = (lockSqA[sq] or 0) + 1
                        end
                        lockedAssaultFoot[#lockedAssaultFoot + 1] = u
                    end
                end
            end
        end
        reach.lockCursor[team] = nextLockCursor ~= nil and nextLockCursor or (startIdx % lcCount)
    end

    -- Release excess calm non-consolidating guards as whole squads/solos, and ensure neither required role is left empty.
    while not heldHot and lockedGuard > targetGuard do
        local bestSq = pickExcessSquad(lockedGuardFoot, lockSqA, 0.0, epoch)
        if not bestSq then
            break
        end
        lockedGuardFoot = removeSquadFromList(lockedGuardFoot, bestSq.members)
        lockedGuard -= #bestSq.members
        if bestSq.sq > 0 then
            lockSqG[bestSq.sq] = (lockSqG[bestSq.sq] or #bestSq.members) - #bestSq.members
        end
        for i = 1, #bestSq.members do
            local u = bestSq.members[i]
            u._prevGuard = false
            freeFoot[#freeFoot + 1] = u
        end
    end
    if lockedGuard == 0 and minGuard > 0 and #freeVehs == 0 and #freeFoot == 0 then
        local bestSq = pickExcessSquad(lockedAssaultFoot, lockSqG, 0.0, epoch)
        if bestSq then
            lockedAssaultFoot = removeSquadFromList(lockedAssaultFoot, bestSq.members)
            lockedAssault -= #bestSq.members
            if bestSq.sq > 0 then
                lockSqA[bestSq.sq] = (lockSqA[bestSq.sq] or #bestSq.members) - #bestSq.members
            end
            for i = 1, #bestSq.members do
                local u = bestSq.members[i]
                u._prevAssault = false
                freeFoot[#freeFoot + 1] = u
            end
        end
    elseif lockedAssault == 0 and minAssault > 0 and #freeVehs == 0 and #freeFoot == 0 then
        local bestSq = pickExcessSquad(lockedGuardFoot, lockSqA, 0.0, epoch)
        if bestSq then
            lockedGuardFoot = removeSquadFromList(lockedGuardFoot, bestSq.members)
            lockedGuard -= #bestSq.members
            if bestSq.sq > 0 then
                lockSqG[bestSq.sq] = (lockSqG[bestSq.sq] or #bestSq.members) - #bestSq.members
            end
            for i = 1, #bestSq.members do
                local u = bestSq.members[i]
                u._prevGuard = false
                freeFoot[#freeFoot + 1] = u
            end
        end
    end
    assignGroup(lockedAssaultFoot, #lockedAssaultFoot, hostObj, 1)
    assignGroup(lockedGuardFoot, #lockedGuardFoot, heldObj, 2)

    local groups = scr.groups
    clearArray(groups)
    local ng = 0
    for i = 1, #freeVehs do
        local vb = freeVehs[i]
        local sz = vb.size
        local dG = flat(heldPos, vb.position) * sz
        local dA = flat(hostPos, vb.position) * sz
        local seen = {}
        local splitG = 0.0
        local splitA = 0.0
        local repSq = 0
        for m = 1, sz do
            local sq = safeSquad(vb.members[m].bot.player.squadId)
            if sq > 0 and not seen[sq] then
                seen[sq] = true
                if repSq == 0 or sq < repSq then
                    repSq = sq
                end
                if (lockSqA[sq] or 0) > 0 then
                    splitG += CFG.W_SPLIT
                end
                if (lockSqG[sq] or 0) > 0 then
                    splitA += CFG.W_SPLIT
                end
            end
        end
        local swG = (not vb.stalledTimedOut and vb.prevAssault) and sz or 0
        local swA = (not vb.stalledTimedOut and vb.prevGuard) and sz or 0
        ng += 1
        local g = acquireGroup(ng)
        g.members = vb.members
        g.size = sz
        g.sq = repSq
        g.armour = vb.armour == true
        for sq in pairs(seen) do
            g.sqs[sq] = true
            if sq ~= repSq then
                g.hasMultiSq = true
            end
        end
        g.minId = vb.minId
        g.leadPos = vb.position
        g.costA = dG + splitG + swG * CFG.W_ROLE_SWITCH
        g.costB = dA + splitA + swA * CFG.W_ROLE_SWITCH
        g.swA = swG
        g.swB = swA
        groups[ng] = g
    end

    local footBySq = scr.footBySq
    local sqOrder = scr.footSqOrder
    local sqPool = scr.sqPool
    clearMap(footBySq)
    clearArray(sqOrder)
    local sqPoolIdx = 0
    for i = 1, #freeFoot do
        local u = freeFoot[i]
        local sq = safeSquad(u.bot.player.squadId)
        local pid = safeId(u.bot.player.id)
        if sq > 0 then
            local sg = footBySq[sq]
            if not sg then
                sqPoolIdx += 1
                sg = sqPool[sqPoolIdx]
                if not sg then
                    sg = { members = {} }
                    sqPool[sqPoolIdx] = sg
                else
                    clearArray(sg.members)
                end
                sg.sq = sq
                sg.minId = pid
                sg.leadPos = u.position
                sg.size = 0
                footBySq[sq] = sg
                sqOrder[sqPoolIdx] = sq
            end
            sg.size += 1
            sg.members[sg.size] = u
            if pid < sg.minId then
                sg.minId = pid
                sg.leadPos = u.position
            end
        else
            local suppress = u._freshFar or u._stalledTimedOut
            local swG = (not suppress and u._prevAssault) and 1 or 0
            local swA = (not suppress and u._prevGuard) and 1 or 0
            ng += 1
            local g = acquireGroup(ng)
            g.soloMembers[1] = u
            g.members = g.soloMembers
            g.size = 1
            g.sq = 0
            g.minId = pid
            g.leadPos = u.position
            g.costA = u._dHeld + swG * CFG.W_ROLE_SWITCH
            g.costB = u._dHost + swA * CFG.W_ROLE_SWITCH
            g.swA = swG
            g.swB = swA
            groups[ng] = g
        end
    end
    for i = 1, sqPoolIdx do
        local sg = footBySq[sqOrder[i]]
        local sz = sg.size
        local dG = 0.0
        local dA = 0.0
        local swG = 0
        local swA = 0
        for m = 1, sz do
            local u = sg.members[m]
            dG += u._dHeld
            dA += u._dHost
            if not u._freshFar and not u._stalledTimedOut then
                if u._prevAssault then
                    swG += 1
                elseif u._prevGuard then
                    swA += 1
                end
            end
        end
        local splitG = (lockSqA[sg.sq] or 0) > 0 and CFG.W_SPLIT or 0.0
        local splitA = (lockSqG[sg.sq] or 0) > 0 and CFG.W_SPLIT or 0.0
        ng += 1
        local g = acquireGroup(ng)
        g.members = sg.members
        g.size = sz
        g.sq = sg.sq
        g.minId = sg.minId
        g.leadPos = sg.leadPos
        g.costA = dG + splitG + swG * CFG.W_ROLE_SWITCH
        g.costB = dA + splitA + swA * CFG.W_ROLE_SWITCH
        g.swA = swG
        g.swB = swA
        groups[ng] = g
    end

    sortEpoch = epoch
    table.sort(groups, compareGroups)
    if ng > 0 then
        local startIdx = (reach.teamCursor[team] % ng) + 1
        local nextCursor = nil
        for step = 0, ng - 1 do
            local gi = ((startIdx - 1 + step) % ng) + 1
            local g = groups[gi]
            reach.missedCap = false
            local navG = groupNavPenalty(g.members, g.size, g.leadPos, heldObj, false, g.minId)
            local uncertainG = reach.lastUncertain
            local navA = groupNavPenalty(g.members, g.size, g.leadPos, hostObj, false, g.minId)
            local uncertainA = reach.lastUncertain
            local discThresh = CFG.DISCONNECTED_PENALTY * g.size * 0.5
            g.discG = navG >= discThresh
            g.discA = navA >= discThresh
            g.costA += navG + ((g.discG and not g.discA and not uncertainA) and (DP_ONE_SIDED_DISC_PENALTY * g.size) or 0.0)
            g.costB += navA + ((g.discA and not g.discG and not uncertainG) and (DP_ONE_SIDED_DISC_PENALTY * g.size) or 0.0)
            if supHost and not heldObj.contested and not g.discA and groupMatchesCaller(g, supHost) then
                local bonus = reinfGroupBonus(g, supHost, flat(hostPos, g.leadPos))
                local maxBonus
                if heldHot or isDefTeam then
                    maxBonus = CFG.LAMBDA_BAL * g.size * g.size * CFG.DYN_BT_CALLER_PROTECT_BAL_FRAC
                else
                    maxBonus = CFG.LAMBDA_BAL * g.size * g.size * CFG.DYN_BT_CALLER_CALM_BAL_FRAC + (g.swB or 0) * CFG.W_ROLE_SWITCH
                end
                if bonus > maxBonus then
                    bonus = maxBonus
                end
                g.costB -= bonus
            end
            if nextCursor == nil and reach.missedCap then
                nextCursor = step == 0 and (gi % ng) or (gi - 1)
            end
        end
        reach.teamCursor[team] = nextCursor ~= nil and nextCursor or (startIdx % ng)
    end

    local effMinGuard = minGuard
    local effTargetGuard = targetGuard
    if ng > 0 then
        local anyFreeReachG = false
        local anyFreeReachA = false
        for i = 1, ng do
            if not groups[i].discG then
                anyFreeReachG = true
            end
            if not groups[i].discA then
                anyFreeReachA = true
            end
        end
        if not anyFreeReachG and anyFreeReachA then
            effMinGuard = lockedGuard > 0 and 1 or 0
            effTargetGuard = lockedGuard
        end
    end

    local contestedBonus = heldObj.contested and CFG.BT_CONTESTED_GUARD_BONUS
        or (heldHot and (CFG.BT_CONTESTED_GUARD_BONUS * math.min(1.0, pHeld)) or 0.0)
    local _, takeGuard = solveTwoFlagDP(groups, ng, lockedGuard, lockedAssault, effTargetGuard, effMinGuard, minAssault, contestedBonus, true)
    local assignedG = lockedGuard
    local assignedA = lockedAssault
    for i = 1, ng do
        local g = groups[i]
        if takeGuard[i] then
            assignGroup(g.members, g.size, heldObj, 2)
            assignedG += g.size
        else
            assignGroup(g.members, g.size, hostObj, 1)
            assignedA += g.size
        end
    end
    guards[heldIdx] += assignedG
    counts[heldIdx] += assignedG
    counts[hostileIdx] += assignedA
end

local function finishTeam(team, units, objectives, counts, guards, hostile, logNow)
    -- Guards defend; the director's word replaces the bot's own garrison draw.
    for i = 1, #units do
        local u = units[i]
        u.bot.objective.defenderRole = u.bot.objective.directorRole == 2
    end
    if logNow then
        local split = {}
        for f = 1, #objectives do
            local p = objectives[f]
            local state = Points.Secured(p, team) and "held" or p.team == 0 and "neutral" or "enemy"
            if p.contested then
                state ..= ",contested"
            end
            if Points.RecentlyLost(p, team) then
                state ..= ",lost"
            end
            table.insert(split, string.format("%s(%s)=%d%s", tostring(p.name or p.key), state, counts[f], guards[f] > 0 and ("/" .. guards[f] .. "g") or ""))
        end
        Log.Limited("director", string.format("director: team %d %d bots, %d to take - %s", team, #units, hostile, table.concat(split, " ")))
    end
end

-- Module-level helper for multi-flag capture-keep lookup: checks o.flag.key first, then falls back to o.directorKey.
local function capturingFlagIdx(u, objectives)
    local o = u.bot.objective
    local keyToIdx = scr.keyToIdx
    local isHeld = scr.isHeld
    local flKey = o.flag and o.flag.key or nil
    if flKey ~= nil then
        local f1 = keyToIdx[flKey]
        if f1 and not isHeld[f1] and Points.IsCapturable(objectives[f1]) and Points.IsInside(objectives[f1], u.bot.player) then
            return f1
        end
    end
    local dk = o.directorKey
    if dk ~= nil and dk ~= flKey then
        local f2 = keyToIdx[dk]
        if f2 and not isHeld[f2] and Points.IsCapturable(objectives[f2]) and Points.IsInside(objectives[f2], u.bot.player) then
            return f2
        end
    end
    return nil
end

local function noteSqLockMulti(u, f)
    local sq = safeSquad(u.bot.player.squadId)
    if sq > 0 then
        local lockSqFlag = scr.lockSqFlag
        local t = lockSqFlag[sq]
        if not t then
            scr.lockSqUsed += 1
            t = scr.lockSqPool[scr.lockSqUsed]
            if not t then
                t = {}
                scr.lockSqPool[scr.lockSqUsed] = t
            else
                clearMap(t)
            end
            lockSqFlag[sq] = t
        end
        t[f] = (t[f] or 0) + 1
    end
end

local function evalAttackCost(g, f, currentCountOnF)
    local sz = g.size
    local newCount = currentCountOnF + sz
    local target = scr.targetAtt[f]
    local diffNew = newCount - target
    local diffCur = currentCountOnF - target
    local overload = CFG.CQ_OVERLOAD * (diffNew * diffNew - diffCur * diffCur)
    local keep = g.prev1[f] * CFG.CQ_W_SWITCH
    local progKeep = g.prog[f] * (CFG.CQ_W_SWITCH * 0.5)
    local lockT = g.sq > 0 and scr.lockSqFlag[g.sq] or nil
    local splitKeep = (lockT and (lockT[f] or 0) > 0) and CFG.CQ_W_SPLIT_KEEP or 0.0
    local stalledExp = g.stalledExpired[f] == true
    local stallExpPen = stalledExp and (CFG.PATH_STALL_PENALTY * sz) or 0.0
    local uncov = (currentCountOnF == 0 and not stalledExp) and (CFG.CQ_UNCOV_BONUS * sz) or 0.0
    local tact = (scr.isContested[f] and CFG.CQ_CONTESTED_ATK_BONUS or 0.0)
        + (scr.isRetake[f] and CFG.CQ_RETAKE_BONUS or 0.0)
        + (scr.isNeutral[f] and CFG.CQ_NEUTRAL_BONUS or 0.0)
    local armourBonus = (g.armour and (scr.isContested[f] or scr.isFrontHostile[f])) and (CFG.CQ_ARMOUR_FRONT_BONUS * sz) or 0.0
    local reinfBonus = 0.0
    local sup = scr.flagSup[f]
    if not stalledExp and sup and g.navPen[f] < CFG.DISCONNECTED_PENALTY * sz * 0.5 then
        local lockedOther = false
        if lockT and (lockT[f] or 0) == 0 then
            for lf, cnt in pairs(lockT) do
                if lf ~= f and cnt > 0 then
                    lockedOther = true
                    break
                end
            end
        end
        if not lockedOther then
            local committedOther = (g.activeAtk or 0) > 0 and g.prev1[f] == 0
            reinfBonus = reinfGroupBonus(g, sup, g.dists[f] / sz, committedOther)
        end
    end
    return g.dists[f] + g.navPen[f] + stallExpPen + overload - keep - progKeep - splitKeep - uncov - tact * sz - armourBonus - reinfBonus
end

local function hasLockedCapturer(g)
    if g.sq > 0 then
        local lt = scr.lockSqFlag[g.sq]
        if lt ~= nil and next(lt) ~= nil then
            return true
        end
    end
    if g.hasMultiSq and g.sqs then
        for sq in pairs(g.sqs) do
            if sq > 0 then
                local lt = scr.lockSqFlag[sq]
                if lt ~= nil and next(lt) ~= nil then
                    return true
                end
            end
        end
    end
    return false
end

-- Multi-flag Defense / Garrison phase (role 2): whole infantry squads guard contested, frontline, then quiet rear held flags.
-- Armored vehicle crews are excluded from garrison duty.
local function assignMultiFlagDefense(objectives, counts, guards, nf, n, hostile, heldCount, singleFrontHeld, ng)
    local ordIdx = scr.ordIdx
    local isHeld = scr.isHeld
    local isContested = scr.isContested
    local isFrontHeld = scr.isFrontHeld
    local flagPressure = scr.flagPressure
    local flagHot = scr.flagHot
    local groups = scr.groups
    local guardCap = scr.guardCap
    local maxFlagCap = math.min(CFG.DYN_CQ_MAX_FLAG_CAP, math.max(CFG.DYN_CQ_MIN_FLAG_CAP, math.floor(n * CFG.DYN_CQ_FLAG_CAP_FRAC)))
    local totalPressure = 0.0
    for f = 1, nf do
        local cap = sanitizeMaxCapture(objectives[f].maxCapture)
        local pF = isHeld[f] and (flagPressure[f] or 0.0) or 0.0
        totalPressure += pF
        local baseCap
        if hostile == 1 and singleFrontHeld == f then
            baseCap = math.max(cap, 8)
        elseif isContested[f] then
            baseCap = math.max(cap, 6)
        elseif isFrontHeld[f] or flagHot[f] then
            baseCap = math.max(cap, 4)
        else
            baseCap = math.min(cap, 4)
        end
        local dynExtra = math.floor(pF * CFG.DYN_CQ_CAP_PER_PRESSURE + 0.5)
        guardCap[f] = math.min(maxFlagCap, baseCap + dynExtra)
    end

    local holdRatio = nf > 0 and (heldCount / nf) or 0.0
    local postureFrac = CFG.CQ_GUARD_FRAC + math.max(0.0, holdRatio - CFG.DYN_CQ_HOLD_BASE) * CFG.DYN_CQ_HOLD_SCALE
    local pressureAdd = math.min(CFG.DYN_CQ_MAX_PRESSURE_FRAC, totalPressure * CFG.DYN_CQ_PRESSURE_FRAC)
    local effFrac = math.min(CFG.DYN_CQ_MAX_GUARD_FRAC, postureFrac + pressureAdd)
    local minReserveAtk = n >= CFG.DYN_CQ_MIN_ATK_N and CFG.DYN_CQ_MIN_ATK or 1
    local guardBudget = math.min(math.floor(n * effFrac + 0.5), math.max(1, n - minReserveAtk))
    if hostile == 1 and singleFrontHeld and n >= CFG.DYN_BT_MIN_ASSAULT_N then
        local singlePressureAdd = math.min(CFG.DYN_CQ_MAX_PRESSURE_FRAC, (flagPressure[singleFrontHeld] or 0.0) * CFG.DYN_BT_PRESSURE_FRAC)
        local singleFloor = math.floor(n * (CFG.DYN_BT_ATK_BASE_FRAC + singlePressureAdd) + 0.5)
        guardBudget = math.min(n - minReserveAtk, math.max(guardBudget, singleFloor))
    end
    local maxGuardTotal = math.min(guardBudget + 2, n - 1)
    local retainGuardBudget = math.min(guardBudget + CFG.DYN_CQ_RETAIN_HEADROOM, math.max(1, n - minReserveAtk))
    local retainGuardTotal = math.min(retainGuardBudget + 2, n - 1)
    local firstContestedLimit = math.min(math.max(guardBudget + CFG.DYN_CQ_RETAIN_HEADROOM, retainGuardTotal), n - 1)
    if heldCount <= 0 or guardBudget <= 0 then
        return
    end

    local guardAssigned = 0

    local function guardMaxDist(f)
        if isContested[f] then
            return CFG.CQ_MAX_GUARD_DIST + CFG.CQ_CONTESTED_EXTRA_DIST
        end
        if hostile == 1 and singleFrontHeld == f then
            return CFG.CQ_SINGLE_HOSTILE_GUARD_DIST
        end
        if isFrontHeld[f] or flagHot[f] then
            return CFG.CQ_MAX_GUARD_DIST
        end
        return CFG.CQ_QUIET_GUARD_DIST
    end

    local function isCallingOffensiveSupport(g)
        if not g or (g.sq <= 0 and not g.hasMultiSq) then
            return false
        end
        for hf = 1, nf do
            if not isHeld[hf] and groupMatchesCaller(g, scr.flagSup[hf]) then
                return true
            end
        end
        return false
    end

    -- Retain existing role-2 squads for held flags matching `tier` (1=contested, 2=frontline/hot, 3=quiet rear).
    -- Uses extra retention headroom above dispatch budget so minor pressure ripples never ping-pong garrison squads.
    local function retainTier(tier, firstOnly)
        local isFirstContested = tier == 1 and firstOnly
        local capLimit = isFirstContested and firstContestedLimit or retainGuardTotal
        local budgetLimit = isFirstContested and firstContestedLimit or retainGuardBudget
        for gi = 1, ng do
            local g = groups[gi]
            if not g.flag and not g.armour and guardAssigned < budgetLimit
                and (tier == 1 or not hasLockedCapturer(g))
                and (tier < 2 or not isCallingOffensiveSupport(g)) then
                local bestF = nil
                local bestKeep = 0
                for oi = 1, nf do
                    local f = ordIdx[oi]
                    local capOk
                    if firstOnly then
                        capOk = guards[f] == 0 and guardCap[f] > 0
                    else
                        capOk = guards[f] < guardCap[f]
                    end
                    if isHeld[f] and capOk and (tier ~= 3 or guards[f] + g.size <= guardCap[f] + 2) then
                        local hot = isFrontHeld[f] or flagHot[f] == true
                        local match = (tier == 1 and isContested[f])
                            or (tier == 2 and hot and not isContested[f])
                            or (tier == 3 and not isContested[f] and not hot)
                        if match then
                            local k = g.prev2[f]
                            if k > bestKeep then
                                bestKeep = k
                                bestF = f
                            end
                        end
                    end
                end
                if bestF and (guardAssigned + g.size <= capLimit) then
                    local avgDist = g.dists[bestF] / g.size
                    local keepDist = guardMaxDist(bestF) + CFG.CQ_GUARD_RETAIN_HYST
                    local allowDist = avgDist <= keepDist
                        or (isContested[bestF] and guards[bestF] == 0
                        and avgDist <= CFG.CQ_CONTESTED_FALLBACK_DIST + CFG.CQ_GUARD_RETAIN_HYST)
                    if allowDist and g.navPen[bestF] < CFG.DISCONNECTED_PENALTY * g.size * 0.5 then
                        g.flag = bestF
                        g.role = 2
                        guards[bestF] += g.size
                        counts[bestF] += g.size
                        guardAssigned += g.size
                    end
                end
            end
        end
    end

    -- Dispatch unassigned non-armour squads to held flags matching `tier` (1=contested, 2=frontline, 3=quiet rear).
    -- When `firstOnly` is true, only dispatch to uncovered flags (guards[f] == 0).
    local function dispatchTier(tier, firstOnly)
        local isFirstContested = tier == 1 and firstOnly
        local capLimit = isFirstContested and firstContestedLimit or maxGuardTotal
        local budgetLimit = isFirstContested and firstContestedLimit or guardBudget
        while guardAssigned < budgetLimit do
            local bestGi = nil
            local bestF = nil
            local bestScore = DP_INF
            for oi = 1, nf do
                local f = ordIdx[oi]
                local capOk
                if firstOnly then
                    capOk = guards[f] == 0 and guardCap[f] > 0
                else
                    capOk = guards[f] < guardCap[f]
                end
                if isHeld[f] and capOk then
                    local hot = isFrontHeld[f] or flagHot[f] == true
                    local match = (tier == 1 and isContested[f])
                        or (tier == 2 and hot and not isContested[f])
                        or (tier == 3 and not isContested[f] and not hot)
                    if match then
                        local pF = flagPressure[f] or 0.0
                        local urgent = isContested[f] or (hostile == 1 and isFrontHeld[f])
                        local maxD = guardMaxDist(f)
                        for gi = 1, ng do
                            local g = groups[gi]
                            if not g.flag and not g.armour and (guardAssigned + g.size <= capLimit)
                                and (tier == 1 or not hasLockedCapturer(g))
                                and (tier ~= 3 or guards[f] + g.size <= guardCap[f] + 2)
                            then
                                local skipCallerGarrison = tier >= 2 and isCallingOffensiveSupport(g)
                                local atkCnt = g.activeAtk or 0
                                if not skipCallerGarrison and (urgent or atkCnt == 0) then
                                    local avgDist = g.dists[f] / g.size
                                    if avgDist <= maxD and g.navPen[f] < CFG.DISCONNECTED_PENALTY * g.size * 0.5 then
                                        local sz = g.size
                                        local rolePen = atkCnt * CFG.CQ_ROLE_SWITCH
                                        local score = g.dists[f] + g.navPen[f] + rolePen
                                            - (isContested[f] and CFG.CQ_CONTESTED_DEF_BONUS * sz or 0.0)
                                            - (isFrontHeld[f] and CFG.CQ_FRONT_DEF_BONUS * sz or 0.0)
                                            - pF * CFG.DYN_CQ_PRESSURE_BONUS * sz
                                            + (guards[f] > 0 and CFG.CQ_GUARD_SPREAD_PENALTY * sz or 0.0)
                                            - g.prev2[f] * CFG.CQ_W_SWITCH
                                        if score < bestScore - DP_EPS then
                                            bestScore = score
                                            bestGi = gi
                                            bestF = f
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
            if not bestGi then
                break
            end
            local g = groups[bestGi]
            g.flag = bestF
            g.role = 2
            guards[bestF] += g.size
            counts[bestF] += g.size
            guardAssigned += g.size
        end
    end

    -- Step 4a: Cover every contested held flag with at least one squad first (retain, 240 m dispatch, 420 m fallback),
    -- then reinforce contested held flags up to guardCap unless a reachable in-range contested flag was budget-blocked.
    retainTier(1, true)
    dispatchTier(1, true)
    for oi = 1, nf do
        local f = ordIdx[oi]
        if guardAssigned < firstContestedLimit and isHeld[f] and isContested[f] and guards[f] == 0 and guardCap[f] > 0 then
            local bestGi = nil
            local bestScore = DP_INF
            for gi = 1, ng do
                local g = groups[gi]
                if not g.flag and not g.armour and (guardAssigned + g.size <= firstContestedLimit) then
                    local avgDist = g.dists[f] / g.size
                    if avgDist <= CFG.CQ_CONTESTED_FALLBACK_DIST and g.navPen[f] < CFG.DISCONNECTED_PENALTY * g.size * 0.5 then
                        local score = g.dists[f] + g.navPen[f] + (g.activeAtk or 0) * CFG.CQ_ROLE_SWITCH
                            - g.prev2[f] * CFG.CQ_W_SWITCH
                        if score < bestScore - DP_EPS then
                            bestScore = score
                            bestGi = gi
                        end
                    end
                end
            end
            if bestGi then
                local g = groups[bestGi]
                g.flag = f
                g.role = 2
                guards[f] += g.size
                counts[f] += g.size
                guardAssigned += g.size
            end
        end
    end

    -- Only treat an unguarded contested flag as blocking further stacking if an unassigned in-range reachable
    -- non-armour squad exists (rejected purely by budget/size cap), not when the flag is >420 m away or disconnected.
    local hasCoverableUnguardedContested = false
    for oi = 1, nf do
        local f = ordIdx[oi]
        if isHeld[f] and isContested[f] and guards[f] == 0 and guardCap[f] > 0 then
            for gi = 1, ng do
                local g = groups[gi]
                if not g.flag and not g.armour then
                    local avgDist = g.dists[f] / g.size
                    if avgDist <= CFG.CQ_CONTESTED_FALLBACK_DIST and g.navPen[f] < CFG.DISCONNECTED_PENALTY * g.size * 0.5 then
                        hasCoverableUnguardedContested = true
                        break
                    end
                end
            end
            if hasCoverableUnguardedContested then
                break
            end
        end
    end

    if not hasCoverableUnguardedContested and guardAssigned < retainGuardBudget then
        retainTier(1, false)
        dispatchTier(1, false)
    end

    -- Step 4b: Retain and dispatch frontline held flags (not blocked by unreachable/far contested rear flags).
    if not hasCoverableUnguardedContested and guardAssigned < retainGuardBudget then
        retainTier(2, false)
        dispatchTier(2, false)
    end

    -- Step 4c: Retain and dispatch quiet rear held flags only with leftover budget and no coverable contested flag waiting.
    -- Tier 2/3 retain and dispatch skip squads actively calling offensive support on a hostile flag.
    if not hasCoverableUnguardedContested and guardAssigned < retainGuardBudget then
        retainTier(3, false)
        dispatchTier(3, false)
    end
end

-- Multi-flag Offense phase (role 1): whole-squad assignment across hostile flags + exact best-response refinement.
local function assignMultiFlagOffense(counts, nf, ng)
    local ordIdx = scr.ordIdx
    local isHeld = scr.isHeld
    local isContested = scr.isContested
    local isRetake = scr.isRetake
    local isNeutral = scr.isNeutral
    local isFrontHostile = scr.isFrontHostile
    local flagAllDisc = scr.flagAllDisc
    local groups = scr.groups
    local attackGroups = scr.attackGroups
    clearArray(attackGroups)
    local atkCount = 0
    local totalAttackers = 0
    for f = 1, nf do
        if not isHeld[f] then
            totalAttackers += counts[f]
        end
    end
    for gi = 1, ng do
        if not groups[gi].flag then
            atkCount += 1
            attackGroups[atkCount] = gi
            totalAttackers += groups[gi].size
        end
    end
    if atkCount == 0 then
        return
    end

    -- Identify hostile flags disconnected for all attacking groups so reachable flags receive the full attacker share.
    local anyReachableHostile = false
    for f = 1, nf do
        flagAllDisc[f] = false
        if not isHeld[f] then
            local allDisc = true
            for ai = 1, atkCount do
                local g = groups[attackGroups[ai]]
                if g.navPen[f] < CFG.DISCONNECTED_PENALTY * g.size * 0.5 then
                    allDisc = false
                    break
                end
            end
            flagAllDisc[f] = allDisc
            if not allDisc then
                anyReachableHostile = true
            end
        end
    end

    local flagWeight = scr.flagWeight
    local totalWeight = 0.0
    for f = 1, nf do
        if not isHeld[f] then
            if anyReachableHostile and flagAllDisc[f] then
                flagWeight[f] = 0.0
            else
                local w = 1.0
                if isContested[f] then
                    w += 0.35
                end
                if isRetake[f] then
                    w += 0.30
                end
                if isNeutral[f] then
                    w += 0.25
                end
                if isFrontHostile[f] then
                    w += 0.20
                end
                local sup = scr.flagSup[f]
                if sup then
                    w += CFG.REINF_CQ_WEIGHT_BOOST * (sup.combo and CFG.REINF_COMBO_MULT or 1.0)
                end
                flagWeight[f] = w
                totalWeight += w
            end
        end
    end
    local targetAtt = scr.targetAtt
    local weightDenom = math.max(totalWeight, 1e-4)
    for f = 1, nf do
        if not isHeld[f] then
            if anyReachableHostile and flagAllDisc[f] then
                targetAtt[f] = 1.0
            else
                targetAtt[f] = math.max(1.0, totalAttackers * (flagWeight[f] / weightDenom))
            end
        end
    end

    -- Pass 0 (Warm-start): place groups with a valid non-stalled, reachable previous hostile objective first so
    -- refinement evaluates moves against complete team counts and avoids greedy cycle-3 oscillation.
    for ai = 1, atkCount do
        local g = groups[attackGroups[ai]]
        local discThresh = CFG.DISCONNECTED_PENALTY * g.size * 0.5
        local hasReachable = false
        for oi = 1, nf do
            local f = ordIdx[oi]
            if not isHeld[f] and g.navPen[f] < discThresh then
                hasReachable = true
                break
            end
        end
        local prevF = nil
        local prevVotes = 0
        -- If this squad just called smoke/artillery/V-1 onto a reachable non-stalled hostile flag and has no
        -- teammates locked inside another flag, warm-start it straight onto its supported flag in Pass 0.
        local calledSupF = nil
        if g.sq > 0 or g.hasMultiSq then
            for oi = 1, nf do
                local f = ordIdx[oi]
                local sup = not isHeld[f] and scr.flagSup[f] or nil
                if groupMatchesCaller(g, sup) and not g.stalledExpired[f]
                    and (not hasReachable or g.navPen[f] < discThresh) then
                    local lockedElsewhere = false
                    local lockT = g.sq > 0 and scr.lockSqFlag[g.sq] or nil
                    if lockT and (lockT[f] or 0) == 0 then
                        for lf, cnt in pairs(lockT) do
                            if lf ~= f and cnt > 0 then
                                lockedElsewhere = true
                                break
                            end
                        end
                    end
                    if not lockedElsewhere then
                        calledSupF = f
                        break
                    end
                end
            end
        end
        for oi = 1, nf do
            local f = ordIdx[oi]
            if not isHeld[f] and not g.stalledExpired[f] and (not hasReachable or g.navPen[f] < discThresh) then
                local v = g.prev1[f]
                if v > prevVotes then
                    prevVotes = v
                    prevF = f
                end
            end
        end
        if calledSupF ~= nil then
            prevF = calledSupF
        end
        if prevF then
            g.flag = prevF
            g.role = 1
            counts[prevF] += g.size
        end
    end

    -- Pass 1 (Greedy): assign remaining unplaced attack groups in canonical order (hard-skip disconnected flags when any reachable flag exists).
    for ai = 1, atkCount do
        local g = groups[attackGroups[ai]]
        if not g.flag then
            local discThresh = CFG.DISCONNECTED_PENALTY * g.size * 0.5
            local hasReachable = false
            for oi = 1, nf do
                local f = ordIdx[oi]
                if not isHeld[f] and g.navPen[f] < discThresh then
                    hasReachable = true
                    break
                end
            end
            local bestF = nil
            local bestCost = DP_INF
            for oi = 1, nf do
                local f = ordIdx[oi]
                if not isHeld[f] and (not hasReachable or g.navPen[f] < discThresh) then
                    local c = evalAttackCost(g, f, counts[f])
                    if c < bestCost - DP_EPS then
                        bestCost = c
                        bestF = f
                    end
                end
            end
            if bestF then
                g.flag = bestF
                g.role = 1
                counts[bestF] += g.size
            end
        end
    end

    -- Exact best-response refinement: move a whole group if it improves cost without uncovering a reachable flag.
    local passes = math.max(0, math.floor(CFG.CQ_REFINE_PASSES))
    for _ = 1, passes do
        local improved = false
        for ai = 1, atkCount do
            local g = groups[attackGroups[ai]]
            local curF = g.flag
            if curF then
                local sz = g.size
                local curRem = counts[curF] - sz
                local discThresh = CFG.DISCONNECTED_PENALTY * sz * 0.5
                local curDisc = g.navPen[curF] >= discThresh
                local curCost = evalAttackCost(g, curF, curRem)
                local refineMargin = CFG.CQ_REFINE_MARGIN * sz
                local bestF = curF
                local bestCost = curCost
                for oi = 1, nf do
                    local f = ordIdx[oi]
                    if not isHeld[f] and f ~= curF then
                        local targetDisc = g.navPen[f] >= discThresh
                        if (curDisc or not targetDisc) and (curRem > 0 or counts[f] == 0) then
                            local c = evalAttackCost(g, f, counts[f])
                            if c < curCost - refineMargin and c < bestCost - DP_EPS then
                                bestCost = c
                                bestF = f
                            end
                        end
                    end
                end
                if bestF ~= curF then
                    counts[curF] = curRem
                    counts[bestF] += sz
                    g.flag = bestF
                    improved = true
                end
            end
        end
        if not improved then
            break
        end
    end
end

-- Order-independent whole-squad Multi-Flag Commander for Conquest / 3+ flag sectors (nf >= 3) and single-flag sectors.
-- Keeps infantry squads and vehicle crews intact across Defense (role 2), Offense (role 1), and Patrol (role 3),
-- prioritizes contested held-flag rescue, armored spearheads on frontline objectives, and nav reachability,
-- then runs exact best-response whole-squad coordinate refinement.
local function updateMultiFlagWholeSquad(team, units, objectives, counts, guards, hostile)
    local nf = #objectives
    local n = #units
    if n == 0 or nf == 0 then
        return
    end

    -- Canonical objective ordering (by key) so output is independent of Points.List() order.
    local ordIdx = scr.ordIdx
    clearArray(ordIdx)
    for f = 1, nf do
        ordIdx[f] = f
    end
    scr.sortObjectives = objectives
    table.sort(ordIdx, compareOrd)

    local keyToIdx = scr.keyToIdx
    local isHeld = scr.isHeld
    local isContested = scr.isContested
    local isRetake = scr.isRetake
    local isNeutral = scr.isNeutral
    local isFrontHeld = scr.isFrontHeld
    local isFrontHostile = scr.isFrontHostile
    local flagSup = scr.flagSup
    clearMap(keyToIdx)
    for f = 1, nf do
        local obj = objectives[f]
        keyToIdx[obj.key] = f
        local heldFlag = Points.Secured(obj, team)
        isHeld[f] = heldFlag
        isContested[f] = obj.contested == true
        isRetake[f] = (not heldFlag) and Points.RecentlyLost(obj, team) or false
        isNeutral[f] = (not heldFlag) and obj.team == 0 or false
        isFrontHeld[f] = false
        isFrontHostile[f] = false
        flagSup[f] = (not heldFlag) and flagSupportFor(team, obj.key) or nil
    end

    -- Compute frontline held flag (nearest to any hostile flag) in canonical ordIdx order.
    local singleFrontHeld = nil
    if hostile > 0 and hostile < nf then
        local bestPairD = math.huge
        for oi = 1, nf do
            local f = ordIdx[oi]
            if isHeld[f] then
                local minD = math.huge
                for oh = 1, nf do
                    local h = ordIdx[oh]
                    if not isHeld[h] then
                        local d = flat(objectives[f].position, objectives[h].position)
                        if d < minD then
                            minD = d
                        end
                    end
                end
                if minD < bestPairD - DP_EPS then
                    bestPairD = minD
                    singleFrontHeld = f
                end
            end
        end
        if singleFrontHeld then
            isFrontHeld[singleFrontHeld] = true
        end
        for oh = 1, nf do
            local h = ordIdx[oh]
            if not isHeld[h] then
                local minD = math.huge
                for oi = 1, nf do
                    local f = ordIdx[oi]
                    if isHeld[f] then
                        local d = flat(objectives[f].position, objectives[h].position)
                        if d < minD then
                            minD = d
                        end
                    end
                end
                if minD <= bestPairD * 1.35 + 25.0 then
                    isFrontHostile[h] = true
                end
            end
        end
    elseif hostile > 0 then
        for f = 1, nf do
            if not isHeld[f] then
                isFrontHostile[f] = true
            end
        end
    end

    local epoch = sectorEpochFor(team, objectives, ordIdx, nf)
    local heldCount = nf - hostile

    -- 1. Aggregate vehicle crews first, then lock active capturers inside hostile flags without splitting vehicle crews.
    local vehList, footList = collectCrewsAndFoot(units, true)
    clearMap(scr.lockSqFlag)
    scr.lockSqUsed = 0

    if hostile > 0 then
        for i = 1, #vehList do
            local vb = vehList[i]
            local capF = capturingFlagIdx(vb.leadUnit, objectives)
            if not capF then
                local bestPid = math.huge
                for m = 1, vb.size do
                    local mu = vb.members[m]
                    if mu ~= vb.leadUnit then
                        local cf = capturingFlagIdx(mu, objectives)
                        if cf then
                            local pid = safeId(mu.bot.player.id)
                            if pid < bestPid then
                                bestPid = pid
                                capF = cf
                            end
                        end
                    end
                end
            end
            if capF then
                local targetObj = objectives[capF]
                local targetPos = targetObj.position
                for m = 1, vb.size do
                    local mu = vb.members[m]
                    refreshProgress(mu, targetObj, flat(targetPos, mu.position))
                    assignUnit(mu, targetObj, 1)
                    counts[capF] += 1
                    noteSqLockMulti(mu, capF)
                    if Points.IsInside(targetObj, mu.bot.player) then
                        Stats.Add("directorCaptureKeeps")
                    end
                end
                vb.locked = true
            end
        end

        for i = 1, #footList do
            local u = footList[i]
            local capF = capturingFlagIdx(u, objectives)
            if capF then
                local targetObj = objectives[capF]
                refreshProgress(u, targetObj, flat(targetObj.position, u.position))
                assignUnit(u, targetObj, 1)
                counts[capF] += 1
                noteSqLockMulti(u, capF)
                Stats.Add("directorCaptureKeeps")
            end
        end
    end

    -- 2. Build indivisible vehicle crew groups and whole foot squad groups (solos kept individual).
    local groups = scr.groups
    clearArray(groups)
    local ng = 0

    for i = 1, #vehList do
        local vb = vehList[i]
        if not vb.locked then
            local sz = vb.size
            local repSq = 0
            for m = 1, sz do
                local sq = safeSquad(vb.members[m].bot.player.squadId)
                if sq > 0 and (repSq == 0 or sq < repSq) then
                    repSq = sq
                end
            end
            ng += 1
            local g = acquireGroup(ng)
            g.members = vb.members
            g.size = sz
            g.sq = repSq
            for m = 1, sz do
                local sq = safeSquad(vb.members[m].bot.player.squadId)
                if sq > 0 then
                    g.sqs[sq] = true
                    if sq ~= repSq then
                        g.hasMultiSq = true
                    end
                end
            end
            g.minId = vb.minId
            g.leadPos = vb.position
            g.armour = vb.armour == true
            g.role = nil
            g.flag = nil
            groups[ng] = g
        end
    end

    local footBySq = scr.footBySq
    local footSqOrder = scr.footSqOrder
    local sqPool = scr.sqPool
    clearMap(footBySq)
    clearArray(footSqOrder)
    local sqPoolIdx = 0
    for i = 1, #footList do
        local u = footList[i]
        if not u.used then
            local sq = safeSquad(u.bot.player.squadId)
            local pid = safeId(u.bot.player.id)
            if sq > 0 then
                local sg = footBySq[sq]
                if not sg then
                    sqPoolIdx += 1
                    sg = sqPool[sqPoolIdx]
                    if not sg then
                        sg = { members = {} }
                        sqPool[sqPoolIdx] = sg
                    else
                        clearArray(sg.members)
                    end
                    sg.sq = sq
                    sg.minId = pid
                    sg.leadPos = u.position
                    sg.size = 0
                    footBySq[sq] = sg
                    footSqOrder[sqPoolIdx] = sq
                end
                sg.size += 1
                sg.members[sg.size] = u
                if pid < sg.minId then
                    sg.minId = pid
                    sg.leadPos = u.position
                end
            else
                ng += 1
                local g = acquireGroup(ng)
                g.soloMembers[1] = u
                g.members = g.soloMembers
                g.size = 1
                g.sq = 0
                g.minId = pid
                g.leadPos = u.position
                g.armour = false
                g.role = nil
                g.flag = nil
                groups[ng] = g
            end
        end
    end
    for i = 1, sqPoolIdx do
        local sg = footBySq[footSqOrder[i]]
        ng += 1
        local g = acquireGroup(ng)
        g.members = sg.members
        g.size = sg.size
        g.sq = sg.sq
        g.minId = sg.minId
        g.leadPos = sg.leadPos
        g.armour = false
        g.role = nil
        g.flag = nil
        groups[ng] = g
    end

    sortEpoch = epoch
    table.sort(groups, compareGroups)
    if ng == 0 then
        return
    end

    -- Precompute per-group distances, valid prev-assignment counts, and nav penalties with per-team cursor rotation.
    local singleFlag = nf <= 1
    local startIdx = (reach.teamCursor[team] % ng) + 1
    local nextCursor = nil
    for step = 0, ng - 1 do
        local gi = ((startIdx - 1 + step) % ng) + 1
        local g = groups[gi]
        local sz = g.size
        local dists = g.dists
        local navPen = g.navPen
        local prev1 = g.prev1
        local prev2 = g.prev2
        local prev3 = g.prev3
        local prog = g.prog
        local stalledExpired = g.stalledExpired
        local members = g.members
        local leadPos = g.leadPos
        local leadId = g.minId
        local isArmour = g.armour
        local activeAtk = 0
        reach.missedCap = false
        for oi = 1, nf do
            local f = ordIdx[oi]
            local fObj = objectives[f]
            local fPos = fObj.position
            local fk = fObj.key
            local dSum = 0.0
            local c1 = 0
            local c2 = 0
            local c3 = 0
            local progCnt = 0
            local stalledExp = false
            for m = 1, sz do
                local u = members[m]
                local d = flat(fPos, u.position)
                dSum += d
                local o = u.bot.objective
                local fl = o.flag
                if fl then
                    if fl.key == fk and fl.localNoFloor == true then
                        stalledExp = true
                    else
                        local flFail = fl.failedLocal and fl.failedLocal[fk]
                        if flFail ~= nil and isFinite(flFail.untilAt) and flFail.untilAt > now then
                            stalledExp = true
                        end
                    end
                end
                if o.directorKey == fk then
                    local best, progressAt, clockBack = sanitizeProgress(o)
                    local freshFar = best == math.huge and d > CFG.FRESH_SPAWN_REUNITE_DIST
                    if not freshFar and d < best - CFG.PROGRESS_STEP then
                        o.directorBest = d
                        o.directorProgressAt = now
                        progressAt = now
                        clockBack = false
                    end
                    local r = o.directorRole
                    if not freshFar then
                        local stalled = isUnitPathStalled(u, fk)
                        local win = stalled and CFG.STALL_PROGRESS_WINDOW or CFG.PROGRESS_WINDOW
                        local inWindow = not (clockBack and stalled) and (now - progressAt < win)
                        if inWindow then
                            progCnt += 1
                            if r == 1 then
                                c1 += 1
                                if not isHeld[f] and not stalled then
                                    activeAtk += 1
                                end
                            elseif r == 2 then
                                c2 += 1
                            elseif r == 3 then
                                c3 += 1
                            end
                        else
                            if stalled then
                                stalledExp = true
                            elseif r == 2 then
                                c2 += 1
                            elseif r == 3 then
                                c3 += 1
                            end
                        end
                    end
                end
            end
            dists[f] = dSum
            local skipReach = singleFlag
            if not skipReach and hostile > 0 and isHeld[f] then
                if isArmour then
                    skipReach = true
                else
                    local avgDist = dSum / sz
                    if isContested[f] then
                        if avgDist > CFG.CQ_CONTESTED_FALLBACK_DIST + CFG.CQ_GUARD_RETAIN_HYST then
                            skipReach = true
                        end
                    else
                        local maxD = (hostile == 1 and singleFrontHeld == f) and CFG.CQ_SINGLE_HOSTILE_GUARD_DIST
                            or ((isFrontHeld[f] or scr.flagHot[f]) and CFG.CQ_MAX_GUARD_DIST or CFG.CQ_QUIET_GUARD_DIST)
                        if avgDist > maxD + CFG.CQ_GUARD_RETAIN_HYST then
                            skipReach = true
                        end
                    end
                end
            end
            navPen[f] = groupNavPenalty(members, sz, leadPos, fObj, skipReach, leadId)
            prev1[f] = c1
            prev2[f] = c2
            prev3[f] = c3
            prog[f] = progCnt
            stalledExpired[f] = stalledExp
        end
        g.activeAtk = activeAtk
        if nextCursor == nil and reach.missedCap then
            nextCursor = step == 0 and (gi % ng) or (gi - 1)
        end
    end
    reach.teamCursor[team] = nextCursor ~= nil and nextCursor or (startIdx % ng)

    -- 3. All flags held (hostile == 0): whole-squad balanced patrol (role 3, zero churn, skips disconnected flags).
    if hostile == 0 then
        local targetPerFlag = math.max(1.0, n / nf)
        for gi = 1, ng do
            local g = groups[gi]
            local sz = g.size
            local discThresh = CFG.DISCONNECTED_PENALTY * sz * 0.5
            local hasReachable = false
            for oi = 1, nf do
                if g.navPen[ordIdx[oi]] < discThresh then
                    hasReachable = true
                    break
                end
            end
            local bestF = ordIdx[1]
            local bestScore = DP_INF
            for oi = 1, nf do
                local f = ordIdx[oi]
                if not hasReachable or g.navPen[f] < discThresh then
                    local excess = math.max(0.0, (counts[f] + sz) - targetPerFlag)
                    local keepBonus = g.prev3[f] * CFG.CQ_W_SWITCH
                    local score = g.dists[f] + g.navPen[f] + CFG.CQ_OVERLOAD * excess * excess - keepBonus
                    if score < bestScore - DP_EPS then
                        bestF = f
                        bestScore = score
                    end
                end
            end
            counts[bestF] += sz
            assignGroup(g.members, sz, objectives[bestF], 3)
        end
        return
    end

    -- 4. Defense / Garrison phase (role 2) and 5. Offense phase (role 1).
    assignMultiFlagDefense(objectives, counts, guards, nf, n, hostile, heldCount, singleFrontHeld, ng)
    assignMultiFlagOffense(counts, nf, ng)

    -- 6. Commit final whole-group assignments.
    for gi = 1, ng do
        local g = groups[gi]
        if g.flag and g.role then
            assignGroup(g.members, g.size, objectives[g.flag], g.role)
        end
    end
end

local function updateTeam(team, units, objectives, logNow)
    local nf = #objectives
    local counts = scr.counts
    local guards = scr.guards
    local hostile = 0
    for f = 1, nf do
        counts[f] = 0
        guards[f] = 0
        if not Points.Secured(objectives[f], team) then
            hostile += 1
        end
    end
    reach.teamChecks = 0
    updateFlagDefenseState(team, objectives, units)

    -- 2-flag sectors: exact whole-squad 1D DP across 0-held (attack), 1-held (guard/assault), and 2-held (patrol).
    if nf == 2 then
        if hostile == 2 then
            updateTwoFlagSameRole(team, units, objectives, counts, 1)
        elseif hostile == 1 then
            local heldIdx = Points.Secured(objectives[1], team) and 1 or 2
            updateTwoFlagGuardAssault(team, units, objectives, heldIdx, 3 - heldIdx, counts, guards)
        else
            updateTwoFlagSameRole(team, units, objectives, counts, 3)
        end
        finishTeam(team, units, objectives, counts, guards, hostile, logNow)
        return
    end

    -- Multi-flag sectors (Conquest / 3+ flags) and single-flag sectors: order-independent whole-squad Commander.
    updateMultiFlagWholeSquad(team, units, objectives, counts, guards, hostile)
    finishTeam(team, units, objectives, counts, guards, hostile, logNow)
end

-- Once per simulation tick; runs every PERIOD. bots: the bot list; alive: this tick's soldier snapshot (positions).
function Director.Update(bots, deltaTime, alive, reinf, anchorFn)
    if not isFinite(deltaTime) or deltaTime < 0 then
        deltaTime = 0.0
    end
    timer -= deltaTime
    logTimer -= deltaTime
    if timer > 0 then
        return
    end
    local nextPeriod = firstUpdate and FIRST_PERIOD or PERIOD
    firstUpdate = false
    timer += nextPeriod
    if timer <= 0 then
        timer = nextPeriod
    end
    now = isFinite(Clock.now) and Clock.now or 0.0
    activeReinf = reinf
    activeAnchorFn = anchorFn
    local objectives = scr.objectives
    clearArray(objectives)
    local objCount = 0
    local allPoints = Points.List()
    for i = 1, #allPoints do
        local p = allPoints[i]
        if isValidFlag(p) and Points.IsCapturable(p) and not Points.IsBase(p) then
            objCount += 1
            objectives[objCount] = p
        end
    end
    if objCount == 0 then
        for i = 1, #allPoints do
            local p = allPoints[i]
            if isValidFlag(p) and Points.IsStaging(p) then
                objCount += 1
                objectives[objCount] = p
            end
        end
    end
    if objCount == 0 then
        clearAll(bots)
        activeReinf = nil
        activeAnchorFn = nil
        return
    end
    local logNow = logTimer <= 0
    if logNow then
        logTimer = LOG_PERIOD
    end
    refreshHasLinks()
    reach.tickChecks = 0

    local units = scr.units
    local unitPool = scr.unitPool
    local deadIds = scr.deadIds
    for team = 1, 2 do
        clearArray(units)
        local uCount = 0
        local deadCount = 0
        for i = 1, #bots do
            local bot = bots[i]
            local o = bot.objective
            if o and bot.player and bot.player.teamId == team then
                -- Skip bots escorting a human squad leader or locked to a valid human squad order so they do not
                -- starve team flag budgets or oscillate with SquadLead at 1 Hz.
                if o.escort == nil and not SquadLead.HasActiveOrder(bot, activeReinf) then
                    local entry = Perception.Find(alive, bot.player.id)
                    -- Include vehicle crews so tank drivers receive a director flag.
                    local position = entry and entry.position or Vehicles.CrewPosition(bot)
                    if isValidPos(position) then
                        uCount += 1
                        local u = unitPool[uCount]
                        if not u then
                            u = {}
                            unitPool[uCount] = u
                        end
                        u.bot = bot
                        u.position = position
                        u.used = false
                        u._insideLocked = false
                        u._distLocked = 0.0
                        u._prevSide = nil
                        u._freshFar = false
                        u._stalledTimedOut = false
                        u._timedOut = false
                        u._dHeld = 0.0
                        u._dHost = 0.0
                        u._prevGuard = false
                        u._prevAssault = false
                        units[uCount] = u
                    else
                        o.directorKey = nil
                        local pid = bot.player.id
                        if isFinite(pid) and pid > 0 then
                            deadCount += 1
                            deadIds[deadCount] = pid
                        end
                    end
                end
            end
        end
        if deadCount > 0 then
            if deadCount > 1 then
                table.sort(deadIds)
            end
            for i = 1, deadCount do
                clearLastReach(deadIds[i])
            end
            clearArray(deadIds)
        end
        if uCount > 0 then
            updateTeam(team, units, objectives, logNow)
            for i = 1, uCount do
                local u = units[i]
                u.bot = nil
                u.position = nil
            end
        end
    end
    scr.sortObjectives = nil
    activeReinf = nil
    activeAnchorFn = nil
end

return Director
