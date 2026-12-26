-- Fortifications round held flags (flag modes): every REFRESH s each unbuilt supply / repair station, then other
-- fortifications, gets the team's nearest free bot, up to TEAM_JOBS at once. The building itself is Build.Step.

local Config = require('../../Shared/Config')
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
local SCAN_EVERY = 15.0       -- the walk over every fortification of the level (hundreds)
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
local STALL_TIME = 20.0       -- a station a builder is on that gains nothing this long is skipped
local SKIP_TIME = 60.0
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

local stations = {}   -- { entity, key (flag), category, restriction, distance }
local wirePieces = {} -- { entity, pos } for proactive NavMesh obstacle marking while constructed
local jobs = {}       -- player id -> { station, at, stand, gainAt, lastHealth, sides, glanceAt }
local progress = {}   -- station uniqueId -> { health, at, builtOn, skipUntil }
local released = {}   -- player id -> { station uniqueId -> until } (JOB_TIMEOUT)
local releasedSpots = {} -- player id -> { "flagKey:category" -> until } (bars unreachable multi-piece spots)
local refreshTimer, scanTimer, wireMarkTimer = 0.0, 0.0, 0.0
local surveyed = false
local buildKinds = {} -- (Config.BotBuilds "limited") "kind category" -> pieces, told once a level
local buildKindsTold = false

function Fortify.Reset()
    stations, wirePieces, jobs, progress, released, releasedSpots = {}, {}, {}, {}, {}, {}
    refreshTimer, scanTimer, wireMarkTimer = 0.0, 0.0, 0.0
    surveyed = false
    buildKinds, buildKindsTold = {}, false
    Build.Reset()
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
    local id = station.entity and station.entity.isValid and station.entity.uniqueId or nil
    if id then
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

