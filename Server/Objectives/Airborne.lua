-- Airborne: attackers spawn in transport planes, jump over the defenders' four artillery guns and blow them up with a
-- bomb one of them carries; defenders guard the guns, defuse plants and destroy dropped bombs. Planting / defusing is
-- Rush.lua's and Mcoms.lua's; this file adds the planes, the bombs (read from their ID_M_DEFUSE_EXPLOSIVES interaction)
-- and the rule that only the carrier may plant (the others fetch, escort or press the guns).

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Steering = require('../Movement/Steering')
local Perception = require('../Combat/Perception')
local Navigator = require('../Movement/Navigator')
local Doors = require('../Movement/Doors')
local Vehicles = require('../Vehicles')
local Mcoms = require('Mcoms')
local Rush = require('Rush')

local Airborne = {}

local BOMB_HINT = "ID_M_DEFUSE_EXPLOSIVES"
local REFRESH = 0.25
-- Within this distance (flat m) of an active enemy gun a bomb carrier commits to planting with an enemy in view.
local ARM_COMMIT_RANGE = 6.0
-- The bomb's own interaction (EBX Airborne_Bomb UseWithinRadius 2): a defender taps interact within this.
local BOMB_USE_RADIUS = 2.0
-- A carrier: an attacker this close to the bomb (flat), within 2.5 m of its height.
local CARRY_RADIUS = 2.0
-- Bots sent for a loose bomb (the nearest of each team), and how far a defender goes for one.
local FETCHERS = 2
local DEFENDER_BOMB_RANGE = 80.0
-- An attacker sent for a loose bomb goes for it with an enemy in view within this (flat m) (Airborne.Commit).
local FETCH_COMMIT_RANGE = 15.0
-- A jump: over the nearest gun within this (flat m), else once the plane has passed its closest point to it, else after
-- this long aboard.
local JUMP_RANGE = 120.0
local JUMP_AFTER = 60.0
-- Escorts: the nearest this many attackers within ESCORT_RANGE m of a carrier, this far round it. The rest press the
-- guns, split over them.
local ESCORTS = 4
local ESCORT_RANGE = 150.0
local ESCORT_RADIUS = 8.0
-- An escort never stands closer than this (m) to its carrier: it backs off (doorways and rooms stay clear for it).
local ESCORT_MIN_M = 4.0
-- A gun is threatened while a bomb (carried or loose) is within this (m) of it, and THREAT_LINGER s after; defenders
-- within GATHER_RANGE then guard it instead of their own pick (a quarter of the team per gun was too few).
local THREAT_RANGE = 120.0
local GATHER_RANGE = 200.0
-- A gun threatened only by a bomb lying on its landing spot gathers the defenders within this (m), besides its own guards.
local QUIET_GATHER_RANGE = 60.0
-- The defenders' home guns follow the attackers: every WEIGHT_PERIOD s, those within WEIGHT_RANGE m of each live gun.
local WEIGHT_PERIOD = 10.0
local WEIGHT_RANGE = 80.0
-- Splitting over two urgent guns: this many metres nearer counts as one defender fewer going there.
local GATHER_BALANCE_M = 40.0
local THREAT_LINGER = 30.0
-- While a gun is urgent, one defender in this many stays on its own gun; the rest go.
local URGENT_STAY_ONE_IN = 6
-- A defender this close (flat m) to its planted gun goes for the defuse with an enemy in view (Airborne.Commit).
-- (Rush's 6 m did no better.)
local DEFUSE_COMMIT_RANGE = 15.0
-- A threatened gun with attackers within OCCUPIED_RANGE (flat m): its defenders stop STAGE_RADIUS m out, crouched and
-- facing it, to clear them before walking in (walking up standing got them killed). The hold ends after STAGE_TIME s,
-- or once the carrier is within STAGE_CARRIER_RANGE of the gun (else it holds nearly all round).
local OCCUPIED_RANGE = 20.0
local STAGE_RADIUS = 35.0
local STAGE_TIME = 10.0
local STAGE_CARRIER_RANGE = 60.0
-- How far from a gun (flat m) a defender's guard spot is, picked once per bot.
local GUARD_RADIUS_MIN = 8.0
local GUARD_RADIUS_MAX = 25.0
-- Group retake of a planted gun: defenders RETAKE_STAY_RANGE-RETAKE_RANGE m away gather RETAKE_RALLY_RADIUS m out, then
-- push in once RETAKE_GROUP are there or RETAKE_LATEST s after the plant (a defuse started by then beats the 30 s fuse).
local RETAKE_RANGE = 150.0
local RETAKE_STAY_RANGE = 20.0
local RETAKE_RALLY_RADIUS = 38.0
local RETAKE_GATHER_RADIUS = 12.0
local RETAKE_GROUP = 6
local RETAKE_LATEST = 16.0
local TWO_PI = 2 * math.pi
-- A fetcher's way in (points a metre apart, the last this many) and how far (m) / how long (s) a new carrier backs out
-- along it before it goes for the gun.
local FETCH_TRAIL_POINTS = 25
-- A miss on a bomb: out of its 1.5 m pickup sphere (the pickup is its OnEnter) to this far, along its way in, within
-- this long, before walking onto it again.
local STEP_OUT_M = 2.5
local STEP_OUT_TIME = 6.0
-- A fetcher this near a bomb with a wall between follows the way in of the first bot that reached it (entryTrails).
local ENTRY_TRAIL_RANGE = 25.0
-- A carried bomb counts a gun another carried bomb already goes to this much farther (targetGun), among the guns no more
-- than SPREAD_MAX_EXTRA_M farther than the nearest (the carried bomb's ~60 s fuse).
local SPREAD_PENALTY_M = 75.0
local SPREAD_MAX_EXTRA_M = 40.0
-- A fetcher stalled behind a wall goes round to a spot this far from the bomb with a clear line to it (wayInSpot):
-- outside BadGoals' 3 m mark on the bomb's own spot. Given up after WAY_IN_TIME s.
local WAY_IN_RADII = { 3.5, 5.0 }
local WAY_IN_TIME = 20.0
-- A human attacker's claim on a loose bomb (claimForHumans): within this range, lapsing after this long with no this
-- many metres nearer, or once the bomb has lain dropped this long; a lapsed claim isn't made again for this long.
local HUMAN_CLAIM_RANGE = 120.0
local HUMAN_CLAIM_STALL = 10.0
local HUMAN_CLAIM_PROGRESS = 5.0
local HUMAN_CLAIM_DROPPED = 15.0
local HUMAN_CLAIM_LAPSE = 30.0
-- An attacker holding a planted gun: a spot PRESS_RADIUS_MIN-MAX m out that sees it (guardSpot); one in
-- PRESS_CLOSE_ONE_IN holds it close, 10-13 m (so they don't form one blob on the gun).
local PRESS_RADIUS_MIN = 15.0
local PRESS_RADIUS_MAX = 40.0
local PRESS_CLOSE_ONE_IN = 6
local guardSpot -- (defined below, before defenderMove)
-- walkOnto: within this (flat m) of its point, on its level, and no closer for WALK_ONTO_STALL s - straight at it.
local WALK_ONTO_STRAIGHT_M = 6.0
local WALK_ONTO_STALL = 2.0
local CARRIER_RETRACE_M = 10.0
-- (Short: the carried bomb's ~60 s fuse, see targetGun.)
local CARRIER_RETRACE_TIME = 8.0
-- Guard spots (guardSpot): bearings tried round the gun for one whose eye sees it, and the sight ray's flags (static
-- geometry, not water, soldiers or ragdolls - Rush.lua's OBSTACLE_FLAGS).
local GUARD_SPOT_TRIES = 16
-- No two of a team's guard / hold spots round a gun closer than this (m) (guardSpot).
local GUARD_SPOT_SPACING = 5.0
-- A guard / hold spot is in cover when a chest-height ray this long from it, outward from the gun, hits something.
local GUARD_COVER_M = 2.0
local GUARD_SIGHT_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)

local bombs = {}          -- { key, position, defusable, carrierId, carrierName, since }
local bombData = {}       -- interaction uniqueId -> true (a bomb) / false
local fetchers = {}       -- player id -> bomb key: the bots sent for a loose bomb this refresh
local escorts = {}        -- player id -> { id, position, name }: the carrier it escorts this refresh
local threatened = {}     -- gun key -> { gun, toward, distance, untilTime }: the guns a bomb is coming for
local gatherChoice = {}   -- defender player id -> the urgent gun key it goes to (the split, kept until the urgent set changes)
local gatherCounts = {}   -- gun key -> living defenders whose pick it is (this refresh)
local urgentSignature = "" -- the urgent gun keys, sorted, at the last refresh
local splitLogAt = 0.0
local retakes = {}        -- planted gun (Mcoms kind 2) key -> { gun, rally, armedAt, pushing }: the group retake
local takenSpots = {}     -- "gun key:team" -> { [player id] = spot }: the guard / hold spots taken (guardSpot's spacing)
local entryTrails = {}    -- bomb key -> the way in (points a metre apart) of the first bot that reached it (fetch branch)
local gunWeights = {}     -- live gun key -> 1 + attackers near it: the defenders' home-gun weights (defenderMove)
local weightTimer = 0.0
local planes = {}         -- Vehicles.Planes(): { id, entity, position, type }
local refusedPlanes = {}  -- vehicle id -> Clock.now until which it is skipped
local refreshTimer = 0.0
local lastBombState = {}  -- bomb key -> string, for the change log
local landing = {}        -- bomb key -> where it was placed (its landing spot; again after each plant / time-out)
local lastSpot = {}       -- bomb key -> its spot at the last refresh
local carriers = {}       -- bomb key -> the carrier's player id at the last refresh
local bombTargets = {}    -- bomb key -> the key of the gun its carrier goes to (targetGun)
local droppedSince = {}   -- bomb key -> when it was dropped off its landing spot (while it lies there)
local getBot = nil        -- player -> Bot or nil (Airborne.Install): a human is a player with no bot
local humanClaims = {}    -- "player id:bomb key" -> { best, bestAt }: a human's claim on a loose bomb (claimForHumans)
local humanLapses = {}    -- "player id:bomb key" -> until when that human doesn't claim that bomb again
local humanClaimed = {}   -- bomb key -> the human's player id, this refresh: bots don't fetch it
local plantSeen = {}      -- gun key -> true while it is armed (the plant log)

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

-- botOf(player): its Bot or nil - who is a human, for the human bomb claim (from init.lua, as ArmourHits).
function Airborne.Install(botOf)
    getBot = botOf
end

local function clearTakenSpots(playerId)
    if not playerId then
        return
    end
    for _, taken in pairs(takenSpots) do
        taken[playerId] = nil
    end
end

function Airborne.Reset()
    bombs, bombData, fetchers, escorts, planes, refusedPlanes, lastBombState = {}, {}, {}, {}, {}, {}, {}
    threatened = {}
    gatherChoice, gatherCounts, urgentSignature, splitLogAt = {}, {}, "", 0.0
    retakes = {}
    takenSpots, entryTrails, bombTargets, droppedSince = {}, {}, {}, {}
    humanClaims, humanLapses, humanClaimed = {}, {}, {}
    gunWeights, weightTimer = {}, 0.0
    landing, lastSpot, carriers, plantSeen = {}, {}, {}, {}
    refreshTimer = 0.0
end

-- The guns still standing: their plant interactions (Mcoms kind 1) not destroyed.
local function liveGuns()
    local guns = {}
    for _, m in ipairs(Mcoms.List()) do
        if m.kind == 1 and not m.destroyed then
            table.insert(guns, m)
        end
    end
    return guns
end

local function nearestGun(position)
    local best, bestDistance = nil, math.huge
    for _, m in ipairs(liveGuns()) do
        local d = flat(m.position, position)
        if d < bestDistance then
            best, bestDistance = m, d
        end
    end
    return best, bestDistance
end

-- The gun a carried bomb goes to, kept while carried: the nearest live one, a gun another carried bomb already goes to
-- counting SPREAD_PENALTY_M farther (so both bombs don't pile onto one gun).
local function targetGun(key, position)
    local guns = liveGuns()
    for _, m in ipairs(guns) do
        if m.key == bombTargets[key] then
            return m, flat(m.position, position)
        end
    end
    local taken = {}
    for other, gunKey in pairs(bombTargets) do
        if other ~= key and carriers[other] then
            taken[gunKey] = true
        end
    end
    -- Only guns within SPREAD_MAX_EXTRA_M of the nearest: the game blows a carried bomb up on its carrier ~60 s after
    -- pickup, so a long way round costs the bomb.
    local _, nearestAll = nearestGun(position)
    local best, bestScore, bestDistance = nil, math.huge, math.huge
    for _, m in ipairs(guns) do
        local d = flat(m.position, position)
        local score = d + (taken[m.key] and SPREAD_PENALTY_M or 0)
        if d <= nearestAll + SPREAD_MAX_EXTRA_M and score < bestScore then
            best, bestScore, bestDistance = m, score, d
        end
    end
    bombTargets[key] = best and best.key or nil
    if best then
        local nearest, nearestDistance = nearestGun(position)
        if nearest and nearest.key ~= best.key then
            Stats.Add("bombTargetsSpread")
            Log.Limited("bomb target spread", string.format("airborne: bomb %d goes to the gun at [%.0f, %.0f] %.0f m away, not the nearest at [%.0f, %.0f] %.0f m - another bomb is going there",
                key, best.position.x, best.position.z, bestDistance, nearest.position.x, nearest.position.z, nearestDistance))
        end
    end
    return best, bestDistance
end

local function readBombs(alive, attackerTeam, defenderTeam)
    local found = {}
    local iterator = EntityManager:GetIterator("ServerInteractionEntity")
    local entity = iterator:Next()
    while entity do
        local interaction = InteractionEntity(entity)
        local id = interaction and interaction.uniqueId
        if id and bombData[id] == nil then
            local data = interaction.data
            bombData[id] = data ~= nil and data:Is("GameInteractionEntityData")
                and tostring(GameInteractionEntityData(data).FriendlyTextSid or "") == BOMB_HINT
        end
        local transform = id and bombData[id] and interaction.transform
        if transform then
            local position = transform.trans
            local enabled = interaction.isEnabled == true
            table.insert(found, { key = id, position = position,
                defusable = enabled and interaction:IsEnabledForTeam(defenderTeam) == true })
        end
        entity = iterator:Next()
    end
    -- The carrier: the bomb's interaction moves with its carrier, so a bomb off its landing spot is carried by the
    -- attacker on it, or lies where it was dropped. It sits at [0, 2.3, 0] before placement and after a plant.
    local function placed(position)
        return math.abs(position.x) > 1 or math.abs(position.z) > 1
    end
    for _, bomb in ipairs(found) do
        local spot = bomb.position
        local previous = lastSpot[bomb.key]
        if not placed(spot) then
            landing[bomb.key] = nil
        elseif not landing[bomb.key] or (previous and flat(previous, spot) > 25) then
            landing[bomb.key] = spot -- (placed, or back on its landing spot after a plant / time-out)
        end
        lastSpot[bomb.key] = spot
        local home = landing[bomb.key]
        local moved = home ~= nil and flat(spot, home) > 1.0
        local carrier = nil
        -- A carrier stays one while the bomb's spot stays on it, back over the landing spot too.
        local held = carriers[bomb.key] and placed(spot) and Perception.Find(alive, carriers[bomb.key])
        if held and flat(held.position, spot) <= CARRY_RADIUS and math.abs(held.position.y - spot.y) < 3 then
            carrier = held
        elseif previous and placed(previous) and flat(previous, spot) > 0.05 and flat(previous, spot) < 10 then
            -- A new carrier only while the spot moves (it follows a soldier). A bomb lying still is loose, even off its
            -- landing spot.
            local best = CARRY_RADIUS
            for _, entry in ipairs(alive) do
                local d = flat(entry.position, spot)
                if entry.team == attackerTeam and d <= best and math.abs(entry.position.y - spot.y) < 3 then
                    carrier, best = entry, d
                end
            end
        end
        -- The carrier stopped before the plant: dead (not alive any more) with the bomb still on the level.
        local before = carriers[bomb.key]
        if before and not carrier and placed(spot) and not Perception.Find(alive, before) then
            local gun, gd = nearestGun(spot)
            Stats.Add("carriersKilled")
            Log.Limited("carrier killed", string.format("airborne: the bomb carrier died at [%.0f, %.0f, %.0f]%s - the bomb is loose",
                spot.x, spot.y, spot.z, gun and string.format(", %.0f m from the gun at [%.0f, %.0f]", gd, gun.position.x, gun.position.z) or ""))
        end
        carriers[bomb.key] = carrier and carrier.id or nil
        if not carrier then
            bombTargets[bomb.key] = nil -- (picked again by its next carrier: targetGun)
        end
        bomb.placed = placed(spot)
        bomb.dropped = moved and not carrier
        droppedSince[bomb.key] = bomb.dropped and (droppedSince[bomb.key] or Clock.now) or nil
        bomb.droppedAt = droppedSince[bomb.key]
        bomb.carrierId = carrier and carrier.id or nil
        bomb.carrierName = carrier and tostring(carrier.player.name) or nil
        local state = not bomb.placed and "not on the level (planted, or not placed yet)"
            or carrier and ("carried by " .. bomb.carrierName)
            or bomb.dropped and "dropped away from its landing spot"
            or "on its landing spot"
        state = state .. (bomb.defusable and ", defenders can destroy it" or "")
        if lastBombState[bomb.key] ~= state then
            Stats.Add("bombChanges")
            Log.Limited("bomb change", string.format("airborne: bomb %d at [%.1f, %.1f, %.1f]: %s%s", bomb.key, spot.x, spot.y, spot.z,
                state, lastBombState[bomb.key] == nil and " (first seen)" or ""))
            lastBombState[bomb.key] = state
        end
    end
    -- A bomb that went away (blown on a gun, destroyed, or respawned under a new entity).
    for key, state in pairs(lastBombState) do
        local still = false
        for _, bomb in ipairs(found) do
            still = still or bomb.key == key
        end
        if not still then
            Stats.Add("bombsGone")
            Log.Limited("bomb gone", string.format("airborne: bomb %d gone (last: %s)", key, state))
            lastBombState[key], landing[key], lastSpot[key], carriers[key] = nil, nil, nil, nil
            bombTargets[key], droppedSince[key], entryTrails[key] = nil, nil, nil
        end
    end
    return found
end

-- Human attackers claim the nearest loose bomb within HUMAN_CLAIM_RANGE (one each, nearest pairs first); bots leave it.
-- The claim lapses if the human stalls or the bomb lies dropped too long (the game takes it back ~30 s after a drop).
local function claimForHumans(alive, team)
    local pairsList = {}
    for _, entry in ipairs(alive) do
        if entry.team == team and getBot and not getBot(entry.player) then
            for _, bomb in ipairs(bombs) do
                local lapsed = humanLapses[entry.id .. ":" .. bomb.key]
                local d = flat(entry.position, bomb.position)
                if bomb.placed and not bomb.carrierId and d <= HUMAN_CLAIM_RANGE and not (lapsed and Clock.now < lapsed)
                    and not (bomb.dropped and bomb.droppedAt and Clock.now - bomb.droppedAt > HUMAN_CLAIM_DROPPED) then
                    table.insert(pairsList, { entry = entry, bomb = bomb, d = d })
                end
            end
        end
    end
    table.sort(pairsList, function(a, b)
        return a.d < b.d
    end)
    local claimed, humanTaken, now = {}, {}, {}
    for _, p in ipairs(pairsList) do
        if not claimed[p.bomb.key] and not humanTaken[p.entry.id] then
            claimed[p.bomb.key], humanTaken[p.entry.id] = true, true
            local key = p.entry.id .. ":" .. p.bomb.key
            local claim = humanClaims[key]
            if not claim then
                claim = { best = p.d, bestAt = Clock.now }
                Stats.Add("bombHumanClaims")
                Log.Limited("bomb human claim", string.format("airborne: bomb %d at [%.0f, %.0f] left to %s (a player, %.0f m away) - the bots leave it",
                    p.bomb.key, p.bomb.position.x, p.bomb.position.z, tostring(p.entry.player.name), p.d))
            elseif p.d < claim.best - HUMAN_CLAIM_PROGRESS then
                claim.best, claim.bestAt = p.d, Clock.now
            end
            if Clock.now - claim.bestAt > HUMAN_CLAIM_STALL then
                humanLapses[key] = Clock.now + HUMAN_CLAIM_LAPSE
                claimed[p.bomb.key] = nil
                Stats.Add("bombHumanClaimsLapsed")
                Log.Limited("bomb human lapse", string.format("airborne: %s got no %.0f m nearer bomb %d in %.0f s (%.0f m away) - the bots take it",
                    tostring(p.entry.player.name), HUMAN_CLAIM_PROGRESS, p.bomb.key, HUMAN_CLAIM_STALL, p.d))
            else
                now[key] = claim
                humanClaimed[p.bomb.key] = p.entry.id
            end
        end
    end
    humanClaims = now
end

-- The nearest FETCHERS soldiers of `team` to each loose bomb (no carrier) go for it.
local function pickFetchers(alive, team, defendersOnly)
    for _, bomb in ipairs(bombs) do
        if bomb.placed and not bomb.carrierId and (not defendersOnly or bomb.defusable)
            and (defendersOnly or not humanClaimed[bomb.key]) then
            local near = {}
            for _, entry in ipairs(alive) do
                -- (Bots only: a human isn't sent anywhere, and counted here it took a fetcher's place.)
                if entry.team == team and fetchers[entry.id] == nil and (not getBot or getBot(entry.player)) then
                    local d = flat(entry.position, bomb.position)
                    if not defendersOnly or d <= DEFENDER_BOMB_RANGE then
                        table.insert(near, { id = entry.id, d = d })
                    end
                end
            end
            table.sort(near, function(a, b)
                return a.d < b.d
            end)
            for i = 1, math.min(FETCHERS, #near) do
                fetchers[near[i].id] = bomb.key
            end
        end
    end
end

-- Once a simulation tick (Airborne only), after Mcoms.Update.
function Airborne.Update(deltaTime, alive)
    refreshTimer -= deltaTime
    if refreshTimer > 0 then
        return
    end
    refreshTimer = REFRESH
    local attackerTeam, defenderTeam = Mcoms.Teams()
    bombs = readBombs(alive, attackerTeam, defenderTeam)
    fetchers, humanClaimed = {}, {}
    claimForHumans(alive, attackerTeam)
    pickFetchers(alive, attackerTeam, false)
    pickFetchers(alive, defenderTeam, true)
    -- Each carrier's escort: its ESCORTS nearest attackers within ESCORT_RANGE (not the whole team).
    escorts = {}
    for _, bomb in ipairs(bombs) do
        local carrier = bomb.carrierId and Perception.Find(alive, bomb.carrierId)
        if carrier then
            local near = {}
            for _, entry in ipairs(alive) do
                local d = flat(entry.position, carrier.position)
                if entry.team == attackerTeam and entry.id ~= carrier.id and fetchers[entry.id] == nil and escorts[entry.id] == nil
                    and (not getBot or getBot(entry.player)) and d <= ESCORT_RANGE then
                    table.insert(near, { id = entry.id, d = d })
                end
            end
            table.sort(near, function(a, b)
                return a.d < b.d
            end)
            local carrierInfo = {
                id = carrier.id,
                position = carrier.position,
                name = tostring(carrier.player and carrier.player.isValid and carrier.player.name or "?"),
            }
            for i = 1, math.min(ESCORTS, #near) do
                escorts[near[i].id] = carrierInfo
            end
        end
    end
    -- The guns a bomb is coming for: the live gun nearest each bomb on the level - carried, dropped or on a landing spot
    -- (a loose one is picked up again) - within THREAT_RANGE, and for THREAT_LINGER s after. The defenders near one
    -- gather on it (defenderMove); the bomb's HUD icon shows both teams where it is.
    for _, bomb in ipairs(bombs) do
        local carrier = bomb.carrierId and Perception.Find(alive, bomb.carrierId)
        local at = carrier and carrier.position or (bomb.placed and bomb.position)
        if at then
            local gun, d
            if carrier then
                gun, d = targetGun(bomb.key, at) -- (the gun its carrier goes to)
            else
                gun, d = nearestGun(at)
            end
            if gun and d <= THREAT_RANGE then
                if not threatened[gun.key] then
                    Stats.Add("gunsThreatened")
                    Log.Limited("gun threatened", string.format("airborne: a bomb (%s) is %.0f m from the gun at [%.0f, %.0f] - its defenders gather on it",
                        carrier and ("carried by " .. tostring(carrier.player.name)) or "loose", d, gun.position.x, gun.position.z))
                end
                -- Urgent: the bomb is carried or dropped off its landing spot (one still on its landing spot only
                -- gathers the defenders near the gun, or they'd camp there all round).
                local previous = threatened[gun.key]
                local urgentUntil = previous and previous.urgentUntil or 0
                if carrier or bomb.dropped then
                    urgentUntil = Clock.now + THREAT_LINGER
                end
                -- (The carrier within STAGE_CARRIER_RANGE of a gun: its defenders go in, attackers on it or not.)
                local carrierNear = (carrier ~= nil and d <= STAGE_CARRIER_RANGE)
                    or (previous ~= nil and previous.refreshedAt == Clock.now and previous.carrierNear)
                local sameTick = previous ~= nil and previous.refreshedAt == Clock.now
                local isCarried = carrier ~= nil
                local keepPrev = sameTick and ((previous.carried and not isCarried)
                    or (previous.carried == isCarried and previous.distance <= d))
                threatened[gun.key] = {
                    gun = gun,
                    toward = keepPrev and previous.toward or at,
                    distance = keepPrev and previous.distance or d,
                    carried = keepPrev and previous.carried or isCarried,
                    untilTime = Clock.now + THREAT_LINGER,
                    urgentUntil = urgentUntil,
                    occupiers = previous and previous.occupiers or 0,
                    carrierNear = carrierNear,
                    refreshedAt = Clock.now,
                }
            end
        end
    end
    local standing = {}
    for _, m in ipairs(liveGuns()) do
        standing[m.key] = m
    end
    -- The defenders round a gun the moment it is planted (who can still defuse it in its 30 s).
    for _, m in ipairs(Mcoms.List()) do
        local armedNow = Mcoms.IsArmed(m, defenderTeam)
        if armedNow and not plantSeen[m.key] then
            local within = { 0, 0, 0 }
            local nearest = math.huge
            for _, entry in ipairs(alive) do
                if entry.team == defenderTeam then
                    local d = flat(entry.position, m.position)
                    nearest = math.min(nearest, d)
                    within[1] += d <= 15 and 1 or 0
                    within[2] += d <= 30 and 1 or 0
                    within[3] += d <= 60 and 1 or 0
                end
            end
            Log.Info(string.format("airborne: gun [%.0f, %.0f] planted - defenders alive within 15 / 30 / 60 m: %d / %d / %d, nearest %.0f m",
                m.position.x, m.position.z, within[1], within[2], within[3], nearest))
        end
        plantSeen[m.key] = armedNow or nil
    end
    -- The group retake of each planted gun (Airborne.RetakeGoal): a rally spot RETAKE_RALLY_RADIUS m out on the side the
    -- defenders come from (the mean of those within RETAKE_RANGE), and the push once RETAKE_GROUP have gathered there or
    -- RETAKE_LATEST s after the plant (one or two at a time never reach the gun).
    local armedKeys = {}
    for _, m in ipairs(Mcoms.List()) do
        if Mcoms.IsArmed(m, defenderTeam) then
            armedKeys[m.key] = true
            local r = retakes[m.key]
            if not r then
                local sx, sz, n = 0, 0, 0
                for _, entry in ipairs(alive) do
                    if entry.team == defenderTeam and flat(entry.position, m.position) <= RETAKE_RANGE then
                        sx, sz, n = sx + entry.position.x, sz + entry.position.z, n + 1
                    end
                end
                local dx, dz = 1, 0
                if n > 0 and flat(vector.create(sx / n, 0, sz / n), vector.create(m.position.x, 0, m.position.z)) > 1 then
                    dx, dz = sx / n - m.position.x, sz / n - m.position.z
                end
                local length = math.sqrt(dx * dx + dz * dz)
                local spot = vector.create(m.position.x + dx / length * RETAKE_RALLY_RADIUS, m.position.y + 1,
                    m.position.z + dz / length * RETAKE_RALLY_RADIUS)
                local onMesh = NavMesh:Snap(spot)
                r = { gun = m, rally = onMesh or spot, armedAt = Clock.now, pushing = false }
                retakes[m.key] = r
                Stats.Add("retakeRallies")
                Log.Limited("retake rally", string.format("airborne: gun [%.0f, %.0f] planted - retake rally at [%.0f, %.0f] (%d defenders within %d m)",
                    m.position.x, m.position.z, r.rally.x, r.rally.z, n, RETAKE_RANGE))
            end
            local gathered = 0
            for _, entry in ipairs(alive) do
                if entry.team == defenderTeam and flat(entry.position, r.rally) <= RETAKE_GATHER_RADIUS then
                    gathered += 1
                end
            end
            if not r.pushing and (gathered >= RETAKE_GROUP or Clock.now - r.armedAt >= RETAKE_LATEST) then
                r.pushing = true
                Stats.Add("retakePushes")
                Log.Limited("retake push", string.format("airborne: retake push on gun [%.0f, %.0f] - %d defender(s) at the rally, %.1f s after the plant (%s)",
                    m.position.x, m.position.z, gathered, Clock.now - r.armedAt, gathered >= RETAKE_GROUP and "group gathered" or "time up"))
            end
        end
    end
    for key in pairs(retakes) do
        if not armedKeys[key] then
            retakes[key] = nil
        end
    end
    for key, t in pairs(threatened) do
        if Clock.now > t.untilTime or not standing[key] then
            threatened[key] = nil
        else
            t.gun = standing[key]
            -- The attackers already on it (within OCCUPIED_RANGE): the defenders clear them from STAGE_RADIUS first.
            local occupiers = 0
            for _, entry in ipairs(alive) do
                if entry.team == attackerTeam and not entry.inVehicle and flat(entry.position, t.gun.position) <= OCCUPIED_RANGE then
                    occupiers += 1
                end
            end
            t.occupiers = occupiers
        end
    end
    -- Who goes to which urgent gun (defenderMove's split): picked again by everybody when the set of urgent guns changes,
    -- else counted from the living defenders' picks.
    local urgentKeys = {}
    for key, t in pairs(threatened) do
        if Clock.now < t.urgentUntil then
            table.insert(urgentKeys, key)
        end
    end
    table.sort(urgentKeys)
    local signature = table.concat(urgentKeys, ",")
    if signature ~= urgentSignature then
        urgentSignature = signature
        gatherChoice = {}
    end
    gatherCounts = {}
    for _, entry in ipairs(alive) do
        local key = gatherChoice[entry.id]
        if key and entry.team == defenderTeam and threatened[key] then
            gatherCounts[key] = (gatherCounts[key] or 0) + 1
        end
    end
    if #urgentKeys >= 2 and Clock.now >= splitLogAt then
        splitLogAt = Clock.now + 10
        local parts = {}
        for _, key in ipairs(urgentKeys) do
            local g = threatened[key].gun
            table.insert(parts, string.format("[%.0f, %.0f] %d", g.position.x, g.position.z, gatherCounts[key] or 0))
        end
        Stats.Add("gatherSplitLogs")
        Log.Limited("gather split", "airborne: two guns threatened at once - defenders going to each: " .. table.concat(parts, ", "))
    end
    -- The defenders' home-gun weights (defenderMove), every WEIGHT_PERIOD s: 1 + the attackers within WEIGHT_RANGE m of each
    -- live gun (on the ground, out of the planes).
    weightTimer -= REFRESH
    if weightTimer <= 0 then
        weightTimer = WEIGHT_PERIOD
        local weights, parts = {}, {}
        for _, m in ipairs(liveGuns()) do
            local n = 0
            for _, entry in ipairs(alive) do
                if entry.team == attackerTeam and not entry.inVehicle and flat(entry.position, m.position) <= WEIGHT_RANGE then
                    n += 1
                end
            end
            weights[m.key] = 1 + n
            table.insert(parts, string.format("[%.0f, %.0f] %d", m.position.x, m.position.z, n))
        end
        gunWeights = weights
        Log.Limited("gun weights", "airborne: attackers within " .. WEIGHT_RANGE .. " m of each gun (the defence follows): " .. table.concat(parts, ", "))
    end
    local fresh = Vehicles.Planes()
    if #fresh ~= #planes then
        Log.Limited("planes", string.format("airborne: %d plane(s) in the air%s", #fresh, #fresh > 0 and string.format(
            " - first at [%.0f, %.0f, %.0f]", fresh[1].position.x, fresh[1].position.y, fresh[1].position.z) or ""))
    end
    planes = fresh
end

local function bombOf(key)
    for _, bomb in ipairs(bombs) do
        if bomb.key == key then
            return bomb
        end
    end
    return nil
end

local function carriedBy(playerId)
    for _, bomb in ipairs(bombs) do
        if bomb.carrierId == playerId then
            return bomb
        end
    end
    return nil
end

local function freeSeats(vehicle)
    local free = 0
    for seat = 1, vehicle.entryCount - 1 do -- (seat 0 is the pilot's)
        if not vehicle:GetPlayerInEntry(seat) then
            free += 1
        end
    end
    return free
end

-- An attacker's deploy onto the plane with the most free seats. true when spawned; false with a reason when no plane
-- took it (the bot waits for the next wave); nil for a defender (the usual spawn).
function Airborne.SpawnAttacker(bot)
    local attackerTeam = Mcoms.Teams()
    local player = bot.player
    if player.teamId ~= attackerTeam then
        return nil
    end
    local candidates = {}
    for _, plane in ipairs(planes) do
        local vehicle = plane.entity
        if vehicle.isValid and Clock.now >= (refusedPlanes[plane.id] or 0) then
            local free = freeSeats(vehicle)
            if free > 0 then
                table.insert(candidates, { plane = plane, free = free })
            end
        end
    end
    if #candidates == 0 then
        Stats.Add("planeSpawnWaits")
        return false, #planes == 0 and "no plane in the air" or "every plane full or refused"
    end
    table.sort(candidates, function(a, b)
        return a.free > b.free
    end)
    local plane = candidates[1].plane
    local result = player:SpawnOnVehicle(plane.entity)
    Log.Limited("plane spawn", string.format("%s deploys on the plane at [%.0f, %.0f, %.0f] (%d free seats) -> %d%s", bot.name,
        plane.position.x, plane.position.y, plane.position.z, candidates[1].free, result,
        result == 0 and "" or " (4 team, 6 combat area, 7 full, 9 not allowed yet)"))
    if result == 0 then
        Stats.Add("spawnsInPlane")
        bot.airborne = { boardedAt = Clock.now, closest = math.huge, nextTry = 0.0, tries = 0 }
        return true
    end
    Stats.Add("planeSpawnRefused")
    refusedPlanes[plane.id] = Clock.now + 5
    return false, "the plane refused (" .. result .. ")"
end

-- A bot in a paratroop plane: nothing to drive or shoot; it jumps over the nearest gun (or once the plane has passed it,
-- or after JUMP_AFTER s). True when the bot is in a plane (the caller applies the input and stops there).
function Airborne.InPlane(bot, transform)
    local vehicle = bot.player.inVehicle and bot.player.vehicle
    if not vehicle or not Vehicles.IsPlane(vehicle.controllableType) then
        return false
    end
    local move = bot.move
    move.forward, move.strafe, move.sprint = 0, 0, false
    bot.action.fire, bot.action.zoom = false, false
    local state = bot.airborne
    if not state then
        state = { boardedAt = Clock.now, closest = math.huge, nextTry = 0.0, tries = 0 }
        bot.airborne = state
    end
    Stats.Add("planeTicks")
    -- (The plane's own spot: a seat's soldier transform can be hundreds of metres off.)
    local planeTransform = vehicle.transform
    local at = planeTransform and planeTransform.trans or transform.trans
    local gun, d = nearestGun(at)
    local passed = gun ~= nil and d > state.closest + 15
    state.closest = math.min(state.closest, d)
    local aboard = Clock.now - state.boardedAt
    local why = nil
    if gun == nil then
        why = aboard > 3 and "no gun known" or nil
    elseif d <= JUMP_RANGE then
        why = string.format("%.0f m from the gun at [%.0f, %.0f]", d, gun.position.x, gun.position.z)
    elseif passed then
        why = string.format("past the gun at [%.0f, %.0f] (closest %.0f m, now %.0f m)", gun.position.x, gun.position.z, state.closest, d)
    elseif aboard > JUMP_AFTER then
        why = string.format("%.0f s aboard", aboard)
    end
    if bot.objective then
        bot.objective.why = "in the plane"
        bot.objective.activity = gun and string.format("flying, %.0f m from the nearest gun", d) or "flying"
    end
    if not why or aboard < 1.5 or Clock.now < state.nextTry then
        return true
    end
    state.nextTry = Clock.now + 0.5
    state.tries += 1
    local left = bot.player:ExitVehicle(true)
    Stats.Add(left and "planeJumps" or "planeJumpsRefused")
    Log.Limited(left and "plane jump" or "plane jump refused", string.format("%s jumps from the plane at [%.0f, %.0f, %.0f] (%s, %.0f s aboard, try %d) -> %s",
        bot.name, at.x, at.y, at.z, why, aboard, state.tries, tostring(left)))
    if left then
        bot.airborne = nil
        local fall = bot.fall
        if not fall then
            fall = { prevY = nil, time = 0.0, press = 0.0, retry = 0.0, tried = false }
            bot.fall = fall
        else
            fall.prevY = nil
        end
        fall.airborneExit = true
        fall.contactTime = 0.0
        fall.groundedTime = 0.0
    end
    return true
end

-- The bomb a bot was sent for this refresh, if it is still loose.
local function fetchTarget(bot)
    local bomb = bombOf(fetchers[bot.player.id])
    if bomb and not bomb.carrierId then
        return bomb
    end
    return nil
end

-- "standing / crouched / prone, health N, wants crouch": what the bomb's pickup checks (must stand, health 100+),
-- logged with each miss and pickup.
local function pickupState(bot, alive)
    local me = Perception.Find(alive, bot.player.id)
    if not me then
        return "no snapshot"
    end
    local pose = me.pose == CharacterPoseType.CharacterPoseType_Crouch and "crouched"
        or me.pose == CharacterPoseType.CharacterPoseType_Prone and "prone" or "standing"
    return string.format("%s, health %s, wants crouch %s", pose, tostring(me.health), tostring(bot.wantCrouch))
end

-- True when something solid lies between a and b (each a soldier's feet or a spot on the floor): a ray from 1 m over a
-- to 0.6 m over b (95% of the way).
local function blockedBetween(a, b)
    return RaycastManager:Raycast(a + vector.create(0, 1.0, 0), b + vector.create(0, 0.6, 0), GUARD_SIGHT_FLAGS, 0.95) ~= nil
end

-- A spot on the navmesh WAY_IN_RADII from the bomb at its level, with a clear line to it and over 2 m from the bot: the
-- bomb's open side (a shed's doorway). Bearings from the far side of the bomb (seen from the bot) round, the start turned
-- with each try so a spot that didn't work isn't the first again.
local function wayInSpot(bombAt, feet, tries)
    local start = math.atan2(bombAt.z - feet.z, bombAt.x - feet.x) + tries * 2.2
    for k = 0, 11 do
        local bearing = start + (k % 2 == 0 and 1 or -1) * math.floor((k + 1) / 2) * 0.524
        for _, radius in ipairs(WAY_IN_RADII) do
            local spot = vector.create(bombAt.x + math.cos(bearing) * radius, bombAt.y, bombAt.z + math.sin(bearing) * radius)
            local snapped = NavMesh:Snap(spot)
            if snapped and flat(snapped, spot) <= 0.7 and math.abs(snapped.y - bombAt.y) <= 1.5 and flat(snapped, feet) > 2
                and not blockedBetween(bombAt, snapped) then
                return snapped
            end
        end
    end
    return nil
end

-- Walks onto a point (the bomb's pickup takes whoever enters its 1.5 m sphere): the navmesh path, the last metre straight.
local function walkOnto(bot, transform, point, deltaTime)
    local feet = transform.trans
    local d = flat(point, feet)
    -- Within WALK_ONTO_STRAIGHT_M on its level and no closer for WALK_ONTO_STALL s on the path: straight at it (a path
    -- can end at a doorway short of it).
    local o = bot.objective
    local level = math.abs(point.y - feet.y) <= 1.5
    if d <= WALK_ONTO_STRAIGHT_M and level then
        if o.walkOntoPoint == nil or flat(o.walkOntoPoint, point) > 0.5 then
            o.walkOntoDoorPassed = false
        end
        if o.walkOntoPoint == nil or flat(o.walkOntoPoint, point) > 0.5 or d < o.walkOntoBest - 0.3 then
            o.walkOntoPoint, o.walkOntoBest, o.walkOntoAt = point, d, Clock.now
        end
        if o.walkOntoStraight then
            local door = Doors.Nearest(point, 6.0)
            if door and flat(door, feet) <= 0.8 then
                o.walkOntoDoorPassed = true -- (at the door: in, straight)
            end
        end
        if Clock.now - o.walkOntoAt > WALK_ONTO_STALL and d > 0.4 then
            -- Straight only along a clear line; through the nearest door first when a wall is in the way (a bomb in a
            -- hut); else the path as before.
            local goal, how = nil, nil
            if not blockedBetween(feet, point) then
                goal, how = point, "straight at it"
            elseif not o.walkOntoDoorPassed then
                local door = Doors.Nearest(point, 6.0)
                if door and flat(door, feet) > 0.8 and not blockedBetween(feet, door) then
                    goal, how = door, "a wall in the way - through the door first"
                elseif door then
                    o.walkOntoDoorPassed = true
                end
            end
            if goal then
                if o.walkOntoStraight ~= how then
                    o.walkOntoStraight = how
                    Stats.Add("walkOntoStraights")
                    Log.Limited("walk onto straight", string.format("%s no closer to [%.1f, %.1f, %.1f] for %.0f s at %.1f m on its path - %s",
                        bot.name, point.x, point.y, point.z, WALK_ONTO_STALL, d, how))
                end
                Steering.Face(bot, transform, goal.x - feet.x, goal.z - feet.z, deltaTime)
                bot.move.forward = 0.8
                return d
            end
        end
    else
        o.walkOntoPoint, o.walkOntoStraight, o.walkOntoDoorPassed = nil, nil, false
    end
    if d > 1.0 or not level then
        Navigator.NavigateTo(bot, transform, point, deltaTime, d > 15)
        return d
    end
    Steering.Face(bot, transform, point.x - feet.x, point.z - feet.z, deltaTime)
    bot.move.forward = d > 0.4 and 0.6 or 0.0
    return d
end

local function attackerMove(bot, transform, deltaTime, alive)
    local o = bot.objective
    local feet = transform.trans
    local carried = carriedBy(bot.player.id)
    if carried then
        -- The carrier: to the gun and plant (Rush's button work: reach, floor, claim, refusals).
        Stats.Add("bombCarryTicks")
        if not o.carrying then
            o.carrying = true
            local gun, d = targetGun(carried.key, feet)
            Log.Limited("bomb carry", string.format("%s carries the bomb (after %d miss(es) on it, at [%.1f, %.1f, %.1f]; %s) - to the gun at %s", bot.name,
                o.bombMisses or 0, feet.x, feet.y, feet.z, pickupState(bot, alive),
                gun and string.format("[%.0f, %.0f] %.0f m away", gun.position.x, gun.position.z, d) or "? (none known)"))
            -- First back out the way it came in (its fetch trail), up to CARRIER_RETRACE_M m: in a cluttered room the
            -- path to the gun can run into the clutter, while the way in is known to work.
            o.exitTrail = nil
            local trail = (o.trailFor ~= nil and o.fetchTrail) or {}
            local exit, length, previous = {}, 0, feet
            for i = #trail, 1, -1 do
                local p = trail[i]
                if flat(p, feet) > 1.5 then
                    length += flat(p, previous)
                    table.insert(exit, p)
                    previous = p
                    if length >= CARRIER_RETRACE_M then
                        break
                    end
                end
            end
            if #exit > 0 then
                o.exitTrail, o.exitUntil = exit, Clock.now + CARRIER_RETRACE_TIME
                Stats.Add("carrierRetraces")
                Log.Limited("carrier retrace", string.format("%s backs out the way it came in first: %d point(s), %.0f m, to [%.0f, %.0f]",
                    bot.name, #exit, length, exit[#exit].x, exit[#exit].z))
            end
            o.trailFor, o.fetchTrail = nil, nil
        end
        -- Backing out the way it came in (above): a straight step to each point of its trail in turn.
        if o.exitTrail then
            while o.exitTrail[1] and flat(o.exitTrail[1], feet) < 1.0 do
                table.remove(o.exitTrail, 1)
            end
            local nextPoint = o.exitTrail[1]
            if not nextPoint or Clock.now > o.exitUntil then
                if nextPoint then
                    Stats.Add("carrierRetracesTimedOut")
                    Log.Limited("carrier retrace end", string.format("%s gave up backing out after %.0f s, %d point(s) left at [%.1f, %.1f, %.1f]",
                        bot.name, CARRIER_RETRACE_TIME, #o.exitTrail, feet.x, feet.y, feet.z))
                end
                o.exitTrail = nil
            else
                o.carrierHolding = false
                o.carrierHoldAt = nil
                o.carrierHoldStart = nil
                if o.rush then
                    o.rush.hold = 0
                    o.rush.key = nil
                end
                Stats.Add("carrierRetraceTicks")
                o.why = "carry the bomb out the way it came in"
                o.activity = string.format("%d point(s) to go", #o.exitTrail)
                Steering.Face(bot, transform, nextPoint.x - feet.x, nextPoint.z - feet.z, deltaTime)
                bot.move.forward = 1.0
                return true
            end
        end
        local gun, gd = targetGun(carried.key, feet)
        if not gun then
            o.carrierHolding = false
            o.carrierHoldAt = nil
            o.carrierHoldStart = nil
            o.carrierSideActive = false
            o.carrierSideUntil = nil
            if o.rush then
                o.rush.hold = 0
                o.rush.key = nil
            end
            return false
        end
        local team = bot.player.teamId
        -- The game lets it plant here: Rush's button work, pinned on this gun (Rush's own pick may choose another).
        if gun.usable[team] then
            o.rush.key, o.rush.retarget = gun.key, 3.0
        end
        if gun.usable[team] and Rush.Update(bot, transform, deltaTime, alive) then
            o.carrierHolding = false
            o.carrierHoldAt = nil
            o.carrierHoldStart = nil
            o.carrierSideActive = false
            o.carrierSideUntil = nil
            return true
        end
        if o.rush then
            o.rush.hold = 0
            o.rush.key = nil
        end
        -- Not plantable yet for the attackers: walk onto the plant spot and hold interact there, as a player carrying
        -- the bomb does, with the game's state logged.
        o.why = string.format("carry the bomb to the gun at [%.0f, %.0f]", gun.position.x, gun.position.z)
        if o.carrierSideFor ~= gun.key then
            o.carrierSideActive = false
            o.carrierSideUntil = nil
            o.carrierHoldStart = nil
        elseif o.carrierSideActive and o.carrierSideUntil and Clock.now > o.carrierSideUntil then
            o.carrierSideActive = false
            o.carrierSideUntil = nil
        end
        local holdTarget = gun.position
        if o.carrierSideActive and o.carrierSide then
            holdTarget = vector.create(gun.position.x + math.cos(o.carrierSide) * 1.2, gun.position.y,
                gun.position.z + math.sin(o.carrierSide) * 1.2)
        end
        local gunDy = math.abs(gun.position.y - feet.y)
        local targetDist = flat(holdTarget, feet)
        local atGun = gunDy <= 2.5 and ((o.carrierSideActive and targetDist <= 0.6) or (not o.carrierSideActive and gd <= 1.5))
        if not atGun then
            o.carrierHolding = false
            o.carrierHoldAt = nil
            o.carrierHoldStart = nil
            walkOnto(bot, transform, holdTarget, deltaTime)
            o.activity = string.format("%.0f m to go", gd)
            return true
        end
        o.carrierSideUntil = nil
        o.carrierHoldStart = o.carrierHoldStart or Clock.now
        local held = Clock.now - o.carrierHoldStart
        local holdNeed = (gun.holdTime or 2.0) + 1.5
        if held > holdNeed + 0.5 then
            -- Refused for > holdNeed: release interact and step 90 degrees around the gun to retry instead of locking.
            o.carrierHoldStart = nil
            o.carrierHolding = false
            o.carrierHoldAt = nil
            o.carrierSideFor = gun.key
            o.carrierSide = o.carrierSideActive and (o.carrierSide + 1.5708)
                or (math.atan2(feet.z - gun.position.z, feet.x - gun.position.x) + 1.5708)
            o.carrierSideActive = true
            o.carrierSideUntil = Clock.now + 4.0
            Stats.Add("carrierHoldRetries")
            Log.Limited("carrier hold retry", string.format("%s carrier plant refused for > %.1f s at [%.0f, %.0f] (%.1f m, dy %.1f) - stepping round to retry",
                bot.name, holdNeed, gun.position.x, gun.position.z, gd, gun.position.y - feet.y))
            return true
        end
        Steering.Face(bot, transform, gun.position.x - feet.x, gun.position.z - feet.z, deltaTime)
        bot.wantCrouch = true
        local pressing = held < holdNeed
        bot.action.interact = pressing
        o.carrierHolding = pressing
        o.carrierHoldAt = pressing and Clock.now or nil
        Stats.Add("carrierHoldTicks")
        o.activity = string.format("holding interact at the gun (%.1f m)", gd)
        if Clock.now >= (o.carrierHoldLog or 0) then
            o.carrierHoldLog = Clock.now + 5
            Log.Limited("carrier hold", string.format("%s holds interact with the bomb at the gun [%.0f, %.0f] from %.1f m (dy %.1f) - plant enabled %s, team 1 %s, team 2 %s",
                bot.name, gun.position.x, gun.position.z, gd, gun.position.y - feet.y, tostring(gun.enabled),
                gun.usable[1] and "CAN" or "can't", gun.usable[2] and "CAN" or "can't"))
        end
        return true
    end
    o.carrying = false
    o.carrierHolding = false
    o.carrierHoldAt = nil
    o.carrierHoldStart = nil
    o.carrierSideActive = false
    o.carrierSideUntil = nil
    if o.rush then
        o.rush.hold = 0
        o.rush.key = nil
    end
    local bomb = fetchTarget(bot)
    if bomb then
        Stats.Add("bombFetchTicks")
        o.why = "fetch the bomb"
        -- Standing on it without a pickup: step off and back on - the pickup takes a soldier entering its sphere, not
        -- one standing inside. After a miss, aim 1.2 m round it on a new bearing: the pickup can be off the interaction.
        if o.onBombKey ~= bomb.key then
            o.bombMisses, o.stepOut, o.wayIn, o.wayInTries = 0, nil, nil, 0
        end
        -- Its way in, a point a metre apart (the last FETCH_TRAIL_POINTS): the carrier walks back out this way first.
        if o.trailFor ~= bomb.key then
            o.trailFor, o.fetchTrail = bomb.key, {}
        end
        local lastPoint = o.fetchTrail[#o.fetchTrail]
        if not o.stepOut and (not lastPoint or flat(lastPoint, feet) >= 1.0) then
            table.insert(o.fetchTrail, feet)
            if #o.fetchTrail > FETCH_TRAIL_POINTS then
                table.remove(o.fetchTrail, 1)
            end
        end
        local aim = bomb.position
        if (o.bombMisses or 0) > 0 and o.bombMisses % 2 == 1 then
            -- Every other miss: the next of 6 bearings whose spot the bomb can see, on the navmesh at its level (a blind
            -- spot can lie behind a wall or in crates). None: the bomb itself.
            for k = 0, 5 do
                local bearing = o.bombMisses * 2.4 + k * 1.047
                local spot = vector.create(bomb.position.x + math.cos(bearing) * 1.2, bomb.position.y, bomb.position.z + math.sin(bearing) * 1.2)
                local snapped = not blockedBetween(bomb.position, spot) and NavMesh:Snap(spot)
                if snapped and flat(snapped, spot) <= 0.5 and math.abs(snapped.y - bomb.position.y) <= 1.5 then
                    aim = snapped
                    break
                end
            end
        end
        local onIt = flat(aim, feet) <= 0.6 and math.abs(bomb.position.y - feet.y) <= 1.5
        if not onIt or o.onBombKey ~= bomb.key then
            o.onBombSince = Clock.now
        end
        o.onBombKey = bomb.key
        -- Within 3 m and no 0.2 m nearer its spot in 3 s: a miss as well (the spot can't be reached).
        local aimDistance = flat(aim, feet)
        if o.aimBestKey ~= bomb.key or not o.aimBest or aimDistance < o.aimBest - 0.2 or flat(bomb.position, feet) > 3 then
            o.aimBestKey, o.aimBest, o.aimBestAt = bomb.key, aimDistance, Clock.now
        end
        local stalled = not onIt and Clock.now - o.aimBestAt > 3.0
        -- Stalled with a wall between: not a step out (it is outside the sphere already) but round to the bomb's open side.
        if stalled and not o.stepOut and not o.wayIn and blockedBetween(feet, bomb.position) then
            local tries = o.wayInTries or 0
            o.wayInTries = tries + 1
            o.aimBest = nil
            local spot = wayInSpot(bomb.position, feet, tries)
            if spot then
                o.wayIn = { point = spot, untilTime = Clock.now + WAY_IN_TIME }
                Stats.Add("bombWayInSearches")
                Log.Limited("bomb way in", string.format("%s: a wall between it and the bomb at [%.1f, %.1f, %.1f] (%.1f m) - round to its open side at [%.1f, %.1f] (try %d)",
                    bot.name, bomb.position.x, bomb.position.y, bomb.position.z, flat(bomb.position, feet), spot.x, spot.z, tries + 1))
            else
                Stats.Add("bombWayInNone")
                Log.Limited("bomb way in none", string.format("%s: a wall between it and the bomb at [%.1f, %.1f, %.1f] and no open side on the navmesh found",
                    bot.name, bomb.position.x, bomb.position.y, bomb.position.z))
            end
            stalled = false
        end
        if o.wayIn then
            local w = o.wayIn
            local clear = not blockedBetween(feet, bomb.position)
            if flat(w.point, feet) <= 1.0 or Clock.now > w.untilTime or clear then
                Stats.Add(flat(w.point, feet) <= 1.0 and "bombWayInsReached" or clear and "bombWayInsClear" or "bombWayInsTimedOut")
                Log.Limited("bomb way in end", string.format("%s: way round to the bomb ended %s, %.1f m from it", bot.name,
                    flat(w.point, feet) <= 1.0 and "at its open side" or clear and "with a clear line to it" or "timed out", flat(bomb.position, feet)))
                o.wayIn = nil
                o.aimBest = nil
            else
                o.activity = string.format("round to the bomb's open side (%.0f m to go)", flat(w.point, feet))
                Navigator.NavigateTo(bot, transform, w.point, deltaTime, false)
                return true
            end
        end
        if (stalled or (onIt and Clock.now - o.onBombSince > 2.0)) and not o.stepOut then
            -- Out of the 1.5 m sphere the way it came in, to STEP_OUT_M from the bomb (backing up blind can stay inside).
            local exit = nil
            for i = #o.fetchTrail, 1, -1 do
                if flat(o.fetchTrail[i], bomb.position) >= STEP_OUT_M then
                    exit = o.fetchTrail[i]
                    break
                end
            end
            -- (Walked back point by point, a metre apart, not straight at the exit: round the crates it came round.)
            o.stepOut = { point = exit, index = #o.fetchTrail, untilTime = Clock.now + (exit and STEP_OUT_TIME or 1.5) }
            o.onBombSince = Clock.now
            o.aimBest = nil
            o.bombMisses = (o.bombMisses or 0) + 1
            Stats.Add(stalled and "bombApproachStalls" or "bombStepOffs")
            Log.Limited("bomb step off", string.format("%s %s the bomb at [%.1f, %.1f, %.1f] (%.1f m off it, at [%.1f, %.1f, %.1f]; %s) with no pickup - miss %d, steps out %s",
                bot.name, stalled and "can't get nearer its spot by" or "stands on", bomb.position.x, bomb.position.y, bomb.position.z,
                flat(bomb.position, feet), feet.x, feet.y, feet.z, pickupState(bot, alive), o.bombMisses,
                exit and string.format("the way it came in to [%.1f, %.1f]", exit.x, exit.z) or "backwards (no point of its way in that far out)"))
        end
        if o.stepOut then
            local out = o.stepOut
            local away = flat(bomb.position, feet)
            if away >= STEP_OUT_M or Clock.now > out.untilTime then
                Stats.Add(away >= STEP_OUT_M and "bombStepOutsDone" or "bombStepOutsTimedOut")
                Log.Limited("bomb step out", string.format("%s stepped out to %.1f m from the bomb%s", bot.name, away,
                    away >= STEP_OUT_M and "" or " (timed out)"))
                o.stepOut = nil
                o.aimBest = nil
            else
                o.activity = string.format("stepping out of the bomb's pickup sphere (%.1f m)", away)
                while out.point and out.index > 1 and flat(o.fetchTrail[out.index], feet) < 0.7 do
                    out.index -= 1
                end
                local nextPoint = out.point and o.fetchTrail[out.index]
                if nextPoint then
                    Steering.Face(bot, transform, nextPoint.x - feet.x, nextPoint.z - feet.z, deltaTime)
                    bot.move.forward = 1.0
                else
                    bot.move.forward = -1.0
                end
                return true
            end
        end
        -- The first bot within 1.5 m of a bomb leaves its way in for the others; a fetcher within ENTRY_TRAIL_RANGE with
        -- a wall between follows it.
        local bombDistance = flat(bomb.position, feet)
        local kept = entryTrails[bomb.key]
        local entry = kept and flat(kept.at, bomb.position) <= 1.5 and kept.points -- (the bomb moved since: not its way in)
        if not entry and bombDistance <= 1.5 and #o.fetchTrail >= 3 then
            entryTrails[bomb.key] = { at = bomb.position, points = table.clone(o.fetchTrail) }
            Log.Limited("bomb entry trail", string.format("%s reached the bomb at [%.1f, %.1f, %.1f]: its way in (%d points) kept for the others",
                bot.name, bomb.position.x, bomb.position.y, bomb.position.z, #o.fetchTrail))
        elseif entry and bombDistance > 1.5 and bombDistance < ENTRY_TRAIL_RANGE and blockedBetween(feet, bomb.position) then
            local nearest, nearestDistance = 1, math.huge
            for i, point in ipairs(entry) do
                local pd = flat(point, feet)
                if pd < nearestDistance then
                    nearest, nearestDistance = i, pd
                end
            end
            Stats.Add("bombEntryTrailTicks")
            o.activity = string.format("to the bomb at [%.0f, %.0f] (%.0f m) the way another bot got in (point %d of %d)",
                bomb.position.x, bomb.position.z, bombDistance, nearest, #entry)
            if nearestDistance > 2 then
                Navigator.NavigateTo(bot, transform, entry[nearest], deltaTime, false)
            else
                local nextPoint = entry[math.min(nearest + 1, #entry)]
                Steering.Face(bot, transform, nextPoint.x - feet.x, nextPoint.z - feet.z, deltaTime)
                bot.move.forward = 1.0
            end
            if o.entryLogged ~= bomb.key then
                o.entryLogged = bomb.key
                Log.Limited("bomb entry follow", string.format("%s: a wall between it and the bomb at [%.0f, %.0f] (%.1f m) - follows another bot's way in, from point %d of %d (%.1f m off)",
                    bot.name, bomb.position.x, bomb.position.z, bombDistance, nearest, #entry, nearestDistance))
            end
            return true
        end
        local d = walkOnto(bot, transform, aim, deltaTime)
        o.activity = string.format("to the bomb at [%.0f, %.0f] (%.0f m)", bomb.position.x, bomb.position.z, d)
        if o.fetchLogged ~= bomb.key then
            o.fetchLogged = bomb.key
            Log.Limited("bomb fetch", string.format("%s (attacker) goes for the loose bomb at [%.0f, %.0f] %.0f m away", bot.name,
                bomb.position.x, bomb.position.z, d))
        end
        return true
    end
    -- An escort (one of the carrier's nearest few - Airborne.Update): round the carrier, on the bot's own bearing.
    local rush = o.rush
    local carrier = escorts[bot.player.id]
    if carrier then
        Stats.Add("bombEscortTicks")
        local carrierDistance = flat(carrier.position, feet)
        local spot = vector.create(carrier.position.x + math.cos(rush.ringBearing) * ESCORT_RADIUS, carrier.position.y,
            carrier.position.z + math.sin(rush.ringBearing) * ESCORT_RADIUS)
        o.why = "escort the bomb carrier " .. tostring(carrier.name)
        o.activity = string.format("%.0f m from the carrier", carrierDistance)
        -- Never in its way: within ESCORT_MIN_M of the carrier it backs off, facing it, to ESCORT_MIN_M + 1 (it could
        -- block a doorway the carrier needs).
        if carrierDistance < ESCORT_MIN_M or (o.escortBackOff and carrierDistance < ESCORT_MIN_M + 1) then
            o.escortBackOff = true
            Stats.Add("escortBackOffTicks")
            o.activity = string.format("backing off the carrier (%.1f m)", carrierDistance)
            Steering.Face(bot, transform, carrier.position.x - feet.x, carrier.position.z - feet.z, deltaTime)
            bot.move.forward = -1.0
            return true
        end
        o.escortBackOff = false
        if flat(spot, feet) > 3 then
            Navigator.NavigateTo(bot, transform, spot, deltaTime, carrierDistance > 20, true, "airborneEscort")
        else
            Steering.Hold(bot)
        end
        return true
    end
    -- The rest press the guns: a planted gun within 150 m first (held until it blows), else the bot's own pick of the
    -- live guns (its Rush split).
    local _, defenderTeam = Mcoms.Teams()
    local gun = nil
    local guns = liveGuns()
    for _, m in ipairs(Mcoms.List()) do
        if m.kind == 2 and Mcoms.IsArmed(m, defenderTeam) and flat(m.position, feet) < 150 then
            gun = m
        end
    end
    if not gun and #guns > 0 then
        table.sort(guns, function(a, b)
            return a.key < b.key
        end)
        gun = guns[rush.split % #guns + 1]
    end
    if not gun then
        return false
    end
    local d = flat(gun.position, feet)
    Stats.Add("gunPressTicks")
    local spot
    if gun.kind == 2 then
        -- A planted gun: held spread out (PRESS_RADIUS_MIN-MAX, seeing it), one in PRESS_CLOSE_ONE_IN close in.
        local close = rush.split % PRESS_CLOSE_ONE_IN == 0
        o.pressRadius = o.pressRadius or (PRESS_RADIUS_MIN + math.random() * (PRESS_RADIUS_MAX - PRESS_RADIUS_MIN))
        o.pressCache = o.pressCache or {}
        spot = guardSpot(bot, o.pressCache, rush, gun, close and (rush.ringRadius + 6) or o.pressRadius)
        Stats.Add(close and "plantedHoldCloseTicks" or "plantedHoldWideTicks")
    else
        spot = vector.create(gun.position.x + math.cos(rush.ringBearing) * (rush.ringRadius + 6), gun.position.y,
            gun.position.z + math.sin(rush.ringBearing) * (rush.ringRadius + 6))
    end
    o.why = string.format("press the gun at [%.0f, %.0f]", gun.position.x, gun.position.z)
    o.activity = string.format("%.0f m from it", d)
    if flat(spot, feet) > 3 then
        Navigator.NavigateTo(bot, transform, spot, deltaTime, d > 20)
    else
        Steering.Face(bot, transform, gun.position.x - feet.x, gun.position.z - feet.z, deltaTime)
    end
    return true
end

-- A spot round `gun` to guard or hold it from (a defender's guard spot, an attacker's on a planted gun), picked once per
-- gun and kept in `cache`: on its own bearing `radius` m out, on the navmesh, where its eye can see the gun - else the
-- next of GUARD_SPOT_TRIES bearings. With no clear spot, the first one on the navmesh (or the bare one).
guardSpot = function(bot, cache, rush, gun, radius)
    if cache.spotFor == gun.key and cache.spot then
        return cache.spot
    end
    -- Its team's spots already taken round this gun: a new one keeps GUARD_SPOT_SPACING m from each (else they pack
    -- into the few open gaps).
    clearTakenSpots(bot.player.id)
    local takenKey = tostring(gun.key) .. ":" .. tostring(bot.player.teamId)
    local taken = takenSpots[takenKey]
    if not taken then
        taken = {}
        takenSpots[takenKey] = taken
    end
    local function spaced(p)
        for _, other in pairs(taken) do
            if flat(other, p) < GUARD_SPOT_SPACING then
                return false
            end
        end
        return true
    end
    local target = gun.position + vector.create(0, 0.5, 0)
    local radii = { radius, radius + 6, math.max(GUARD_RADIUS_MIN, radius - 6) }
    -- Cover first: something solid at chest height within GUARD_COVER_M on the spot's outward side (where the enemy
    -- comes from) - seeing the gun, spaced and covered beats only seeing it.
    local function covered(p, bearing)
        local chest = p + vector.create(0, 1.0, 0)
        local out = chest + vector.create(math.cos(bearing) * GUARD_COVER_M, 0, math.sin(bearing) * GUARD_COVER_M)
        return RaycastManager:Raycast(chest, out, GUARD_SIGHT_FLAGS, 1.0) ~= nil
    end
    local fallback, clear, picked, tries = nil, nil, nil, 0
    local open = nil -- (sees the gun and spaced, no cover: used when no bearing has a covered one)
    for i = 0, GUARD_SPOT_TRIES - 1 do
        -- (Alternating either side of its own bearing: 0, +1, -1, +2, -2 ... steps.)
        local step = (i % 2 == 1) and (i + 1) / 2 or -i / 2
        local bearing = rush.ringBearing + step * (TWO_PI / GUARD_SPOT_TRIES)
        for _, r in ipairs(radii) do
            local candidate = vector.create(gun.position.x + math.cos(bearing) * r, gun.position.y + 1,
                gun.position.z + math.sin(bearing) * r)
            local onMesh = NavMesh:Snap(candidate)
            tries += 1
            if onMesh then
                fallback = fallback or onMesh
                local eye = onMesh + vector.create(0, 1.6, 0)
                -- (90% of the way: the gun's own model round its point doesn't count.)
                if RaycastManager:Raycast(eye, target, GUARD_SIGHT_FLAGS, 0.9) == nil then
                    clear = clear or onMesh
                    if spaced(onMesh) then
                        if covered(onMesh, bearing) then
                            picked = onMesh
                            break
                        end
                        open = open or onMesh
                    end
                end
            end
        end
        if picked then
            break
        end
    end
    local spot = picked or open or clear or fallback or vector.create(gun.position.x + math.cos(rush.ringBearing) * radius, gun.position.y,
        gun.position.z + math.sin(rush.ringBearing) * radius)
    taken[bot.player.id] = spot
    Stats.Add(picked and "guardSpotsCovered" or open and "guardSpotsClear" or clear and "guardSpotsCrowded" or "guardSpotsNoSight")
    if tries > 1 or not picked then
        Log.Limited("guard spot", string.format("%s guard spot for the gun at [%.0f, %.0f]: [%.0f, %.0f] %.0f m out (%s, try %d)",
            bot.name, gun.position.x, gun.position.z, spot.x, spot.z, flat(spot, gun.position),
            picked and "sees the gun, spaced, in cover" or open and "sees the gun, spaced, no cover on any bearing"
                or clear and "sees the gun, every clear spot taken" or "no spot that sees the gun", tries))
    end
    cache.spotFor, cache.spot = gun.key, spot
    return spot
end

local function defenderMove(bot, transform, deltaTime, alive)
    local o = bot.objective
    local feet = transform.trans
    local bomb = fetchTarget(bot)
    -- (Not in the middle of a defuse hold: leaving it starts the defuse over - Rush.HoldingDefuse.)
    if bomb and bomb.defusable and not Rush.HoldingDefuse(bot) then
        if o.rush then
            o.rush.hold = 0
            o.rush.key = nil
        end
        o.carrierHolding = false
        o.carrierHoldAt = nil
        -- A dropped bomb: destroy it (a tap of interact within 2 m - its interaction's hold is 0).
        Stats.Add("bombDestroyTicks")
        local d = flat(bomb.position, feet)
        local dy = math.abs(bomb.position.y - feet.y)
        o.why = "destroy the dropped bomb"
        o.activity = string.format("to the bomb at [%.0f, %.0f] (%.0f m)", bomb.position.x, bomb.position.z, d)
        if d > BOMB_USE_RADIUS * 0.75 or dy > 2.5 then
            walkOnto(bot, transform, bomb.position, deltaTime)
            return true
        end
        Steering.Face(bot, transform, bomb.position.x - feet.x, bomb.position.z - feet.z, deltaTime)
        local phase = Clock.now % 0.6
        bot.action.interact = phase < 0.2
        if phase < deltaTime then
            Stats.Add("bombDestroyTries")
            Log.Limited("bomb destroy", string.format("%s taps interact on the dropped bomb at [%.0f, %.0f] from %.1f m", bot.name,
                bomb.position.x, bomb.position.z, d))
        end
        return true
    end
    -- A planted gun of ours within 150 m: the group retake's rally first (Airborne.RetakeGoal), then Rush's defuse (the run,
    -- the button, the reach it learns).
    local team = bot.player.teamId
    local armed = Mcoms.NearestArmedOwn(team, feet, 150)
    local rally = armed and Airborne.RetakeGoal(bot, armed, feet)
    if rally then
        if o.rush then
            o.rush.hold = 0
            o.rush.key = nil
        end
        o.carrierHolding = false
        o.carrierHoldAt = nil
        Stats.Add("retakeRallyTicks")
        local dr = flat(rally, feet)
        o.why = string.format("retake rally for the planted gun at [%.0f, %.0f]", armed.position.x, armed.position.z)
        o.activity = string.format("%.0f m from the rally", dr)
        if dr > 3 then
            Navigator.NavigateTo(bot, transform, rally, deltaTime, dr > 10)
        else
            bot.wantCrouch = true
            Steering.Face(bot, transform, armed.position.x - feet.x, armed.position.z - feet.z, deltaTime)
        end
        return true
    end
    if armed and Rush.Update(bot, transform, deltaTime, alive) then
        Stats.Add("gunDefuseTicks")
        return true
    end
    if o.rush then
        o.rush.hold = 0
        o.rush.key = nil
    end
    o.carrierHolding = false
    o.carrierHoldAt = nil
    -- Else guard a gun of its own pick. (Not Rush's guard rule: a plant only opens for the carrier, so no gun ever reads
    -- plantable and Rush would send every defender to the nearest gun.)
    local guns = liveGuns()
    if #guns == 0 then
        return Rush.Update(bot, transform, deltaTime, alive)
    end
    table.sort(guns, function(a, b)
        return a.key < b.key
    end)
    local rush = o.rush
    -- Its home gun: a pick by its own split, weighted by the attackers near each live gun (gunWeights), so the defence
    -- goes where the enemy is.
    local gun = guns[rush.split % #guns + 1]
    local total = 0
    for _, m in ipairs(guns) do
        total += gunWeights[m.key] or 1
    end
    local pick = (rush.split % 1000) / 1000 * total
    for _, m in ipairs(guns) do
        pick -= gunWeights[m.key] or 1
        if pick < 0 then
            gun = m
            break
        end
    end
    -- A gun a bomb is coming for: the nearest such, watching the bomb. While urgent (carried or dropped) most of the team
    -- goes, from anywhere (one in URGENT_STAY_ONE_IN stays home); urgent guns come before quiet ones.
    -- Two urgent guns at once: split over them by defenders already going (GATHER_BALANCE_M m nearer = one fewer),
    -- kept until the set of urgent guns changes.
    local threat, threatDistance, threatUrgent = nil, math.huge, false
    local id = bot.player.id
    local choice, best, bestCost = threatened[gatherChoice[id] or -1], nil, math.huge
    local choiceGoes = false
    for key, t in pairs(threatened) do
        local dt = flat(t.gun.position, feet)
        local urgent = Clock.now < t.urgentUntil
        -- (A bomb lying on its landing spot: only its own guards and those within QUIET_GATHER_RANGE.)
        local goes = key == gun.key
            or (urgent and (dt <= GATHER_RANGE * 0.5 or rush.split % URGENT_STAY_ONE_IN ~= 0)) or (not urgent and dt <= QUIET_GATHER_RANGE)
        if goes and urgent then
            choiceGoes = choiceGoes or t == choice
            local cost = (gatherCounts[key] or 0) + dt / GATHER_BALANCE_M
            if cost < bestCost then
                best, bestCost = t, cost
            end
        end
        if goes and ((urgent and not threatUrgent) or (urgent == threatUrgent and dt <= threatDistance)) then
            threat, threatDistance, threatUrgent = t, dt, urgent
        end
    end
    if threatUrgent then
        if not choiceGoes then
            choice = best
            gatherChoice[id] = choice.gun.key
            gatherCounts[choice.gun.key] = (gatherCounts[choice.gun.key] or 0) + 1
        end
        threat = choice
    else
        gatherChoice[id] = nil
    end
    if threat then
        gun = threat.gun
        Stats.Add("gunGatherTicks")
    else
        Stats.Add("gunGuardTicks")
    end
    local d = flat(gun.position, feet)
    -- Attackers on the threatened gun: stop STAGE_RADIUS out on the bot's own side of it, crouched and facing it, so
    -- the attackers there come into its view first (combat takes over from here); the guard spot once it is clear.
    -- (A defender already within OCCUPIED_RANGE is in the fight there: its guard spot as usual.)
    local staging = threat ~= nil and threat.occupiers > 0 and not threat.carrierNear and d > OCCUPIED_RANGE
    -- Its stop: on an arc of the bot's own side, +-60 degrees by its own bearing, picked once per stop (so defenders
    -- coming the same way don't share one spot).
    if staging and (o.stageGun ~= gun.key or not o.stagePoint) then
        local approach = math.atan2(feet.z - gun.position.z, feet.x - gun.position.x)
        local offset = ((rush.ringBearing / TWO_PI) % 1 - 0.5) * (2 * math.pi / 3)
        o.stageGun = gun.key
        o.stagePoint = vector.create(gun.position.x + math.cos(approach + offset) * STAGE_RADIUS, gun.position.y,
            gun.position.z + math.sin(approach + offset) * STAGE_RADIUS)
    end
    local atStage = staging and flat(o.stagePoint, feet) <= 4
    if not staging then
        o.stageSince, o.stagePoint = nil, nil
    elseif o.stageSince and Clock.now - o.stageSince >= STAGE_TIME then
        staging = false -- (held its STAGE_TIME: in to its guard spot until the gun is clear or the threat ends)
    elseif atStage then
        o.stageSince = o.stageSince or Clock.now
    end
    if staging then
        Stats.Add("gunStageTicks")
        o.why = string.format("clear the gun at [%.0f, %.0f] (%d attacker(s) on it)", gun.position.x, gun.position.z, threat.occupiers)
        o.activity = string.format("%.0f m from it", d)
        if not atStage then
            Navigator.NavigateTo(bot, transform, o.stagePoint, deltaTime, d > STAGE_RADIUS + 30)
        else
            bot.wantCrouch = true
            Steering.Face(bot, transform, gun.position.x - feet.x, gun.position.z - feet.z, deltaTime)
            if not o.stageLogged then
                o.stageLogged = true
                Stats.Add("gunStageHolds")
                Log.Limited("gun stage", string.format("%s holds %.0f m off the gun at [%.0f, %.0f] - %d attacker(s) on it, clearing them first",
                    bot.name, d, gun.position.x, gun.position.z, threat.occupiers))
            end
        end
        return true
    end
    o.stageLogged = false
    -- Its guard spot: on its own bearing, GUARD_RADIUS_MIN-MAX m out (wider than Rush's 4-7 m ring, which packs a big
    -- group too tight).
    o.guardRadius = o.guardRadius or (GUARD_RADIUS_MIN + math.random() * (GUARD_RADIUS_MAX - GUARD_RADIUS_MIN))
    o.guardCache = o.guardCache or {}
    local spot = guardSpot(bot, o.guardCache, rush, gun, o.guardRadius)
    o.why = string.format("%s the gun at [%.0f, %.0f]", threat and "gather on (bomb coming)" or "guard", gun.position.x, gun.position.z)
    o.activity = string.format("%.0f m from it", d)
    if flat(spot, feet) > 3 then
        Navigator.NavigateTo(bot, transform, spot, deltaTime, d > 30)
    else
        -- At its spot: crouched (behind its cover, and a smaller target in the open).
        bot.wantCrouch = true
        Stats.Add("gunGuardCrouchTicks")
        if threat then
            local c = threat.toward
            Steering.Face(bot, transform, c.x - feet.x, c.z - feet.z, deltaTime) -- (toward the bomb)
        else
            Steering.Face(bot, transform, feet.x - gun.position.x, feet.z - gun.position.z, deltaTime) -- (watching outward)
        end
    end
    return true
end

-- The threatened gun nearest `position` within `range` (flat m), or nil - for the defenders' spawn beside a squadmate
-- guarding it (BotSpawner).
function Airborne.ThreatenedGunNear(position, range)
    local best, bestDistance = nil, range
    for _, t in pairs(threatened) do
        local d = flat(t.gun.position, position)
        if d <= bestDistance then
            best, bestDistance = t.gun, d
        end
    end
    return best
end

function Airborne.AnyThreatened()
    return next(threatened) ~= nil
end

-- The live gun nearest `position` within `range` (flat m), or nil - a defender's spawn beside a squadmate near any gun,
-- not only a threatened one (spawning at the HQ is too far out).
function Airborne.LiveGunNear(position, range)
    local gun, d = nearestGun(position)
    return gun ~= nil and d <= range and gun or nil
end

-- Where a defender goes for its planted gun `armed` (Mcoms kind 2) during its group retake: the rally spot while the
-- group is still gathering, or nil - pushing (the defuse as usual), no retake known, or the bot already within
-- RETAKE_STAY_RANGE of the gun (in the fight there). defenderMove and Combat's fight-time push use it.
function Airborne.RetakeGoal(_, armed, feet)
    local r = retakes[armed.key]
    if not r or r.pushing or flat(armed.position, feet) <= RETAKE_STAY_RANGE then
        return nil
    end
    return r.rally
end

-- True when the player with this id is sent for a loose bomb this refresh (an attacker's pickup, a defender's destroy)
-- and the bomb is within `than` m of `position` (flat): Revive leaves such a bot out, but not for a bomb across the map.
function Airborne.IsFetcher(playerId, position, than)
    local bomb = bombOf(fetchers[playerId])
    return bomb ~= nil and not bomb.carrierId and bomb.placed and flat(bomb.position, position) <= than
end

-- True when the player (playerId or Bot) carries a bomb (Targeting's carrier-first rule, Revive exclusion).
function Airborne.IsCarrier(playerOrId)
    local id = type(playerOrId) == "table" and (playerOrId.player and playerOrId.player.id or playerOrId.id) or playerOrId
    return id ~= nil and carriedBy(id) ~= nil
end

-- Nothing to fight: Airborne's objective moves the bot. False when there is nothing to do (the caller hunts / roams).
function Airborne.Move(bot, transform, deltaTime, alive)
    local attackerTeam = Mcoms.Teams()
    if bot.player.teamId == attackerTeam then
        return attackerMove(bot, transform, deltaTime, alive)
    end
    return defenderMove(bot, transform, deltaTime, alive)
end

-- An enemy in view. True when the objective takes the bot over anyway (as Rush.Commit): the carrier at the button keeps
-- holding, a defender within 6 m of a dropped bomb destroys it, a defender at its planted gun defuses.
function Airborne.Commit(bot, transform, enemy)
    local feet = transform.trans
    local attackerTeam = Mcoms.Teams()
    if bot.player.teamId ~= attackerTeam then
        local bomb = fetchTarget(bot)
        if bomb and bomb.defusable and flat(bomb.position, feet) <= 6 then
            Stats.Add("bombDestroyRuns")
            return true
        end
        -- A planted gun of its own within DEFUSE_COMMIT_RANGE: the defuse run with the enemy in view (guards that
        -- fought instead never defused).
        local armed = Mcoms.NearestArmedOwn(bot.player.teamId, feet, DEFUSE_COMMIT_RANGE)
        if armed then
            local o = bot.objective
            if not o.gunDefuseRun then
                o.gunDefuseRun = true
                Stats.Add("gunDefuseRuns")
                Log.Limited("gun defuse run", string.format("%s DEFUSE RUN to the planted gun at [%.0f, %.0f] %.0f m away, enemy in view %.0f m away",
                    bot.name, armed.position.x, armed.position.z, flat(armed.position, feet), enemy and flat(enemy.position, feet) or -1))
            end
            return true
        end
        bot.objective.gunDefuseRun = false
        -- (Not running for the gun from further out with the enemy in view: the runners died short of it.)
        return Rush.Commit(bot, transform, enemy)
    end
    local carried = carriedBy(bot.player.id)
    if carried then
        local o = bot.objective
        local holding = (o.rush.hold > 0 and o.rush.key ~= nil and (Clock.now - (o.rush.holdAt or 0)) < 0.5)
            or (o.carrierHolding and o.carrierHoldAt ~= nil and (Clock.now - o.carrierHoldAt) < 0.5)
        local gun, gd = targetGun(carried.key, feet)
        local nearGun = gun ~= nil and gd <= ARM_COMMIT_RANGE
        local committing = holding or nearGun
        if committing ~= o.rushCommitting then
            o.rushCommitting = committing
            if committing then
                Stats.Add(nearGun and not holding and "mcomArmRuns" or "mcomCommits")
                Log.Limited("mcom commit", string.format("%s (bomb carrier) %s with an enemy in view %.0f m away",
                    bot.name, holding and "keeps holding interact at the gun" or "goes for the gun",
                    enemy and flat(enemy.position, feet) or -1))
            end
        end
        return committing
    end
    -- A loose bomb it was sent for within FETCH_COMMIT_RANGE: it goes for it with the enemy in view (a dropped bomb is
    -- taken back ~30 s after the drop).
    local bomb = fetchTarget(bot)
    if bomb and flat(bomb.position, feet) <= FETCH_COMMIT_RANGE then
        Stats.Add("bombFetchCommitTicks")
        return true
    end
    return false
end

-- Where the bot's Airborne task points (Targeting's hint), or nil.
function Airborne.Hint(bot, transform)
    local feet = transform.trans
    local bomb = fetchTarget(bot)
    if bomb then
        return bomb.position
    end
    local gun = nearestGun(feet)
    return gun and gun.position or nil
end

return Airborne
