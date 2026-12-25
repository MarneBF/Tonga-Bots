-- The level's capture points, refreshed twice a second from the game's own state, plus their history: HQ bases, when
-- each was switched on and last lost, the defending team and sectors fallen. Every state change is logged.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local GameMode = require('GameMode')

local Points = {}

-- Seconds between refreshes (reading every tick costs too much).
local REFRESH = 0.5
-- Seconds between periodic capture point discovery sweeps.
local DISCOVER_EVERY = 15.0
-- Seconds before a one-shot startup rediscovery sweep catches late-streamed points.
local STARTUP_DISCOVER_DELAY = 0.5

local list = {}           -- this refresh's points (see refresh for the fields)
local byKey = {}
local known = {}          -- cached CapturePointEntity handles between discovery sweeps
local refreshTimer = 0.0
local discoverTimer = 0.0
local initialDiscoverDone = false
local seenKeys = {}       -- key -> true for the point set tracked on the previous non-empty refresh
local bases = {}          -- key -> true: an HQ base (owned and captured when the point set appeared)
local wasDisabled = {}    -- key -> true: seen with not p.enabled (sector 2..N flags start disabled)
local lastState = {}      -- key -> { team, bits } at the last refresh
local enabledAt = {}      -- key -> Clock.now it gained Enabled (0: not enabled)
local lostAt = {}         -- key -> { [team] = Clock.now that team lost it }
local maxCapture = {}     -- key -> the data's MaxCaptureMultiplier
local sectorFalls = 0
local defenderTeam = 0
local lastFallAt = -1e9


local function bitsOf(p)
    return (p.enabled and 0x02 or 0) + (p.controlled and 0x08 or 0) + (p.captureEnabled and 0x10 or 0)
        + (p.locked and 0x20 or 0) + (p.contested and 0x80 or 0)
end

-- The data's MaxCaptureMultiplier (more teammates inside capture no faster), 4 if unreadable.
local function readMaxCapture(point)
    local data = point.data
    if data and data:Is("CapturePointEntityData") then
        local value = CapturePointEntityData(data).MaxCaptureMultiplier
        if type(value) == "number" and value > 0 then
            return value
        end
    end
    return 4
end

-- Forgets everything (a new level).
function Points.Reset()
    list, byKey, known = {}, {}, {}
    seenKeys = {}
    bases, wasDisabled, lastState, enabledAt, lostAt, maxCapture = {}, {}, {}, {}, {}, {}
    sectorFalls, defenderTeam, lastFallAt = 0, 0, -1e9
    refreshTimer = 0.0
    discoverTimer = 0.0
    initialDiscoverDone = false
end

function Points.IsBase(p)
    return bases[p.key] == true
end

-- Capturable right now: Enabled and CaptureEnabled, not locked. Never in Rush, where the points beside the MCOMs stay
-- capturable after they are destroyed.
function Points.IsCapturable(p)
    return not GameMode.IsRush() and p.enabled and p.captureEnabled and not p.locked
end

-- Owned AND captured: the owner field alone flips as soon as a team starts capturing.
function Points.Secured(p, team)
    return p.team == team and p.controlled
end

-- A captured flag of ours under attack (contested).
function Points.Threatened(p, team)
    return p.team == team and p.controlled and p.contested and Points.IsCapturable(p) and not Points.IsBase(p)
end

function Points.RecentlyLost(p, team)
    local lost = lostAt[p.key]
    return lost ~= nil and lost[team] ~= nil and Clock.now - lost[team] < 120
end

function Points.IsInside(p, player)
    return p.inside[player.id] == true
end

-- Sector modes between sectors: the next sector's flags are Enabled but not yet capturable for a while. The flags
-- switched on last (within 10 s of the newest) are where both sides go meanwhile.
function Points.IsStaging(p)
    if not GameMode.HasSectors() or GameMode.HasPlantObjectives() or not p.enabled or Points.IsBase(p) or not p.hasLabel then
        return false
    end
    local newest = 0
    for _, other in ipairs(list) do
        if Points.IsCapturable(other) and not Points.IsBase(other) then
            return false
        end
        if other.enabled and not Points.IsBase(other) and other.hasLabel then
            newest = math.max(newest, enabledAt[other.key] or 0)
        end
    end
    local at = enabledAt[p.key] or 0
    return newest > 0 and at > 0 and at + 10 >= newest
end

function Points.List()
    return list
end

function Points.Get(key)
    return key and byKey[key] or nil
end

function Points.SectorFalls()
    return sectorFalls
end

function Points.DefenderTeam()
    return defenderTeam
end

