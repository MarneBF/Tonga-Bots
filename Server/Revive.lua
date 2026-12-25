-- Revives: each downed teammate gets the nearest free medic (60 m) or squadmate (40 m), which walks to it and starts
-- the game's own revive interaction. If the game refuses or it doesn't take, the bot drives the health state directly
-- (BeginRevive / EndRevive). A downed bot with a reviver on the way doesn't give up.

local Clock = require('Clock')
local Log = require('Log')
local Stats = require('Stats')
local Navigator = require('Movement/Navigator')
local Water = require('Movement/Water')
local Perception = require('Combat/Perception')
local GameMode = require('Objectives/GameMode')
local Airborne = require('Objectives/Airborne')

local Revive = {}

-- A medic revives any teammate, quickly; another class only its own squad, more slowly (the game's rule).
local MEDIC_RANGE = 60.0
local SQUAD_RANGE = 40.0
local MEDIC_PREFERENCE = 15.0 -- metres a squadmate must be closer by to be picked over a medic
local START_DISTANCE = 1.6    -- flat metres from the downed soldier to start the revive
local STARTED_MAX_DRIFT = 3.0 -- m max drift beyond START_DISTANCE before aborting an active revive
local STARTED_MAX_DY = 3.0    -- m max vertical separation before aborting an active revive
local STALL_SECONDS = 6.0     -- no metre closer in this long: give the assignment up
local IGNORE_SECONDS = 20.0   -- ... and leave that teammate to others this long
-- Durations of the direct revive (fallback when the game's interaction refuses or doesn't take).
local DIRECT_MEDIC_SECONDS = 3.0
local DIRECT_SQUAD_SECONDS = 6.0
local MAX_REVIVE_SECONDS = 15.0
local ROUTE_REVIVE_RANGE = 8.0 -- a bot on a recorded route revives only this close (flat metres)
local BODY_MESH_MAX_FLAT = 1.5 -- m max flat distance from a downed body to a walkable navmesh point
local BODY_MESH_MAX_DY = 1.0 -- m max vertical offset between a downed body and its cached navmesh point
local BODY_CACHE_MOVE_FLAT = 1.0 -- m body flat displacement that invalidates cached reachability
local BODY_CACHE_MOVE_DY = 1.5 -- m body vertical displacement that invalidates cached reachability
local BODY_FAIL_RECHECK_MOVE = 0.05 -- m displacement that triggers a throttled off-mesh or cross-bank recheck
local BODY_FAIL_RECHECK_INTERVAL = 0.5 -- s minimum interval between off-mesh rechecks for a moving body
local BODY_SETTLE_EPS = 0.001 -- m tolerance for detecting movement away from a failed spot
local BODY_SETTLE_TOL = 0.01 -- m consecutive-sample band treated as settled micro-sway
local BODY_FAIL_ZONE_MAX_CHECKS = 2 -- max failed checks allowed inside one 5 cm fail zone
local BODY_REST_RECHECK_HOLD = 1.0 -- s stationary dwell at a moved spot before a post-cap recheck
local BODY_REST_RECHECK_COOLDOWN = 4.0 -- s cooldown between repeated post-cap stationary failures
local BODY_UNKNOWN_RETRY_INTERVAL = 0.5 -- s delayed single recheck when a medic's origin was briefly off-mesh

-- Downed player ids with a reviver assigned (a downed bot holds on for it).
local incoming = {}
local assignTime = 0.0
local lastMapKey = nil

-- Whether a body lies where a reviver can walk (navmesh within 1.5 m at its level), else revivers get stuck on it.
-- Cached per active downed cycle: player id -> { soldier, position, ok, meshPos }.
local reachable = {}
local seenDowned = {}

local function isHoldingInteract(bot)
    local rush = bot.objective and bot.objective.rush
    return rush ~= nil and (rush.hold or 0) > 0 and Clock.now - (rush.holdAt or -1e9) <= 0.5
end

local function confirmedUnreachable(from, to)
    if not NavMesh or NavMesh.IsReachable == nil then
        return false, false
    end
    local ok, onMesh = NavMesh:IsReachable(from, to)
    return onMesh == true and not ok, onMesh == false
end

local function flatDistance(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

local function isTargetUnreachable(from, targetPos, meshPos)
    local needsWalk = flatDistance(from, targetPos) > START_DISTANCE or math.abs(targetPos.y - from.y) > 2.0
    if not needsWalk then
        return false, false
    end
    local checkPos = meshPos or targetPos
    local blocked, unknown = confirmedUnreachable(from, checkPos)
    if not blocked then
        return false, unknown
    end
    if meshPos and (flatDistance(meshPos, targetPos) > BODY_FAIL_RECHECK_MOVE
        or math.abs(meshPos.y - targetPos.y) > BODY_FAIL_RECHECK_MOVE) then
        local directOk, directOnMesh = NavMesh:IsReachable(from, targetPos)
        if directOnMesh == true and directOk == true then
            return false, false
        end
    end
    return true, false
end

local function bodyReachable(id, soldier, position)
    local known = reachable[id]
    if known and known.soldier == soldier then
        local movedFlat = flatDistance(known.position, position)
        local movedDy = math.abs(known.position.y - position.y)
        if not known.ok then
            local anchor = known.failAnchor or known.position
            local inFailZone = flatDistance(anchor, position) < BODY_FAIL_RECHECK_MOVE
                and math.abs(anchor.y - position.y) < BODY_FAIL_RECHECK_MOVE
            local movedFromFail = movedFlat > BODY_SETTLE_EPS or movedDy > BODY_SETTLE_EPS
            local oldMesh = known.lastGood
            local inOldGood = oldMesh ~= nil
                and flatDistance(oldMesh, position) <= BODY_MESH_MAX_FLAT
                and math.abs(oldMesh.y - position.y) < BODY_MESH_MAX_DY
            local returnedToGood = movedFromFail and inOldGood and not known.failGoodTried
            local settled = movedFromFail and (known.failChecks or 1) < BODY_FAIL_ZONE_MAX_CHECKS
                and known.pending ~= nil
                and flatDistance(known.pending, position) < BODY_SETTLE_TOL
                and math.abs(known.pending.y - position.y) < BODY_SETTLE_TOL
            local stopped = false
            if movedFromFail and inFailZone and (known.failChecks or 1) >= BODY_FAIL_ZONE_MAX_CHECKS then
                if not known.rest or flatDistance(known.rest, position) >= BODY_SETTLE_TOL
                    or math.abs(known.rest.y - position.y) >= BODY_SETTLE_TOL then
                    known.rest = position
                    known.restAt = Clock.now
                elseif Clock.now - known.restAt >= BODY_REST_RECHECK_HOLD
                    and Clock.now >= (known.restRetryAt or 0) then
                    stopped = true
                end
            else
                known.rest = nil
            end
            if movedFlat < BODY_CACHE_MOVE_FLAT and movedDy < BODY_CACHE_MOVE_DY
                and ((inFailZone and not (returnedToGood or settled or stopped))
                    or Clock.now < (known.retryAt or 0)) then
                known.pending = position
                return false, nil
            end
        elseif movedFlat < BODY_CACHE_MOVE_FLAT and movedDy < BODY_CACHE_MOVE_DY
            and known.meshPos
            and flatDistance(known.meshPos, position) <= BODY_MESH_MAX_FLAT
            and math.abs(known.meshPos.y - position.y) < BODY_MESH_MAX_DY then
            return true, known.meshPos
        end
    end
    local onMesh = Navigator.NearestMeshAtLevel(position)
    local ok = onMesh ~= nil and flatDistance(onMesh, position) <= BODY_MESH_MAX_FLAT
    local meshPos = ok and onMesh or nil
    local retryAt = not ok and (Clock.now + BODY_FAIL_RECHECK_INTERVAL) or 0
    local sameSoldier = known ~= nil and known.soldier == soldier
    local prevGood = sameSoldier and (known.ok and known.meshPos or known.lastGood) or nil
    local lastGood = ok and meshPos or prevGood
    local failAnchor, failChecks, failGoodTried, restRetryAt = nil, 0, false, 0
    if not ok then
        local prevAnchor = sameSoldier and not known.ok and (known.failAnchor or known.position) or nil
        if prevAnchor and flatDistance(prevAnchor, position) < BODY_FAIL_RECHECK_MOVE
            and math.abs(prevAnchor.y - position.y) < BODY_FAIL_RECHECK_MOVE then
            local prevChecks = known.failChecks or 1
            failAnchor = prevAnchor
            failChecks = prevChecks + 1
            failGoodTried = known.failGoodTried == true
            restRetryAt = prevChecks >= BODY_FAIL_ZONE_MAX_CHECKS
                and (Clock.now + BODY_REST_RECHECK_COOLDOWN)
                or (known.restRetryAt or 0)
        else
            failAnchor = position
            failChecks = 1
            failGoodTried = false
        end
        if lastGood and flatDistance(lastGood, position) <= BODY_MESH_MAX_FLAT
            and math.abs(lastGood.y - position.y) < BODY_MESH_MAX_DY then
            failGoodTried = true
        end
    end
    if known then
        known.soldier = soldier
        known.position = position
        known.ok = ok
        known.meshPos = meshPos
        known.lastGood = lastGood
        known.failAnchor = failAnchor
        known.failChecks = failChecks
        known.failGoodTried = failGoodTried
        known.pending = nil
        known.rest = nil
        known.restAt = nil
        known.restRetryAt = restRetryAt
        known.retryAt = retryAt
    else
        reachable[id] = { soldier = soldier, position = position, ok = ok, meshPos = meshPos,
            lastGood = lastGood, failAnchor = failAnchor, failChecks = failChecks,
            failGoodTried = failGoodTried, pending = nil, rest = nil, restAt = nil,
            restRetryAt = restRetryAt, retryAt = retryAt }
    end
    if not ok then
        Stats.Add("reviveBodiesOffMesh")
        Log.Limited("revive off mesh", string.format("downed soldier at [%.1f, %.1f, %.1f] has no navmesh within 1.5 m at its level - no reviver sent",
            position.x, position.y, position.z))
    end
    return ok, meshPos
end

-- Ends a direct revive left running, or the teammate stays BeingRevived forever (can't be revived or give up).
local function endDirect(r, success)
    if r and r.direct and r.started and r.soldier.isValid then
        r.soldier:EndRevive(success)
    end
end

function Revive.Reset(bot)
    endDirect(bot.revive, false)
    bot.revive = nil
end

-- True while a bot is on its way to revive `player`.
function Revive.IsIncoming(player)
    return incoming[player.id] ~= nil
end

local function drop(bot, why, ignore)
    local r = bot.revive
    endDirect(r, false)
    if ignore and r then
        -- One ignored teammate at a time: a new one replaces the last.
        bot.reviveIgnoreId, bot.reviveIgnoreUntil = r.id, Clock.now + IGNORE_SECONDS
    end
    if r and why then
        Log.Limited("revive dropped", string.format("%s: revive of %s given up - %s", bot.name, r.name, why))
    end
    bot.revive = nil
end

-- Why a walk to a downed teammate stalled (fighting, path failed, not moving, detour ...), for the log and stats.
local function stallReason(bot, r, feet, distance)
    local nav, steer = bot.nav, bot.steer
    local moved = r.stallFrom and flatDistance(feet, r.stallFrom) or 0
    local pathLeft = 0
    if nav and #nav.path > 0 then
        local from = feet
        for k = nav.index, #nav.path do
            pathLeft += flatDistance(nav.path[k], from)
            from = nav.path[k]
        end
    end
    local reason
    if (r.stallUnderFire or 0) > STALL_SECONDS * 0.5 then
        reason = "underFire"
    elseif (r.stallFighting or 0) > STALL_SECONDS * 0.5 then
        reason = "fighting" -- an enemy in view beyond the under-fire range: the fight held it
    elseif (r.stallSupplying or 0) > STALL_SECONDS * 0.5 then
        reason = "supplying" -- a pouch / crate action held it
    elseif nav and nav.failed > 0 then
        reason = "pathFailed"
    elseif nav and nav.request ~= 0 and #nav.path == 0 then
        reason = "pathPending"
    elseif moved < 2 then
        reason = "notMoving"
    elseif nav and #nav.path > 0 and pathLeft > distance * 1.5 + 5 then
        reason = "detour"
    else
        reason = "noProgress"
    end
    Stats.Add("reviveStallBy_" .. reason)
    return string.format("%s (fighting %.1f s, supplying %.1f s, moved %.1f m, under fire %.1f s, path %d waypoint(s), %.0f m of path left, failed %d, stuck streak %d)",
        reason, r.stallFighting or 0, r.stallSupplying or 0, moved, r.stallUnderFire or 0, nav and #nav.path or 0, pathLeft, nav and nav.failed or 0, steer and steer.stuckStreak or 0)
end

-- Every other tick (with the objectives): re-checks the assignments and gives every downed soldier without a reviver
-- the best free bot. alive: the soldier snapshot (Perception.Snapshot; the downed come from Perception.Downed).
function Revive.Assign(bots, alive, deltaTime)
    -- Every 0.25 s (every tick costs too much), with the time since the last pass.
    assignTime += deltaTime
    if assignTime < 0.25 then
        return
    end
    deltaTime, assignTime = assignTime, 0.0
    local mapKey = tostring(Game:GetMapName() or "") .. ":" .. tostring(Game:GetGameMode() or "")
    if mapKey ~= lastMapKey then
        lastMapKey = mapKey
        table.clear(reachable)
        table.clear(seenDowned)
    end
    table.clear(seenDowned)
    local downed = {}
    local downedMesh = {}
    for _, entry in ipairs(Perception.Downed()) do
        local p = entry.position
        -- (Not one down in water or outside the combat area: the reviver would swim or desert after it.)
        if not Water.IsWaterAt(p.x, p.y + 1.0, p.z)
            and not (Game and Game.IsOutsideCombatArea and Game:IsOutsideCombatArea(p, entry.team)) then
            seenDowned[entry.id] = true
            local ok, meshPos = bodyReachable(entry.id, entry.soldier, p)
            if ok then
                downed[entry.id] = entry
                downedMesh[entry.id] = meshPos
            end
        end
    end
    for id in pairs(reachable) do
        if not seenDowned[id] then
            reachable[id] = nil
        end
    end

    table.clear(incoming)
    for _, bot in ipairs(bots) do
        local r = bot.revive
        if r then
            local target = downed[r.id]
            local soldier = bot:Soldier()
            local me = soldier and Perception.Find(alive, bot.player.id)
            if soldier and bot.player.vehicle then
                -- Got into a vehicle: someone else revives (Revive.Update doesn't run in a seat).
                Stats.Add("reviveDroppedInVehicle")
                drop(bot, "got into a vehicle")
            elseif not me then
                -- The reviver died, went down, or entered an enclosed vehicle mid-revive: end a started direct revive as failed.
                -- The game cancels its own interaction (native revive), and a player's health state is never ours to drive.
                if r.direct and r.started and r.soldier.isValid then
                    r.soldier:EndRevive(false)
                end
                bot.revive = nil
            elseif (bot.bounds and bot.bounds.outside)
                or (r.started and (flatDistance(me.position, r.position) > START_DISTANCE + STARTED_MAX_DRIFT
                    or math.abs(me.position.y - r.position.y) > STARTED_MAX_DY)) then
                incoming[r.id] = nil
                drop(bot, "left the revive spot")
            elseif not target and not r.started then
                bot.revive = nil -- revived by someone else, gave up or died
            elseif not r.started and target and r.soldier ~= target.soldier then
                bot.revive = nil
            elseif not r.started and (isHoldingInteract(bot)
                or (GameMode.IsAirborne() and Airborne.IsCarrier(bot.player.id))) then
                drop(bot, "busy with objective")
            else
                local curMesh = target and downedMesh[r.id] or nil
                local movedUnreachable = false
                if not r.started and target then
                    local refPos = r.checkedPos or r.position
                    local meshChanged = curMesh ~= r.checkedMesh
                    local posMoved = flatDistance(target.position, refPos) > BODY_FAIL_RECHECK_MOVE
                        or math.abs(target.position.y - refPos.y) > BODY_FAIL_RECHECK_MOVE
                    local retryUnknown = r.unknownRetryAt ~= nil and Clock.now >= r.unknownRetryAt
                    if meshChanged or posMoved or retryUnknown then
                        local blocked, unknown = isTargetUnreachable(me.position, target.position, curMesh)
                        if blocked then
                            movedUnreachable = true
                        else
                            r.unknownRetryAt = (unknown and not retryUnknown) and (Clock.now + BODY_UNKNOWN_RETRY_INTERVAL) or nil
                            r.checkedPos = target.position
                            r.checkedMesh = curMesh
                        end
                    end
                end
                if movedUnreachable then
                    bot.revive = nil
                else
                    if target then
                        r.position = target.position
                    end
                    incoming[r.id] = bot.name
                    -- Airborne: drop an unstarted revive when the bot is sent for a loose bomb no farther than the teammate.
                    if not r.started and GameMode.IsAirborne()
                        and Airborne.IsFetcher(bot.player.id, me.position, flatDistance(me.position, r.position)) then
                        Stats.Add("reviveDropBombFetcher")
                        incoming[r.id] = nil
                        drop(bot, "sent for the loose bomb", true)
                    elseif not r.started then
                        -- Not a metre closer in STALL_SECONDS (plain time, fighting included): give it up for someone else,
                        -- so the teammate isn't held down waiting.
                        local distance = flatDistance(me.position, r.position)
                        if not r.best or distance < r.best - 1.0 then
                            r.best, r.stall, r.stallFrom, r.stallUnderFire = distance, 0.0, me.position, 0.0
                            r.stallFighting, r.stallSupplying = 0.0, 0.0
                        end
                        r.stall += deltaTime
                        if r.stall > STALL_SECONDS then
                            Stats.Add("reviveStalls")
                            incoming[r.id] = nil
                            drop(bot, string.format("%.1f m away, no metre closer in %.0f s - %s", distance, STALL_SECONDS,
                                stallReason(bot, r, me.position, distance)), true)
                        end
                    end
                end
            end
        end
    end

    -- Humans first: they get the pick of the revivers, and their squadmates come from twice SQUAD_RANGE.
    local order = {}
    for id, target in pairs(downed) do
        table.insert(order, { id = id, target = target, human = target.player and target.player.isValid and target.player.onlineId ~= 0 })
    end
    table.sort(order, function(a, b)
        return a.human and not b.human
    end)
    for _, item in ipairs(order) do
        local id, target = item.id, item.target
        local meshPos = downedMesh[id]
        if not incoming[id] and target.player and target.player.isValid then
            local best, bestCost, bestMedic, bestUnknown = nil, math.huge, false, false
            local squad = target.player.squadId
            for _, bot in ipairs(bots) do
                local ignored = bot.reviveIgnoreId == id and Clock.now < (bot.reviveIgnoreUntil or 0)
                if not bot.revive and not bot.passive and bot.player.teamId == target.team and bot.player.id ~= id
                    and not ignored and bot:Soldier()
                    and not (bot.bounds and bot.bounds.outside)
                    and not (bot.drive and (bot.drive.phase == "walking" or bot.drive.phase == "swimming"))
                    and not (bot.steer and bot.steer.water and bot.steer.water.crossing)
                    and not isHoldingInteract(bot)
                    and not (GameMode.IsAirborne() and Airborne.IsCarrier(bot.player.id)) then
                    local inVehicle = bot.player.vehicle ~= nil
                    local me = Perception.Find(alive, bot.player.id)
                    local seat = inVehicle and bot.player.seatTransform
                    local position = me and me.position or (seat and seat.trans)
                    if position then
                        local distance = flatDistance(position, target.position)
                        local medic = bot.kitClass == "Medic"
                        local squadmate = squad ~= 0 and bot.player.squadId == squad
                        local inRange = (medic and distance < MEDIC_RANGE)
                            or (squadmate and distance < SQUAD_RANGE * (item.human and 2 or 1))
                        -- A bot on a recorded route only revives right beside it, so it doesn't leave the route.
                        local onRoute = bot.nav and bot.nav.route ~= nil
                        if inRange and onRoute and distance > ROUTE_REVIVE_RANGE then
                            inRange = false
                            Stats.Add("reviveSkipOnRoute")
                        end
                        -- Airborne: a bot sent for a loose bomb no farther than the teammate fetches it first.
                        if inRange and GameMode.IsAirborne() and Airborne.IsFetcher(bot.player.id, position, distance) then
                            inRange = false
                            Stats.Add("reviveSkipBombFetcher")
                        end
                        if inRange and inVehicle then
                            -- Not from a vehicle: it can't reach the body.
                            Stats.Add("reviveSkipInVehicle")
                        elseif inRange then
                            local cost = distance + (medic and 0 or MEDIC_PREFERENCE)
                            if cost < bestCost then
                                local unreachable, unknown = isTargetUnreachable(position, target.position, meshPos)
                                if unreachable then
                                    Stats.Add("reviveSkipUnreachable")
                                else
                                    best, bestCost, bestMedic, bestUnknown = bot, cost, medic, unknown
                                end
                            end
                        end
                    end
                end
            end
            if best then
                best.revive = {
                    id = id, name = target.player.name, player = target.player, soldier = target.soldier, position = target.position,
                    checkedPos = target.position, checkedMesh = meshPos,
                    unknownRetryAt = bestUnknown and (Clock.now + BODY_UNKNOWN_RETRY_INTERVAL) or nil,
                    started = false, elapsed = 0.0, best = nil, stall = 0.0,
                    medic = bestMedic, direct = false, human = item.human,
                }
                incoming[id] = best.name
                Stats.Add(bestMedic and "reviveAssignedMedic" or "reviveAssignedSquad")
                Log.Limited("revive assigned", string.format("%s (%s) goes to revive %s, %.0f m away", best.name,
                    bestMedic and "medic" or "squadmate", target.player.name, bestCost - (bestMedic and 0 or MEDIC_PREFERENCE)))
            end
        end
    end
end

-- The direct revive: the teammate goes to BeingRevived now, and Update ends it after the medic / squadmate time.
-- Drops immediately if BeginRevive refuses (e.g. target already revived or dead).
local function beginDirect(bot, r, why, distance)
    local seconds = r.medic and DIRECT_MEDIC_SECONDS or DIRECT_SQUAD_SECONDS
    local began = r.soldier:BeginRevive(bot.player, seconds)
    if not began then
        Stats.Add("reviveDirectRefused")
        drop(bot, string.format("%s - BeginRevive refused", why), true)
        return false
    end
    r.started, r.direct, r.type, r.timer = true, true, r.medic and 1 or 2, seconds
    Stats.Add("revivesStartedDirect")
    Log.Limited("revive direct", string.format("%s reviving %s directly (%s, %.0f s, %.1f m away) - %s", bot.name, r.name,
        r.medic and "medic" or "squadmate", seconds, distance, why))
    return true
end

local function done(bot, r)
    Stats.Add("revivesDone")
    Stats.Add("revivesDoneTeam" .. tostring(bot.player.teamId))
    if r.direct then
        Stats.Add("revivesDoneDirect")
    end
    Log.Limited("revive done", string.format("%s revived %s (%s%s revive, %.1f s)", bot.name, r.name,
        r.direct and "direct " or "", r.type == 1 and "medic" or "squad", r.elapsed))
end

-- The bot's revive this tick: walks to the teammate, faces it, starts the game's revive (else the direct one), then
-- holds still over it until it is done. True while it does (the caller leaves the movement alone).
function Revive.Update(bot, soldier, transform, deltaTime)
    local r = bot.revive
    if not r then
        return false
    end
    local target = r.soldier
    if not target.isValid or (r.player and (not r.player.isValid or not r.player.soldier)) then
        drop(bot, "the teammate's soldier is gone")
        return false
    end
    local feet = transform.trans
    local dx, dz = r.position.x - feet.x, r.position.z - feet.z

    local distance = math.sqrt(dx * dx + dz * dz)
    if not r.started then
        if target.isAlive then
            drop(bot, "the teammate is already alive")
            return false
        end
        -- Sprint to within START_DISTANCE of the teammate, at its level.
        if distance > START_DISTANCE or math.abs(r.position.y - feet.y) > 2.0 then
            Navigator.NavigateTo(bot, transform, r.position, deltaTime, true, false, r)
            Stats.Add("reviveMovingTicks")
            return true
        end
        -- There: start the game's own revive once; if refused, the direct revive.
        r.elapsed = 0.0
        local type = soldier:Revive(target)
        if type ~= 0 then
            r.started, r.type = true, type
            r.timer = MAX_REVIVE_SECONDS -- a safety net only: the interaction completes it
            Stats.Add(type == 1 and "revivesStartedMedic" or "revivesStartedSquad")
            Log.Limited("revive start", string.format("%s reviving %s - %s revive, %.1f m away", bot.name, r.name,
                type == 1 and "medic" or "squad", distance))
        elseif r.human then
            -- Never drive a player's health state directly (it leaves them stuck in man-down); leave them for the
            -- game's own revive from someone else.
            Stats.Add("reviveRefusals")
            drop(bot, "the game refused to revive a player", true)
            return false
        else
            Stats.Add("reviveRefusals")
            if not beginDirect(bot, r, "the game refused", distance) then
                return false
            end
        end
    else
        if target.isAlive then
            done(bot, r)
            bot.revive = nil
            return false
        end
        if distance > START_DISTANCE + STARTED_MAX_DRIFT or math.abs(r.position.y - feet.y) > STARTED_MAX_DY then
            drop(bot, "moved away from the revive spot")
            return false
        end
        r.elapsed += deltaTime
        r.timer -= deltaTime
        if not r.direct then
            -- Still man-down a second in: the game's revive didn't take, go direct.
            if r.human then
                -- A player: only the game's own revive, never the direct health-state path (it leaves them stuck
                -- down). Give the interaction its full window; if it never takes, let the player be.
                if r.timer <= 0 then
                    Stats.Add("reviveTimeouts")
                    drop(bot, "the game's revive of a player didn't complete in time")
                    return false
                end
            elseif r.elapsed > 1.0 and target.isInteractiveManDown then
                Stats.Add("reviveDirectAfterNative")
                if not beginDirect(bot, r, "the game's revive didn't take", distance) then
                    return false
                end
            elseif r.timer <= 0 then
                Stats.Add("reviveTimeouts")
                target:EndRevive(true)
                bot.revive = nil
                return false
            end
        elseif r.timer <= 0 then
            -- Nothing finishes a direct revive but this, after the medic / squad time.
            if target:EndRevive(true) then
                done(bot, r)
            else
                Log.Limited("revive dropped", string.format("%s: revive of %s ended - the teammate was no longer being revived",
                    bot.name, r.name))
            end
            bot.revive = nil
            return false
        end
    end
    -- Reviving: stand over the teammate, looking down a little (the pitch only - the view's yaw is left alone).
    local state = bot.steer
    state.viewPitch += math.clamp(-0.6 - state.viewPitch, -4 * deltaTime, 4 * deltaTime)
    return true
end

return Revive
