-- Bots in a human-led squad play with the human: they go for the flag the leader ordered, else the flag the leader is
-- at, else escort the leader on their own spot round it. Not in plant modes, Outpost or Final Stand.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Points = require('Points')

local SquadLead = {}

local LEADER_FLAG_RANGE = 50.0
local IMPLICIT_EXIT_MARGIN = 6.0 -- m beyond LEADER_FLAG_RANGE before dropping an active implicit flag immediately
local IMPLICIT_EXIT_HOLD = 1.5 -- s leader must stay in [LEADER_FLAG_RANGE, +IMPLICIT_EXIT_MARGIN) before switching to escort
local IMPLICIT_SWITCH_MARGIN = 10.0 -- m closer a new flag must be to switch implicit leader-follow immediately
local IMPLICIT_SWITCH_HOLD = 1.5 -- s a closer flag must stay nearest before switching implicit leader-follow
local ESCORT_RADIUS = { 6.0, 14.0 }
local ESCORT_LEASH = 20.0  -- the spot is picked again when the leader is this far from it
local CACHE_TIME = 1.0
local ORDER_FLAG_RANGE = 30.0 -- m from the ordered entity to the flag it is taken for
local ESCORT_NAV_OWNER = "squadLeadEscort"

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

local orders = {} -- "team:squad" -> { point = capturePoint, issuer = humanSquadLeader }
local reinfOrders = {} -- team*1024+squad -> { key = flagKey, expiresAt = number, callerId = number }
local implicitFlags = {} -- team*1024+squad -> { key, secured, leader, candidateKey, candidateSince, exitSince }
local squadLeaders = {} -- team*1024+squad -> { at, leader }

-- A level: the old level's orders go.
function SquadLead.Reset()
    orders = {}
    reinfOrders = {}
    implicitFlags = {}
    squadLeaders = {}
end

local function clearImplicitFlag(teamId, squadId)
    if not teamId or not squadId or squadId == 0 then
        return
    end
    local state = implicitFlags[teamId * 1024 + squadId]
    if state then
        state.key = nil
        state.secured = false
        state.leader = nil
        state.candidateKey = nil
        state.candidateSince = 0.0
        state.exitSince = nil
    end
end

-- The live capturable non-base flag ordered by a still-valid human squad leader of (teamId, squadId), plus the issuer.
-- Does not require the leader to be alive or on foot (orders persist while the leader is dead or in a vehicle).
local function activeOrder(teamId, squadId)
    if not teamId or not squadId or squadId == 0 then
        return nil, nil
    end
    local orderKey = teamId .. ":" .. squadId
    local entry = orders[orderKey]
    if not entry then
        return nil, nil
    end
    local issuer = entry.issuer
    if not issuer or not issuer.isValid or issuer.onlineId == 0
        or issuer.teamId ~= teamId or issuer.squadId ~= squadId or not issuer.isSquadLeader then
        orders[orderKey] = nil
        return nil, nil
    end
    local live = Points.Get(entry.point.key)
    if not live or not Points.IsCapturable(live) or Points.IsBase(live) then
        orders[orderKey] = nil
        return nil, nil
    end
    return live, issuer
end

-- A human squad leader ordered the entity at x, y, z: a capturable flag there becomes the squad's order, else none.
function SquadLead.OnSquadOrder(player, x, y, z)
    if player.onlineId == 0 or player.squadId == 0 or not player.isSquadLeader then
        return
    end
    local at = vector.create(x, y, z)
    local best, bestDistance = nil, ORDER_FLAG_RANGE
    for _, p in ipairs(Points.List()) do
        local d = flat(p.position, at)
        if Points.IsCapturable(p) and d < bestDistance then
            best, bestDistance = p, d
        end
    end
    orders[player.teamId .. ":" .. player.squadId] = best and { point = best, issuer = player } or nil
    Stats.Add(best and "squadOrders" or "squadOrdersNotFlag")
    Log.Notice(string.format("squad order: %s (team %d squad %d) -> %s", tostring(player.name), player.teamId,
        player.squadId, best and ("flag " .. best.name) or string.format("not a flag, at [%.0f, %.0f]", x, z)))
end

