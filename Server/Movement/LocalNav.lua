-- Local navigation layer on top of TONGA's native NavMesh:
--   1. 4-state non-polluting stuck classifier (traffic / door_leaf / cliff / blocked) so friendly queues and doorways
--      never trigger NavMesh:MarkObstacle / MarkBlocked.
--   2. Doorway centerline threading using each barrier's world forward vector so bots cross door frames squarely.
--   3. Lightweight 2D reciprocal friendly separation (ORCA-style shoulder passing) with a shared 5 Hz team snapshot.
--   4. Floor-locked monotonic waypoint cursor & same-floor corner lead for multi-story buildings (Rotterdam, Underground).
--   5. Squad-shared corridor cache so squadmates moving to the same objective reuse a fresh path instead of issuing
--      redundant NavMesh:RequestPath calls.
--   6. Multi-band smart climb / vault assist (0.55 m low step, 1.10 m sandbag/fence, 1.55-2.05 m BFV high mantle)
--      running before chest detour, with facing alignment, 0.20 s vault hold, per-spot failure cooldown, and calm-only
--      low-obstacle shortcut gating.
--   7. Context-aware anti-clumping spacing (1.35 m doorways, 2.5 m streets, 3.2 m live fire lines) & zero-prebake
--      online multi-probe flanking with ephemeral runtime danger/chokepoint avoidance.

local Clock = require('../Clock')
local Stats = require('../Stats')
local Doors = require('Doors')
local Water = require('Water')
local BadGoals = require('BadGoals')

local LocalNav = {}

local HOLD_STRAFE_FLAGS = RayCastFlags and bit32 and bit32.bor(
    RayCastFlags.CheckDetailMesh or 0, RayCastFlags.DontCheckWater or 0,
    RayCastFlags.DontCheckRagdoll or 0, RayCastFlags.DontCheckCharacter or 0,
    RayCastFlags.DontCheckPhantoms or 0) or 0

local MAX_FLOOR_DY = 1.85 -- vertical tolerance for same-floor waypoint/friendly checks (m)
local STAIR_REACH = 0.95 -- horizontal reach radius on steep stair/hairpin landings (m)
local STAIR_REACH_DY = 1.05 -- vertical reach tolerance on stair legs (m)
local STAIR_HAIRPIN_REACH = 0.50 -- horizontal reach on 180-deg hairpin landings at landing height (m)
local STAIR_HAIRPIN_REACH_DY = 0.35 -- vertical reach on 180-deg hairpin landings at wider horizontal radius (m)
local STAIR_HAIRPIN_TIGHT_REACH = 0.15 -- tight horizontal radius tolerating vertical navmesh-vs-floor offset on landings (m)
local STAIR_HAIRPIN_MESH_DY = 0.60 -- max vertical navmesh-vs-floor offset accepted once within STAIR_HAIRPIN_TIGHT_REACH (m)
local STAIR_LEG_HEIGHT_TOL = 0.8 -- max vertical offset from projected stair leg height (m)
local CORNER_LEAD_SHIFT_SQ = 0.45 * 0.45 -- m^2 shift in blended corner-lead target that invalidates cached straight check
local STAIR_CONTINUE_DOT = 0.20 -- min horizontal dot product to advance a stair landing onto the next leg
local STAIR_CONTINUE_DY_EPS = -0.05 -- m^2 tolerance on vertical slope-sign continuation across a stair landing
local STAIR_RAMP_MIN_PROGRESS = 0.35 -- min fraction of prev->cur vertical rise climbed before advancing a flat ramp crest
local STAIR_TALL_LEG_DY = 1.5 -- vertical rise of a tall stair flight guarded even on straight transitions (m)
local STAIR_ORIGIN_MATCH_DIST = 0.5 -- m max offset matching a replanned stair waypoint to its prior climb origin
local STAIR_ORIGIN_KEEP_DIST = 12.0 -- m max flat distance from a stair waypoint to keep its climb origin across replans
local STAIR_ORIGIN_ALIGN_DOT = 0.5 -- min horizontal dot product keeping a prior climb origin across a replanned prev->cur leg
local STAIR_ANCHOR_MAX_FLAT = 0.85 -- m max flat length of a short near-feet replan anchor stub on a stair waypoint
local STAIR_ANCHOR_FEET_MAX_FLAT = 1.45 -- m max flat distance from a short replan anchor to feet (allows crossing cur within 0.5 m)
local STAIR_ANCHOR_REVERSE_DOT = -0.25 -- min horizontal dot product on a short anchor stub to reject 180-deg reversals
local WAYPOINT_PASS_DIST = 4.0 -- max lateral distance to advance past an intermediate waypoint (m)
local WAYPOINT_BYPASS_DIST = 5.5 -- extended bypass distance around a wide obstacle when line to next is open (m)
local WAYPOINT_BYPASS_MARGIN = 1.0 -- closer to nextPoint than current required for extended obstacle bypass (m)
local WAYPOINT_BYPASS_CHECK_TTL = 0.5 -- s cooldown between NavMesh:CanGoStraight bypass queries on the same waypoint
local TEAM_CACHE_TTL = 0.20     -- refresh team positions at 5 Hz across all bots on that team
local TRAFFIC_DIST = 2.10       -- friendly ahead within this range counts as body-block traffic, not a solid wall
local TRAFFIC_COS = 0.42        -- ~65 deg half-cone ahead
local ORCA_RADIUS = 2.45        -- lateral yield radius in open corridors & streets
local ORCA_DOOR_RADIUS = 1.90   -- early approach lane-selection radius near doorways & narrow chutes
local ORCA_DOOR_PUSH = 0.30     -- gentle lateral push near doorways so bots don't clip frames
local ORCA_OPEN_PUSH = 0.82     -- decisive shoulder-passing push in tunnels & streets
local DOOR_GUIDE_RANGE = 3.05   -- approach distance where doorway centerline alignment engages
local DOOR_STANDOFF = 1.38      -- alignment point distance along the door's normal (m)
local DOOR_ENTRY_LAT = 0.32     -- lateral offset threshold for two-stage doorway entry alignment
local DOOR_ENTRY_SWITCH_SQ = 0.65 * 0.65 -- switch from entry to exit centerline once inside 0.65 m (m^2)
local DOOR_EXIT_DONE_SQ = 0.60 * 0.60 -- release doorway alignment once within 0.60 m of exit centerline (m^2)
local SQUAD_PATH_TTL = 6.0      -- max age (s) of a shared squad corridor
local SQUAD_GOAL_TOL = 10.0     -- max flat distance between shared goal and requesting bot's goal
local SQUAD_ENTRY_DIST = 14.0   -- max flat distance from bot to the shared corridor's nearest waypoint
local GRID_CELL = 4.0           -- 2D spatial hash cell size (m) for O(1) friendly yield & separation
local INV_GRID_CELL = 1.0 / GRID_CELL
local GRID_STRIDE = 65536
local LOW_VAULT_INTERVAL = 0.24 -- throttle open-ground low-step/railing probe to ~4 Hz when 1.20 m is clear
local DANGER_TTL = 55.0         -- ephemeral runtime memory (s) for live kill-zones / choke wedges
local DANGER_CAP = 32           -- max active danger entries per team (ring buffer, zero pre-baked data)
local FLANK_SHORT_MIN_DIST = 30.0 -- m minimum goal distance for high-pressure online flank
local FLANK_BASE_MIN_DIST = 68.0 -- m minimum goal distance for routine online flank
local FLANK_SHORT_LAT_DIST = 50.0 -- m goal distance below which shorter lateral clearance applies
local FLANK_SHORT_MIN_LAT = 6.0 -- m minimum lateral offset for short high-pressure flanks
local FLANK_BASE_MIN_LAT = 8.0 -- m minimum lateral offset for standard flanks
local FLANK_CROWD_FAST_EXIT = 1.1 -- crowd heat threshold below which probe 1 exits early
local FLANK_CROWD_STAT_MIN = 1.1 -- probe 1 crowd heat threshold to count a crowd-driven flank switch
local FLANK_CROWD_IMPROVE_MIN = 0.5 -- minimum crowd heat drop to count a crowd-driven flank switch
local FLANK_LAT_FRAC = 0.24 -- baseline lateral flank offset fraction of flag distance
local FLANK_HIGH_LAT_FRAC = 0.32 -- wider lateral flank offset fraction under high pressure or post-landing assault
local FLANK_LAT_MAX = 34.0 -- m baseline lateral flank cap (scaled by mapScale)
local FLANK_HIGH_LAT_MAX = 42.0 -- m high-pressure lateral flank cap (scaled by mapScale)

local teamSnapshots = {}        -- teamId -> { at = number, entries = {...}, buckets = { [cellKey] = {...} } }
local aliveGrid = nil           -- { buckets = { [cellKey] = {...} }, at = number }
local aliveTeamEntries = {}     -- teamId -> { { id, x, y, z }, ... } built in UpdateAliveGrid for O(32) CrowdHeat
local squadCorridors = {}       -- "team:squad" -> { at = number, goal = vec, path = { vec, ... } }
local dangerSpots = {}          -- teamId -> { next = int, list = { { x, z, at, w }, ... } }
local doorFlow = {}             -- teamId -> { [cellKey] = { fx, fz, at } } active chokepoint flow wave (1.6 s TTL)
local DOOR_FLOW_TTL = 1.6

-- 12-slot zero-allocation Context Steering tables (Andrew Fray, Game AI Pro 2):
-- Slot 1 is straight ahead (0 rad); slots step counter-clockwise by 30 deg (pi/6).
local CTX_SLOTS = 12
local CTX_STEP = (2.0 * math.pi) / CTX_SLOTS
local CTX_ANGLES = {}
local CTX_COS = {}
local CTX_SIN = {}
local CTX_INT = {}
local CTX_DNG = {}
local CTX_PROBED = {}
local CTX_PROBE_PRIMARY = { 2, 12, 3, 11 } -- +/-30 deg, +/-60 deg
local CTX_PROBE_WIDE = { 4, 10 } -- +/-90 deg
local CTX_PROBE_ESCAPE = { 5, 9 } -- +/-120 deg
for i = 1, CTX_SLOTS do
    local a = (i - 1) * CTX_STEP
    if a > math.pi then
        a = a - 2.0 * math.pi
    end
    CTX_ANGLES[i] = a
    CTX_COS[i] = math.cos(a)
    CTX_SIN[i] = math.sin(a)
    CTX_INT[i] = 0.0
    CTX_DNG[i] = 0.0
    CTX_PROBED[i] = false
end

-- Sparse 2D Modular Tactical Influence Grid (Dave Mark, Game AI Pro 2 Ch. 30):
-- Coarse 12 m cells keyed by integer (cx * 65536 + cz) with 3x3 kernel stamping and lazy exponential decay.
-- Three decoupled atomic layers per team: friendly crowd density (2 Hz), enemy threat/deaths (half-life ~22 s),
-- and dynamic stuck/choke hotspots (half-life ~38 s).
local INF_CELL = 12.0
local INV_INF_CELL = 1.0 / INF_CELL
local INF_CROWD_PERIOD = 0.50
local INF_THREAT_LAMBDA = 0.032 -- ln(2) / ~21.7 s
local INF_CHOKE_LAMBDA = 0.018 -- ln(2) / ~38.5 s
local INF_MAX_VALUE = 6.0
local infCrowd = {} -- teamId -> { [cellKey] = val } (reused via clearTable)
local infSquadCrowd = {} -- teamId -> { [squadId] = { [cellKey] = val } } (reused via clearTable, excludes own squad)
local infCrowdAt = -1e9

local function clearTable(t)
    if table.clear then
        table.clear(t)
    else
        for k in pairs(t) do
            t[k] = nil
        end
    end
end
local infThreat = {} -- teamId -> { [cellKey] = { v = num, t = num } }
local infChoke = {} -- teamId -> { [cellKey] = { v = num, t = num } }
local INF_KERNEL_DX = { 0, -1, 1, 0, 0, -1, -1, 1, 1 }
local INF_KERNEL_DZ = { 0, 0, 0, -1, 1, -1, 1, -1, 1 }
local INF_KERNEL_W = { 1.0, 0.40, 0.40, 0.40, 0.40, 0.20, 0.20, 0.20, 0.20 }

local function clamp(x, lo, hi)
    if x < lo then return lo end
    if x > hi then return hi end
    return x
end

local function flatDistSq(ax, az, bx, bz)
    local dx = ax - bx
    local dz = az - bz
    return dx * dx + dz * dz
end

local function flatDist(ax, az, bx, bz)
    return math.sqrt(flatDistSq(ax, az, bx, bz))
end

