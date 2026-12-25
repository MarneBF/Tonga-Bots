-- Fortifications round held flags (flag modes): every REFRESH s each unbuilt supply / repair station, then other
-- fortifications, gets the team's nearest free bot, up to TEAM_JOBS at once. The building itself is Build.Step.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Navigator = require('../Movement/Navigator')
local Steering = require('../Movement/Steering')
local LocalNav = require('../Movement/LocalNav')
local Points = require('Points')
local Build = require('Build')
local Perception = require('../Combat/Perception')

local Fortify = {}

local PROBE_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter)

local REFRESH = 1.0
local FIRST_REFRESH = 0.65    -- phase-offsets Fortify after tick 1 away from Points (0.5/1.0), Director (0.85), and Revive (0.25)
local SCAN_EVERY = 15.0       -- seconds between periodic reconstruction entity rescans
local SCAN_CHUNK_SIZE = 64    -- max reconstruction entities classified per tick during a scan
local SCAN_ASSIGN_DEFER = 0.08 -- seconds to defer one-shot assign() after draining a large iterator (stays off 0.25/0.50/0.75/0.85)
local WIRE_MARK_PERIOD = 5.0  -- seconds between NavMesh obstacle refresh sweeps for constructed wire pieces
local WIRE_MARK_TTL = 12.0    -- seconds each NavMesh wire obstacle mark remains active
local WIRE_MARK_RADIUS = 1.8  -- meters radius passed to NavMesh:MarkObstacle for constructed wire
local MAX_WIRE_MARKS_PER_TICK = 4 -- max NavMesh:MarkObstacle calls per tick during a wire refresh sweep
local MAX_WIRE_CHECKS_PER_TICK = 64 -- max wire pieces inspected per tick during a wire refresh sweep
local STATION_RANGE = 60.0    -- a station belongs to the nearest non-HQ flag within this
local TEAM_JOBS = 3           -- stations built at once per team
-- Other fortifications (foxholes, bridges, gun nests ...) within FORT_RANGE of a held flag. Not window boards or ladders
-- (up a wall, out of the tool's reach), nor tower-sized pieces, nor walls: the navmesh doesn't know a built sandbag wall
-- or tank blocker, and bots walled their own flags in (Rotterdam A and E, issue #32).
local FORT_RANGE = 30.0
local TEAM_FORT_JOBS = 4
local FLAG_FORT_JOBS = 1
local FORT_MAX_HEALTH = 300.0
-- Support-built specialized stationary emplacements (Bofors / Flak / 6-Pounder / MG nests, ReconstructionType 1).
local EMPLACEMENT_RANGE = 60.0
local EMPLACEMENT_CATEGORIES = { StatsUnlockLargeStationary = true, StatsUnlockSmallStationary = true }
local EMPLACEMENT_PRIORITY = 10
local TEAM_EMPLACEMENT_JOBS = 2
local FLAG_EMPLACEMENT_JOBS = 1
local FORT_SKIP = { StatsUnlockWindow = true, StatsUnlockLadder = true, StatsUnlockBarbedWire = true, StatsUnlockWire = true,
    StatsUnlockSmallBarricade = true, StatsUnlockLargeBarricade = true, StatsUnlockTankblocker = true }
local SUPPORT_BONUS = 30.0    -- metres a support counts nearer when builders are picked (BFV's builder class)
local ASSIGN_RANGE = 150.0    -- a builder comes from no further than this
local STAND_DISTANCE = 1.4    -- from the station's base (the build tool reaches 3 m)
local STAND_RETRY = 8.0       -- no gain from one side this long: the next side
local SIDE_TURN_RAD = 2.1     -- rad bearing step when shifting to another side of a blocked piece
local SIDE_REPROBE_INTERVAL = 0.5 -- s between eye-line checks and blocked stand-spot reprobes
local SIDE_PROBE_BEARINGS = 12 -- bearings swept per stand-spot search
local SIDE_BASE_MOVE_DIST = 0.5 -- m piece base move that resets an in-progress side stand-spot sweep
local SIDE_FEET_MOVE_DIST = 3.0 -- m horizontal bot move that resets an in-progress side stand-spot sweep
local MAX_SIDE_DEFERS = 3     -- consecutive 0-probe deferrals before advancing a blocked side shift
local STALL_TIME = 20.0       -- a station a builder is on that gains nothing this long is skipped
local SKIP_TIME = 60.0
local UNREACHED_SKIP_FAILS = 2 -- consecutive non-progress failures across bots before team-wide SKIP_TIME backoff
local BUILD_IGNORE_RANGE = 40.0 -- an enemy in view nearer than this: the builder stops to fight
local GLANCE_EVERY = 6.0
local GLANCE_TIME = 1.0
local JOB_TIMEOUT = 45.0      -- a builder not building at its station this long after the job: released
local UNREACHED_JOB_TIMEOUT = 18.0 -- s before releasing a fortify job the builder still has not reached ...
local UNREACHED_PER_METRE = 0.3 -- ... plus this per metre of walk or path length (handles winding tunnels)
local UNREACHED_MAX_TIMEOUT = 75.0 -- s upper cap when scaling unreached timeout by path length
local RELEASE_TIME = 60.0     -- ... and not given that station or spot again for this long
local FORTIFY_FLOOR_DY = 2.5 -- m vertical offset treated as a different floor when assigning builders
local FORTIFY_FLOOR_PENALTY = 35.0 -- m extra assignment cost for cross-floor fortification pieces
local FORTIFY_MAX_DY = 5.0 -- m maximum vertical offset to assign a non-station fortification piece
local FORTIFY_FLOOR_RANGE = 25.0 -- m: the floor rules only apply this close (further away a height gap is a slope)
local NAV_FAIL_ABORT = 2 -- nav failures since the job started before abandoning an unreached fortify job
local MAX_BLOCKED_SIDES = 3 -- max stand-spot side shifts when blocked or out of reach before releasing the bot
local BUILD_MAX_HEIGHT = 2.0 -- m vertical tolerance matching Build.InReach before building
local BUILD_STAND_MAX_RANGE = 2.6 -- m max flat base distance when arrived at a same-floor stand spot or fallback
local STATION_DEMOTE_TTL = 120.0 -- s to deprioritize a station behind siblings after a non-progress timeout
local ASSIGN_STAND_FAIL_TTL = 6.0 -- s to cache an unreachable or blocked stand-spot check per bot and station
local ASSIGN_STAND_MOVE_DIST = 4.0 -- m movement that invalidates a bot's cached stand-spot failure
local TEAM_ASSIGN_PROBE_BUDGET = 12 -- max stand-spot probes per team per assign refresh
local TEAM_ASSIGN_REACH_BUDGET = 24 -- max NavMesh:IsReachable checks per team per assign refresh
local MAX_STATION_EYE_CHECKS = 4 -- max EyeLineClear raycasts per station in Step 0 of assign()
local TEAM_ASSIGN_EYE_BUDGET = 8 -- max EyeLineClear raycasts per team per assign refresh

local stations = {}   -- { entity, key (flag), category, restriction, distance }
local wirePieces = {} -- { entity } for proactive NavMesh obstacle marking while constructed
local jobs = {}       -- player id -> { station, at, stand, gainAt, lastHealth, sides, glanceAt }
local progress = {}   -- station uniqueId -> { health, at, builtOn, builderId, skipUntil }
local released = {}   -- player id -> { station uniqueId -> until } (JOB_TIMEOUT)
local releasedSpots = {} -- player id -> { "flagKey:category" -> until } (bars unreachable multi-piece spots)
local stationDemote = {} -- station uniqueId -> last non-progress timeout timestamp for sibling rotation
local standBotFail = {} -- playerId -> { stationId -> { x, y, z, untilAt } } (per-bot stand probe failure cache)
local assignStationCursor = {} -- team -> next starting station index for fair rotation on budget exhaustion
local assignEyeSweep = {} -- stationId -> { round, seen = { [botId] = round } } for Step 0 eye-line checks
local assignReachSweep = {} -- stationId -> { round, seen = { [botId] = round } } for direct IsReachable checks
local assignProbeSweep = {} -- stationId -> { round, seen = { [botId] = round } } for stand-spot fallback probes
local assignTeamTurn = 0 -- alternates which team runs first each refresh for fair probe access
local eligibleScratch = {} -- reused sorted candidate array per station in assign()
local eligiblePool = {} -- reused candidate record tables backing eligibleScratch
local refreshTimer, scanTimer = 0.0, 0.0
local firstRefresh = true
local surveyed = false
local scanState = nil -- active incremental scan across ticks (nil when idle)
local scanMeta = { lastFlagSig = "", lastSectorFalls = 0, assignDelay = nil }
local wireState = { cursor = 1, timer = 0.0, sweeping = false, hasSwept = false }

function Fortify.Reset()
    table.clear(stations)
    table.clear(wirePieces)
    jobs, progress, released, releasedSpots = {}, {}, {}, {}
    stationDemote = {}
    standBotFail, assignStationCursor, assignEyeSweep, assignReachSweep, assignProbeSweep = {}, {}, {}, {}, {}
    assignTeamTurn = 0
    table.clear(eligibleScratch)
    eligiblePool = {}
    refreshTimer, scanTimer = 0.0, 0.0
    firstRefresh = true
    surveyed = false
    scanState = nil
    scanMeta.lastFlagSig = ""
    scanMeta.lastSectorFalls = 0
    scanMeta.assignDelay = nil
    wireState.cursor = 1
    wireState.timer = 0.0
    wireState.sweeping = false
    wireState.hasSwept = false
    Build.Reset()
end

local function isPieceValid(piece)
    return piece ~= nil and piece.isValid ~= false
end

local function piecePos(piece)
    if not isPieceValid(piece) then
        return nil
    end
    local transform = piece.transform
    return transform and transform.trans or nil
end

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

local function spotKey(station)
    if not station or not station.key or not station.category then
        return nil
    end
    return tostring(station.key) .. ":" .. tostring(station.category)
end

local function barJob(playerId, station)
    local untilAt = Clock.now + RELEASE_TIME
    local id = station and isPieceValid(station.entity) and station.entity.uniqueId or nil
    if id ~= nil then
        released[playerId] = released[playerId] or {}
        released[playerId][id] = untilAt
    end
    local sk = spotKey(station)
    if sk then
        releasedSpots[playerId] = releasedSpots[playerId] or {}
        releasedSpots[playerId][sk] = untilAt
    end
end

local function isBarred(playerId, id, sk)
    local byId = released[playerId]
    if byId and byId[id] and Clock.now < byId[id] then
        return true
    end
    local bySpot = sk and releasedSpots[playerId]
    return bySpot ~= nil and bySpot[sk] ~= nil and Clock.now < bySpot[sk]
end

local function navPathLength(nav, feet)
    local path = nav and nav.path
    if not path or #path == 0 then
        return 0.0
    end
    local start = nav.index or 1
    if start > #path then
        return 0.0
    end
    local total = flat(feet, path[start])
    for i = start + 1, #path do
        total += flat(path[i - 1], path[i])
    end
    return total
end

local function flagPoints()
    local list = {}
    for _, p in ipairs(Points.List()) do
        if not Points.IsBase(p) and p.position and (p.position.x ^ 2 + p.position.z ^ 2) > 1 then
            table.insert(list, p)
        end
    end
    return list
end

local function flagSignature(points)
    local count = #points
    if count == 0 then
        return ""
    end
    local parts = {}
    for i = 1, count do
        parts[i] = tostring(points[i].key)
    end
    return table.concat(parts, ",")
end

local function currentSectorFalls()
    return Points.SectorFalls and Points.SectorFalls() or 0
end

local function byStationPriority(a, b)
    local pa = Build.SUPPLY_PRIORITY[a.category] or (a.emplacement and EMPLACEMENT_PRIORITY or 99)
    local pb = Build.SUPPLY_PRIORITY[b.category] or (b.emplacement and EMPLACEMENT_PRIORITY or 99)
    if pa ~= pb then
        return pa < pb
    end
    return a.distance < b.distance
end

local function stationDemoteTime(s)
    local e = s.entity
    local id = isPieceValid(e) and e.uniqueId or nil
    return id ~= nil and stationDemote[id] or 0
end

local function byStationAssignOrder(a, b)
    local pa = Build.SUPPLY_PRIORITY[a.category] or (a.emplacement and EMPLACEMENT_PRIORITY or 99)
    local pb = Build.SUPPLY_PRIORITY[b.category] or (b.emplacement and EMPLACEMENT_PRIORITY or 99)
    if pa ~= pb then
        return pa < pb
    end
    local da = stationDemoteTime(a)
    local db = stationDemoteTime(b)
    if da ~= db then
        return da < db
    end
    return a.distance < b.distance
end

local function processScanEntity(piece, st)
    local pos = piecePos(piece)
    if not pos then
        return
    end
    local maxHealth = piece.maxHealth or 0
    local data = piece.data
    if not (maxHealth > 0 and data and data:Is("ReconstructionEntityData")) then
        return
    end
    local d = ReconstructionEntityData(data)
    local category = Build.Category(d)
    local isStation = Build.SUPPLY_PRIORITY[category] ~= nil
    local isWire = not isStation and Build.IsWire(category, d)
    if isWire then
        table.insert(st.wires, { entity = piece })
        Stats.Add("navWireBuildsSkipped")
    end
    local isEmplacement = not isStation and not isWire and not FORT_SKIP[category]
        and piece.reconstructionType == 1 and EMPLACEMENT_CATEGORIES[category] == true
    local isFort = not isStation and not isWire and not isEmplacement and not FORT_SKIP[category]
        and maxHealth < FORT_MAX_HEALTH
    local points = st.points
    if isStation or isEmplacement or isFort then
        local maxRange = (isStation and STATION_RANGE) or (isEmplacement and EMPLACEMENT_RANGE) or FORT_RANGE
        local nearest, nearestDistSq = nil, maxRange * maxRange
        for i = 1, #points do
            local p = points[i]
            local dx, dz = pos.x - p.position.x, pos.z - p.position.z
            local distSq = dx * dx + dz * dz
            if distSq <= nearestDistSq then
                nearest, nearestDistSq = p, distSq
            end
        end
        if nearest then
            table.insert(st.list, {
                entity = piece,
                key = nearest.key,
                category = category ~= "" and category or "fortification",
                restriction = d.TeamRestriction or 0,
                distance = math.sqrt(nearestDistSq),
                fort = isFort,
                emplacement = isEmplacement,
            })
        elseif isEmplacement and not surveyed then
            local bestDSq = math.huge
            for i = 1, #points do
                local p = points[i]
                local dx, dz = pos.x - p.position.x, pos.z - p.position.z
                local distSq = dx * dx + dz * dz
                if distSq < bestDSq then
                    bestDSq = distSq
                end
            end
            table.insert(st.skippedSpec, string.format("%s(%.0fhp,%.0fm)", category, maxHealth, math.sqrt(bestDSq)))
        end
    elseif piece.reconstructionType == 1 and not surveyed then
        local bestDSq = math.huge
        for i = 1, #points do
            local p = points[i]
            local dx, dz = pos.x - p.position.x, pos.z - p.position.z
            local distSq = dx * dx + dz * dz
            if distSq < bestDSq then
                bestDSq = distSq
            end
        end
        table.insert(st.skippedSpec, string.format("%s(%.0fhp,%.0fm)", category, maxHealth, math.sqrt(bestDSq)))
    end
end

local function finishScan(st)
    local points = st.points
    table.clear(stations)
    for i = 1, #st.list do
        local s = st.list[i]
        if isPieceValid(s.entity) then
            stations[#stations + 1] = s
        end
    end
    table.sort(stations, byStationPriority)
    local prevWireCount = #wirePieces
    table.clear(wirePieces)
    for i = 1, #st.wires do
        local w = st.wires[i]
        if isPieceValid(w.entity) then
            wirePieces[#wirePieces + 1] = w
        end
    end
    -- Once a level: what each flag has round it (a flag with none can't get one - the level places them).
    if not surveyed then
        surveyed = true
        for _, p in ipairs(points) do
            local parts = {}
            local forts, fortsBuilt, kinds = 0, 0, {}
            for _, s in ipairs(stations) do
                local e = s.entity
                if isPieceValid(e) then
                    if s.key == p.key and (s.fort or s.emplacement) then
                        forts += 1
                        fortsBuilt += e.isConstructed and 1 or 0
                        kinds[s.category] = (kinds[s.category] or 0) + 1
                    elseif s.key == p.key then
                        table.insert(parts, string.format("%s %d at %.0f m: %.0f/%.0f%s%s%s", s.category, e.uniqueId or -1, s.distance,
                            e.currentHealth or -1, e.maxHealth or -1, e.isBuildLocked and " locked" or "", e.isEnabled and "" or " off",
                            s.restriction ~= 0 and (" team " .. s.restriction .. " only") or ""))
                    end
                end
            end
            local kindParts = {}
            for kind, n in pairs(kinds) do
                table.insert(kindParts, kind .. " " .. n)
            end
            Log.Info(string.format("fortify: flag %s - %d supply / repair station(s) within %.0f m%s; %d other fortification(s) within %.0f/%.0f m, %d built {%s}",
                p.name, #parts, STATION_RANGE, #parts > 0 and (": " .. table.concat(parts, "; ")) or "", forts, FORT_RANGE, EMPLACEMENT_RANGE, fortsBuilt,
                table.concat(kindParts, ", ")))
        end
        if #st.skippedSpec > 0 then
            Log.Info("fortify: skipped specialized piece(s): " .. table.concat(st.skippedSpec, ", "))
        end
    end
    local wireCount = #wirePieces
    if wireCount == 0 then
        wireState.cursor = 1
        wireState.timer = 0.0
        wireState.sweeping = false
        wireState.hasSwept = false
    elseif not wireState.hasSwept or wireCount ~= prevWireCount or wireState.sweeping then
        wireState.cursor = 1
        wireState.timer = WIRE_MARK_PERIOD
        wireState.sweeping = true
        wireState.hasSwept = true
    else
        wireState.cursor = 1
    end
    scanMeta.lastFlagSig = st.flagSig
    scanMeta.lastSectorFalls = st.sectorFalls
    scanState = nil
    Stats.Add("fortifyScans")
end

-- Classifies at most SCAN_CHUNK_SIZE queued reconstruction entities this tick; returns true when finished.
local function stepScan()
    local st = scanState
    if not st then
        return true
    end
    local stopIdx = math.min(st.total, st.index + SCAN_CHUNK_SIZE - 1)
    for i = st.index, stopIdx do
        local piece = st.raw[i]
        st.raw[i] = nil
        if isPieceValid(piece) then
            processScanEntity(piece, st)
        end
    end
    st.index = stopIdx + 1
    if st.index > st.total then
        finishScan(st)
        return true
    end
    return false
end

-- Drains the reconstruction iterator into a raw handle list. Small maps (<= SCAN_CHUNK_SIZE) finish on this tick;
-- large maps defer classification to SCAN_CHUNK_SIZE per tick so GetIterator never stacks with classification/assign.
-- Returns true when a large scan was queued and deferred to subsequent ticks.
local function beginScan(points, flagSig, sectorFalls)
    scanTimer = SCAN_EVERY
    if #points == 0 then
        table.clear(stations)
        table.clear(wirePieces)
        wireState.cursor = 1
        wireState.timer = 0.0
        wireState.sweeping = false
        wireState.hasSwept = false
        scanMeta.lastFlagSig = flagSig
        scanMeta.lastSectorFalls = sectorFalls
        Stats.Add("fortifyScans")
        return false
    end
    local raw = {}
    local iterator = EntityManager:GetIterator("ServerReconstructionEntity")
    local entity = iterator:Next()
    while entity do
        local piece = ReconstructionEntity(entity)
        if isPieceValid(piece) then
            table.insert(raw, piece)
        end
        entity = iterator:Next()
    end
    local deferred = #raw > SCAN_CHUNK_SIZE
    scanState = {
        raw = raw,
        index = 1,
        total = #raw,
        points = points,
        list = {},
        wires = {},
        skippedSpec = {},
        flagSig = flagSig,
        sectorFalls = sectorFalls,
    }
    if not deferred then
        stepScan()
        return false
    end
    return true
end

local function confirmedUnreachable(from, to)
    if not NavMesh or NavMesh.IsReachable == nil then
        return false
    end
    local ok, onMesh = NavMesh:IsReachable(from, to)
    return onMesh == true and not ok
end

local function recordBotStandFail(botId, stationId, from, now)
    local byStation = standBotFail[botId]
    if not byStation then
        byStation = {}
        standBotFail[botId] = byStation
    end
    local rec = byStation[stationId]
    if rec then
        rec.x, rec.y, rec.z, rec.untilAt = from.x, from.y, from.z, now + ASSIGN_STAND_FAIL_TTL
    else
        byStation[stationId] = { x = from.x, y = from.y, z = from.z, untilAt = now + ASSIGN_STAND_FAIL_TTL }
    end
end

local function hasActiveStandFail(botId, stationId, from, now)
    local byStation = standBotFail[botId]
    local fail = byStation and byStation[stationId] or nil
    if not fail then
        return false
    end
    if now >= fail.untilAt then
        byStation[stationId] = nil
        return false
    end
    local dx, dz = from.x - fail.x, from.z - fail.z
    return dx * dx + dz * dz < ASSIGN_STAND_MOVE_DIST * ASSIGN_STAND_MOVE_DIST
        and math.abs(from.y - fail.y) < ASSIGN_STAND_MOVE_DIST
end

local function clearSideProbeState(job)
    job.sideProbeIndex = nil
    job.sideProbeAnchor = nil
    job.sideProbePiece = nil
    job.sideProbeBaseX = nil
    job.sideProbeBaseY = nil
    job.sideProbeBaseZ = nil
    job.sideProbeFeetX = nil
    job.sideProbeFeetZ = nil
    job.sideProbeTurn = nil
    job.sideDefers = nil
end

local function probeSideStandSpot(job, base, feet, turn)
    local piece = job.station and job.station.entity
    if not isPieceValid(piece) or not base then
        clearSideProbeState(job)
        return nil, true
    end
    local pieceKey = piece.uniqueId or piece
    local sameSweep = job.sideProbeAnchor ~= nil
        and job.sideProbePiece == pieceKey
        and job.sideProbeTurn == turn
        and (base.x - job.sideProbeBaseX) ^ 2 + (base.z - job.sideProbeBaseZ) ^ 2 < SIDE_BASE_MOVE_DIST * SIDE_BASE_MOVE_DIST
        and math.abs(base.y - job.sideProbeBaseY) < SIDE_BASE_MOVE_DIST
        and (feet.x - job.sideProbeFeetX) ^ 2 + (feet.z - job.sideProbeFeetZ) ^ 2 < SIDE_FEET_MOVE_DIST * SIDE_FEET_MOVE_DIST
    if not sameSweep then
        clearSideProbeState(job)
        job.sideProbeIndex = 0
        job.sideProbeAnchor = math.atan2(feet.z - base.z, feet.x - base.x) + (turn or 0)
        job.sideProbePiece = pieceKey
        job.sideProbeBaseX, job.sideProbeBaseY, job.sideProbeBaseZ = base.x, base.y, base.z
        job.sideProbeFeetX, job.sideProbeFeetZ = feet.x, feet.z
        job.sideProbeTurn = turn
    end
    if Build.ProbeStandSpotBudgeted then
        local startIndex = job.sideProbeIndex or 0
        local needed = math.max(1, SIDE_PROBE_BEARINGS - startIndex)
        local spot, probes, exhausted = Build.ProbeStandSpotBudgeted(
            base, feet, STAND_DISTANCE, turn, true, needed, startIndex, job.sideProbeAnchor)
        if spot then
            clearSideProbeState(job)
            return spot, true
        end
        if probes > 0 then
            local nextIndex = startIndex + probes
            job.sideDefers = nil
            if exhausted or nextIndex >= SIDE_PROBE_BEARINGS then
                clearSideProbeState(job)
                return nil, true
            end
            job.sideProbeIndex = nextIndex
            return nil, false
        end
        local defers = (job.sideDefers or 0) + 1
        if defers >= MAX_SIDE_DEFERS then
            clearSideProbeState(job)
            return nil, true
        end
        job.sideDefers = defers
        return nil, false
    end
    local spot = Build.StandSpot and Build.StandSpot(
        base, feet, STAND_DISTANCE, turn, true, job.sideProbeIndex, job.sideProbeAnchor) or nil
    clearSideProbeState(job)
    return spot, true
end

-- Probes budgeted stand spots for a candidate whose direct base reach check failed.
-- Returns (status, stand, probesUsed) where status is "ok", "unreachable", or "deferred".
local function probeCandidateStandSpot(botId, id, from, at, teamProbesLeft, now)
    if teamProbesLeft <= 0 then
        return "deferred", nil, 0
    end
    local byStation = standBotFail[botId]
    if Build.ProbeStandSpotBudgeted then
        local stand, probes, exhausted = Build.ProbeStandSpotBudgeted(at, from, STAND_DISTANCE, nil, true, teamProbesLeft)
        if stand then
            if byStation then
                byStation[id] = nil
            end
            return "ok", stand, probes
        elseif exhausted then
            recordBotStandFail(botId, id, from, now)
            return "unreachable", nil, probes
        end
        return "deferred", nil, probes
    end
    local stand = Build.StandSpot and Build.StandSpot(at, from, STAND_DISTANCE, nil, true) or nil
    if stand then
        if byStation then
            byStation[id] = nil
        end
        return "ok", stand, 0
    end
    recordBotStandFail(botId, id, from, now)
    return "unreachable", nil, 0
end

local function valid(list)
    for _, s in ipairs(list) do
        if not isPieceValid(s.entity) then
            return false
        end
    end
    return true
end

local function noteProgress(piece)
    if not isPieceValid(piece) then
        return
    end
    local id = piece.uniqueId
    if id == nil then
        return
    end
    local health = piece.currentHealth or 0
    local p = progress[id]
    if not p or health > p.health + 0.01 then
        if p and health > p.health + 0.01 then
            stationDemote[id] = nil
        end
        progress[id] = {
            health = health,
            at = Clock.now,
            builtOn = p and p.builtOn,
            builderId = p and p.builderId,
            skipUntil = p and p.skipUntil or 0,
            unreachedFails = 0,
        }
    elseif health < p.health - 0.01 then
        p.health = health
    end
end

local function noteUnreachedFail(pieceId, now, entity, builderId)
    if pieceId == nil then
        return false
    end
    local p = progress[pieceId]
    if not p then
        p = {
            health = entity and entity.currentHealth or 0,
            at = now,
            skipUntil = 0,
            unreachedFails = 0,
        }
        progress[pieceId] = p
    end
    if builderId ~= nil and p.builderId == builderId then
        p.builtOn = nil
        p.builderId = nil
    end
    p.unreachedFails = (p.unreachedFails or 0) + 1
    if p.unreachedFails >= UNREACHED_SKIP_FAILS then
        p.skipUntil = now + SKIP_TIME
        p.unreachedFails = 0
        Stats.Add("fortifySkipped")
        return true
    end
    return false
end

-- Not skipped, and - once a builder was on it - it gained something in STALL_TIME (else skipped for SKIP_TIME).
local function buildableNow(s)
    local piece = s.entity
    if not isPieceValid(piece) then
        return false
    end
    local id = piece.uniqueId
    if id == nil then
        return false
    end
    local p = progress[id]
    if p and Clock.now < p.skipUntil then
        return false
    end
    if p and p.builtOn and Clock.now - math.max(p.at, p.builtOn) > STALL_TIME then
        p.skipUntil, p.builtOn, p.builderId, p.unreachedFails = Clock.now + SKIP_TIME, nil, nil, 0
        Stats.Add("fortifySkipped")
        Log.Limited("fortify skip", string.format("fortify: %s %d by flag %s gained nothing in %.0f s at %.0f/%.0f - left for %.0f s",
            s.category, id, tostring(Points.Get(s.key) and Points.Get(s.key).name), STALL_TIME, piece.currentHealth or 0,
            piece.maxHealth or 0, SKIP_TIME))
        return false
    end
    return true
end

-- The team's stations to build now: by an active (capturable or staging) flag it holds in the combat area, enabled,
-- unfinished, open to it, not part-built by the other team, and one the game's build tool takes.
-- Concurrency quotas (per-team and per-flag) are enforced in assign() only when a worker actually holds a job, so an
-- unreachable or rejected piece never consumes its flag's slot before sibling pieces are tried.
local function stationsFor(team)
    local list = {}
    local flagEligible = {}
    for _, s in ipairs(stations) do
        local piece = s.entity
        local flagOk = flagEligible[s.key]
        if flagOk == nil then
            local p = Points.Get(s.key)
            flagOk = p ~= nil and Points.Secured(p, team) and not p.contested
                and (Points.IsCapturable(p) or Points.IsStaging(p))
                and p.position ~= nil and not Game:IsOutsideCombatArea(p.position, team)
            flagEligible[s.key] = flagOk
        end
        if flagOk
            and (s.restriction == 0 or s.restriction == team) and piecePos(piece) ~= nil and piece.uniqueId ~= nil and piece.isEnabled
            and not piece.isConstructed and ((piece.reconstructionType or 0) == 0 or ((s.fort or s.emplacement) and piece.reconstructionType == 1))
            and not ((piece.currentHealth or 0) > 0 and (piece.team or 0) ~= 0 and piece.team ~= team) and Build.ToolCanBuild(piece, team) then
            noteProgress(piece)
            if buildableNow(s) then
                table.insert(list, s)
            end
        end
    end
    if next(stationDemote) ~= nil and #list > 1 then
        table.sort(list, byStationAssignOrder)
    end
    return list
end

local function hasQuota(s, activeStations, activeEmplacements, activeForts, activeFlagEmplacements, activeFlagForts)
    if s.emplacement then
        return activeEmplacements < TEAM_EMPLACEMENT_JOBS and (activeFlagEmplacements[s.key] or 0) < FLAG_EMPLACEMENT_JOBS
    elseif s.fort then
        return activeForts < TEAM_FORT_JOBS and (activeFlagForts[s.key] or 0) < FLAG_FORT_JOBS
    end
    return activeStations < TEAM_JOBS
end

local function consumeQuota(s, activeStations, activeEmplacements, activeForts, activeFlagEmplacements, activeFlagForts)
    if s.emplacement then
        activeEmplacements += 1
        activeFlagEmplacements[s.key] = (activeFlagEmplacements[s.key] or 0) + 1
    elseif s.fort then
        activeForts += 1
        activeFlagForts[s.key] = (activeFlagForts[s.key] or 0) + 1
    else
        activeStations += 1
    end
    return activeStations, activeEmplacements, activeForts
end

-- A bot free for a station: not in a build test, not escorting a squad leader, not retreating, not capturing an unsecured flag.
local function free(bot, feet)
    if bot.buildTest then
        return false
    end
    local o = bot.objective
    if o and (o.escort ~= nil or o.retreating) then
        return false
    end
    local key = o and o.flag.key
    local p = key and Points.Get(key)
    return not (p and not Points.Secured(p, bot.player.teamId) and flat(p.position, feet) < Points.Radius(p) * 1.5)
end

local function syncBuiltOnOwners(activeJobs, aliveSet)
    local ownerById = {}
    for playerId, job in pairs(activeJobs) do
        if (not aliveSet or aliveSet[playerId]) and job.station and isPieceValid(job.station.entity) then
            local id = job.station.entity.uniqueId
            if id ~= nil then
                ownerById[id] = playerId
            end
        end
    end
    for id, p in pairs(progress) do
        if p.builtOn and (ownerById[id] == nil or (p.builderId ~= nil and ownerById[id] ~= p.builderId)) then
            p.builtOn = nil
            p.builderId = nil
        end
    end
end

local function byCostAsc(a, b)
    return a.cost < b.cost
end

local function pruneSweepMap(sweepMap, aliveSet)
    for stationId, sw in pairs(sweepMap) do
        local seen = sw.seen
        local anyLeft = false
        for botId in pairs(seen) do
            if not aliveSet[botId] then
                seen[botId] = nil
            else
                anyLeft = true
            end
        end
        if not anyLeft then
            sweepMap[stationId] = nil
        end
    end
end

local function getAssignSweep(sweepMap, id)
    local sw = sweepMap[id]
    if not sw then
        sw = { round = 1, seen = {} }
        sweepMap[id] = sw
    end
    return sw
end

local function pruneStandBotFail(aliveSet, now)
    for botId, byStation in pairs(standBotFail) do
        if not aliveSet[botId] then
            standBotFail[botId] = nil
        else
            local anyLeft = false
            for stationId, fail in pairs(byStation) do
                if now >= fail.untilAt then
                    byStation[stationId] = nil
                else
                    anyLeft = true
                end
            end
            if not anyLeft then
                standBotFail[botId] = nil
            end
        end
    end
    pruneSweepMap(assignEyeSweep, aliveSet)
    pruneSweepMap(assignReachSweep, aliveSet)
    pruneSweepMap(assignProbeSweep, aliveSet)
end

local function assign(alive, botsById)
    local previous = jobs
    jobs = {}
    local aliveSet = {}
    for _, entry in ipairs(alive) do
        aliveSet[entry.id] = true
    end
    local now = Clock.now
    pruneStandBotFail(aliveSet, now)
    for id, demotedAt in pairs(stationDemote) do
        if now - demotedAt >= STATION_DEMOTE_TTL then
            stationDemote[id] = nil
        end
    end
    syncBuiltOnOwners(previous, aliveSet)
    local firstTeam = (assignTeamTurn % 2) + 1
    assignTeamTurn += 1
    for teamStep = 0, 1 do
        local team = teamStep == 0 and firstTeam or (3 - firstTeam)
        local teamProbesLeft = TEAM_ASSIGN_PROBE_BUDGET
        local teamReachLeft = TEAM_ASSIGN_REACH_BUDGET
        local teamEyeLeft = TEAM_ASSIGN_EYE_BUDGET
        local candidates = {}
        for _, entry in ipairs(alive) do
            local bot = botsById[entry.id]
            if entry.team == team and not entry.onGunPost and bot and free(bot, entry.position) then
                table.insert(candidates, entry)
            end
        end
        local list = stationsFor(team)
        local nStations = #list
        local stationById = {}
        local stationAssigned = {}
        local activeStations, activeEmplacements, activeForts = 0, 0, 0
        local activeFlagEmplacements, activeFlagForts = {}, {}
        for sIdx = 1, nStations do
            local s = list[sIdx]
            local e = s.entity
            if isPieceValid(e) and e.uniqueId ~= nil then
                stationById[e.uniqueId] = s
            end
        end
        -- Preserve valid in-flight jobs across all stations first so budget rotation across unassigned stations
        -- cannot pull a worker off an active station and reset its timeout.
        local demotedAny = false
        for idx = #candidates, 1, -1 do
            local entry = candidates[idx]
            local old = previous[entry.id]
            local oldPiece = old and old.station and old.station.entity
            local oldId = isPieceValid(oldPiece) and oldPiece.uniqueId or nil
            local s = oldId and stationById[oldId] or nil
            if s and not stationAssigned[oldId] then
                local at = piecePos(s.entity)
                if at then
                    local specialized = s.entity.reconstructionType == 1
                    local support = botsById[entry.id].kitClass == "Support"
                    if flat(entry.position, at) <= ASSIGN_RANGE and (support or not specialized) then
                        local timeout = old.reached and JOB_TIMEOUT or (old.reachTimeout or UNREACHED_JOB_TIMEOUT)
                        if not old.gainAt and now - old.since > timeout then
                            -- No build hit yet (stuck or busy): someone else; bar this bot from that spot for RELEASE_TIME.
                            -- After 2 consecutive non-progress timeouts on the same piece across bots, back off team-wide
                            -- for SKIP_TIME so unreachable supply stations do not drain defenders one after another.
                            barJob(entry.id, s)
                            stationDemote[oldId] = now
                            demotedAny = true
                            if noteUnreachedFail(oldId, now, s.entity, entry.id) then
                                stationAssigned[oldId] = true
                            end
                            Stats.Add("fortifyJobTimeouts")
                            Log.Limited("fortify timeout", string.format("fortify: %s's job at the %s by flag %s: no build hit in %.0f s - released",
                                tostring(entry.player.name), s.category, tostring(Points.Get(s.key) and Points.Get(s.key).name), timeout))
                        elseif hasQuota(s, activeStations, activeEmplacements, activeForts, activeFlagEmplacements, activeFlagForts) then
                            old.station = s
                            jobs[entry.id] = old
                            stationAssigned[oldId] = true
                            activeStations, activeEmplacements, activeForts = consumeQuota(
                                s, activeStations, activeEmplacements, activeForts, activeFlagEmplacements, activeFlagForts)
                            if old.reached or old.gainAt then
                                assignEyeSweep[oldId] = nil
                            end
                            assignReachSweep[oldId] = nil
                            assignProbeSweep[oldId] = nil
                            table.remove(candidates, idx)
                        end
                    end
                end
            end
        end
        if demotedAny and nStations > 1 then
            table.sort(list, byStationAssignOrder)
        end
        local stationIds = {}
        local stationPositions = {}
        local remStations, remEmplacements, remForts = 0, 0, 0
        local remFlagEmplacements, remFlagForts = {}, {}
        for sIdx = 1, nStations do
            local s = list[sIdx]
            local at = piecePos(s.entity)
            local id = at and s.entity.uniqueId or nil
            if id ~= nil then
                stationIds[sIdx] = id
                stationPositions[sIdx] = at
                if not stationAssigned[id] then
                    if s.emplacement then
                        if (activeFlagEmplacements[s.key] or 0) < FLAG_EMPLACEMENT_JOBS then
                            remEmplacements += 1
                            remFlagEmplacements[s.key] = (remFlagEmplacements[s.key] or 0) + 1
                        end
                    elseif s.fort then
                        if (activeFlagForts[s.key] or 0) < FLAG_FORT_JOBS then
                            remForts += 1
                            remFlagForts[s.key] = (remFlagForts[s.key] or 0) + 1
                        end
                    else
                        remStations += 1
                    end
                end
            end
        end
        local reachCheckCost = (NavMesh and NavMesh.IsReachable ~= nil) and 1 or 0
        local startStation = nStations > 0 and (((assignStationCursor[team] or 0) % nStations) + 1) or 1
        local firstDeferredStation = nil
        local firstStarvedStation = nil
        for offset = 0, nStations - 1 do
            if activeStations >= TEAM_JOBS and activeEmplacements >= TEAM_EMPLACEMENT_JOBS and activeForts >= TEAM_FORT_JOBS then
                break
            end
            local sIdx = ((startStation - 1 + offset) % nStations) + 1
            local s = list[sIdx]
            local at = stationPositions[sIdx]
            local id = stationIds[sIdx]
            if at and id ~= nil and not stationAssigned[id] then
                local eligible = hasQuota(s, activeStations, activeEmplacements, activeForts, activeFlagEmplacements, activeFlagForts)
                local remainingStations = (activeStations < TEAM_JOBS and remStations or 0)
                    + (activeEmplacements < TEAM_EMPLACEMENT_JOBS and remEmplacements or 0)
                    + (activeForts < TEAM_FORT_JOBS and remForts or 0)
                if s.emplacement then
                    if (remFlagEmplacements[s.key] or 0) > 0 then
                        remEmplacements -= 1
                        remFlagEmplacements[s.key] = remFlagEmplacements[s.key] - 1
                    end
                elseif s.fort then
                    if (remFlagForts[s.key] or 0) > 0 then
                        remForts -= 1
                        remFlagForts[s.key] = remFlagForts[s.key] - 1
                    end
                else
                    remStations -= 1
                end
                if eligible then
                    local stationReachLeft = (remainingStations > 1 and teamReachLeft > 0)
                        and math.max(1, math.floor(teamReachLeft / remainingStations))
                        or math.max(0, teamReachLeft)
                    local best, bestIndex, bestStand = nil, nil, nil
                    local sk = spotKey(s)
                    -- A Specialized piece (MG / AT / AA emplacement, ReconstructionType 1): only a support's build tool takes it.
                    local specialized = s.entity.reconstructionType == 1
                    local eligibleCount = 0
                    table.clear(eligibleScratch)
                    for index, entry in ipairs(candidates) do
                        local d = flat(entry.position, at)
                        local dy = d < FORTIFY_FLOOR_RANGE and math.abs(entry.position.y - at.y) or 0.0
                        local floorOk = not (s.fort or s.emplacement) or dy <= FORTIFY_MAX_DY
                        local cost = d
                        if dy > FORTIFY_FLOOR_DY then
                            cost += FORTIFY_FLOOR_PENALTY
                        end
                        local support = botsById[entry.id].kitClass == "Support"
                        if support then
                            cost -= SUPPORT_BONUS
                        end
                        local barred = isBarred(entry.id, id, sk)
                        if floorOk and d <= ASSIGN_RANGE and not barred and (support or not specialized) then
                            eligibleCount += 1
                            local rec = eligiblePool[eligibleCount]
                            if not rec then
                                rec = {}
                                eligiblePool[eligibleCount] = rec
                            end
                            rec.entry = entry
                            rec.index = index
                            rec.cost = cost
                            rec.d = d
                            rec.eyeChecked = false
                            rec.eyeRound = 0
                            rec.baseChecked = false
                            rec.cachedFail = false
                            rec.reachRound = 0
                            eligibleScratch[eligibleCount] = rec
                        end
                    end
                    table.sort(eligibleScratch, byCostAsc)
                    local deferredStation = false
                    local eyeStarved = false
                    local reachStarved = false
                    local probeStarved = false
                    local eyeUsedOnStation = 0
                    local probesUsedOnStation = 0
                    local reachUsedOnStation = 0
                    local nonCachedCount = 0
                    for cPos = 1, eligibleCount do
                        local cand = eligibleScratch[cPos]
                        if hasActiveStandFail(cand.entry.id, id, cand.entry.position, now) then
                            cand.cachedFail = true
                        else
                            nonCachedCount += 1
                        end
                    end
                    -- Step 0: bounded in-reach and clear-sight check across eligible candidates (including workers
                    -- with a prior standBotFail cache, which only caches stand-spot/reachability failure), keyed
                    -- by worker identity so occluded front-rank bots do not permanently starve deeper ranks.
                    local bestFromEye = false
                    local eyeIncomplete = false
                    local eyeSw = assignEyeSweep[id]
                    local eyeRound = eyeSw and eyeSw.round or 1
                    local eyeSeen = eyeSw and eyeSw.seen or nil
                    local eyeWrapped = false
                    local stationEyeLeft = (remainingStations > 1 and teamEyeLeft > 0)
                        and math.min(MAX_STATION_EYE_CHECKS, math.max(1, math.floor(teamEyeLeft / remainingStations)))
                        or math.min(MAX_STATION_EYE_CHECKS, teamEyeLeft)
                    if eligibleCount > 0 then
                        for pass = 1, 2 do
                            local anyRemainingEye = false
                            for cPos = 1, eligibleCount do
                                local cand = eligibleScratch[cPos]
                                if not cand.eyeChecked
                                    and Build.InReach and Build.InReach(cand.entry.position, at, cand.d) then
                                    local seenEye = eyeSeen ~= nil and eyeSeen[cand.entry.id] == eyeRound
                                    if not seenEye then
                                        if not Build.EyeLineClear then
                                            best, bestIndex, bestStand = cand.entry, cand.index, nil
                                            bestFromEye = true
                                            break
                                        end
                                        if stationEyeLeft <= 0 then
                                            deferredStation = true
                                            eyeIncomplete = true
                                            if eyeUsedOnStation == 0 then
                                                eyeStarved = true
                                            end
                                            anyRemainingEye = true
                                            break
                                        end
                                        teamEyeLeft -= 1
                                        stationEyeLeft -= 1
                                        eyeUsedOnStation += 1
                                        cand.eyeChecked = true
                                        cand.eyeRound = eyeRound
                                        if Build.EyeLineClear(cand.entry.position, at) then
                                            best, bestIndex, bestStand = cand.entry, cand.index, nil
                                            bestFromEye = true
                                            break
                                        end
                                    end
                                end
                            end
                            if best or anyRemainingEye or pass == 2 or stationEyeLeft <= 0 then
                                break
                            end
                            eyeRound += 1
                            eyeSeen = nil
                            eyeWrapped = true
                        end
                    end
                    if not best and eligibleCount > 0 then
                        -- Pick the highest-priority non-cached candidate not yet probed in the current round,
                        -- keyed by worker identity so cost rank swaps cannot skip a persistent eligible worker.
                        local probeSw = assignProbeSweep[id]
                        local probeRound = probeSw and probeSw.round or 1
                        local probeSeen = probeSw and probeSw.seen or nil
                        local probeCandPos = nil
                        local firstNonCachedPos = nil
                        for cPos = 1, eligibleCount do
                            local cand = eligibleScratch[cPos]
                            if not cand.cachedFail then
                                if not firstNonCachedPos then
                                    firstNonCachedPos = cPos
                                end
                                if not probeCandPos and (not probeSeen or probeSeen[cand.entry.id] ~= probeRound) then
                                    probeCandPos = cPos
                                end
                            end
                        end
                        if not probeCandPos and firstNonCachedPos then
                            if probeSw then
                                probeSw.round += 1
                                probeRound = probeSw.round
                            end
                            probeCandPos = firstNonCachedPos
                        end
                        local reachSw = assignReachSweep[id]
                        local reachRound = reachSw and reachSw.round or 1
                        local reachSeen = reachSw and reachSw.seen or nil
                        local probedUnreachableId = nil
                        -- Step 1: evaluate the highest-priority unprobed candidate first (direct base reach, then
                        -- stand-spot fallback while probes remain) so a nearby worker with a reachable stand spot is
                        -- assigned before pulling a distant worker away from another station.
                        if probeCandPos then
                            if teamProbesLeft <= 0 then
                                deferredStation = true
                                probeStarved = true
                            elseif stationReachLeft <= 0 then
                                deferredStation = true
                                reachStarved = true
                            else
                                local pCand = eligibleScratch[probeCandPos]
                                teamReachLeft -= reachCheckCost
                                stationReachLeft -= reachCheckCost
                                reachUsedOnStation += reachCheckCost
                                pCand.baseChecked = true
                                pCand.reachRound = reachRound
                                if not confirmedUnreachable(pCand.entry.position, at) then
                                    best, bestIndex, bestStand = pCand.entry, pCand.index, nil
                                else
                                    local status, stand, probes = probeCandidateStandSpot(
                                        pCand.entry.id, id, pCand.entry.position, at, teamProbesLeft, now)
                                    if probes > 0 then
                                        teamProbesLeft -= probes
                                        probesUsedOnStation += probes
                                    end
                                    if status == "ok" then
                                        best, bestIndex, bestStand = pCand.entry, pCand.index, stand
                                    elseif status == "unreachable" then
                                        Stats.Add("fortifySkipUnreachable")
                                        probedUnreachableId = pCand.entry.id
                                        if nonCachedCount > 1 then
                                            deferredStation = true
                                        end
                                    else
                                        deferredStation = true
                                        if probesUsedOnStation == 0 then
                                            probeStarved = true
                                        end
                                    end
                                end
                            end
                        end
                        -- Step 2: advance direct base reachability by worker identity using any remaining reach budget.
                        if not best and nonCachedCount > 0 then
                            local reachWrapped = false
                            for pass = 1, 2 do
                                local anyRemainingInRound = false
                                for cPos = 1, eligibleCount do
                                    local cand = eligibleScratch[cPos]
                                    if cand.cachedFail then
                                        if pass == 1 then
                                            Stats.Add("fortifySkipUnreachable")
                                        end
                                    elseif not cand.baseChecked then
                                        local seenInRound = reachSeen ~= nil and reachSeen[cand.entry.id] == reachRound
                                        if not seenInRound then
                                            if stationReachLeft <= 0 then
                                                deferredStation = true
                                                if reachUsedOnStation == 0 then
                                                    reachStarved = true
                                                end
                                                anyRemainingInRound = true
                                                break
                                            end
                                            teamReachLeft -= reachCheckCost
                                            stationReachLeft -= reachCheckCost
                                            reachUsedOnStation += reachCheckCost
                                            cand.baseChecked = true
                                            cand.reachRound = reachRound
                                            if not confirmedUnreachable(cand.entry.position, at) then
                                                best, bestIndex, bestStand = cand.entry, cand.index, nil
                                                break
                                            end
                                        end
                                    end
                                end
                                if best or anyRemainingInRound or pass == 2 then
                                    break
                                end
                                reachRound += 1
                                reachSeen = nil
                                reachWrapped = true
                            end
                            if not best and deferredStation then
                                local rSw = reachSw or getAssignSweep(assignReachSweep, id)
                                if reachWrapped then
                                    rSw.round = reachRound
                                end
                                for cPos = 1, eligibleCount do
                                    local cand = eligibleScratch[cPos]
                                    if cand.baseChecked then
                                        rSw.seen[cand.entry.id] = cand.reachRound
                                    end
                                end
                            end
                        elseif not best then
                            for cPos = 1, eligibleCount do
                                if eligibleScratch[cPos].cachedFail then
                                    Stats.Add("fortifySkipUnreachable")
                                end
                            end
                        end
                        if not best and deferredStation and probedUnreachableId ~= nil then
                            local pSw = probeSw or getAssignSweep(assignProbeSweep, id)
                            pSw.seen[probedUnreachableId] = pSw.round
                        end
                    end
                    -- Preserve unfinished Step 0 eye-sweep progress even when Step 1/2 assigns a fallback worker,
                    -- so releasing a blocked fallback resumes Step 0 with unchecked in-reach workers.
                    if not bestFromEye and eyeIncomplete and eyeUsedOnStation > 0 then
                        local eSw = eyeSw or getAssignSweep(assignEyeSweep, id)
                        if eyeWrapped then
                            eSw.round = eyeRound
                        end
                        for cPos = 1, eligibleCount do
                            local cand = eligibleScratch[cPos]
                            if cand.eyeChecked then
                                eSw.seen[cand.entry.id] = cand.eyeRound
                            end
                        end
                    end
                    for i = 1, eligibleCount do
                        eligibleScratch[i].entry = nil
                    end
                    if bestFromEye or not eyeIncomplete then
                        assignEyeSweep[id] = nil
                    end
                    if best or not deferredStation then
                        assignReachSweep[id] = nil
                        assignProbeSweep[id] = nil
                    end
                    if not best and deferredStation then
                        if not firstDeferredStation then
                            firstDeferredStation = sIdx
                        end
                        if offset > 0 and (eyeStarved or reachStarved or probeStarved) and not firstStarvedStation then
                            firstStarvedStation = sIdx
                        end
                    end
                    if best then
                        table.remove(candidates, bestIndex)
                        stationAssigned[id] = true
                        activeStations, activeEmplacements, activeForts = consumeQuota(
                            s, activeStations, activeEmplacements, activeForts, activeFlagEmplacements, activeFlagForts)
                        if s.emplacement and (activeFlagEmplacements[s.key] or 0) >= FLAG_EMPLACEMENT_JOBS then
                            remEmplacements -= (remFlagEmplacements[s.key] or 0)
                            remFlagEmplacements[s.key] = 0
                        elseif s.fort and (activeFlagForts[s.key] or 0) >= FLAG_FORT_JOBS then
                            remForts -= (remFlagForts[s.key] or 0)
                            remFlagForts[s.key] = 0
                        end
                        local p = progress[id]
                        if p and p.builtOn and p.builderId ~= best.id then
                            p.builtOn = nil
                            p.builderId = nil
                        end
                        jobs[best.id] = { station = s, at = at, stand = bestStand, since = now,
                            reachTimeout = UNREACHED_JOB_TIMEOUT + flat(best.position, at) * UNREACHED_PER_METRE }
                        Stats.Add((s.fort or s.emplacement) and "fortifyFortJobs" or "fortifyJobs")
                        if specialized then
                            Stats.Add("fortifyEmplacementJobs")
                        end
                        if botsById[best.id].kitClass == "Support" then
                            Stats.Add("fortifyJobsBySupports")
                        end
                        Log.Limited("fortify job", string.format("fortify: %s (team %d) -> build the %s by flag %s, %.0f m away (%.0f/%.0f)",
                            tostring(best.player.name), team, s.category, tostring(Points.Get(s.key) and Points.Get(s.key).name), flat(best.position, at),
                            s.entity.currentHealth or 0, s.entity.maxHealth or 0))
                    end
                end
            end
        end
        local nextStartStation = firstStarvedStation or firstDeferredStation
        if nextStartStation then
            assignStationCursor[team] = nextStartStation - 1
        elseif nStations > 0 then
            assignStationCursor[team] = 0
        end
    end
    for id in pairs(previous) do
        if not jobs[id] then
            local b = botsById[id]
            if b and b.build and b.build.kind ~= "vehicle" then
                Build.Stop(b)
            end
        end
    end
    syncBuiltOnOwners(jobs, nil)
end

-- Proactive barbed wire oracle: runs a capped sweep once every WIRE_MARK_PERIOD (5 s, 12 s TTL) at up to
-- MAX_WIRE_MARKS_PER_TICK NavMesh:MarkObstacle calls per tick, then stays idle until the next period.
local function stepWireMarks(deltaTime)
    local count = #wirePieces
    if count == 0 then
        return
    end
    if wireState.timer > 0 then
        wireState.timer -= deltaTime
    end
    if not wireState.sweeping then
        if wireState.timer > 0 then
            return
        end
        wireState.cursor = 1
        wireState.timer += WIRE_MARK_PERIOD
        if wireState.timer <= 0 then
            wireState.timer = WIRE_MARK_PERIOD
        end
        wireState.sweeping = true
        wireState.hasSwept = true
    end
    local marks = 0
    local checked = 0
    while wireState.cursor <= count and marks < MAX_WIRE_MARKS_PER_TICK and checked < MAX_WIRE_CHECKS_PER_TICK do
        local w = wirePieces[wireState.cursor]
        wireState.cursor += 1
        checked += 1
        local piece = w.entity
        if isPieceValid(piece) and piece.isConstructed then
            local pos = piecePos(piece)
            if pos then
                NavMesh:MarkObstacle(pos, WIRE_MARK_RADIUS, WIRE_MARK_TTL)
                LocalNav.NoteWireSpot(pos, WIRE_MARK_TTL)
                Stats.Add("navWireOracleMarks")
                marks += 1
            end
        end
    end
    if wireState.cursor > count then
        wireState.cursor = 1
        wireState.sweeping = false
    end
end

-- Once a simulation tick (flag modes). botsById: player id -> Bot (only bots get jobs).
function Fortify.Update(deltaTime, alive, botsById)
    if scanState then
        stepScan()
    end
    stepWireMarks(deltaTime)
    refreshTimer -= deltaTime
    if not scanState then
        scanTimer -= deltaTime
    end
    if refreshTimer > 0 then
        if scanMeta.assignDelay then
            scanMeta.assignDelay -= deltaTime
            if scanMeta.assignDelay <= 0 then
                scanMeta.assignDelay = nil
                assign(alive, botsById)
            end
        end
        return
    end
    scanMeta.assignDelay = nil
    local nextRefresh = firstRefresh and FIRST_REFRESH or REFRESH
    firstRefresh = false
    refreshTimer += nextRefresh
    if refreshTimer <= 0 then
        refreshTimer = nextRefresh
    end
    if not scanState then
        local points = flagPoints()
        local flagSig = flagSignature(points)
        local sectorFalls = currentSectorFalls()
        local structureChanged = flagSig ~= scanMeta.lastFlagSig or sectorFalls ~= scanMeta.lastSectorFalls
        local needsScan = not valid(stations) or not valid(wirePieces) or structureChanged or scanTimer <= 0
        if needsScan then
            local deferred = beginScan(points, flagSig, sectorFalls)
            if deferred then
                scanMeta.assignDelay = SCAN_ASSIGN_DEFER
                return
            end
        end
    end
    assign(alive, botsById)
end

-- Nothing to fight: the bot's station job. False when it has none.
function Fortify.Move(bot, transform, deltaTime)
    local job = jobs[bot.player.id]
    local soldier = bot:Soldier()
    if not job or not soldier then
        if bot.build and not job then
            Build.Stop(bot)
        end
        return false
    end
    local piece = job.station and job.station.entity
    local base = piecePos(piece)
    if not base then
        jobs[bot.player.id] = nil
        Build.Stop(bot)
        return false
    end
    local o = bot.objective
    local stationPoint = Points.Get(job.station.key)
    if (o and (o.escort ~= nil or o.retreating)) or (stationPoint and stationPoint.contested) then
        jobs[bot.player.id] = nil
        Build.Stop(bot)
        return false
    end
    local flagName = tostring(stationPoint and stationPoint.name)
    o.why = string.format("build the %s by flag %s", job.station.category, flagName)
    local feet = transform.trans
    local pieceId = piece.uniqueId
    local fromBase = flat(feet, base)
    local inReach = Build.InReach(feet, base, fromBase)
    local sideProbedThisTick = false
    if (job.stand or inReach) and job.sideAt and Clock.now - job.sideAt > STAND_RETRY then
        sideProbedThisTick = true
        local nextSides = (job.sides or 0) + 1
        local nextStand, exhausted = probeSideStandSpot(job, base, feet, nextSides * SIDE_TURN_RAD)
        if nextStand or exhausted then
            job.sides = nextSides
            if nextStand then
                job.stand = nextStand
                job.relocateToStand = true
            else
                job.relocateToStand = nil
            end
            job.sideAt = Clock.now
            Stats.Add("fortifySideMoves")
        else
            job.sideAt = Clock.now - STAND_RETRY + SIDE_REPROBE_INTERVAL
            Stats.Add("buildStandSpotBudgetDefers")
        end
    end
    if not job.stand and not inReach then
        local _, standStatus = Build.ResolveStandSpot(job, pieceId or piece, base, feet, STAND_DISTANCE, soldier, true)
        if standStatus == "deferred" then
            o.activity = "waiting for build spot"
            return true
        end
    end
    local stand = job.stand or base
    local d = flat(feet, stand)
    if job.relocateToStand and (not job.stand or d <= 0.6) then
        job.relocateToStand = nil
    end
    -- Verify 3D height and eye-line sight before building: accept Build.InReach (unless relocating to a new side
    -- stand spot after a build stall) or same-floor arrival within 0.6 m of the stand spot (covering
    -- Build.StandSpot's 0.8 m snap drift and same-floor no-stand fallback).
    local sameFloor = math.abs(feet.y - base.y) <= BUILD_MAX_HEIGHT
    local near = (inReach and not job.relocateToStand)
        or (sameFloor and d <= 0.6 and fromBase <= BUILD_STAND_MAX_RANGE)
    if near then
        if not job.lineAt or Clock.now - job.lineAt > SIDE_REPROBE_INTERVAL then
            job.lineAt, job.lineClear = Clock.now, Build.EyeLineClear(feet, base)
            if job.lineClear then
                clearSideProbeState(job)
            elseif not sideProbedThisTick and (d <= 0.6 or not job.stand) then
                local nextSides = (job.sides or 0) + 1
                if (job.stand or inReach) and nextSides < MAX_BLOCKED_SIDES then
                    sideProbedThisTick = true
                    local nextStand, exhausted = probeSideStandSpot(job, base, feet, nextSides * SIDE_TURN_RAD)
                    if nextStand then
                        job.sides = nextSides
                        job.stand = nextStand
                        stand = nextStand
                        d = flat(feet, stand)
                        Stats.Add("fortifyBlockedSideMoves")
                    elseif exhausted then
                        job.sides = nextSides
                    else
                        Stats.Add("buildStandSpotBudgetDefers")
                    end
                else
                    job.sides = nextSides
                end
            end
        end
    else
        job.lineAt = nil
        job.lineClear = nil
    end
    if not (near and job.lineClear) then
        if d <= 0.6 or (near and not job.lineClear and not job.stand) then
            local releaseStandFail = false
            if near and not job.lineClear and (job.sides or 0) >= MAX_BLOCKED_SIDES then
                releaseStandFail = true
            elseif not job.stand then
                -- Arrived horizontally at the piece fallback with no valid stand spot and no 3D reach: release cleanly.
                if not near then
                    releaseStandFail = true
                end
            elseif math.abs(feet.y - job.stand.y) <= 2.0 then
                if not near and d <= 0.6 and not sideProbedThisTick then
                    if not job.reprobeAt or Clock.now - job.reprobeAt > SIDE_REPROBE_INTERVAL then
                        job.reprobeAt = Clock.now
                        local nextSides = (job.sides or 0) + 1
                        if nextSides < MAX_BLOCKED_SIDES then
                            local nextStand, exhausted = probeSideStandSpot(job, base, feet, nextSides * SIDE_TURN_RAD)
                            if nextStand then
                                job.sides = nextSides
                                job.stand = nextStand
                                stand = nextStand
                                d = flat(feet, stand)
                                Stats.Add("fortifyBlockedSideMoves")
                            elseif exhausted then
                                job.sides = nextSides
                                releaseStandFail = true
                            else
                                Stats.Add("buildStandSpotBudgetDefers")
                            end
                        else
                            job.sides = nextSides
                            releaseStandFail = true
                        end
                    end
                end
            end
            if releaseStandFail then
                if pieceId ~= nil then
                    recordBotStandFail(bot.player.id, pieceId, feet, Clock.now)
                    released[bot.player.id] = released[bot.player.id] or {}
                    released[bot.player.id][pieceId] = Clock.now + RELEASE_TIME
                    stationDemote[pieceId] = Clock.now
                    noteUnreachedFail(pieceId, Clock.now, piece, bot.player.id)
                end
                jobs[bot.player.id] = nil
                Build.Stop(bot)
                return false
            end
        end
        -- Failures counted from this job's start: nav.failed carries over from earlier goals (and drops on a path).
        local failed = bot.nav and bot.nav.failed or 0
        if not job.navFailBase or failed < job.navFailBase then
            job.navFailBase = failed
        end
        if not job.reached and failed - job.navFailBase >= NAV_FAIL_ABORT then
            barJob(bot.player.id, job.station)
            if pieceId ~= nil then
                stationDemote[pieceId] = Clock.now
                noteUnreachedFail(pieceId, Clock.now, piece, bot.player.id)
            end
            jobs[bot.player.id] = nil
            Build.Stop(bot)
            Stats.Add("fortifyJobTimeouts")
            Log.Limited("fortify timeout", string.format("fortify: %s couldn't path to %s by flag %s - released",
                bot.name, job.station.category, flagName))
            return false
        end
        o.activity = string.format("to the station (%.0f m)", d)
        if Navigator and Navigator.NavigateTo then
            Navigator.NavigateTo(bot, transform, stand, deltaTime, d > 15, false, job)
        end
        if not job.reached and not job.pathSized and bot.nav and bot.nav.path and #bot.nav.path > 0
            and bot.nav.goal and flat(bot.nav.goal, stand) < 4.0 then
            local pathLen = navPathLength(bot.nav, feet)
            local scaled = math.min(UNREACHED_MAX_TIMEOUT, UNREACHED_JOB_TIMEOUT + pathLen * UNREACHED_PER_METRE)
            if scaled > (job.reachTimeout or 0) then
                job.reachTimeout = scaled
            end
            job.pathSized = true
        end
        return true
    end
    job.reached = true
    job.glanceAt = job.glanceAt or (Clock.now + GLANCE_EVERY)
    if Clock.now >= job.glanceAt then
        if Clock.now < job.glanceAt + GLANCE_TIME then
            Steering.LookAround(bot, transform, 3.0, deltaTime)
            o.activity = "building - looking round"
            return true
        end
        job.glanceAt = Clock.now + GLANCE_EVERY
    end
    local state = Build.Step(bot, soldier, transform, piece, deltaTime)
    if state == "gone" or not isPieceValid(piece) then
        jobs[bot.player.id] = nil
        return false
    end
    local id = piece.uniqueId
    local p = id ~= nil and progress[id] or nil
    if p and state == "building" and (not p.builtOn or p.builderId ~= bot.player.id) then
        p.builtOn = Clock.now
        p.builderId = bot.player.id
    end
    if state == "building" then
        local health = piece.currentHealth or 0
        job.sideAt = job.sideAt or Clock.now
        if job.lastHealth ~= nil and health > job.lastHealth + 0.01 then
            job.gainAt = Clock.now
            job.sideAt = Clock.now
            if p then
                p.unreachedFails = 0
            end
        end
        job.lastHealth = health
        -- No gain for 5 s: log what is on the eye line to the station (only see-through hits pass). Once per job.
        if job.sideAt and Clock.now - job.sideAt > 5 and not job.probed then
            job.probed = true
            local eye = feet + vector.create(0, Perception.EyeHeight(0), 0)
            local parts = {}
            for _, h in ipairs({ 0.4, 1.0 }) do
                local to = base + vector.create(0, h, 0)
                local dist3d = math.sqrt((to.x - eye.x) ^ 2 + (to.y - eye.y) ^ 2 + (to.z - eye.z) ^ 2)
                local hits = RaycastManager:CollisionRaycast(eye, to, 5, MaterialFlags.MfSeeThrough, PROBE_FLAGS)
                local list = {}
                for _, hit in ipairs(hits) do
                    table.insert(list, string.format("%.2f (flags 0x%x)", (hit.fraction or 0) * dist3d, hit.material or 0))
                end
                table.insert(parts, string.format("to %.1f m over the base, %.1f m: %d hit(s) [%s]", h, dist3d, #hits, table.concat(list, ", ")))
            end
            Stats.Add("fortifyStallProbes")
            Log.Limited("fortify probe", string.format("fortify: %s no gain 5 s at the %s by flag %s, %.0f/%.0f, %.1f m from its base (%s): %s",
                bot.name, job.station.category, flagName, health, piece.maxHealth or 0, flat(feet, base), Build.Describe(bot),
                table.concat(parts, "; ")))
        end
    end
    o.activity = string.format("building: %.0f / %.0f (%s, %s)", piece.currentHealth or 0, piece.maxHealth or 0, state, Build.Describe(bot))
    if state == "done" then
        Stats.Add((job.station.fort or job.station.emplacement) and "fortifyFortsFinished" or "fortifyFinished")
        if piece.reconstructionType == 1 then
            Stats.Add("fortifyEmplacementsFinished")
            Log.Info(string.format("fortify: %s built an emplacement (%s) by flag %s at [%.0f, %.0f, %.0f]", bot.name,
                job.station.category, flagName, base.x, base.y, base.z))
        end
        Log.Limited("fortify built", string.format("fortify: %s finished the %s by flag %s (%.0f s after the job)", bot.name,
            job.station.category, flagName, Clock.now - job.since))
    end
    if state == "done" then
        if id ~= nil then
            stationDemote[id] = nil
            assignEyeSweep[id] = nil
            if p then
                p.unreachedFails = 0
            end
        end
        jobs[bot.player.id] = nil
        return false
    end
    return true
end

-- An enemy in view: keep building while it is over BUILD_IGNORE_RANGE away and nobody has hit the builder lately.
function Fortify.Commit(bot, transform, enemy)
    local o = bot.objective
    if o and (o.escort ~= nil or o.retreating) then
        if jobs[bot.player.id] then
            jobs[bot.player.id] = nil
            Build.Stop(bot)
        end
        return false
    end
    local job = jobs[bot.player.id]
    local stationPoint = job and job.station and Points.Get(job.station.key) or nil
    if stationPoint and stationPoint.contested then
        jobs[bot.player.id] = nil
        Build.Stop(bot)
        return false
    end
    local target = job and (job.stand or job.at)
    if not target or flat(transform.trans, target) > 4.0 or math.abs(transform.trans.y - target.y) > 2.0
        or (bot.combat.attackerTimer or 0) > 0 then
        return false
    end
    if enemy and flat(transform.trans, enemy.position) < BUILD_IGNORE_RANGE then
        return false
    end
    return true
end

-- Where the bot's station job is (Targeting's hint), or nil.
function Fortify.Hint(bot)
    local job = jobs[bot.player.id]
    return job and job.at or nil
end

return Fortify