-- Cached human squad leader handle for (teamId, squadId), refreshed at most once per CACHE_TIME s or on invalidation.
local function cachedHumanLeader(teamId, squadId, excludePlayer)
    local squadKey = teamId * 1024 + squadId
    local entry = squadLeaders[squadKey]
    local leader = entry and entry.leader or nil
    local leaderInvalid = leader ~= nil and (not leader.isValid or leader.teamId ~= teamId
        or leader.squadId ~= squadId or not leader.isSquadLeader)
    if not entry or leaderInvalid or Clock.now - entry.at >= CACHE_TIME or Clock.now < entry.at then
        if not entry then
            entry = { at = Clock.now, leader = nil }
            squadLeaders[squadKey] = entry
        else
            entry.at = Clock.now
            entry.leader = nil
        end
        if PlayerManager and PlayerManager.GetPlayersBySquad then
            local mates = PlayerManager:GetPlayersBySquad(teamId, squadId)
            if mates then
                for i = 1, #mates do
                    local mate = mates[i]
                    if mate and mate ~= excludePlayer and mate.isValid and mate.onlineId ~= 0 and mate.isSquadLeader then
                        entry.leader = mate
                        break
                    end
                end
            end
        end
        leader = entry.leader
    end
    if not leader or leader == excludePlayer or not leader.isValid or leader.teamId ~= teamId
        or leader.squadId ~= squadId or not leader.isSquadLeader then
        if entry then
            entry.leader = nil
        end
        return nil
    end
    return leader
end

-- The bot's squad's human leader with a living soldier on foot, or nil (cached CACHE_TIME s per team and squad).
local function leaderOf(bot)
    local me = bot.player
    local squadId = me.squadId
    if not squadId or squadId == 0 then
        return nil
    end
    local leader = cachedHumanLeader(me.teamId, squadId, me)
    if not leader or leader.inVehicle then
        return nil
    end
    local soldier = leader.soldier
    return soldier and soldier.isAlive and leader or nil
end

-- The live capturable non-base flag the bot's human squad leader ordered, or nil.
function SquadLead.OrderedFlag(bot)
    local me = bot and bot.player
    if not me or me.squadId == 0 then
        return nil
    end
    local ordered = activeOrder(me.teamId, me.squadId)
    return ordered
end

-- The live capturable non-base flag ordered by the human squad leader of (teamId, squadId), or nil.
function SquadLead.OrderedFlagForSquad(teamId, squadId)
    if not teamId or not squadId or squadId == 0 then
        return nil
    end
    local ordered = activeOrder(teamId, squadId)
    return ordered
end

-- Reuses the 1 Hz squadLeaders cache (zero per-tick GetPlayersBySquad bridge allocations) while immediately
-- invalidating whenever the leader leaves the squad, switches team, loses leader status, or disconnects.
local function isValidHumanCaller(teamId, squadId, callerId)
    local leader = cachedHumanLeader(teamId, squadId, nil)
    return leader ~= nil and (callerId == nil or leader.id == callerId)
end

local function activeHumanSupport(teamId, squadId, reinf)
    if not teamId or not squadId or squadId <= 0 then
        return nil, nil
    end
    local sk = teamId * 1024 + squadId
    if reinf and reinf.ActiveSquadOp then
        local supOp = reinf.ActiveSquadOp(teamId, squadId)
        if supOp and supOp.isHuman and supOp.flagKey ~= nil
            and isValidHumanCaller(teamId, squadId, supOp.callerId) then
            local live = Points.Get(supOp.flagKey)
            if live and Points.IsCapturable(live) and not Points.IsBase(live)
                and (not Points.Secured(live, teamId) or live.contested) then
                local rec = reinfOrders[sk]
                if not rec then
                    rec = {}
                    reinfOrders[sk] = rec
                end
                rec.key = live.key
                rec.expiresAt = supOp.endAt
                rec.callerId = supOp.callerId
                return live, supOp
            end
        end
        reinfOrders[sk] = nil
        return nil, nil
    end
    local rec = reinfOrders[sk]
    if not rec or Clock.now >= rec.expiresAt or not isValidHumanCaller(teamId, squadId, rec.callerId) then
        reinfOrders[sk] = nil
        return nil, nil
    end
    local live = Points.Get(rec.key)
    if not live or not Points.IsCapturable(live) or Points.IsBase(live)
        or (Points.Secured(live, teamId) and not live.contested) then
        reinfOrders[sk] = nil
        return nil, nil
    end
    return live, nil