local function describe(p)
    return string.format("%s [%.0f, %.0f, %.0f] owner %d bits 0x%02x%s", p.name, p.position.x, p.position.y, p.position.z, p.team,
        bitsOf(p), Points.IsBase(p) and " (HQ base)" or "")
end

local function pruneRemoved(tbl, activeKeys)
    for k in pairs(tbl) do
        if not activeKeys[k] then
            tbl[k] = nil
        end
    end
end

-- Bookkeeping on each refresh: base list, enabled times, losses, the defending team, sector falls, change log.
local function track(points)
    if #points == 0 then
        return
    end
    local hadPrevious = next(seenKeys) ~= nil
    local overlap = 0
    local added = 0
    for _, p in ipairs(points) do
        if seenKeys[p.key] then
            overlap += 1
        else
            added += 1
        end
    end
    local removed = 0
    for k in pairs(seenKeys) do
        if not byKey[k] then
            removed += 1
        end
    end
    local sectors = GameMode.HasSectors()
    if not hadPrevious or overlap == 0 then
        -- Initial point set after Reset, or complete disjoint swap to a new map without Reset.
        table.clear(seenKeys)
        bases, wasDisabled, lastState, enabledAt, lostAt = {}, {}, {}, {}, {}
        pruneRemoved(maxCapture, byKey)
        sectorFalls, defenderTeam, lastFallAt = 0, 0, -1e9
        -- HQ bases: already owned AND captured when the point set appears.
        local baseCount = 0
        for _, p in ipairs(points) do
            seenKeys[p.key] = true
            if p.team ~= 0 and p.controlled then
                bases[p.key] = true
                baseCount += 1
            end
        end
        Log.Info(string.format("objectives: %d capture point(s) (%s), %d of them HQ bases", #points, tostring(Game:GetGameMode()), baseCount))
        for i, p in ipairs(points) do
            Log.Info(string.format("  point %d: %s radius %s", i, describe(p), tostring(p.radius)))
        end
    elseif added > 0 or removed > 0 then
        -- Incremental addition, removal, or partial same-count replacement: preserve surviving keys and sector history.
        if removed > 0 then
            pruneRemoved(seenKeys, byKey)
            pruneRemoved(bases, byKey)
            pruneRemoved(wasDisabled, byKey)
            pruneRemoved(lastState, byKey)
            pruneRemoved(enabledAt, byKey)
            pruneRemoved(lostAt, byKey)
            pruneRemoved(maxCapture, byKey)
        end
        local fellThisRefresh = false
        if sectors and added > 0 and sectorFalls == 0 then
            for _, p in ipairs(points) do
                local before = lastState[p.key]
                if before and not bases[p.key] and bit32.band(before.bits, 0x12) == 0x12
                    and not p.captureEnabled and p.enabled then
                    fellThisRefresh = true
                    break
                end
            end
        end
        for _, p in ipairs(points) do
            if not seenKeys[p.key] then
                seenKeys[p.key] = true
                if sectors and (sectorFalls > 0 or fellThisRefresh) then
                    -- Points appearing during or after a sector fall were inactive at map start.
                    wasDisabled[p.key] = true
                end
                if p.team ~= 0 and p.controlled then
                    bases[p.key] = true
                end
                Log.Info(string.format("objectives: added capture point %s radius %s", describe(p), tostring(p.radius)))
            end
        end
        Log.Info(string.format("objectives: point set updated (%d total, +%d/-%d)", #points, added, removed))
    end
    for _, p in ipairs(points) do
        local before = lastState[p.key]
        local bits = bitsOf(p)
        if not p.enabled then
            wasDisabled[p.key] = true
        end
        -- A "base" the game makes capturable is a real flag: Breakthrough's defenders own and hold every flag from the
        -- start, like an HQ, until its sector opens. Conquest's HQ bases never get CaptureEnabled.
        -- Likewise, a previously disabled labelled flag that switches on in a sector mode is the next sector's staging
        -- flag (not an HQ base); unnamed points (empty name and flagId) that switch on are sector HQ spawn bases.
        local capturable = Points.IsCapturable(p)
        local stagingSectorFlag = sectors and p.enabled and wasDisabled[p.key] and p.hasLabel
            and (GameMode.Current() ~= "Breakthrough" or defenderTeam == 0 or p.team == defenderTeam)
        if bases[p.key] and (capturable or stagingSectorFlag) then
            bases[p.key] = nil
            Log.Limited("base became flag", "objectives: " .. describe(p)
                .. (capturable and " became capturable" or " enabled in sector mode") .. " - a flag, not an HQ base")
        end
        if p.enabled then
            if (enabledAt[p.key] or 0) == 0 and (not before or bit32.band(before.bits, 0x02) == 0) then
                enabledAt[p.key] = Clock.now
            end
        else
            enabledAt[p.key] = 0
        end
        if before and before.team ~= 0 and before.team ~= p.team then
            lostAt[p.key] = lostAt[p.key] or {}
            lostAt[p.key][before.team] = Clock.now
        end
        -- The defenders: whoever first owns a capturable sector flag.
        if sectors and defenderTeam == 0 and p.team ~= 0 and p.controlled and p.captureEnabled and not bases[p.key] then
            defenderTeam = p.team
            Log.Info(string.format("objectives: sector mode - team %d defends (holds %s)", defenderTeam, p.name))
        end
        -- A sector fell: its flags lose CaptureEnabled but stay Enabled.
        if sectors and before and not bases[p.key] and bit32.band(before.bits, 0x12) == 0x12 and not p.captureEnabled and p.enabled then
            if Clock.now - lastFallAt > 5 then
                sectorFalls += 1
                discoverTimer = 0.0
                Stats.Add("sectorFalls")
                Log.Info(string.format("objectives: sector %d fell (%s 0x%02x -> 0x%02x)", sectorFalls, p.name, before.bits, bits))
            end
            lastFallAt = Clock.now
        end
        if before and (before.team ~= p.team or before.bits ~= bits) then
            Stats.Add("flagChanges")
            Log.Limited("flag change", string.format("objectives: %s owner %d -> %d bits 0x%02x -> 0x%02x%s (%d inside)", p.name,
                before.team, p.team, before.bits, bits, p.controlled and " (captured)" or "", p.insideCount))
        end
        lastState[p.key] = { team = p.team, bits = bits }
    end
end

local function discoverPoints()
    table.clear(known)
    local iterator = EntityManager:GetIterator("ServerCapturePointEntity")
    local entity = iterator:Next()
    while entity do
        local point = CapturePointEntity(entity)
        if point and point.isValid ~= false then
            table.insert(known, point)
        end
        entity = iterator:Next()
    end
    if not initialDiscoverDone and #known > 0 then
        initialDiscoverDone = true
        discoverTimer = math.min(STARTUP_DISCOVER_DELAY, math.max(0.0, refreshTimer - 0.01))
    else
        discoverTimer = DISCOVER_EVERY
    end
end

local function knownValid()
    if #known == 0 then
        return false
    end
    for i = 1, #known do
        if not known[i] or known[i].isValid == false then
            return false
        end
    end
    return true
end

local function refresh()
    if not knownValid() or discoverTimer <= 0 then
        discoverPoints()
    end
    local points = {}
    local keys = {}
    for i = 1, #known do
        local point = known[i]
        local transform = point and point.isValid ~= false and point.transform
        local position = transform and transform.trans
        if position then
            -- The game's flag name, else its flag id (some maps' names read empty), for the log lines.
            local name = point.name
            local hasName = type(name) == "string" and name ~= ""
            local flagId = point.flagId
            local hasFlagId = flagId ~= nil and tostring(flagId) ~= ""
            if not hasName then
                name = "flag#" .. tostring(flagId or "")
            end
            -- Identity across refreshes: the entity's id (handles are new each time; name and place aren't unique).
            local key = point.uniqueId
            if key ~= nil then
                if maxCapture[key] == nil then
                    maxCapture[key] = readMaxCapture(point)
                end
                local inside, insideCount = {}, 0
                for _, player in ipairs(point.playersInside or {}) do
                    inside[player.id] = true
                    insideCount += 1
                end
                local p = {
                    key = key,
                    name = name,
                    hasLabel = hasName or hasFlagId,
                    position = position,
                    radius = point.radius,
                    team = point.team or 0,
                    controlled = point.isControlled == true,
                    captureEnabled = point.isCaptureEnabled == true,
                    enabled = point.isEnabled == true,
                    locked = point.isLocked == true,
                    contested = point.isContested == true,
                    maxCapture = maxCapture[key],
                    inside = inside,
                    insideCount = insideCount,
                }
                table.insert(points, p)
                keys[key] = p
            end
        end
    end
    list, byKey = points, keys
    track(points)
end

-- Once per simulation tick, before the bots think.
function Points.Update(deltaTime)
    refreshTimer -= deltaTime
    discoverTimer -= deltaTime
    if refreshTimer > 0 then
        return
    end
    refreshTimer += REFRESH
    if refreshTimer <= 0 then
        refreshTimer = REFRESH
    end
    refresh()
end

-- The radius to use for a point (8 m when the game hasn't given one yet).
function Points.Radius(p)
    return (p.radius and p.radius > 1) and p.radius or 8.0
end

return Points