local function buildBuckets(entries)
    local buckets = {}
    for i = 1, #entries do
        local e = entries[i]
        local key = math.floor(e.x * INV_GRID_CELL) * GRID_STRIDE + math.floor(e.z * INV_GRID_CELL)
        local b = buckets[key]
        if not b then
            buckets[key] = { e }
        else
            b[#b + 1] = e
        end
    end
    return buckets
end

local function refreshTeamSnapshot(team)
    local now = Clock.now
    local snap = teamSnapshots[team]
    if snap and (now - snap.at) < TEAM_CACHE_TTL then
        return snap
    end
    local entries = {}
    if PlayerManager and PlayerManager.GetPlayersByTeam then
        local players = PlayerManager:GetPlayersByTeam(team)
        if players then
            for i = 1, #players do
                local p = players[i]
                local sol = p and not p.inVehicle and p.soldier
                if sol and sol.isAlive then
                    local tf = sol.worldTransform
                    local tr = tf and tf.trans
                    if tr then
                        local fwd = tf.forward
                        local fx, fz = 0.0, 1.0
                        if fwd then
                            local fl = math.sqrt(fwd.x * fwd.x + fwd.z * fwd.z)
                            if fl > 1e-3 then
                                fx, fz = fwd.x / fl, fwd.z / fl
                            end
                        end
                        entries[#entries + 1] = {
                            id = p.id or i,
                            x = tr.x,
                            y = tr.y,
                            z = tr.z,
                            fx = fx,
                            fz = fz,
                            isHuman = p.onlineId ~= 0,
                        }
                    end
                end
            end
        end
    end
    snap = { at = now, entries = entries, buckets = buildBuckets(entries) }
    teamSnapshots[team] = snap
    return snap
end

-- Resets per-level caches on Level:Loaded.
local wireSpots = {} -- active barbed wire spots { x, y, z, untilAt }
local wirePool = {} -- recycled wire spot tables to avoid per-mark allocations
local WIRE_MAX = 128
local WIRE_DEFAULT_TTL = 60.0 -- default wire spot lifetime when caller omits ttl (s)
local WIRE_MERGE_RADIUS_SQ = 1.0 * 1.0 -- dedup radius squared (m^2); keeps 1.4 m adjacent wires distinct
local WIRE_Y_TOL = 2.0 -- vertical same-floor tolerance for wire dedup and steering (m)

function LocalNav.Reset()
    teamSnapshots = {}
    aliveGrid = nil
    aliveTeamEntries = {}
    squadCorridors = {}
    dangerSpots = {}
    doorFlow = {}
    infCrowd = {}
    infSquadCrowd = {}
    infCrowdAt = -1e9
    infThreat = {}
    infChoke = {}
    wireSpots = {}
    wirePool = {}
end

local function isFiniteNumber(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

-- Records a barbed wire position (from Fortify oracle or damageType==3 contact) for local steering avoidance.
-- Compacts expired entries into wirePool before growing up to WIRE_MAX, keeps existing anchor coordinates
-- fixed on dedup to prevent centroid drift, and evicts the soonest-to-expire entry only when full.
function LocalNav.NoteWireSpot(pos, ttl)
    if not pos then
        return
    end
    local px, py, pz = pos.x, pos.y, pos.z
    if not (isFiniteNumber(px) and isFiniteNumber(py) and isFiniteNumber(pz)) then
        return
    end
    local dur = ttl == nil and WIRE_DEFAULT_TTL or ttl
    if not isFiniteNumber(dur) then
        return
    end
    local now = Clock.now
    local untilAt = now + dur
    if not (isFiniteNumber(untilAt) and untilAt > now) then
        return
    end
    local n = #wireSpots
    local earliestIdx = nil
    local earliestUntil = math.huge
    local i = 1
    while i <= n do
        local w = wireSpots[i]
        if not (w.untilAt > now) then
            wirePool[#wirePool + 1] = w
            if i < n then
                wireSpots[i] = wireSpots[n]
            end
            wireSpots[n] = nil
            n = n - 1
        else
            local dx, dz = w.x - px, w.z - pz
            if dx * dx + dz * dz < WIRE_MERGE_RADIUS_SQ and math.abs(w.y - py) <= WIRE_Y_TOL then
                if untilAt > w.untilAt then
                    w.untilAt = untilAt
                end
                return
            end
            if w.untilAt < earliestUntil then
                earliestUntil = w.untilAt
                earliestIdx = i
            end
            i = i + 1
        end
    end
    local slot
    if n < WIRE_MAX then
        local poolCount = #wirePool
        if poolCount > 0 then
            slot = wirePool[poolCount]
            wirePool[poolCount] = nil
        else
            slot = {}
        end
        wireSpots[n + 1] = slot
    else
        if not earliestIdx or earliestUntil >= untilAt then
            return
        end
        slot = wireSpots[earliestIdx]
    end
    slot.x = px
    slot.y = py
    slot.z = pz
    slot.untilAt = untilAt
end

-- Gently steers a walking bot laterally away from known barbed wire spots within 2.6 m ahead.
-- Prunes expired entries into wirePool in place so stale spots are not re-scanned.
-- Returns (ndx, ndz, avoided).
function LocalNav.WireAvoidSteer(feet, dx, dz)
    local n = #wireSpots
    if n == 0 or not feet then
        return dx, dz, false
    end
    local now = Clock.now
    local fx, fy, fz = feet.x, feet.y, feet.z
    local pushX, pushZ = 0.0, 0.0
    local hit = false
    local i = 1
    while i <= n do
        local w = wireSpots[i]
        if not (w.untilAt > now) then
            wirePool[#wirePool + 1] = w
            if i < n then
                wireSpots[i] = wireSpots[n]
            end
            wireSpots[n] = nil
            n = n - 1
        else
            if math.abs(w.y - fy) <= WIRE_Y_TOL then
                local rx, rz = w.x - fx, w.z - fz
                local d2 = rx * rx + rz * rz
                if d2 > 0.01 and d2 < 6.76 then -- 2.6 m radius
                    local d = math.sqrt(d2)
                    local ahead = (rx * dx + rz * dz) / d
                    if ahead > 0.15 or d < 1.6 then
                        local weight = (2.6 - d) / 2.6
                        -- Lateral side away from wire center + slight outward push
                        local side = (dx * rz - dz * rx) >= 0 and -1.0 or 1.0
                        pushX = pushX + (-dz * side * 0.85 - (rx / d) * 0.45) * weight
                        pushZ = pushZ + (dx * side * 0.85 - (rz / d) * 0.45) * weight
                        hit = true
                    end
                end
            end
            i = i + 1
        end
    end
    if not hit then
        return dx, dz, false
    end
    local nx, nz = dx + pushX, dz + pushZ
    local nl = math.sqrt(nx * nx + nz * nz)
    if nl < 1e-3 then
        return dx, dz, false
    end
    Stats.Add("navWireAvoids")
    return nx / nl, nz / nl, true
end

local function stampLazyLayer(layersByTeam, team, x, z, weight, lambda, maxVal)
    if not team then
        return
    end
    local grid = layersByTeam[team]
    if not grid then
        grid = {}
        layersByTeam[team] = grid
    end
    local now = Clock.now
    local cx = math.floor(x * INV_INF_CELL)
    local cz = math.floor(z * INV_INF_CELL)
    local w = weight or 1.0
    for i = 1, 9 do
        local key = (cx + INF_KERNEL_DX[i]) * GRID_STRIDE + (cz + INF_KERNEL_DZ[i])
        local add = w * INF_KERNEL_W[i]
        local cell = grid[key]
        if cell then
            local age = now - cell.t
            local prev = age > 0 and (cell.v * math.exp(-lambda * age)) or cell.v
            cell.v = math.min(maxVal, prev + add)
            cell.t = now
        else
            grid[key] = { v = math.min(maxVal, add), t = now }
        end
    end
end

local function sampleLazyLayer(layersByTeam, team, x, z, lambda)
    local grid = team and layersByTeam[team]
    if not grid then
        return 0.0
    end
    local key = math.floor(x * INV_INF_CELL) * GRID_STRIDE + math.floor(z * INV_INF_CELL)
    local cell = grid[key]
    if not cell then
        return 0.0
    end
    local age = Clock.now - cell.t
    if age < 0 then
        return cell.v
    end
    local val = cell.v * math.exp(-lambda * age)
    if val < 0.02 then
        grid[key] = nil
        return 0.0
    end
    return val
end

local function sampleCrowdLayer(team, x, z, squadId, selfCx, selfCz)
    local grid = team and infCrowd[team]
    if not grid then
        return 0.0
    end
    local gx = math.floor(x * INV_INF_CELL)
    local gz = math.floor(z * INV_INF_CELL)
    local key = gx * GRID_STRIDE + gz
    local val = grid[key] or 0.0
    if squadId and squadId > 0 then
        local bySq = infSquadCrowd[team]
        local sqGrid = bySq and bySq[squadId]
        if sqGrid then
            val -= sqGrid[key] or 0.0
        end
    elseif selfCx ~= nil and selfCz ~= nil then
        local ddx = math.abs(gx - selfCx)
        local ddz = math.abs(gz - selfCz)
        if ddx == 0 and ddz == 0 then
            val -= INF_KERNEL_W[1]
        elseif ddx <= 1 and ddz <= 1 then
            val -= (ddx + ddz == 1) and INF_KERNEL_W[2] or INF_KERNEL_W[6]
        end
    end
    return val > 0.0 and val or 0.0
end

-- Ephemeral runtime memory of recent bot deaths & choke long-stucks (100% online, zero pre-baked waypoints).
-- Online flanking uses this to steer squads around active meat-grinders on any map.
function LocalNav.NoteDangerSpot(team, pos, weight)
    if not team or not pos then
        return
    end
    local rec = dangerSpots[team]
    if not rec then
        rec = { next = 1, list = {} }
        dangerSpots[team] = rec
    end
    local idx = rec.next
    rec.list[idx] = { x = pos.x, z = pos.z, at = Clock.now, w = weight or 1.0 }
    rec.next = (idx % DANGER_CAP) + 1
    stampLazyLayer(infThreat, team, pos.x, pos.z, weight or 1.0, INF_THREAT_LAMBDA, INF_MAX_VALUE)
end

-- Records a repeated stuck pocket or chokepoint into the sparse tactical influence grid so teammates detour around it.
function LocalNav.NoteChokeSpot(team, pos, weight)
    if not team or not pos then
        return
    end
    stampLazyLayer(infChoke, team, pos.x, pos.z, weight or 1.0, INF_CHOKE_LAMBDA, INF_MAX_VALUE)
end

-- Samples combined tactical pressure (friendly crowd excluding self/own squad + enemy threat + stuck chokes) along 3 points of a corridor (O(3)).
-- notFromFeet: the corridor doesn't start at the bot (a second leg), so a squadless bot's own stamp isn't taken off at a.
function LocalNav.CorridorPressure(team, ax, az, bx, bz, bot, notFromFeet)
    if not team then
        return 0.0, 0.0, 0.0, 0.0
    end
    local squadId = (bot and bot.player and bot.player.squadId) or 0
    local selfCx = (bot and squadId == 0 and not notFromFeet) and math.floor(ax * INV_INF_CELL) or nil
    local selfCz = (bot and squadId == 0 and not notFromFeet) and math.floor(az * INV_INF_CELL) or nil
    local crowdSum, threatSum, chokeSum = 0.0, 0.0, 0.0
    for k = 1, 3 do
        local t = k * 0.25
        local px = ax + (bx - ax) * t
        local pz = az + (bz - az) * t
        crowdSum += sampleCrowdLayer(team, px, pz, squadId, selfCx, selfCz)
        threatSum += sampleLazyLayer(infThreat, team, px, pz, INF_THREAT_LAMBDA)
        chokeSum += sampleLazyLayer(infChoke, team, px, pz, INF_CHOKE_LAMBDA)
    end
    local crowd = crowdSum / 3.0
    local threat = threatSum / 3.0
    local choke = chokeSum / 3.0
    local total = crowd * 0.65 + threat * 1.9 + choke * 1.5
    return total, crowd, threat, choke
end

-- Decaying danger heat at (x, z) within `radius` metres for `team` (O(32) scalar loop, called only on flank picks).
local function dangerHeat(team, x, z, radius)
    local rec = team and dangerSpots[team]
    if not rec then
        return 0.0
    end
    local now = Clock.now
    local r = radius or 30.0
    local r2 = r * r
    local heat = 0.0
    local list = rec.list
    for i = 1, #list do
        local s = list[i]
        local age = now - s.at
        if age >= 0 and age < DANGER_TTL then
            local dx = x - s.x
            local dz = z - s.z
            local d2 = dx * dx + dz * dz
            if d2 < r2 then
                local distFrac = 1.0 - math.sqrt(d2) / r
                local timeFrac = 1.0 - (age / DANGER_TTL)
                heat = heat + (s.w or 1.0) * distFrac * timeFrac
            end
        end
    end
    return heat
end

-- Returns the tick's cached living on-foot entries for `team` (read-only, zero allocation).
function LocalNav.AlivePeers(team)
    return team and aliveTeamEntries[team] or nil
end

-- Friendly infantry density heat around (x, z) within `radius` metres (O(<=32) scalar loop, zero raycasts).
-- Used by online flanking to spread squads across parallel streets/tunnels instead of piling into one corridor.
function LocalNav.CrowdHeat(team, x, z, radius, excludeId)
    if not team then
        return 0.0
    end
    local list = aliveTeamEntries[team]
    if not list then
        local snap = refreshTeamSnapshot(team)
        list = snap and snap.entries
    end
    if not list or #list == 0 then
        return 0.0
    end
    local r = radius or 18.0
    local r2 = r * r
    local heat = 0.0
    for i = 1, #list do
        local s = list[i]
        if s.id ~= excludeId then
            local dx = x - s.x
            local dz = z - s.z
            local d2 = dx * dx + dz * dz
            if d2 < r2 then
                heat = heat + (1.0 - math.sqrt(d2) / r)
            end
        end
    end
    return heat
end

-- Map-agnostic, zero-prebake online multi-probe flank picker.
-- Scales automatically from compact CQB/tunnel maps to vast open desert/island maps using runtime `avgFlagSpacing`,
-- tests up to 3 online NavMesh:Snap candidates (early-exiting on the first clean uncrowded candidate), and routes
-- around BOTH ephemeral live kill-zones (DangerHeat) AND packed friendly corridors (CrowdHeat).
-- Returns: flankPos (vector), lateralOut (number), side (-1|1) or nil.
function LocalNav.PickOnlineFlank(bot, feet, goalPos, team, avgFlagSpacing, allowShort)
    if not feet or not goalPos or not NavMesh or not NavMesh.Snap then
        return nil
    end
    local dx = goalPos.x - feet.x
    local dz = goalPos.z - feet.z
    local dist = math.sqrt(dx * dx + dz * dz)
    local minDist = allowShort and FLANK_SHORT_MIN_DIST or FLANK_BASE_MIN_DIST
    if dist <= minDist then
        return nil
    end
    local ux, uz = dx / dist, dz / dist
    local mapScale = clamp((avgFlagSpacing or 90.0) / 90.0, 0.68, 1.55)
    local squadId = (bot and bot.player and bot.player.squadId) or 0
    local myId = (bot and bot.player and bot.player.id) or nil
    local side
    if squadId > 0 then
        local wingSplit = (type(myId) == "number" and (myId % 3 == 0)) and 1 or 0
        side = ((squadId + wingSplit) % 2 == 0) and 1 or -1
    else
        side = math.random() < 0.5 and -1 or 1
    end
    local latFrac = allowShort and FLANK_HIGH_LAT_FRAC or FLANK_LAT_FRAC
    local latMax = allowShort and FLANK_HIGH_LAT_MAX or FLANK_LAT_MAX
    local latBase = clamp(dist * latFrac * (0.80 + 0.20 * mapScale), 13.0, latMax * mapScale)
    local jitter = 0.82 + math.random() * 0.34
    local snapMax = 15.5
    -- Anchor snap query near the lower/reachable floor on multi-story maps so tunnels do not pull flanks onto roofs.
    local midY = math.abs(feet.y - goalPos.y) <= 6.0 and (math.min(feet.y, goalPos.y) + 0.5)
        or ((feet.y + goalPos.y) * 0.5)
    local crowdR = clamp(18.0 * mapScale, 14.0, 26.0)

    local bestMesh, bestOut, bestSide, bestScore, bestHeat, bestCrowd = nil, 0, side, -1e9, 0, 0
    local probe1Heat, probe1Crowd = 0.0, 0.0

    for probe = 1, 3 do
        local pSide, pLat, pFrac
        if probe == 1 then
            pSide, pLat, pFrac = side, latBase * jitter, 0.44
        elseif probe == 2 then
            -- Fallback 1: shallower alternate-depth lane (clears tight mountain/subway walls)
            pSide, pLat, pFrac = side, latBase * 0.61 * jitter, 0.59
        else
            -- Fallback 2: opposite flank lane (bypasses blocked side, kill-zone, or friendly traffic jam)
            pSide, pLat, pFrac = -side, latBase * 0.85 * jitter, 0.44
        end

        local out = pLat * pSide
        local qx = feet.x + ux * (dist * pFrac) - uz * out
        local qz = feet.z + uz * (dist * pFrac) + ux * out
        local query = (vector and vector.create) and vector.create(qx, midY, qz) or { x = qx, y = midY, z = qz }
        local onMesh = NavMesh:Snap(query)
        if onMesh then
            local snapD = flatDist(onMesh.x, onMesh.z, qx, qz)
            local outside = Game and Game.IsOutsideCombatArea and Game:IsOutsideCombatArea(onMesh, team) or false
            local badFlank = BadGoals and BadGoals.Near and BadGoals.Near(onMesh) or false
            local deepWater = Water and Water.IsDeep and Water.IsDeep(onMesh) or false
            if snapD < snapMax and not outside and not badFlank and not deepWater then
                -- Geometric progress sanity: ensure snapped point stays between start and goal with real lateral offset.
                local along = (onMesh.x - feet.x) * ux + (onMesh.z - feet.z) * uz
                local latActual = math.abs((onMesh.x - feet.x) * (-uz) + (onMesh.z - feet.z) * ux)
                local minLat = (allowShort and dist < FLANK_SHORT_LAT_DIST) and FLANK_SHORT_MIN_LAT or FLANK_BASE_MIN_LAT
                local reachableOk = along > dist * 0.12 and along < dist * 0.88 and latActual >= minLat
                if reachableOk and NavMesh and NavMesh.IsReachable ~= nil then
                    local r1, m1 = NavMesh:IsReachable(feet, onMesh)
                    if m1 == true and not r1 then
                        reachableOk = false
                    else
                        local r2, m2 = NavMesh:IsReachable(onMesh, goalPos)
                        if m2 == true and not r2 then
                            reachableOk = false
                        end
                    end
                end
                if reachableOk then
                    local dangerR = clamp(30.0 * mapScale, 26.0, 52.0)
                    local midHeat = dangerHeat(team, (onMesh.x + goalPos.x) * 0.5, (onMesh.z + goalPos.z) * 0.5, dangerR)
                    local heat = dangerHeat(team, onMesh.x, onMesh.z, dangerR) + midHeat * 0.65
                    local midCrowd = LocalNav.CrowdHeat(team, (feet.x + onMesh.x) * 0.5, (feet.z + onMesh.z) * 0.5, crowdR, myId)
                    local crowd = LocalNav.CrowdHeat(team, onMesh.x, onMesh.z, crowdR, myId) + midCrowd * 0.5
                    -- Add modular sparse influence layers (2 Hz friendly density + decaying threat + stuck chokes).
                    local _, leg1Crowd, leg1T, leg1K = LocalNav.CorridorPressure(team, feet.x, feet.z, onMesh.x, onMesh.z, bot)
                    local _, leg2Crowd, leg2T, leg2K = LocalNav.CorridorPressure(team, onMesh.x, onMesh.z, goalPos.x, goalPos.z, bot, true)
                    local chokePen = leg1K + leg2K
                    heat = heat + (leg1T + leg2T) * 0.55 + chokePen * 0.70
                    crowd = crowd + (leg1Crowd + leg2Crowd) * 0.25
                    if probe == 1 then
                        probe1Heat = heat
                        probe1Crowd = crowd
                    end
                    local sc = latActual * 0.55 - snapD * 1.15 - heat * 36.0 - crowd * 10.5 - (probe - 1) * 3.0
                    if sc > bestScore then
                        bestScore = sc
                        bestMesh, bestOut, bestSide, bestHeat, bestCrowd = onMesh, out, pSide, heat, crowd
                    end
                    -- Fast path: first probe snapped cleanly with low danger and low friendly crowd -> skip extra snaps.
                    if probe == 1 and heat <= 0.05 and crowd < FLANK_CROWD_FAST_EXIT and snapD <= 5.0 then
                        break
                    end
                end
            end
        end
    end

    if bestMesh then
        if probe1Heat > 0.20 and bestHeat + 0.15 < probe1Heat then
            Stats.Add("navDangerAvoided")
        end
        if probe1Crowd >= FLANK_CROWD_STAT_MIN and bestCrowd + FLANK_CROWD_IMPROVE_MIN < probe1Crowd then
            Stats.Add("navCrowdFlanks")
        end
        return bestMesh, bestOut, bestSide
    end
    return nil
end

-- Builds a 4 m x 4 m 2D spatial hash over the tick's living soldiers once per perception snapshot (30 Hz),
-- replacing O(N^2) full-server loops in Bot:ApplySeparation with O(1) 3x3 cell lookups.
function LocalNav.UpdateAliveGrid(alive)
    if not alive or #alive == 0 then
        aliveGrid = nil
        aliveTeamEntries = {}
        return
    end
    local buckets = {}
    local byTeam = {}
    for i = 1, #alive do
        local other = alive[i]
        if not other.inVehicle then
            local p = other.position
            if p then
                local px, py, pz = p.x, p.y, p.z
                local key = math.floor(px * INV_GRID_CELL) * GRID_STRIDE + math.floor(pz * INV_GRID_CELL)
                local entry = {
                    id = other.id,
                    x = px,
                    y = py,
                    z = pz,
                    squadId = other.player ~= nil and other.player.squadId or 0,
                    isHuman = other.player ~= nil and other.player.onlineId ~= 0,
                }
                local b = buckets[key]
                if not b then
                    buckets[key] = { entry }
                else
                    b[#b + 1] = entry
                end
                local t = other.team or (other.player and other.player.teamId)
                if t then
                    local tl = byTeam[t]
                    if not tl then
                        byTeam[t] = { entry }
                    else
                        tl[#tl + 1] = entry
                    end
                end
            end
        end
    end
    aliveGrid = { buckets = buckets, at = Clock.now }
    aliveTeamEntries = byTeam

    -- Update coarse 12 m friendly density influence layer at 2 Hz using 3x3 kernel splatting (reuse tables via clearTable).
    if Clock.now - infCrowdAt >= INF_CROWD_PERIOD then
        infCrowdAt = Clock.now
        for _, grid in pairs(infCrowd) do
            clearTable(grid)
        end
        for _, bySq in pairs(infSquadCrowd) do
            for _, sqGrid in pairs(bySq) do
                clearTable(sqGrid)
            end
        end
        for tid, list in pairs(byTeam) do
            local grid = infCrowd[tid]
            if not grid then
                grid = {}
                infCrowd[tid] = grid
            end
            local bySq = infSquadCrowd[tid]
            if not bySq then
                bySq = {}
                infSquadCrowd[tid] = bySq
            end
            for i = 1, #list do
                local e = list[i]
                local cx = math.floor(e.x * INV_INF_CELL)
                local cz = math.floor(e.z * INV_INF_CELL)
                local sqId = e.squadId or 0
                local sqGrid = nil
                if sqId > 0 then
                    sqGrid = bySq[sqId]
                    if not sqGrid then
                        sqGrid = {}
                        bySq[sqId] = sqGrid
                    end
                end
                for k = 1, 9 do
                    local key = (cx + INF_KERNEL_DX[k]) * GRID_STRIDE + (cz + INF_KERNEL_DZ[k])
                    local w = INF_KERNEL_W[k]
                    grid[key] = (grid[key] or 0.0) + w
                    if sqGrid then
                        sqGrid[key] = (sqGrid[key] or 0.0) + w
                    end
                end
            end
        end
    end
end

-- Computes reciprocal separation push from nearby living soldiers using the shared 4 m spatial grid
-- (falls back to linear scan when UpdateAliveGrid wasn't called).
function LocalNav.ComputeSeparationPush(bot, feet, space, alive)
    local myId = bot.player.id
    local fx, fy, fz = feet.x, feet.y, feet.z
    local spaceSq = space * space
    local pushX, pushZ, nearestSq, yieldAhead = 0.0, 0.0, math.huge, false

    local grid = aliveGrid
    if grid then
        local buckets = grid.buckets
        local cx = math.floor(fx * INV_GRID_CELL)
        local cz = math.floor(fz * INV_GRID_CELL)
        for gx = cx - 1, cx + 1 do
            local row = gx * GRID_STRIDE
            for gz = cz - 1, cz + 1 do
                local bucket = buckets[row + gz]
                if bucket then
                    for i = 1, #bucket do
                        local o = bucket[i]
                        if o.id ~= myId and math.abs(o.y - fy) <= 2.0 then
                            local dx, dz = fx - o.x, fz - o.z
                            local d2 = dx * dx + dz * dz
                            if d2 < nearestSq then
                                nearestSq = d2
                            end
                            if d2 > 1e-6 and d2 < spaceSq then
                                local d = math.sqrt(d2)
                                local strength = (space - d) / space
                                local invD = strength / d
                                pushX = pushX + dx * invD
                                pushZ = pushZ + dz * invD
                                if o.isHuman or myId < o.id then
                                    yieldAhead = true
                                end
                            end
                        end
                    end
                end
            end
        end
        local nearest = nearestSq < math.huge and math.sqrt(nearestSq) or math.huge
        return pushX, pushZ, nearest, yieldAhead
    end

    if alive then
        for i = 1, #alive do
            local other = alive[i]
            local p = other.position
            if other.id ~= myId and not other.inVehicle and math.abs(p.y - fy) <= 2.0 then
                local dx, dz = fx - p.x, fz - p.z
                local d2 = dx * dx + dz * dz
                if d2 < nearestSq then
                    nearestSq = d2
                end
                if d2 > 1e-6 and d2 < spaceSq then
                    local d = math.sqrt(d2)
                    local strength = (space - d) / space
                    local invD = strength / d
                    pushX = pushX + dx * invD
                    pushZ = pushZ + dz * invD
                    if (other.player and other.player.onlineId ~= 0) or myId < other.id then
                        yieldAhead = true
                    end
                end
            end
        end
    end
    local nearest = nearestSq < math.huge and math.sqrt(nearestSq) or math.huge
    return pushX, pushZ, nearest, yieldAhead
end

-- 1. 4-State Non-Polluting Stuck Classifier.
-- Returns: kind ("traffic" | "door_leaf" | "cliff" | "blocked"), yieldSide (-1 or +1 when kind == "traffic"), blockerId, blockerIsHuman.
function LocalNav.ClassifyStuck(bot, feet, dx, dz, goalDy)
    -- (a) Check for a friendly soldier directly ahead on the same floor (doorway/corridor traffic jam).
    local player = bot and bot.player
    local team = player and player.teamId
    local selfId = (player and player.id) or 0
    if team then
        local snap = refreshTeamSnapshot(team)
        local buckets = snap.buckets
        local fx, fy, fz = feet.x, feet.y, feet.z
        local cx = math.floor(fx * INV_GRID_CELL)
        local cz = math.floor(fz * INV_GRID_CELL)
        local bestD2 = TRAFFIC_DIST * TRAFFIC_DIST
        local blockerCross = 0.0
        local blockerId = 0
        local blockerAlign = 0.0
        local blockerIsHuman = false
        local found = false
        for gx = cx - 1, cx + 1 do
            local row = gx * GRID_STRIDE
            for gz = cz - 1, cz + 1 do
                local bucket = buckets[row + gz]
                if bucket then
                    for i = 1, #bucket do
                        local m = bucket[i]
                        if m.id ~= selfId and math.abs(m.y - fy) <= MAX_FLOOR_DY then
                            local rx = m.x - fx
                            local rz = m.z - fz
                            local d2 = rx * rx + rz * rz
                            if d2 > 1e-4 and d2 < bestD2 then
                                local d = math.sqrt(d2)
                                local dot = (rx * dx + rz * dz) / d
                                if dot >= TRAFFIC_COS then
                                    bestD2 = d2
                                    blockerCross = dx * rz - dz * rx
                                    blockerId = m.id
                                    blockerAlign = dx * m.fx + dz * m.fz
                                    blockerIsHuman = m.isHuman == true
                                    found = true
                                end
                            end
                        end
                    end
                end
            end
        end
        if found then
            -- Steer away from blocker's side; on exact head-on both keep right (opposite world sides),
            -- on same-direction overtaking split deterministically by player.id.
            local yieldSide
            if math.abs(blockerCross) > 0.15 then
                yieldSide = blockerCross > 0 and -1 or 1
            elseif blockerAlign < -0.3 then
                yieldSide = -1
            else
                yieldSide = (selfId < blockerId) and 1 or -1
            end
            Stats.Add("navTrafficYields")
            return "traffic", yieldSide, blockerId, blockerIsHuman
        end
    end

    -- (b) Standing inside/against a doorway: never poison a door with NavMesh:MarkObstacle.
    if Doors and Doors.Near and Doors.Near(feet, 2.0) then
        Stats.Add("navDoorBlocksAvoided")
        return "door_leaf", 0
    end

    -- (c) Steep vertical mismatch with target/waypoint: handle via drop-vault/repath, not flat obstacle marking.
    if goalDy and (goalDy > 1.75 or goalDy < -2.20) then
        return "cliff", 0
    end

    -- (d) Confirmed static obstruction.
    return "blocked", 0
end

local function evalDoorAxis(fx, fz, goalX, goalZ, dpx, dpz, nx, nz)
    local fAlong = (fx - dpx) * nx + (fz - dpz) * nz
    local gAlong = (goalX - dpx) * nx + (goalZ - dpz) * nz
    local fLat = (fx - dpx) * (-nz) + (fz - dpz) * nx
    local gLat = (goalX - dpx) * (-nz) + (goalZ - dpz) * nx
    -- Crossing: feet and goal are on opposite sides of the door plane and the segment passes near the jamb.
    if (fAlong * gAlong) < -0.15 and math.abs(fAlong) < 2.65 then
        local t = math.abs(fAlong) / (math.abs(fAlong) + math.abs(gAlong) + 1e-4)
        local crossLat = fLat + (gLat - fLat) * t
        if math.abs(crossLat) <= 1.25 then
            return true, fAlong, fLat, gAlong
        end
    end
    return false, 0, 0, 0
end

-- 2. Doorway Centerline Threading.
-- When a bot's line to (goalX, goalZ) crosses a nearby door, aligns the bot through the door's centerline axis
-- (`door.position +/- normal * DOOR_STANDOFF`) so it walks straight through instead of snagging on the frame.
-- Returns adjusted (targetX, targetZ, active, nearDoor).
function LocalNav.DoorCenterlineTarget(feet, goalX, goalZ, goalY)
    if not Doors or not Doors.NearestInfo then
        return goalX, goalZ, false, false
    end
    local door = Doors.NearestInfo(feet, DOOR_GUIDE_RANGE)
    if not door or (not door.x and not door.position) then
        return goalX, goalZ, false, false
    end
    local dpx = door.x or door.position.x
    local dpy = door.y or door.position.y
    local dpz = door.z or door.position.z
    local fx, fy, fz = feet.x, feet.y, feet.z
    local nearDoor = ((dpx - fx) * (dpx - fx) + (dpz - fz) * (dpz - fz)) <= (2.2 * 2.2)
    if math.abs(dpy - fy) > 2.2 then
        return goalX, goalZ, false, nearDoor
    end
    if goalY and math.abs(goalY - dpy) > 2.5 then
        return goalX, goalZ, false, nearDoor
    end
    -- Don't override when already right at the final goal next to the door.
    if flatDistSq(fx, fz, goalX, goalZ) < 1.44 then
        return goalX, goalZ, false, nearDoor
    end

    -- Pick the axis (door forward vs orthogonal) that actually separates feet and goal across the doorway.
    local ax, az = door.fx or 0.0, door.fz or 1.0
    local al = math.sqrt(ax * ax + az * az)
    if al < 1e-3 then
        return goalX, goalZ, false, nearDoor
    end
    ax, az = ax / al, az / al

    local ok, fAlong, fLat, gAlong = evalDoorAxis(fx, fz, goalX, goalZ, dpx, dpz, ax, az)
    local nx, nz = ax, az
    if not ok then
        local ox, oz = -az, ax
        ok, fAlong, fLat, gAlong = evalDoorAxis(fx, fz, goalX, goalZ, dpx, dpz, ox, oz)
        if ok then
            nx, nz = ox, oz
        end
    end
    if not ok then
        return goalX, goalZ, false, nearDoor
    end

    local exitSign = gAlong >= 0 and 1.0 or -1.0
    -- Approaching off-center before the threshold: aim at the entry centerline first; if that point is already
    -- within 0.65 m of feet, switch straight to the exit centerline so Steering never stalls inside its < 0.5 m gate.
    local tx, tz
    if math.abs(fAlong) > 0.65 and math.abs(fLat) > DOOR_ENTRY_LAT then
        local entrySign = -exitSign
        local off = math.min(DOOR_STANDOFF, math.abs(fAlong) * 0.75)
        tx = dpx + nx * (entrySign * off)
        tz = dpz + nz * (entrySign * off)
        if flatDistSq(fx, fz, tx, tz) < DOOR_ENTRY_SWITCH_SQ then
            tx = dpx + nx * (exitSign * DOOR_STANDOFF)
            tz = dpz + nz * (exitSign * DOOR_STANDOFF)
        end
    else
        tx = dpx + nx * (exitSign * DOOR_STANDOFF)
        tz = dpz + nz * (exitSign * DOOR_STANDOFF)
    end
    if flatDistSq(fx, fz, tx, tz) < DOOR_EXIT_DONE_SQ then
        return goalX, goalZ, false, true
    end
    Stats.Add("navDoorAligns")
    return tx, tz, true, true
end

-- 3. Lightweight 2D Reciprocal Friendly Separation (ORCA-style shoulder yield).
-- Gently biases desired unit direction (dx, dz) around close same-floor teammates with deterministic head-on
-- tie-breaking by player.id so two bots in a tunnel pass cleanly without ping-ponging.
-- Returns: outDx, outDz, yielded (bool), speedScale (0.65..1.0).
function LocalNav.ApplyFriendlyYield(bot, feet, dx, dz, nearDoor)
    local player = bot and bot.player
    local team = player and player.teamId
    local selfId = (player and player.id) or 0
    if not team then
        return dx, dz, false, 1.0
    end

    local snap = refreshTeamSnapshot(team)
    local buckets = snap.buckets
    local fx, fy, fz = feet.x, feet.y, feet.z
    local cx = math.floor(fx * INV_GRID_CELL)
    local cz = math.floor(fz * INV_GRID_CELL)
    local radius = nearDoor and ORCA_DOOR_RADIUS or ORCA_RADIUS
    local r2 = radius * radius
    local rxSum, rzSum = 0.0, 0.0
    local yielded = false
    local speedScale = 1.0
    local now = Clock.now

    -- Active doorway flow wave (team-scoped zero-alloc cell lookup): teammates moving with the wave win right-of-way.
    local doorCellKey = nearDoor and (cx * GRID_STRIDE + cz) or nil
    local teamFlow = doorFlow[team]
    local activeFlow = doorCellKey and teamFlow and teamFlow[doorCellKey] or nil
    local hasFlow = activeFlow ~= nil and (now - activeFlow.at) < DOOR_FLOW_TTL
    local selfWithFlow = hasFlow and ((dx * activeFlow.fx + dz * activeFlow.fz) > 0.45) or false
    local selfYieldedDoor = false

    -- Left perpendicular of travel direction (dx, dz)
    local lx, lz = -dz, dx

    for gx = cx - 1, cx + 1 do
        local row = gx * GRID_STRIDE
        for gz = cz - 1, cz + 1 do
            local bucket = buckets[row + gz]
            if bucket then
                for i = 1, #bucket do
                    local m = bucket[i]
                    if m.id ~= selfId and math.abs(m.y - fy) <= MAX_FLOOR_DY then
                        local ox = m.x - fx
                        local oz = m.z - fz
                        local d2 = ox * ox + oz * oz
                        if d2 > 1e-4 and d2 < r2 then
                            local d = math.sqrt(d2)
                            local ahead = (ox * dx + oz * dz) / d
                            -- Only yield to teammates ahead or right alongside (ignore teammates trailing behind).
                            if ahead > -0.15 then
                                local weight = (radius - d) / radius
                                local lat = (ox * lx + oz * lz) / d
                                local headOn = (dx * m.fx + dz * m.fz) < -0.35
                                local sideSign
                                if headOn and math.abs(lat) < 0.48 then
                                    -- Asymmetric right-hand rule bias across a wide head-on band breaks symmetric corridor/door freeze.
                                    sideSign = -1.0
                                elseif math.abs(lat) > 0.18 then
                                    -- Push away from the side the teammate occupies.
                                    sideSign = lat > 0 and -1.0 or 1.0
                                else
                                    -- Same-direction overtaking: deterministic left/right split by player.id.
                                    sideSign = (selfId < m.id) and 1.0 or -1.0
                                end

                                local push = weight * (nearDoor and ORCA_DOOR_PUSH or ORCA_OPEN_PUSH)
                                if nearDoor then
                                    local otherWithFlow = hasFlow and ((m.fx * activeFlow.fx + m.fz * activeFlow.fz) > 0.45) or false
                                    local otherHasPriority
                                    if otherWithFlow ~= selfWithFlow then
                                        otherHasPriority = otherWithFlow
                                    else
                                        otherHasPriority = (selfId > m.id)
                                    end
                                    if headOn and otherHasPriority and d < 1.75 then
                                        -- Head-on chokepoint pre-threshold yield: lower-priority bot steps aside and pauses
                                        -- briefly so the higher-priority flow clears the doorframe/stair cleanly.
                                        push = push * 1.40
                                        local doorScale = d < 1.25 and 0.35 or 0.55
                                        if doorScale < speedScale then
                                            speedScale = doorScale
                                        end
                                        selfYieldedDoor = true
                                    elseif headOn and not otherHasPriority then
                                        -- Higher-priority head-on bot holds a tighter centerline through the chokepoint.
                                        push = push * 0.45
                                    elseif not headOn and d < 1.30 and ahead > 0.68 and selfId > m.id then
                                        -- Same-direction file: mild spacing ease only (avoid braking squads on stairs).
                                        speedScale = math.min(speedScale, 0.72)
                                    end
                                end

                                rxSum = rxSum + lx * (sideSign * push)
                                rzSum = rzSum + lz * (sideSign * push)
                                yielded = true
                            end
                        end
                    end
                end
            end
        end
    end

    -- Refresh active doorway flow wave when punching through without yielding (isolated per team).
    if doorCellKey and not selfYieldedDoor then
        if not teamFlow then
            teamFlow = {}
            doorFlow[team] = teamFlow
        end
        local flow = teamFlow[doorCellKey]
        if flow then
            flow.fx, flow.fz, flow.at = dx, dz, now
        else
            teamFlow[doorCellKey] = { fx = dx, fz = dz, at = now }
        end
    end
    if selfYieldedDoor and speedScale <= 0.56 then
        Stats.Add("navDoorPreYields")
    end

    if not yielded then
        return dx, dz, false, 1.0
    end

    local nx = dx + rxSum
    local nz = dz + rzSum
    local nl = math.sqrt(nx * nx + nz * nz)
    if nl < 1e-3 then
        return dx, dz, false, speedScale
    end
    nx, nz = nx / nl, nz / nl

    -- Clamp max steering deflection to +/-55 deg so friendly yield never reverses a bot into a wall.
    local dot = nx * dx + nz * dz
    if dot < 0.57 then
        local cross = dx * nz - dz * nx
        local s = cross >= 0 and 0.819 or -0.819
        nx = dx * 0.573 - dz * s
        nz = dx * s + dz * 0.573
    end

    Stats.Add("navOrcaYields")
    return nx, nz, true, speedScale
end

-- 3b. 12-Slot Context Steering Detour with Danger Masking and Sub-Slot Parabolic Gradient Interpolation
-- (Andrew Fray, Game AI Pro 2). Invoked only when the straight chest probe is blocked; zero per-call heap allocations.
-- Returns: outDx, outDz, detourYaw, found (bool).
function LocalNav.ContextDetour(state, feet, dx, dz, probeLen, probeFn, nearDoor, bot)
    local now = Clock.now
    local fx, fy, fz = feet.x, feet.y, feet.z
    local hasPrev = state ~= nil and state.lastDetourYaw ~= nil and (now - (state.lastDetourAt or -1e9)) < 2.2
    local prevYaw = hasPrev and state.lastDetourYaw or 0.0

    -- 1. Interest Map (goal alignment + detour hysteresis) and initial Danger Map (slot 1 is already known blocked).
    for i = 1, CTX_SLOTS do
        local goalInt = CTX_COS[i] > 0.0 and CTX_COS[i] or (CTX_COS[i] > -0.55 and 0.08 or 0.02)
        local hyst = 0.0
        if hasPrev then
            local hc = math.cos(CTX_ANGLES[i] - prevYaw)
            if hc > 0.0 then
                hyst = 0.22 * hc
            end
        end
        CTX_INT[i] = goalInt + hyst
        CTX_DNG[i] = 0.0
        CTX_PROBED[i] = false
    end
    CTX_DNG[1] = 1.0
    CTX_PROBED[1] = true
    -- Soft shoulder danger spill from blocked dead-ahead obstacle into +/-30 deg slots.
    CTX_DNG[2] = 0.22
    CTX_DNG[12] = 0.22

    -- 2. Zero-ray Danger Projection from known nearby barbed wire spots.
    for i = 1, #wireSpots do
        local w = wireSpots[i]
        if w and w.untilAt > now and math.abs(w.y - fy) <= MAX_FLOOR_DY then
            local ox, oz = w.x - fx, w.z - fz
            local d2 = ox * ox + oz * oz
            if d2 > 1e-4 and d2 < 20.25 then -- within 4.5 m
                local d = math.sqrt(d2)
                -- Transform wire offset into goal-aligned local frame: forward = (dx, dz), left = (-dz, dx).
                local locFwd = (ox * dx + oz * dz) / d
                local locLeft = (ox * (-dz) + oz * dx) / d
                local prox = clamp((4.5 - d) / 4.5, 0.0, 1.0)
                for s = 2, CTX_SLOTS do
                    local align = CTX_COS[s] * locFwd + CTX_SIN[s] * locLeft
                    if align > 0.25 then
                        local wd = prox * align * 0.90
                        if wd > CTX_DNG[s] then
                            CTX_DNG[s] = wd
                        end
                    end
                end
            end
        end
    end

    -- 3. Zero-ray Danger Projection from close same-floor teammates.
    local player = bot and bot.player
    local team = player and player.teamId
    local selfId = (player and player.id) or 0
    if team then
        local snap = refreshTeamSnapshot(team)
        local buckets = snap.buckets
        local cx = math.floor(fx * INV_GRID_CELL)
        local cz = math.floor(fz * INV_GRID_CELL)
        for gx = cx - 1, cx + 1 do
            local row = gx * GRID_STRIDE
            for gz = cz - 1, cz + 1 do
                local bucket = buckets[row + gz]
                if bucket then
                    for bi = 1, #bucket do
                        local m = bucket[bi]
                        if m.id ~= selfId and math.abs(m.y - fy) <= MAX_FLOOR_DY then
                            local ox, oz = m.x - fx, m.z - fz
                            local d2 = ox * ox + oz * oz
                            if d2 > 1e-4 and d2 < 6.25 then -- within 2.5 m
                                local d = math.sqrt(d2)
                                local locFwd = (ox * dx + oz * dz) / d
                                local locLeft = (ox * (-dz) + oz * dx) / d
                                local prox = clamp((2.5 - d) / 2.5, 0.0, 1.0) * (nearDoor and 0.55 or 0.72)
                                for s = 2, CTX_SLOTS do
                                    local align = CTX_COS[s] * locFwd + CTX_SIN[s] * locLeft
                                    if align > 0.30 then
                                        local td = prox * align
                                        if td > CTX_DNG[s] then
                                            CTX_DNG[s] = td
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    -- 4. Minimal staged ray probing: test primary (+/-30, +/-60 deg = 4 rays); expand to +/-90 or +/-120 if all blocked.
    local anyOpen = false
    for p = 1, #CTX_PROBE_PRIMARY do
        local s = CTX_PROBE_PRIMARY[p]
        local c, sn = CTX_COS[s], CTX_SIN[s]
        local tx, tz = dx * c - dz * sn, dx * sn + dz * c
        CTX_PROBED[s] = true
        if probeFn(tx, tz, probeLen) then
            CTX_DNG[s] = 1.0
        elseif CTX_DNG[s] < 0.85 then
            anyOpen = true
        end
    end
    if not anyOpen then
        for p = 1, #CTX_PROBE_WIDE do
            local s = CTX_PROBE_WIDE[p]
            local c, sn = CTX_COS[s], CTX_SIN[s]
            local tx, tz = dx * c - dz * sn, dx * sn + dz * c
            CTX_PROBED[s] = true
            if probeFn(tx, tz, probeLen) then
                CTX_DNG[s] = 1.0
            elseif CTX_DNG[s] < 0.85 then
                anyOpen = true
            end
        end
    end
    if not anyOpen then
        for p = 1, #CTX_PROBE_ESCAPE do
            local s = CTX_PROBE_ESCAPE[p]
            local c, sn = CTX_COS[s], CTX_SIN[s]
            local tx, tz = dx * c - dz * sn, dx * sn + dz * c
            CTX_PROBED[s] = true
            if probeFn(tx, tz, probeLen) then
                CTX_DNG[s] = 1.0
            elseif CTX_DNG[s] < 0.85 then
                anyOpen = true
            end
        end
    end
    if not anyOpen then
        return dx, dz, 0.0, false
    end

    -- 5. Danger Masking and Winner Selection over probed open slots.
    local bestIdx = 0
    local bestScore = -1.0
    for s = 2, CTX_SLOTS do
        if CTX_PROBED[s] and CTX_DNG[s] < 0.85 then
            local eff = CTX_INT[s] * (1.0 - 0.65 * CTX_DNG[s])
            CTX_INT[s] = eff
            if eff > bestScore then
                bestScore = eff
                bestIdx = s
            end
        else
            CTX_INT[s] = 0.0
        end
    end
    if bestIdx == 0 then
        return dx, dz, 0.0, false
    end

    -- 6. Sub-Slot Parabolic Gradient Interpolation + wall-clearance margin (never interpolate into a blocked wall).
    local leftIdx = (bestIdx == 1) and CTX_SLOTS or (bestIdx - 1)
    local rightIdx = (bestIdx == CTX_SLOTS) and 1 or (bestIdx + 1)
    local vC = CTX_INT[bestIdx]
    local leftBlocked = CTX_PROBED[leftIdx] and CTX_DNG[leftIdx] >= 0.85
    local rightBlocked = CTX_PROBED[rightIdx] and CTX_DNG[rightIdx] >= 0.85
    local vL = (CTX_PROBED[leftIdx] and not leftBlocked) and CTX_INT[leftIdx] or 0.0
    local vR = (CTX_PROBED[rightIdx] and not rightBlocked) and CTX_INT[rightIdx] or 0.0
    local delta = 0.0
    if vL > 0.0 or vR > 0.0 then
        local denom = vL - 2.0 * vC + vR
        if math.abs(denom) > 1e-4 then
            delta = clamp(0.5 * (vL - vR) / denom, -0.42, 0.42)
        end
        if delta < 0.0 and vL <= 0.0 then
            delta = 0.0
        elseif delta > 0.0 and vR <= 0.0 then
            delta = 0.0
        end
    end
    -- Shoulder-clearance margin: when one adjacent slot is a solid wall and the other side is open, step >= 6.5 deg away.
    if leftBlocked and vR > 0.0 and delta < 0.22 then
        delta = 0.22
    elseif rightBlocked and vL > 0.0 and delta > -0.22 then
        delta = -0.22
    end

    local yaw = CTX_ANGLES[bestIdx] + delta * CTX_STEP
    if yaw > math.pi then
        yaw = yaw - 2.0 * math.pi
    elseif yaw < -math.pi then
        yaw = yaw + 2.0 * math.pi
    end
    if state then
        state.lastDetourYaw = yaw
        state.lastDetourAt = now
    end
    local c, sn = math.cos(yaw), math.sin(yaw)
    Stats.Add("navContextDetours")
    return dx * c - dz * sn, dx * sn + dz * c, yaw, true
end

-- 4. Floor-Locked Monotonic Waypoint Cursor, Stairwell Detection & Same-Floor Corner Lead.
-- A stair/ramp leg has a real walkable grade (0.24..1.45, ~13.5..55 deg) rather than a vertical floor jump.
local function isStairLeg(ax, ay, az, bx, by, bz)
    local dy = math.abs(by - ay)
    if dy < 0.45 then
        return false
    end
    local dh = flatDist(ax, az, bx, bz)
    if dh <= 0.35 or dh >= 12.0 then
        return false
    end
    local grade = dy / dh
    return grade >= 0.24 and grade <= 1.45
end

local function feetNearLegHeight(ax, ay, az, bx, by, bz, feet, tol)
    local lx, lz = bx - ax, bz - az
    local len2 = lx * lx + lz * lz
    local t = len2 > 1e-4 and math.clamp(((feet.x - ax) * lx + (feet.z - az) * lz) / len2, 0, 1) or 0
    return math.abs(feet.y - (ay + (by - ay) * t)) <= tol
end

-- True when the active path waypoint is a stairwell landing/hairpin/multi-flight node where standing 1.05-1.85 m
-- above/below the leg must not blindly advance across a divider wall or balcony drop (excludes unobstructed forward
-- hillside crests/valleys where terrain naturally rises and falls).
function LocalNav.IsStairWaypoint(nav)
    local path = nav and nav.path
    if not path or #path == 0 then
        return false
    end
    local idx = nav.index or 1
    local cur = path[idx]
    if not cur then
        return false
    end
    local prev = idx > 1 and path[idx - 1] or nil
    local px, py, pz = nil, nil, nil
    if prev and isStairLeg(prev.x, prev.y, prev.z, cur.x, cur.y, cur.z) then
        px, py, pz = prev.x, prev.y, prev.z
    elseif nav.stairWpX ~= nil
        and math.abs(nav.stairWpY - cur.y) <= 0.65
        and flatDist(nav.stairWpX, nav.stairWpZ, cur.x, cur.z) <= 0.85 then
        px, py, pz = nav.stairPrevX, nav.stairPrevY, nav.stairPrevZ
    else
        local p = prev or nav.pathFrom
        if p then
            px, py, pz = p.x, p.y, p.z
        end
    end
    local nxt = idx < #path and path[idx + 1] or nil
    local prevStair = px ~= nil and isStairLeg(px, py, pz, cur.x, cur.y, cur.z)
    local nxtStair = nxt ~= nil and isStairLeg(cur.x, cur.y, cur.z, nxt.x, nxt.y, nxt.z)
    if not prevStair and not nxtStair then
        return false
    end
    if px == nil or not nxt then
        return true
    end
    if prevStair and nxtStair and (nxt.y - cur.y) * (cur.y - py) >= STAIR_CONTINUE_DY_EPS then
        return true
    end
    local ax, az = cur.x - px, cur.z - pz
    local bx, bz = nxt.x - cur.x, nxt.z - cur.z
    local al = math.sqrt(ax * ax + az * az)
    local bl = math.sqrt(bx * bx + bz * bz)
    if al > 0.2 and bl > 0.2 and ((ax * bx + az * bz) / (al * bl)) < STAIR_CONTINUE_DOT then
        return true
    end
    if (nxtStair and math.abs(nxt.y - cur.y) >= STAIR_TALL_LEG_DY)
        or (prevStair and math.abs(cur.y - py) >= STAIR_TALL_LEG_DY) then
        return true
    end
    return false
end

-- True when feet sits within 0.5 m of a stair-leg waypoint inside MAX_FLOOR_DY and the path continues cleanly forward
-- onto a same-floor next waypoint (rejecting hairpins, balcony drops, and floors directly under a stair leg).
function LocalNav.CanAdvanceStairLanding(nav, feet)
    local path = nav and nav.path
    local idx = nav and nav.index or 1
    if not path or idx < 1 or idx >= #path or not feet then
        return false
    end
    local cur, nxt = path[idx], path[idx + 1]
    if not cur or not nxt then
        return false
    end
    if flatDist(cur.x, cur.z, feet.x, feet.z) >= 0.5 then
        return false
    end
    if math.abs(cur.y - feet.y) > MAX_FLOOR_DY or math.abs(nxt.y - feet.y) > MAX_FLOOR_DY then
        return false
    end
    if idx == 1 then
        return feetNearLegHeight(cur.x, cur.y, cur.z, nxt.x, nxt.y, nxt.z, feet, STAIR_LEG_HEIGHT_TOL)
    end
    local prev = path[idx - 1]
    if not prev then
        return false
    end
    if (nxt.y - cur.y) * (cur.y - prev.y) < STAIR_CONTINUE_DY_EPS then
        return false
    end
    local ax, az = cur.x - prev.x, cur.z - prev.z
    local bx, bz = nxt.x - cur.x, nxt.z - cur.z
    local al = math.sqrt(ax * ax + az * az)
    local bl = math.sqrt(bx * bx + bz * bz)
    if al > 0.2 and bl > 0.2 and ((ax * bx + az * bz) / (al * bl)) < STAIR_CONTINUE_DOT then
        return false
    end
    if feetNearLegHeight(prev.x, prev.y, prev.z, cur.x, cur.y, cur.z, feet, STAIR_LEG_HEIGHT_TOL) then
        return true
    end
    -- Delayed ramp crest onto a flat landing (never a continuing stair flight): require real vertical progress along
    -- prev->cur so a bot standing flat at prev.y on a balcony ledge or lower floor cannot skip cur.
    local legDy = cur.y - prev.y
    if math.abs(legDy) >= 0.45 and not isStairLeg(cur.x, cur.y, cur.z, nxt.x, nxt.y, nxt.z) then
        local progress = (feet.y - prev.y) / legDy
        if progress >= STAIR_RAMP_MIN_PROGRESS and progress <= 1.0 then
            return true
        end
    end
    return false
end

local function clearStairOrigin(nav)
    nav.stairPrevX = nil
    nav.stairPrevY = nil
    nav.stairPrevZ = nil
    nav.stairWpX = nil
    nav.stairWpY = nil
    nav.stairWpZ = nil
end

local function matchesStairOriginWp(nav, wp)
    if not nav.stairWpX or not wp then
        return false
    end
    return flatDist(nav.stairWpX, nav.stairWpZ, wp.x, wp.z) <= STAIR_ORIGIN_MATCH_DIST
        and math.abs(nav.stairWpY - wp.y) <= STAIR_ORIGIN_MATCH_DIST
end

local function vectorsAligned(ax, az, bx, bz, minDot)
    local al = math.sqrt(ax * ax + az * az)
    local bl = math.sqrt(bx * bx + bz * bz)
    if al <= 0.2 or bl <= 0.2 then
        return false
    end
    return ((ax * bx + az * bz) / (al * bl)) >= minDot
end

local function canKeepStairOriginForPrev(nav, prev, cur, nxt, feet)
    if not matchesStairOriginWp(nav, cur) then
        return false
    end
    local prevDy = cur.y - prev.y
    local origDy = cur.y - nav.stairPrevY
    if math.abs(prevDy) < 0.45 or prevDy * origDy <= 0 or math.abs(prevDy) >= math.abs(origDy) then
        return false
    end
    local ox, oz = cur.x - nav.stairPrevX, cur.z - nav.stairPrevZ
    local px, pz = cur.x - prev.x, cur.z - prev.z
    if vectorsAligned(ox, oz, px, pz, STAIR_ORIGIN_ALIGN_DOT) then
        return true
    end
    -- Short near-feet replan anchor: a small lateral waypoint shift tilts prev->cur sideways, so validate the
    -- preserved climb direction stairPrev->cur against cur->nxt while still rejecting reversals.
    if flatDist(prev.x, prev.z, cur.x, cur.z) < STAIR_ANCHOR_MAX_FLAT
        and flatDist(prev.x, prev.z, feet.x, feet.z) < STAIR_ANCHOR_FEET_MAX_FLAT
        and nxt ~= nil
        and (nxt.y - cur.y) * origDy >= STAIR_CONTINUE_DY_EPS
        and vectorsAligned(ox, oz, px, pz, STAIR_ANCHOR_REVERSE_DOT)
        and vectorsAligned(ox, oz, nxt.x - cur.x, nxt.z - cur.z, STAIR_ORIGIN_ALIGN_DOT) then
        return true
    end
    return false
end

-- Preserves the approach origin of an active stair leg across replans so a replacement path starting at the same stair
-- waypoint (idx == 1 or a short anchor at feet) keeps the bot's real vertical climb progress.
function LocalNav.UpdateStairOrigin(nav, feet)
    if not nav or not feet then
        return
    end
    local path = nav.path
    local idx = nav.index or 1
    local cur = path and path[idx] or nil
    if cur then
        local prev = idx > 1 and path[idx - 1] or nil
        local nxt = idx < #path and path[idx + 1] or nil
        if prev then
            if isStairLeg(prev.x, prev.y, prev.z, cur.x, cur.y, cur.z) then
                if not canKeepStairOriginForPrev(nav, prev, cur, nxt, feet) then
                    nav.stairPrevX, nav.stairPrevY, nav.stairPrevZ = prev.x, prev.y, prev.z
                    nav.stairWpX, nav.stairWpY, nav.stairWpZ = cur.x, cur.y, cur.z
                end
                return
            end
            if flatDist(prev.x, prev.z, cur.x, cur.z) > 0.35 then
                if not canKeepStairOriginForPrev(nav, prev, cur, nxt, feet) then
                    clearStairOrigin(nav)
                end
                return
            end
        end
        if not matchesStairOriginWp(nav, cur) then
            clearStairOrigin(nav)
            -- First path packet starting directly at a mid-stair waypoint (idx == 1, no foot anchor): seed climb
            -- origin from the active path's origin nav.pathFrom when pathFrom->cur is a valid stair leg (including
            -- L-turn or 180-deg hairpin landings; CanStepThroughStair validates cur->nxt alignment separately).
            local pathFrom = nav.pathFrom
            if idx == 1 and pathFrom ~= nil
                and isStairLeg(pathFrom.x, pathFrom.y, pathFrom.z, cur.x, cur.y, cur.z) then
                nav.stairPrevX, nav.stairPrevY, nav.stairPrevZ = pathFrom.x, pathFrom.y, pathFrom.z
                nav.stairWpX, nav.stairWpY, nav.stairWpZ = cur.x, cur.y, cur.z
            end
            return
        end
    end
    if nav.stairWpX then
        local loY = math.min(nav.stairPrevY, nav.stairWpY) - MAX_FLOOR_DY
        local hiY = math.max(nav.stairPrevY, nav.stairWpY) + MAX_FLOOR_DY
        if flatDist(nav.stairWpX, nav.stairWpZ, feet.x, feet.z) > STAIR_ORIGIN_KEEP_DIST
            or feet.y < loY or feet.y > hiY then
            clearStairOrigin(nav)
        end
    end
end

-- True when feet sits within 0.5 m of a stair-leg waypoint inside MAX_FLOOR_DY with real vertical progress along
-- prev->cur (or the preserved pre-replan climb origin for the same waypoint) and a forward slope-consistent
-- continuation onto nxt (so multi-flight climbs keep stepping forward).
function LocalNav.CanStepThroughStair(nav, feet)
    local path = nav and nav.path
    local idx = nav and nav.index or 1
    if not path or idx < 1 or idx >= #path or not feet then
        return false
    end
    local cur, nxt = path[idx], path[idx + 1]
    if not cur or not nxt then
        return false
    end
    if flatDist(cur.x, cur.z, feet.x, feet.z) >= 0.5 or math.abs(cur.y - feet.y) > MAX_FLOOR_DY then
        return false
    end
    local prev = idx > 1 and path[idx - 1] or nil
    local hasLongPrev = prev ~= nil and flatDist(prev.x, prev.z, cur.x, cur.z) > 0.35
    local px, py, pz = nil, nil, nil
    if hasLongPrev and math.abs(cur.y - prev.y) >= 0.45 then
        px, py, pz = prev.x, prev.y, prev.z
    end
    if matchesStairOriginWp(nav, cur) then
        if not hasLongPrev then
            px, py, pz = nav.stairPrevX, nav.stairPrevY, nav.stairPrevZ
        elseif px ~= nil and canKeepStairOriginForPrev(nav, prev, cur, nxt, feet) then
            px, py, pz = nav.stairPrevX, nav.stairPrevY, nav.stairPrevZ
        end
    end
    if px == nil then
        return false
    end
    if (nxt.y - cur.y) * (cur.y - py) < STAIR_CONTINUE_DY_EPS then
        return false
    end
    local ax, az = cur.x - px, cur.z - pz
    local bx, bz = nxt.x - cur.x, nxt.z - cur.z
    local al = math.sqrt(ax * ax + az * az)
    local bl = math.sqrt(bx * bx + bz * bz)
    if al > 0.2 and bl > 0.2 and ((ax * bx + az * bz) / (al * bl)) < STAIR_CONTINUE_DOT then
        return false
    end
    local legDy = cur.y - py
    if math.abs(legDy) < 0.45 then
        return false
    end
    local progress = (feet.y - py) / legDy
    return progress >= STAIR_RAMP_MIN_PROGRESS and progress <= 1.0
end

-- Effective pre-replan or path-origin stair anchor coordinates (px, py, pz) for the active waypoint.
function LocalNav.StairPrevCoords(nav)
    local path = nav and nav.path
    local idx = nav and nav.index or 1
    local cur = path and path[idx] or nil
    if not cur then
        return nil, nil, nil
    end
    local prev = idx > 1 and path[idx - 1] or nil
    if prev and isStairLeg(prev.x, prev.y, prev.z, cur.x, cur.y, cur.z) then
        return prev.x, prev.y, prev.z
    end
    if matchesStairOriginWp(nav, cur) then
        return nav.stairPrevX, nav.stairPrevY, nav.stairPrevZ
    end
    local p = prev or nav.pathFrom
    if p then
        return p.x, p.y, p.z
    end
    return nil, nil, nil
end

-- Pure-geometry zero-raycast stairwell detector from active path legs.
-- True only when the bot is on a real stair/ramp leg at its own vertical band (never when standing directly above/below
-- a different-floor waypoint separated by > MAX_FLOOR_DY with a vertical/ceiling jump).
function LocalNav.IsOnStairs(nav, feet)
    local path = nav and nav.path
    if not path or #path == 0 or not feet then
        return false
    end
    local idx = nav.index or 1
    local cur = path[idx]
    if not cur then
        return false
    end
    local toCur = flatDist(cur.x, cur.z, feet.x, feet.z)
    local curDy = math.abs(cur.y - feet.y)
    if curDy >= 0.65 and curDy <= MAX_FLOOR_DY and toCur >= 0.45 and toCur < 6.5 then
        local grade = curDy / toCur
        if grade >= 0.20 and grade <= 1.45 then
            return true
        end
    end
    local px, py, pz = LocalNav.StairPrevCoords(nav)
    if px ~= nil and toCur < 7.5 and isStairLeg(px, py, pz, cur.x, cur.y, cur.z) then
        -- The leg's height where the bot stands (feet projected onto prev->cur, clamped): the floor under a landing
        -- sits in the leg's whole height band but not at this height.
        if feetNearLegHeight(px, py, pz, cur.x, cur.y, cur.z, feet, STAIR_LEG_HEIGHT_TOL) then
            return true
        end
    end
    if idx < #path then
        local nxt = path[idx + 1]
        if nxt and toCur < 3.5 and curDy <= MAX_FLOOR_DY and isStairLeg(cur.x, cur.y, cur.z, nxt.x, nxt.y, nxt.z)
            and feetNearLegHeight(cur.x, cur.y, cur.z, nxt.x, nxt.y, nxt.z, feet, STAIR_LEG_HEIGHT_TOL) then
            return true
        end
    end
    return false
end

-- Advances nav.index past reached/passed waypoints ONLY on the same elevation layer (|dy| <= MAX_FLOOR_DY),
-- preventing multi-story buildings (Underground, Rotterdam, Devastation) from falsely skipping upper/lower waypoints.
-- On steep stair/hairpin landings, tightens reach to 0.95 m and disables passed-skipping so bots step cleanly
-- onto 180-degree U-turn landings instead of cutting diagonally into the stairwell divider wall.
function LocalNav.AdvanceFloorLockedCursor(nav, feet, reachDist)
    local path = nav.path
    local n = #path
    while nav.index < n do
        local current = path[nav.index]
        local nextPoint = path[nav.index + 1]
        local dy = math.abs(current.y - feet.y)
        if dy > MAX_FLOOR_DY then
            Stats.Add("navFloorLocks")
            break
        end
        local prev = nav.index > 1 and path[nav.index - 1] or nil
        local px, py, pz = LocalNav.StairPrevCoords(nav)
        local nextIsStair = isStairLeg(current.x, current.y, current.z, nextPoint.x, nextPoint.y, nextPoint.z)
        local stairLeg = (px ~= nil and isStairLeg(px, py, pz, current.x, current.y, current.z))
            or nextIsStair
        local hairpinTurn = false
        if stairLeg and px ~= nil and math.abs(current.y - py) >= STAIR_TALL_LEG_DY then
            local ax, az = current.x - px, current.z - pz
            local bx, bz = nextPoint.x - current.x, nextPoint.z - current.z
            local al, bl = math.sqrt(ax * ax + az * az), math.sqrt(bx * bx + bz * bz)
            if al > 0.2 and bl > 0.2 and ((ax * bx + az * bz) / (al * bl)) < -0.25 then
                hairpinTurn = true
            end
        end
        local effReach = stairLeg and math.min(reachDist, STAIR_REACH) or reachDist
        local effDyMax = stairLeg and STAIR_REACH_DY or MAX_FLOOR_DY
        local toCurrent = flatDist(current.x, current.z, feet.x, feet.z)
        local laneReached = (not stairLeg) and nav.laneTarget and nav.laneIndex == nav.index and nav.lanePath == path
            and math.abs(nav.laneTarget.y - feet.y) <= MAX_FLOOR_DY
            and flatDist(nav.laneTarget.x, nav.laneTarget.z, feet.x, feet.z) < reachDist
        local reached
        if hairpinTurn then
            reached = (toCurrent < math.min(reachDist, STAIR_HAIRPIN_REACH) and dy <= STAIR_HAIRPIN_REACH_DY)
                or (toCurrent < STAIR_HAIRPIN_TIGHT_REACH and dy <= STAIR_HAIRPIN_MESH_DY)
        else
            reached = (toCurrent < effReach and dy <= effDyMax) or laneReached
        end
        -- Do not advance onto a following stair leg until feet sits within STAIR_LEG_HEIGHT_TOL of that leg's
        -- projected height, closing the 0.25 m gap between STAIR_REACH_DY (1.05) and STAIR_LEG_HEIGHT_TOL (0.80).
        if reached and nextIsStair
            and not feetNearLegHeight(current.x, current.y, current.z, nextPoint.x, nextPoint.y, nextPoint.z, feet, STAIR_LEG_HEIGHT_TOL) then
            reached = false
        end
        local allowPassed = not stairLeg
        if allowPassed and prev then
            local ax, az = current.x - prev.x, current.z - prev.z
            local bx, bz = nextPoint.x - current.x, nextPoint.z - current.z
            local al, bl = math.sqrt(ax * ax + az * az), math.sqrt(bx * bx + bz * bz)
            if al > 0.2 and bl > 0.2 and ((ax * bx + az * bz) / (al * bl)) < 0.20
                and (math.abs(nextPoint.y - current.y) >= 0.35 or math.abs(current.y - prev.y) >= 0.35) then
                allowPassed = false
            end
        end
        local nextSameFloor = math.abs(nextPoint.y - feet.y) <= MAX_FLOOR_DY
        local distNextFeet = flatDist(nextPoint.x, nextPoint.z, feet.x, feet.z)
        local distNextCur = flatDist(nextPoint.x, nextPoint.z, current.x, current.z)
        local canStraight = nil
        local passed = allowPassed and nextSameFloor and toCurrent < WAYPOINT_PASS_DIST
            and distNextFeet < distNextCur
        if passed and NavMesh and NavMesh.CanGoStraight then
            canStraight = NavMesh:CanGoStraight(feet, nextPoint)
            if not canStraight then
                passed = false
            end
        end
        if not passed and allowPassed and nextSameFloor and toCurrent < WAYPOINT_BYPASS_DIST
            and distNextFeet < distNextCur - WAYPOINT_BYPASS_MARGIN
            and NavMesh and NavMesh.CanGoStraight then
            if canStraight ~= nil then
                if canStraight then
                    passed = true
                end
            else
                local now = Clock.now
                if nav.bypassCheckPath ~= path or nav.bypassCheckIdx ~= nav.index
                    or (now - (nav.bypassCheckAt or -1e9)) >= WAYPOINT_BYPASS_CHECK_TTL then
                    nav.bypassCheckPath = path
                    nav.bypassCheckIdx = nav.index
                    nav.bypassCheckAt = now
                    if NavMesh:CanGoStraight(feet, nextPoint) then
                        passed = true
                    end
                end
            end
        end
        if not reached and not passed then
            break
        end
        nav.index = nav.index + 1
    end
end

-- Pure-Pursuit corner lead: when within 2.6 m of an open same-floor corner (not near a door or stairs), gently blends
-- toward the following waypoint so bots arc smoothly around corners instead of braking to a sharp stop at each vertex.
function LocalNav.CornerLeadTarget(nav, feet, target)
    if nav.onStairs or LocalNav.IsStairWaypoint(nav) then
        return target
    end
    local path = nav.path
    if not path or nav.index >= #path then
        return target
    end
    local cur = path[nav.index]
    local nxt = path[nav.index + 1]
    if not cur or not nxt then
        return target
    end
    if math.abs(cur.y - feet.y) > MAX_FLOOR_DY or math.abs(nxt.y - cur.y) > 0.45 then
        return target
    end
    local toCur = flatDist(target.x, target.z, feet.x, feet.z)
    if toCur > 2.6 or toCur < 0.6 then
        return target
    end
    if Doors and Doors.Near and Doors.Near(cur, 2.2) then
        return target
    end
    local segLen = flatDist(nxt.x, nxt.z, cur.x, cur.z)
    if segLen < 1.5 then
        return target
    end
    local legLen = flatDist(nxt.x, nxt.z, target.x, target.z)
    if legLen < 1e-3 then
        return target
    end
    local alpha = clamp((2.6 - toCur) / 2.6, 0.0, 0.55)
    local leadDist = math.min(2.0, legLen * alpha)
    local frac = leadDist / legLen
    local lx = target.x + (nxt.x - target.x) * frac
    local ly = target.y + (nxt.y - target.y) * frac
    local lz = target.z + (nxt.z - target.z) * frac
    local blended = (vector and vector.create) and vector.create(lx, ly, lz) or { x = lx, y = ly, z = lz }
    -- Re-check whenever the path segment, TTL, or blended target coordinate shifts past CORNER_LEAD_SHIFT_SQ.
    if nav.cornerLeadPath ~= path or nav.cornerLeadIndex ~= nav.index
        or nav.cornerLeadX == nil
        or flatDistSq(lx, lz, nav.cornerLeadX, nav.cornerLeadZ) > CORNER_LEAD_SHIFT_SQ
        or Clock.now - (nav.cornerLeadAt or -1e9) >= WAYPOINT_BYPASS_CHECK_TTL then
        nav.cornerLeadPath, nav.cornerLeadIndex, nav.cornerLeadAt = path, nav.index, Clock.now
        nav.cornerLeadX, nav.cornerLeadZ = lx, lz
        nav.cornerLeadOk = not (NavMesh and NavMesh.CanGoStraight and not NavMesh:CanGoStraight(feet, blended))
            and not (Water and Water.IsDeep and Water.IsDeep(blended))
    end
    if not nav.cornerLeadOk then
        return target
    end
    return blended
end

-- 5. Squad-Shared Corridor Cache.
-- Publishes a verified multi-waypoint path for squadmates heading to the same objective.
function LocalNav.PublishSquadPath(bot, goal, waypoints, ownerKind, ownerKey)
    local player = bot and bot.player
    if not player or not goal or not waypoints or #waypoints < 3 or ownerKind == "revive" then
        return
    end
    local team = player.teamId
    local squad = player.squadId
    if not team or not squad or squad == 0 then
        return
    end
    local key = tostring(team) .. ":" .. tostring(squad)
    local copy = {}
    for i = 1, #waypoints do
        copy[i] = waypoints[i]
    end
    squadCorridors[key] = {
        at = Clock.now,
        goal = goal,
        path = copy,
        ownerKind = ownerKind,
        ownerKey = ownerKey,
    }
end

-- Attempts to reuse a fresh squadmate corridor to the same objective.
-- Returns (waypointsSlice, startIndex) if reusable, or nil to let Navigator issue a fresh NavMesh:RequestPath.
function LocalNav.TryReuseSquadPath(bot, feet, goal, ownerKind, ownerKey)
    local player = bot and bot.player
    if not player or not goal or ownerKind == "revive" then
        return nil
    end
    local team = player.teamId
    local squad = player.squadId
    if not team or not squad or squad == 0 then
        return nil
    end
    local key = tostring(team) .. ":" .. tostring(squad)
    local entry = squadCorridors[key]
    if not entry then
        return nil
    end
    if (Clock.now - entry.at) > SQUAD_PATH_TTL then
        squadCorridors[key] = nil
        return nil
    end
    if entry.ownerKind ~= ownerKind or entry.ownerKey ~= ownerKey then
        return nil
    end
    if flatDist(entry.goal.x, entry.goal.z, goal.x, goal.z) > SQUAD_GOAL_TOL
        or math.abs(entry.goal.y - goal.y) > 2.5 then
        return nil
    end

    local path = entry.path
    if #path == 0 then
        return nil
    end
    local tail = path[#path]
    if flatDist(tail.x, tail.z, goal.x, goal.z) + 2.0 >= flatDist(feet.x, feet.z, goal.x, goal.z) then
        return nil
    end
    local bestIdx, bestD = nil, SQUAD_ENTRY_DIST
    for i = 1, #path do
        local wp = path[i]
        if math.abs(wp.y - feet.y) <= MAX_FLOOR_DY then
            local d = flatDist(wp.x, wp.z, feet.x, feet.z)
            if d < bestD then
                bestD = d
                bestIdx = i
            end
        end
    end
    if not bestIdx or (bestIdx == #path and bestD < 2.0) then
        return nil
    end
    -- Require clear direct navmesh walk to the entry waypoint when more than 2.5 m off the shared corridor.
    if bestD > 2.5 and NavMesh and NavMesh.CanGoStraight then
        if not NavMesh:CanGoStraight(feet, path[bestIdx]) then
            return nil
        end
    end

    local slice = {}
    for i = bestIdx, #path do
        slice[#slice + 1] = path[i]
    end
    Stats.Add("navSquadPathsReused")
    return slice, 1
end

--------------------------------------------------------------------------------
-- 6. Multi-Band Smart Climb / Vault Assist (0.55 m low / 1.10 m mid / 1.55-2.05 m high mantle)
--------------------------------------------------------------------------------

local VAULT_HOLD_SEC = 0.20       -- sustained EIAJump+EIAVault hold so Frostbite reliably enters vault/mantle
local VAULT_COMMIT_SEC = 0.85     -- window to verify forward/upward progress after starting a vault
local VAULT_FAIL_TTL = 12.0       -- suppress re-vaulting the same failed 1.5 m cell so bots detour cleanly
local VAULT_ALIGN_COS = 0.78      -- ~38 deg cone: square up to the obstacle before pressing vault

local function vec3(x, y, z)
    if vector and vector.create then
        return vector.create(x, y, z)
    end
    return { x = x, y = y, z = z }
end

local function isDeepWaterLanding(x, fy, z)
    if not Water then
        return false
    end
    if Water.IsWaterAt and Water.IsWaterAt(x, fy, z) then
        return true
    end
    if Water.IsDeep and Water.IsDeep(vec3(x, fy, z)) then
        return true
    end
    return false
end

local function vaultCellKey(feet, dx, dz)
    local ax = feet.x + dx * 0.85
    local az = feet.z + dz * 0.85
    return math.floor(ax * 0.6666667) * GRID_STRIDE + math.floor(az * 0.6666667)
end

local function isVaultCellFailed(state, key, now)
    local failed = state.vaultFailed
    if not failed then
        return false
    end
    local untilAt = failed[key]
    if not untilAt then
        return false
    end
    if now >= untilAt then
        failed[key] = nil
        return false
    end
    return true
end

local function markVaultCellFailed(state, key, now)
    local failed = state.vaultFailed
    if not failed then
        failed = {}
        state.vaultFailed = failed
    end
    failed[key] = now + VAULT_FAIL_TTL
end

-- Advance vault hold & failure verification timers each Steering tick.
function LocalNav.TickVaultState(state, feet, deltaTime)
    if state.vaultHoldTimer and state.vaultHoldTimer > 0 then
        state.vaultHoldTimer = state.vaultHoldTimer - deltaTime
        if state.vaultHoldTimer < 0 then
            state.vaultHoldTimer = 0
        end
    end
    local commit = state.vaultCommit
    if not commit then
        return
    end
    -- Early success: climbed up >= 0.45 m or cleared >= 0.85 m horizontally.
    local moved = flatDist(feet.x, feet.z, commit.startX, commit.startZ)
    local climbed = feet.y - commit.startY
    if moved >= 0.85 or climbed >= 0.45 then
        state.vaultCommit = nil
        return
    end
    commit.timer = commit.timer - deltaTime
    if commit.timer <= 0 then
        markVaultCellFailed(state, commit.key, Clock.now)
        state.vaultCommit = nil
        Stats.Add("navVaultFailed")
    end
end

-- Exposes failed-vault cell cooldown check so Steering's proactive snag jump respects the same 12 s blocklist.
function LocalNav.IsVaultCellFailed(state, feet, dx, dz)
    if not state or not state.vaultFailed then
        return false
    end
    return isVaultCellFailed(state, vaultCellKey(feet, dx, dz), Clock.now)
end

-- Probe ahead BEFORE Steering's CHEST_HEIGHT detour so 1.2-1.6 m sandbags/fences and 1.6-2.05 m BFV high mantles
-- are vaulted squarely instead of triggering a sideways detour.
-- probeFn(height, length) -> bool (true if vertical wall hit)
-- hitFn(fromVec, toVec) -> bool (true if solid surface hit)
-- headroomFn(posVec, height) -> bool (true if overhead clearance is free)
-- Returns vaultKind ("low" | "mid" | "high" | nil).
function LocalNav.AnalyzeVault(state, feet, dx, dz, steerGoalY, trustPath, probeFn, hitFn, headroomFn, nearDoor)
    -- Never vault into an openable door frame; let Doors open it cleanly.
    if nearDoor ~= false and Doors.Near(feet, 1.6) then
        return nil
    end
    local now = Clock.now
    local key = vaultCellKey(feet, dx, dz)
    if isVaultCellFailed(state, key, now) then
        return nil
    end

    local fx, fy, fz = feet.x, feet.y, feet.z
    local pathDrop = (trustPath and steerGoalY) and (fy - steerGoalY) or 0
    local landDepth = math.min(math.max(1.3, pathDrop + 0.65), 6.0)

    -- Single-ray fast check at Steering's exact CHEST_HEIGHT (1.2 m, 1.2 m) so the cached raycast is shared
    -- directly with Steering's detour check 10 lines later (zero extra chest rays on open ground).
    local midHit = probeFn(1.2, 1.2)
    if not midHit then
        -- Throttle open-road low-step/hollow-railing scan to ~4 Hz unless the bot moved or turned,
        -- cutting open-ground vault rays by ~65% while still catching every curb and 0.90 m railing.
        local lowAt = state._lowVaultAt
        if lowAt and (now - lowAt) < LOW_VAULT_INTERVAL
            and math.abs(fx - (state._lowVaultX or 0)) + math.abs(fz - (state._lowVaultZ or 0)) < 0.28
            and (dx * (state._lowVaultDx or 0) + dz * (state._lowVaultDz or 0)) > 0.96 then
            return state._lowVaultRes
        end
        state._lowVaultAt = now
        state._lowVaultX = fx
        state._lowVaultZ = fz
        state._lowVaultDx = dx
        state._lowVaultDz = dz

        local lowHit = probeFn(0.55, 0.90)
        local railHit = (not lowHit) and probeFn(0.90, 0.90) or false
        if lowHit or railHit then
            local aheadPos = vec3(fx + dx * 0.95, fy, fz + dz * 0.95)
            local lx, lz = fx + dx * 1.65, fz + dz * 1.65
            if not isDeepWaterLanding(lx, fy, lz)
                and hitFn(vec3(lx, fy + 0.95, lz), vec3(lx, fy - landDepth, lz))
                and headroomFn(feet, 2.15) and headroomFn(aheadPos, 2.15) then
                state._lowVaultRes = "low"
                return "low"
            end
        end
        state._lowVaultRes = nil
        return nil
    end

    local aheadPos = vec3(fx + dx * 0.95, fy, fz + dz * 0.95)

    -- Band 2: Medium wall / sandbag / fence / railing (0.95 m - 1.60 m)
    local highHit = probeFn(1.65, 1.15)
    if not highHit then
        local lx, lz = fx + dx * 1.75, fz + dz * 1.75
        if not isDeepWaterLanding(lx, fy, lz)
            and hitFn(vec3(lx, fy + 1.45, lz), vec3(lx, fy - landDepth, lz))
            and headroomFn(feet, 2.25) and headroomFn(aheadPos, 2.25) then
            return "mid"
        end
        return nil
    end

    -- Band 3: BFV high mantle / wall climb (1.60 m - 2.05 m)
    if not probeFn(2.15, 1.20) then
        local topX, topZ = fx + dx * 1.05, fz + dz * 1.05
        local hasClimbTop = not isDeepWaterLanding(topX, fy + 1.0, topZ)
            and hitFn(vec3(topX, fy + 2.10, topZ), vec3(topX, fy + 0.95, topZ))
        local farX, farZ = fx + dx * 2.05, fz + dz * 2.05
        local hasFarLand = not isDeepWaterLanding(farX, fy, farZ)
            and hitFn(vec3(farX, fy + 1.95, farZ), vec3(farX, fy - landDepth, farZ))
        -- Mantle onto a thick ledge/balcony (hasClimbTop) OR over a thin courtyard wall onto solid ground (hasFarLand).
        if (hasClimbTop or hasFarLand)
            and headroomFn(feet, 2.65) and headroomFn(aheadPos, 2.65) then
            return "high"
        end
    end

    return nil
end

-- Start a sustained vault/mantle input press once body facing is aligned.
function LocalNav.BeginVault(state, feet, dx, dz, vaultKind)
    state.vaultHoldTimer = VAULT_HOLD_SEC
    state.jumpCooldown = (vaultKind == "high") and 1.5 or (vaultKind == "snag" and 1.0 or 1.1)
    state.vaultCommit = {
        startX = feet.x,
        startZ = feet.z,
        startY = feet.y,
        timer = VAULT_COMMIT_SEC,
        key = vaultCellKey(feet, dx, dz),
    }
    if vaultKind ~= "snag" then
        Stats.Add("navSmartVaults")
    end
    if vaultKind == "high" then
        Stats.Add("navHighMantles")
    end
end

function LocalNav.VaultAlignCos()
    return VAULT_ALIGN_COS
end

-- Safe out-of-combat check for low-obstacle fence/sandbag shortcuts (never vault shortcuts while under fire).
function LocalNav.IsCalmForShortcut(bot)
    local combat = bot and bot.combat
    if not combat then
        return false
    end
    return not combat.targetVisible
        and (combat.lastSeenTimer or 0) <= 0
        and (combat.attackerTimer or 0) <= 0
        and (combat.suppression or 0) <= 0.1
end

--------------------------------------------------------------------------------
-- 7. Context-Aware Anti-Clumping Spacing
--------------------------------------------------------------------------------

-- Context-aware personal spacing radius for Bot:ApplySeparation:
--   * Doorways: tight 1.35 m so teams flow through frames without jamming.
--   * Live gunfights: wide 3.2 m so teammates fan out into a firing line instead of blocking shots.
--   * Open streets / flags: 2.5 m tactical anti-clumping spread.
function LocalNav.SeparationRadius(bot, feet)
    if bot and bot.steer and bot.steer.onStairs then
        return 1.15
    end
    if Doors.Near(feet, 2.2) then
        return 1.35
    end
    local combat = bot and bot.combat
    if combat and combat.targetVisible then
        return 3.20
    end
    return 2.05
end

local UNWEDGE_PROBE = {
    DEFAULT_LEN = 1.0, -- m default short crouch-unwedge step length
    WALL_Y = 0.75, -- m crouch torso ray height
    HEAD_LOW_Y = 0.35, -- m crouch headroom ray bottom
    HEAD_HIGH_Y = 1.35, -- m crouch headroom ray top
    GROUND_TOP_Y = 0.75, -- m ground ray start height
    GROUND_DROP_Y = 1.25, -- m max drop-off depth below feet for safe crouch step
    WALKABLE_NY = 0.65, -- minimum hit normal.y treated as walkable slope
    TEAMMATE_RADIUS_SQ = 0.85 * 0.85, -- m^2 horizontal clearance around nearby teammates
    SAME_FLOOR_DY = 1.85, -- m vertical band for teammate clearance
}

-- Batched safety probe for a short crouch-unwedge step along unit (wx, wz): rejects OOB, water, nearby teammates,
-- vertical walls at crouch height, low crouch ceiling, drop-offs, or unwalkable slopes in one multi-pair raycast.
function LocalNav.ProbeCrouchUnwedge(bot, feet, wx, wz, stepLen)
    if not feet or not (RaycastManager and RaycastManager.RaycastHits) then
        return false
    end
    local len = stepLen or UNWEDGE_PROBE.DEFAULT_LEN
    local midLen = len * 0.5
    local fx, fy, fz = feet.x, feet.y, feet.z
    local midX, midZ = fx + wx * midLen, fz + wz * midLen
    local endX, endZ = fx + wx * len, fz + wz * len
    local endPos = vec3(endX, fy, endZ)
    local team = bot and bot.player and bot.player.teamId
    if team and Game and Game.IsOutsideCombatArea and Game:IsOutsideCombatArea(endPos, team) then
        return false
    end
    if Water then
        if Water.IsDeep and Water.IsDeep(endPos) then
            return false
        end
        if Water.StepIntoWater and Water.StepIntoWater(feet, wx, wz, endPos, fy, false) then
            return false
        end
    end
    local peers = team and LocalNav.AlivePeers and LocalNav.AlivePeers(team) or nil
    if peers then
        local selfId = bot.player and bot.player.id
        for i = 1, #peers do
            local other = peers[i]
            if other and other.id ~= selfId and not other.inVehicle then
                local p = other.position
                local px = p and p.x or other.x
                local py = p and p.y or other.y
                local pz = p and p.z or other.z
                if px and py and pz and math.abs(py - fy) < UNWEDGE_PROBE.SAME_FLOOR_DY then
                    local mdx, mdz = px - midX, pz - midZ
                    local edx, edz = px - endX, pz - endZ
                    if (mdx * mdx + mdz * mdz) < UNWEDGE_PROBE.TEAMMATE_RADIUS_SQ
                        or (edx * edx + edz * edz) < UNWEDGE_PROBE.TEAMMATE_RADIUS_SQ then
                        return false
                    end
                end
            end
        end
    end
    local wall, headroom, midGround, endGround = RaycastManager:RaycastHits(HOLD_STRAFE_FLAGS,
        vec3(fx, fy + UNWEDGE_PROBE.WALL_Y, fz), vec3(endX, fy + UNWEDGE_PROBE.WALL_Y, endZ),
        vec3(endX, fy + UNWEDGE_PROBE.HEAD_LOW_Y, endZ), vec3(endX, fy + UNWEDGE_PROBE.HEAD_HIGH_Y, endZ),
        vec3(midX, fy + UNWEDGE_PROBE.GROUND_TOP_Y, midZ), vec3(midX, fy - UNWEDGE_PROBE.GROUND_DROP_Y, midZ),
        vec3(endX, fy + UNWEDGE_PROBE.GROUND_TOP_Y, endZ), vec3(endX, fy - UNWEDGE_PROBE.GROUND_DROP_Y, endZ),
        0.98)
    local wallBlocked = wall ~= false and (type(wall) ~= "number" or wall < UNWEDGE_PROBE.WALKABLE_NY)
    if wallBlocked or headroom ~= false then
        return false
    end
    local midOk = midGround ~= false and (type(midGround) ~= "number" or midGround >= UNWEDGE_PROBE.WALKABLE_NY)
    local endOk = endGround ~= false and (type(endGround) ~= "number" or endGround >= UNWEDGE_PROBE.WALKABLE_NY)
    return midOk and endOk
end

-- Module-level edge/wall/water safety check for sustained hold-strafes (zero per-tick closures/tables):
-- blocks strafing into a wall, off a roof/bridge/quay/ship-deck drop-off (> 1.35 m), or into deep water.
local function isHoldStrafeUnsafe(feet, wx, wz, len)
    if not feet then
        return false
    end
    -- One call: the chest ray to the side, then ground support at mid-stride and full-stride (roofs, bridges, quays,
    -- ship decks) during a 0.65-1.10 s lateral strafe.
    local fx, fy, fz = feet.x, feet.y, feet.z
    local midX, midZ = fx + wx * 0.85, fz + wz * 0.85
    local endX, endZ = fx + wx * len, fz + wz * len
    local wall, midGround, endGround = RaycastManager:RaycastHits(HOLD_STRAFE_FLAGS,
        vec3(fx, fy + 1.1, fz), vec3(endX, fy + 1.1, endZ),
        vec3(midX, fy + 0.8, midZ), vec3(midX, fy - 1.35, midZ),
        vec3(endX, fy + 0.8, endZ), vec3(endX, fy - 1.35, endZ), 0.98)
    if wall ~= false or midGround == false or endGround == false then
        return true
    end
    if Water and Water.StepIntoWater then
        if Water.StepIntoWater(feet, wx, wz, nil, nil, false) then
            return true
        end
    end
    return false
end

-- Natural alert footwork while holding/capturing/defending a flag or support spot: sustained 0.65-1.10 s wall-,
-- drop-off-, and water-safe lateral shifts alternating with brief 0.35-0.70 s pauses.
function LocalNav.ApplyHoldStrafe(bot, transform, deltaTime)
    local move = bot and bot.move
    if not move or move.prone or not transform then
        return
    end
    local state = bot.objective
    if not state then
        return
    end
    local dirChanged = false
    if not state.holdStrafeDir then
        local id = (bot.player and bot.player.id) or 0
        state.holdStrafeDir = (id % 2 == 0) and 1 or -1
        state.holdStrafeTimer = 0.6 + (id % 4) * 0.15
        state.holdStrafeActive = true
        state.holdStrafeCheckTimer = 0.0
        dirChanged = true
    end
    state.holdStrafeTimer = (state.holdStrafeTimer or 0) - deltaTime
    if state.holdStrafeTimer <= 0 then
        state.holdStrafeActive = not state.holdStrafeActive
        if state.holdStrafeActive then
            state.holdStrafeDir = -state.holdStrafeDir
            state.holdStrafeTimer = 0.65 + math.random() * 0.45
            state.holdStrafeCheckTimer = 0.0
            dirChanged = true
        else
            state.holdStrafeTimer = 0.35 + math.random() * 0.35
        end
    end
    if not state.holdStrafeActive then
        return
    end
    local dir = state.holdStrafeDir
    state.holdStrafeCheckTimer = (state.holdStrafeCheckTimer or 0) - deltaTime
    local shouldProbe = dirChanged or (not state.holdStrafeBlocked and state.holdStrafeCheckTimer <= 0)
    if shouldProbe then
        state.holdStrafeCheckTimer = 1.0
        if dirChanged then
            state.holdStrafeBlocked = false
        end
        local r = transform.right
        local rx, rz = r and r.x or 1, r and r.z or 0
        local rlen = math.sqrt(rx * rx + rz * rz)
        if rlen > 1e-3 then
            rx, rz = rx / rlen, rz / rlen
        else
            rx, rz = 1, 0
        end
        local feet = transform.trans
        if isHoldStrafeUnsafe(feet, -dir * rx, -dir * rz, 1.5) then
            dir = -dir
            state.holdStrafeDir = dir
            if isHoldStrafeUnsafe(feet, -dir * rx, -dir * rz, 1.5) then
                state.holdStrafeBlocked = true
            end
        end
    end
    if state.holdStrafeBlocked then
        return
    end
    move.strafe = dir * 0.55
end

return LocalNav