local function scan()
    local points = flagPoints()
    local list = {}
    local wires = {}
    if #points == 0 then
        wirePieces = wires
        return list
    end
    local iterator = EntityManager:GetIterator("ServerReconstructionEntity")
    local entity = iterator:Next()
    local skippedSpec = {}
    while entity do
        local piece = ReconstructionEntity(entity)
        local transform = piece and piece.transform
        if transform and (piece.maxHealth or 0) > 0 and piece.data and piece.data:Is("ReconstructionEntityData") then
            local d = ReconstructionEntityData(piece.data)
            local category = Build.Category(d)
            local isStation = Build.SUPPLY_PRIORITY[category] ~= nil
            local isWire = not isStation and Build.IsWire(category, d)
            if isWire then
                table.insert(wires, { entity = piece, pos = transform.trans })
                Stats.Add("navWireBuildsSkipped")
            end
            local isEmplacement = not isStation and not isWire and not FORT_SKIP[category]
                and piece.reconstructionType == 1 and EMPLACEMENT_CATEGORIES[category] == true
            local isFort = not isStation and not isWire and not isEmplacement and not FORT_SKIP[category]
                and (piece.maxHealth or 0) < FORT_MAX_HEALTH
            -- Config.BotBuilds "limited": supply / repair stations, bridges and gun emplacements only (machine guns,
            -- anti-aircraft, anti-tank).
            local isBridge = false
            if Config.BotBuilds ~= "all" then
                isBridge = not isStation and not isWire and not isEmplacement and Build.IsBridge(category, d)
                local kind = isStation and "station" or isEmplacement and "emplacement" or isBridge and "bridge" or isFort and "skipped" or nil
                if kind then
                    buildKinds[kind .. " " .. (category ~= "" and category or "?")] = (buildKinds[kind .. " " .. (category ~= "" and category or "?")] or 0) + 1
                end
                isFort = isBridge
            end
            if isStation or isEmplacement or isFort then
                local nearest, nearestDistance = nil, (isStation and STATION_RANGE) or ((isEmplacement or isBridge) and EMPLACEMENT_RANGE) or FORT_RANGE
                for _, p in ipairs(points) do
                    local distance = flat(transform.trans, p.position)
                    if distance <= nearestDistance then
                        nearest, nearestDistance = p, distance
                    end
                end
                if nearest then
                    table.insert(list, { entity = piece, key = nearest.key, category = category ~= "" and category or "fortification",
                        restriction = d.TeamRestriction or 0, distance = nearestDistance, fort = isFort, emplacement = isEmplacement })
                elseif isEmplacement and not surveyed then
                    local bestD = math.huge
                    for _, p in ipairs(points) do
                        bestD = math.min(bestD, flat(transform.trans, p.position))
                    end
                    table.insert(skippedSpec, string.format("%s(%.0fhp,%.0fm)", category, piece.maxHealth or 0, bestD))
                end
            elseif piece.reconstructionType == 1 and not surveyed then
                local bestD = math.huge
                for _, p in ipairs(points) do
                    bestD = math.min(bestD, flat(transform.trans, p.position))
                end
                table.insert(skippedSpec, string.format("%s(%.0fhp,%.0fm)", category, piece.maxHealth or 0, bestD))
            end
        end
        entity = iterator:Next()
    end
    wirePieces = wires
    if not buildKindsTold and next(buildKinds) then
        buildKindsTold = true
        local parts = {}
        for kind, n in pairs(buildKinds) do
            table.insert(parts, kind .. " x" .. n)
        end
        table.sort(parts)
        Log.Notice("bot builds (limited): " .. table.concat(parts, ", "):sub(1, 1500))
    end
    table.sort(list, function(a, b)
        local pa = Build.SUPPLY_PRIORITY[a.category] or (a.emplacement and EMPLACEMENT_PRIORITY or 99)
        local pb = Build.SUPPLY_PRIORITY[b.category] or (b.emplacement and EMPLACEMENT_PRIORITY or 99)
        if pa ~= pb then
            return pa < pb
        end
        return a.distance < b.distance
    end)
    -- Once a level: what each flag has round it (a flag with none can't get one - the level places them).
    if not surveyed then
        surveyed = true
        for _, p in ipairs(points) do
            local parts = {}
            local forts, fortsBuilt, kinds = 0, 0, {}
            for _, s in ipairs(list) do
                if s.key == p.key and (s.fort or s.emplacement) then
                    forts += 1
                    fortsBuilt += s.entity.isConstructed and 1 or 0
                    kinds[s.category] = (kinds[s.category] or 0) + 1
                elseif s.key == p.key then
                    local e = s.entity
                    table.insert(parts, string.format("%s %d at %.0f m: %.0f/%.0f%s%s%s", s.category, e.uniqueId, s.distance,
                        e.currentHealth or -1, e.maxHealth or -1, e.isBuildLocked and " locked" or "", e.isEnabled and "" or " off",
                        s.restriction ~= 0 and (" team " .. s.restriction .. " only") or ""))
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
        if #skippedSpec > 0 then
            Log.Info("fortify: skipped specialized piece(s): " .. table.concat(skippedSpec, ", "))
        end
    end
    return list
end

local function valid(list)
    for _, s in ipairs(list) do
        if not s.entity.isValid then
            return false
        end
    end
    return true
end

local function noteProgress(piece)
    local id = piece.uniqueId
    local health = piece.currentHealth or 0
    local p = progress[id]
    if not p or health > p.health + 0.01 then
        progress[id] = { health = health, at = Clock.now, builtOn = p and p.builtOn, skipUntil = p and p.skipUntil or 0 }
    elseif health < p.health - 0.01 then
        p.health = health
    end
end

-- Not skipped, and - once a builder was on it - it gained something in STALL_TIME (else skipped for SKIP_TIME).
local function buildableNow(s)
    local piece = s.entity
    local p = progress[piece.uniqueId]
    if p and Clock.now < p.skipUntil then
        return false
    end
    if p and p.builtOn and Clock.now - math.max(p.at, p.builtOn) > STALL_TIME then
        p.skipUntil, p.builtOn = Clock.now + SKIP_TIME, nil
        Stats.Add("fortifySkipped")
        Log.Limited("fortify skip", string.format("fortify: %s %d by flag %s gained nothing in %.0f s at %.0f/%.0f - left for %.0f s",
            s.category, piece.uniqueId, tostring(Points.Get(s.key) and Points.Get(s.key).name), STALL_TIME, piece.currentHealth or 0,
            piece.maxHealth or 0, SKIP_TIME))
        return false
    end
    return true
end

-- The team's stations to build now: by an active (capturable or staging) flag it holds in the combat area, enabled,
-- unfinished, open to it, not part-built by the other team, and one the game's build tool takes.
local function stationsFor(team)
    local list = {}
    local stationCount, emplacementCount, fortCount = 0, 0, 0
    local perFlag, perFlagEmplacement = {}, {}
    for _, s in ipairs(stations) do
        local p = Points.Get(s.key)
        local piece = s.entity
        -- (Stations first, then emplacements up to TEAM_EMPLACEMENT_JOBS, then regular forts up to TEAM_FORT_JOBS.)
        local room
        if s.emplacement then
            room = emplacementCount < TEAM_EMPLACEMENT_JOBS and (perFlagEmplacement[s.key] or 0) < FLAG_EMPLACEMENT_JOBS
        elseif s.fort then
            room = fortCount < TEAM_FORT_JOBS and (perFlag[s.key] or 0) < FLAG_FORT_JOBS
        else
            room = stationCount < TEAM_JOBS
        end
        if room and p and Points.Secured(p, team) and (Points.IsCapturable(p) or Points.IsStaging(p))
            and p.position and not Game:IsOutsideCombatArea(p.position, team)
            and (s.restriction == 0 or s.restriction == team) and piece.isValid and piece.isEnabled
            and not piece.isConstructed and ((piece.reconstructionType or 0) == 0 or ((s.fort or s.emplacement) and piece.reconstructionType == 1))
            and not ((piece.currentHealth or 0) > 0 and (piece.team or 0) ~= 0 and piece.team ~= team) and Build.ToolCanBuild(piece, team) then
            noteProgress(piece)
            if buildableNow(s) then
                table.insert(list, s)
                if s.emplacement then
                    emplacementCount += 1
                    perFlagEmplacement[s.key] = (perFlagEmplacement[s.key] or 0) + 1
                elseif s.fort then
                    fortCount += 1
                    perFlag[s.key] = (perFlag[s.key] or 0) + 1
                else
                    stationCount += 1
                end
                if stationCount >= TEAM_JOBS and emplacementCount >= TEAM_EMPLACEMENT_JOBS and fortCount >= TEAM_FORT_JOBS then
                    break
                end
            end
        end
    end
    return list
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

local function clearOrphanBuiltOn(activeJobs, aliveSet)
    local assignedIds = {}
    for playerId, job in pairs(activeJobs) do
        if (not aliveSet or aliveSet[playerId]) and job.station and job.station.entity and job.station.entity.isValid then
            assignedIds[job.station.entity.uniqueId] = true
        end
    end
    for id, p in pairs(progress) do
        if p.builtOn and not assignedIds[id] then
            p.builtOn = nil
        end
    end
end

local function assign(alive, botsById)
    local previous = jobs
    jobs = {}
    local aliveSet = {}
    for _, entry in ipairs(alive) do
        aliveSet[entry.id] = true
    end
    clearOrphanBuiltOn(previous, aliveSet)
    for team = 1, 2 do
        local candidates = {}
        for _, entry in ipairs(alive) do
            local bot = botsById[entry.id]
            if entry.team == team and not entry.onGunPost and bot and free(bot, entry.position) then
                table.insert(candidates, entry)
            end
        end
        for _, s in ipairs(stationsFor(team)) do
            local at = s.entity.transform.trans
            local best, bestCost, bestIndex = nil, math.huge, nil
            local id = s.entity.uniqueId
            local sk = spotKey(s)
            -- A Specialized piece (MG / AT / AA emplacement, ReconstructionType 1): only a support's build tool takes it.
            local specialized = s.entity.reconstructionType == 1
            for index, entry in ipairs(candidates) do
                local d = flat(entry.position, at)
                local dy = d < FORTIFY_FLOOR_RANGE and math.abs(entry.position.y - at.y) or 0.0
                local old = previous[entry.id]
                local oldId = old and old.station.entity.isValid and old.station.entity.uniqueId or nil
                local keeping = oldId == id
                local floorOk = keeping or not (s.fort or s.emplacement) or dy <= FORTIFY_MAX_DY
                local cost = keeping and (d - 1e6) or d
                if not keeping and dy > FORTIFY_FLOOR_DY then
                    cost += FORTIFY_FLOOR_PENALTY
                end
                local support = botsById[entry.id].kitClass == "Support"
                if support then
                    cost -= SUPPORT_BONUS
                end
                local barred = not keeping and isBarred(entry.id, id, sk)
                if floorOk and d <= ASSIGN_RANGE and cost < bestCost and not barred and (support or not specialized) then
                    best, bestCost, bestIndex = entry, cost, index
                end
            end
            if best then
                table.remove(candidates, bestIndex)
                local old = previous[best.id]
                local oldId = old and old.station.entity.isValid and old.station.entity.uniqueId or nil
                -- (Matched by the station's id: each scan makes new entries.)
                local timeout = old and (old.reached and JOB_TIMEOUT or old.reachTimeout) or UNREACHED_JOB_TIMEOUT
                if oldId == id and not old.gainAt and Clock.now - old.since > timeout then
                    -- No build hit yet (stuck or busy): someone else; bar this bot from that spot for RELEASE_TIME.
                    barJob(best.id, s)
                    Stats.Add("fortifyJobTimeouts")
                    Log.Limited("fortify timeout", string.format("fortify: %s's job at the %s by flag %s: no build hit in %.0f s - released",
                        tostring(best.player.name), s.category, tostring(Points.Get(s.key).name), timeout))
                elseif oldId == id then
                    old.station = s
                    jobs[best.id] = old
                else
                    jobs[best.id] = { station = s, at = at, since = Clock.now,
                        reachTimeout = UNREACHED_JOB_TIMEOUT + flat(best.position, at) * UNREACHED_PER_METRE }
                    Stats.Add((s.fort or s.emplacement) and "fortifyFortJobs" or "fortifyJobs")
                    if specialized then
                        Stats.Add("fortifyEmplacementJobs")
                    end
                    if botsById[best.id].kitClass == "Support" then
                        Stats.Add("fortifyJobsBySupports")
                    end
                    Log.Limited("fortify job", string.format("fortify: %s (team %d) -> build the %s by flag %s, %.0f m away (%.0f/%.0f)",
                        tostring(best.player.name), team, s.category, tostring(Points.Get(s.key).name), flat(best.position, at),
                        s.entity.currentHealth or 0, s.entity.maxHealth or 0))
                end
            end
        end
    end
    clearOrphanBuiltOn(jobs, nil)
end

-- Once a simulation tick (flag modes). botsById: player id -> Bot (only bots get jobs).
function Fortify.Update(deltaTime, alive, botsById)
    refreshTimer -= deltaTime
    if refreshTimer > 0 then
        return
    end
    refreshTimer = REFRESH
    scanTimer -= REFRESH
    if scanTimer <= 0 or not valid(stations) then
        scanTimer = SCAN_EVERY
        stations = scan()
        wireMarkTimer = 0
        Stats.Add("fortifyScans")
    end
    -- Proactive barbed wire oracle: mark every currently constructed wire piece on NavMesh every 5 s (12 s TTL),
    -- so bots route around wire BEFORE getting pricked; once destroyed, the lane reopens automatically.
    wireMarkTimer -= REFRESH
    if wireMarkTimer <= 0 and #wirePieces > 0 then
        wireMarkTimer = 5.0
        for _, w in ipairs(wirePieces) do
            if w.entity and w.entity.isValid and w.entity.isConstructed then
                NavMesh:MarkObstacle(w.pos, 1.8, 12)
                LocalNav.NoteWireSpot(w.pos, 12.0)
                Stats.Add("navWireOracleMarks")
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
    local piece = job.station.entity
    local base = piece.isValid and piece.transform and piece.transform.trans
    if not base then
        jobs[bot.player.id] = nil
        Build.Stop(bot)
        return false
    end
    local o = bot.objective
    if o and (o.escort ~= nil or o.retreating) then
        jobs[bot.player.id] = nil
        Build.Stop(bot)
        return false
    end
    local flagName = tostring(Points.Get(job.station.key) and Points.Get(job.station.key).name)
    o.why = string.format("build the %s by flag %s", job.station.category, flagName)
    local feet = transform.trans
    if job.stand and job.sideAt and Clock.now - job.sideAt > STAND_RETRY then
        job.sides = (job.sides or 0) + 1
        job.stand = Build.StandSpot(base, feet, STAND_DISTANCE, job.sides * 2.1) or job.stand
        job.sideAt = Clock.now
        Stats.Add("fortifySideMoves")
    end
    if not job.stand then
        local _, standStatus = Build.ResolveStandSpot(job, piece.uniqueId or piece, base, feet, STAND_DISTANCE, soldier)
        if standStatus == "deferred" then
            o.activity = "waiting for build spot"
            return true
        end
    end
    local stand = job.stand or base
    local d = flat(feet, stand)
    -- In reach only with a clear eye line (checked twice a second); blocked at the stand spot itself: try the next side.
    local fromBase = flat(feet, base)
    local near = Build.InReach(feet, base, fromBase)
    if near and (not job.lineAt or Clock.now - job.lineAt > 0.5) then
        job.lineAt, job.lineClear = Clock.now, Build.EyeLineClear(feet, base)
        if not job.lineClear and d <= 0.6 then
            job.sides = (job.sides or 0) + 1
            job.stand = Build.StandSpot(base, feet, STAND_DISTANCE, job.sides * 2.1) or job.stand
            stand = job.stand or base
            d = flat(feet, stand)
            Stats.Add("fortifyBlockedSideMoves")
        end
    end
    if d > 0.6 and not (near and job.lineClear) then
        -- Failures counted from this job's start: nav.failed carries over from earlier goals (and drops on a path).
        local failed = bot.nav and bot.nav.failed or 0
        if not job.navFailBase or failed < job.navFailBase then
            job.navFailBase = failed
        end
        if not job.reached and failed - job.navFailBase >= NAV_FAIL_ABORT then
            barJob(bot.player.id, job.station)
            jobs[bot.player.id] = nil
            Build.Stop(bot)
            Stats.Add("fortifyJobTimeouts")
            Log.Limited("fortify timeout", string.format("fortify: %s couldn't path to %s by flag %s - released",
                bot.name, job.station.category, flagName))
            return false
        end
        o.activity = string.format("to the station (%.0f m)", d)
        Navigator.NavigateTo(bot, transform, stand, deltaTime, d > 15)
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
    local p = progress[piece.uniqueId]
    if p and state == "building" and not p.builtOn then
        p.builtOn = Clock.now
    end
    if state == "building" then
        local health = piece.currentHealth or 0
        job.sideAt = job.sideAt or Clock.now
        if job.lastHealth ~= nil and health > job.lastHealth + 0.01 then
            job.gainAt = Clock.now
            job.sideAt = Clock.now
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
    if state == "done" or state == "gone" then
        jobs[bot.player.id] = nil
        return false
    end
    return true
end

-- An enemy in view: keep building while it is over BUILD_IGNORE_RANGE away and nobody has hit the builder lately.
function Fortify.Commit(bot, transform, enemy)
    local o = bot.objective
    if o and (o.escort ~= nil or o.retreating) then
        return false
    end
    local job = jobs[bot.player.id]
    if not job or flat(transform.trans, job.stand or job.at) > 4.0 or (bot.combat.attackerTimer or 0) > 0 then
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