end

-- True when the bot is locked to a valid active human squad order, active human reinforcement push, or living human leader at a flag.
function SquadLead.HasActiveOrder(bot, reinf)
    local o = bot and bot.objective
    local me = bot and bot.player
    if not o or not me or not me.squadId or me.squadId == 0 then
        return false
    end
    if activeOrder(me.teamId, me.squadId) then
        return true
    end
    if activeHumanSupport(me.teamId, me.squadId, reinf) then
        return true
    end
    local leader = leaderOf(bot)
    if leader and o.squadLeadFlag then
        local st = implicitFlags[me.teamId * 1024 + me.squadId]
        if st and st.leader == leader and st.key == o.squadLeadFlag then
            local live = Points.Get(o.squadLeadFlag)
            if live and Points.IsCapturable(live) and not Points.IsBase(live) then
                return true
            end
        end
    end
    return false
end

local function clearSquadLeadFlag(o)
    if o.squadLeadFlag then
        if o.directorKey == o.squadLeadFlag then
            o.directorKey = nil
        end
        o.squadLeadFlag = nil
    end
end

-- Before the flag choice: the leader's flag becomes the bot's pick. Returns the escort spot, or nil.
-- Optional `reinf` (Reinforcements module) routes a human leader's squad straight onto the flag their leader just
-- supported with smoke, sector artillery, or V-1/JB-2 even without an explicit Q-order.
function SquadLead.Think(bot, reinf)
    local o = bot.objective
    local teamId = bot.player.teamId
    local squadId = bot.player.squadId
    -- The leader's order first (validates issuer and persists while the leader is dead or in a vehicle).
    local ordered, issuer = activeOrder(teamId, squadId)
    if ordered then
        clearImplicitFlag(teamId, squadId)
        o.directorKey = ordered.key
        local held = Points.Secured(ordered, teamId)
        o.directorRole = held and 2 or 1
        o.defenderRole = held
        o.escort = nil
        if o.squadLeadFlag ~= ordered.key then
            o.squadLeadFlag = ordered.key
            if o.flag then
                o.flag.timer = 0
            end
            Stats.Add("squadOrderFlagPicks")
            Log.Limited("squad order", string.format("%s follows its leader %s's order: flag %s", bot.name,
                tostring(issuer.name), ordered.name))
        end
        return nil
    end
    local supLive, supOp = activeHumanSupport(teamId, squadId, reinf)
    if supLive then
        clearImplicitFlag(teamId, squadId)
        o.directorKey = supLive.key
        local held = Points.Secured(supLive, teamId)
        o.directorRole = held and 2 or 1
        o.defenderRole = held
        o.escort = nil
        if o.squadLeadFlag ~= supLive.key then
            o.squadLeadFlag = supLive.key
            if o.flag then
                o.flag.timer = 0
            end
            Stats.Add("squadReinfFlagPicks")
            Log.Limited("squad reinf push", string.format("%s surges on human %s support at flag %s",
                bot.name, tostring(supOp and supOp.role or "support"), tostring(supLive.name)))
        end
        return nil
    end
    local leader = leaderOf(bot)
    if not leader then
        clearImplicitFlag(teamId, squadId)
        o.escort = nil
        clearSquadLeadFlag(o)
        return nil
    end
    local squadKey = teamId * 1024 + squadId
    local state = implicitFlags[squadKey]
    local incKey = (state and state.leader == leader) and state.key or nil
    local at = leader.soldier.worldTransform.trans
    local best, bestDistance = nil, LEADER_FLAG_RANGE
    local incumbent, incumbentDistance = nil, LEADER_FLAG_RANGE + IMPLICIT_EXIT_MARGIN
    for _, p in ipairs(Points.List()) do
        if Points.IsCapturable(p) and not Points.IsBase(p) then
            local d = flat(p.position, at)
            if d < bestDistance then
                best, bestDistance = p, d
            end
            if incKey ~= nil and p.key == incKey and d < incumbentDistance then
                incumbent, incumbentDistance = p, d
            end
        end
    end
    -- Brief hysteresis when the leader steps just past LEADER_FLAG_RANGE (e.g. 49.8 <-> 50.2 m) so followers do not
    -- repeatedly cancel in-flight paths between the implicit flag and escort. Clear exits (>= +IMPLICIT_EXIT_MARGIN)
    -- or sustained departure (>= IMPLICIT_EXIT_HOLD) still drop to escort cleanly.
    local holdingExit = false
    if not best and incumbent ~= nil then
        local incSecured = Points.Secured(incumbent, teamId)
        local incInvalidated = incSecured and not state.secured
        if not incInvalidated then
            if state.exitSince == nil or Clock.now < state.exitSince then
                state.exitSince = Clock.now
            end
            if (Clock.now - state.exitSince) < IMPLICIT_EXIT_HOLD then
                best = incumbent
                holdingExit = true
            end
        end
    end
    if best then
        local keepingChallenger = false
        if incumbent ~= nil and best ~= incumbent then
            local incSecured = Points.Secured(incumbent, teamId)
            local bestSecured = Points.Secured(best, teamId)
            local incInvalidated = (incSecured and not bestSecured) or (incSecured and not state.secured)
            if not incInvalidated and (incumbentDistance - bestDistance) < IMPLICIT_SWITCH_MARGIN then
                if state.candidateKey ~= best.key or Clock.now < state.candidateSince then
                    state.candidateKey = best.key
                    state.candidateSince = Clock.now
                end
                if (Clock.now - state.candidateSince) < IMPLICIT_SWITCH_HOLD then
                    best = incumbent
                    keepingChallenger = true
                end
            end
        end
        if not state then
            state = { key = nil, secured = false, leader = nil, candidateKey = nil, candidateSince = 0.0, exitSince = nil }
            implicitFlags[squadKey] = state
        end
        local held = Points.Secured(best, teamId)
        state.key = best.key
        state.secured = held
        state.leader = leader
        if not holdingExit then
            state.exitSince = nil
        end
        if not keepingChallenger then
            state.candidateKey = nil
            state.candidateSince = 0.0
        end
        o.directorKey = best.key
        o.directorRole = held and 2 or 1
        o.defenderRole = held
        o.escort = nil
        if o.squadLeadFlag ~= best.key then
            o.squadLeadFlag = best.key
            if o.flag then
                o.flag.timer = 0
            end
            Stats.Add("squadLeadFlagPicks")
            Log.Limited("squad lead flag", string.format("%s goes with its leader %s to flag %s", bot.name, tostring(leader.name), best.name))
        end
        return nil
    end
    clearImplicitFlag(teamId, squadId)
    clearSquadLeadFlag(o)
    -- Vehicle drivers (tanks/LVTs/cars) skip the 10-25 m pedestrian escort leash when no flag is ordered, so they
    -- keep pushing frontline objectives instead of parking idly behind the human squad leader.
    if bot.drive and bot.drive.phase == "driving" then
        o.escort = nil
        return nil
    end
    -- Its own spot round the leader, picked again once the leader has moved off it.
    local e = o.escort
    if not e or flat(e.around, at) > ESCORT_LEASH then
        local angle = (bot.player.id * 2.39996) % (2 * math.pi)
        local radius = ESCORT_RADIUS[1] + (bot.player.id * 0.618 % 1) * (ESCORT_RADIUS[2] - ESCORT_RADIUS[1])
        local spot = vector.create(at.x + math.cos(angle) * radius, at.y, at.z + math.sin(angle) * radius)
        e = { around = at, spot = NavMesh:Snap(spot) or spot, leader = leader.name }
        o.escort = e
        Stats.Add("squadLeadEscortSpots")
    end
    return e.spot
end

-- Walk to the escort spot round the leader and watch there. False when there's no escort.
function SquadLead.Move(bot, transform, deltaTime, Navigator, Steering)
    local e = bot.objective.escort
    if not e then
        return false
    end
    local feet = transform.trans
    local d = flat(feet, e.spot)
    bot.objective.why = "with its squad leader " .. tostring(e.leader)
    bot.objective.activity = string.format("%.0f m from its spot by the leader", d)
    if d > 3 then
        Navigator.NavigateTo(bot, transform, e.spot, deltaTime, d > 15, true, ESCORT_NAV_OWNER)
    else
        Steering.LookAround(bot, transform, 2.0, deltaTime)
    end
    Stats.Add("squadLeadEscortTicks")
    return true
end

return SquadLead
