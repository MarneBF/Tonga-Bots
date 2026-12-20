-- Who a bot fights: hits taken, a periodic scan for the best visible enemy in a 120-degree cone (plus anything within
-- 8 m and its attacker), a noticing delay, a short sight grace, the last-seen spot and gunfire heard out of sight.
-- The scan rate and sight checks per scan follow the load (Governor).

local Clock = require('../Clock')
local GameMode = require('../Objectives/GameMode')
local Mcoms = require('../Objectives/Mcoms')
local Airborne = require('../Objectives/Airborne')
local Log = require('../Log')
local Stats = require('../Stats')
local Governor = require('../Governor')
local Perception = require('Perception')
local Aiming = require('Aiming')

local Targeting = {}

local HEAD_PEEK_RANGE = 80 -- m max range for head-only peek fallback behind cover
local GUN_POST_HEAD_PEEK_RANGE = 115 -- m max range for head-only peek fallback on open emplacements
local headSample = 0 -- (the sightHeadOnly sample count)

local ENGAGE_RANGE = 100.0     -- metres
local ATTACKER_RANGE = 150.0   -- ... for the one shooting at this bot
local VIEW_CONE_COS = 0.5      -- 120 degree field of view for noticing enemies
local THROUGH_COVER_MAX_RANGE = 22.0 -- m max range to return fire through foliage/fences
local HEARING_RANGE = 50.0     -- frontal gunfire heard toward the bot's goal; 30 m in front hemisphere
local SIGHT_GRACE = 0.6        -- seen again this soon after losing sight: still engaged
local CARRIER_PRIORITY = 35.0  -- Airborne: the bomb carrier counts this many metres nearer, and is noticed twice as fast

-- Builds an imprecise directional search point by rotating the vector toward `targetPos` horizontally by a Gaussian
-- angular error `errRad` (headset audio localization vs wide speaker/red-damage-arc searching).
local function makeBearingSpot(feet, targetPos, errRad)
    local dx, dz = targetPos.x - feet.x, targetPos.z - feet.z
    local dist = math.max(math.sqrt(dx * dx + dz * dz), 4.0)
    local angle = math.atan2(dz, dx) + math.clamp(Aiming.Normal(errRad), -1.55, 1.55)
    local r = math.clamp(dist, 4.0, 80.0)
    return vector.create(feet.x + math.cos(angle) * r, targetPos.y, feet.z + math.sin(angle) * r)
end

-- Damage taken since last tick: adds suppression, applies simulated ~55 ms ping + headset/speaker rear-hit reaction
-- delay (speaker bots rely on the on-screen red damage arc and turn slowly toward a rough angle to visually search).
function Targeting.TakeHits(bot, combat, alive, me)
    local dh = combat.delayedHit
    if dh and Clock.now >= dh.readyAt then
        combat.delayedHit = nil
        combat.attackerId = dh.attackerId
        combat.attackerTimer = 5.0
        if dh.spot and not (combat.targetVisible and combat.targetId == dh.attackerId) then
            combat.lastSeen = dh.spot
            combat.lastSeenTimer = math.max(combat.lastSeenTimer, dh.fromRear and 3.4 or 3.0)
            if dh.fromRear then
                local gear = combat.audioGear or "stereo"
                combat.rearSearchUntil = Clock.now + (gear == "speaker" and 2.5 or (gear == "stereo" and 1.8 or 1.15))
            end
            Stats.Add("unseenHitReactions")
            Log.Limited("unseen hit", string.format("%s (%s) hit from %s %.1f m away (%.0f damage) - turning to search",
                bot.name, tostring(combat.audioGear), dh.fromRear and "behind" or "front", dh.dist, dh.damage))
        end
    end
    local rr = combat.rearReactPending
    if rr and Clock.now >= rr.readyAt then
        combat.rearReactPending = nil
        local rushState = bot.objective and bot.objective.rush
        local holding = rushState ~= nil and (rushState.hold or 0) > 0 and Clock.now - (rushState.holdAt or -1e9) <= 0.5
        if not combat.targetVisible and combat.lastSeenTimer <= 0.6 and not holding and not bot.revive then
            combat.lastSeen = rr.spot
            combat.lastSeenTimer = math.max(combat.lastSeenTimer, rr.hold)
            combat.rearSearchUntil = math.max(combat.rearSearchUntil or 0.0, Clock.now + rr.searchDur)
            Stats.Add(rr.stat)
        end
    end
    -- Suppression once for all the damage since the last think; per event, shotgun pellets alone gave full suppression.
    if #combat.pendingHits > 0 then
        local total = 0
        for _, hit in ipairs(combat.pendingHits) do
            total += hit.damage
        end
        Stats.Add("hitsTaken")
        combat.suppression = math.min(1, combat.suppression + 0.25 + total * 0.01)
    end
    for _, hit in ipairs(combat.pendingHits) do
        if hit.attackerId and hit.attackerId ~= me.id then
            local attacker = Perception.Find(alive, hit.attackerId)
            if attacker and attacker.team == me.team then
                continue
            end
            local spot, dist, fromRear = nil, 0.0, false
            if attacker and not (combat.targetVisible and combat.targetId == hit.attackerId) then
                local p = attacker.position
                local hx, hz = p.x - me.feet.x, p.z - me.feet.z
                dist = math.sqrt(hx * hx + hz * hz)
                local cosAngle = dist > 1e-3 and (me.fwdX * hx + me.fwdZ * hz) / dist or 1.0
                fromRear = dist > 1.0 and cosAngle <= VIEW_CONE_COS
                if fromRear then
                    if Clock.now - (combat.rearHitAt or -1e9) <= 2.2 then
                        combat.rearHitCount = (combat.rearHitCount or 0) + 1
                    else
                        combat.rearHitCount = 1
                    end
                    combat.rearHitAt = Clock.now
                    local errRad = (combat.rearAngleErr or 0.54) * (combat.rearHitCount >= 2 and 0.62 or 1.0)
                    spot = makeBearingSpot(me.feet, p, errRad)
                else
                    local scatter = dist > 18.0 and math.min(3.5, dist * 0.08) or 0.0
                    spot = scatter > 0
                        and vector.create(p.x + Aiming.Normal(scatter), p.y, p.z + Aiming.Normal(scatter))
                        or p
                end
            end
            local pingSec = combat.pingSec or 0.055
            if fromRear then
                local existing = combat.delayedHit
                if existing and existing.fromRear and existing.attackerId == hit.attackerId and Clock.now < existing.readyAt then
                    existing.spot = spot or existing.spot
                    existing.damage = existing.damage + hit.damage
                    existing.readyAt = math.max(Clock.now + pingSec, existing.readyAt - 0.10)
                else
                    local reactDelay = (combat.rearHitDelay or 0.50) * (0.82 + math.random() * 0.36)
                    if (combat.rearHitCount or 1) >= 2 then
                        reactDelay *= 0.58
                    end
                    combat.delayedHit = {
                        attackerId = hit.attackerId,
                        spot = spot,
                        dist = dist,
                        damage = hit.damage,
                        fromRear = true,
                        readyAt = Clock.now + pingSec + reactDelay,
                    }
                end
            else
                combat.delayedHit = {
                    attackerId = hit.attackerId,
                    spot = spot,
                    dist = dist,
                    damage = hit.damage,
                    fromRear = false,
                    readyAt = Clock.now + pingSec,
                }
            end
        end
    end
    table.clear(combat.pendingHits)
end

-- The target for this tick (a snapshot entry, visible or not - combat.targetVisible says), re-checked every scan.
-- objective: where the bot's order sends it (nil: none) - gunfire toward it is heard further.
function Targeting.Update(bot, combat, deltaTime, alive, me, objective)
    -- Re-validate the current target against this tick's snapshot.
    local target = Perception.Find(alive, combat.targetId)
    if not target then
        combat.targetVisible = false
        combat.aimHead = false
    end

    -- Spread every bot's scan over different ticks. The interval follows the load (0.25 -> 0.6 s).
    local scanInterval = Governor.ScanInterval()
    if not combat.scanStaggered then
        combat.scanStaggered = true
        combat.rescanTimer = math.random() * scanInterval
    end
    combat.rescanTimer -= deltaTime
    if combat.rescanTimer > 0 and (target or combat.rescanTimer > scanInterval * 0.5) then
        return target
    end
    local scanElapsed = math.max(scanInterval - combat.rescanTimer, 0)
    combat.rescanTimer = scanInterval
    Stats.Add("scans_team" .. tostring(me.team))

    local feet, fwdX, fwdZ = me.feet, me.fwdX, me.fwdZ
    local bestAny, bestAnyDistance = nil, math.huge
    local heard, heardDistance = nil, math.huge
    local rearCue, rearCueScore = nil, math.huge
    local audioGear = combat.audioGear or "stereo"
    local rearStepRange = combat.rearStepRange or 5.2
    local rearStealthRange = combat.rearStealthRange or 2.2
    local rearGunRange = combat.rearGunRange or 17.0
    local plantMode = GameMode.HasPlantObjectives()
    local airborne = GameMode.IsAirborne()
    local candidates = {}
    for _, soldier in ipairs(alive) do
        -- (Not one in a vehicle: its soldier transform can be far off the seat. Main guns use their own list - TankGun.)
        if soldier.id == me.id or soldier.team == me.team or (soldier.team ~= 1 and soldier.team ~= 2) or soldier.inVehicle then
            continue
        end
        local p = soldier.position
        local hx, hz = p.x - feet.x, p.z - feet.z
        local horizontalTo = math.sqrt(hx * hx + hz * hz)
        local distance = math.sqrt(horizontalTo * horizontalTo + (p.y - feet.y) ^ 2)
        if distance < bestAnyDistance then
            bestAny, bestAnyDistance = soldier, distance
        end
        local isAttacker = combat.attackerTimer > 0 and soldier.id == combat.attackerId
        if distance >= (isAttacker and ATTACKER_RANGE or ENGAGE_RANGE) then
            continue
        end
        local isCurrent = soldier.id == combat.targetId and combat.targetVisible
        local cosAngle = horizontalTo > 1e-3 and (fwdX * hx + fwdZ * hz) / horizontalTo or 1
        local inCone = cosAngle > VIEW_CONE_COS
        if inCone then
            -- Frontal gunfire heard: within 30 m in front hemisphere, 50 m toward the bot's goal.
            local towardObjective = false
            if objective and horizontalTo > 1e-3 and not plantMode then
                local ox, oz = objective.x - feet.x, objective.z - feet.z
                towardObjective = hx * ox + hz * oz > 0.5 * horizontalTo * math.max(math.sqrt(ox * ox + oz * oz), 1e-3)
            end
            if soldier.firing and horizontalTo < (towardObjective and HEARING_RANGE or 30) and horizontalTo < heardDistance then
                heard, heardDistance = soldier, horizontalTo
            end
        else
            -- Rear-flank awareness outside 120 deg front FOV: no instant back-of-head target locks.
            -- Queue delayed headset/stereo/speaker audio cues so bots must turn and visually acquire flankers.
            local stealthPose = Perception.IsProne(soldier.pose) or soldier.pose == CharacterPoseType.CharacterPoseType_Crouch or soldier.pose == 1
            local stepLimit = (not stealthPose or soldier.firing) and rearStepRange or rearStealthRange
            if horizontalTo <= stepLimit then
                local sc = horizontalTo - 30.0
                if sc < rearCueScore then
                    rearCueScore = sc
                    rearCue = { soldier = soldier, dist = horizontalTo, kind = "step" }
                end
            elseif soldier.firing and horizontalTo <= rearGunRange then
                if horizontalTo < rearCueScore then
                    rearCueScore = horizontalTo
                    rearCue = { soldier = soldier, dist = horizontalTo, kind = "gun" }
                end
            end
            -- Only keep an already-engaged close opponent (<= 14 m) who strafed slightly past the FOV edge.
            if not (isCurrent and horizontalTo <= 14.0) then
                continue
            end
        end
        -- Score in metres: distance, plus turn needed (up to +30 m behind), minus bonuses for the attacker, the current
        -- target, and an enemy facing this bot (10 m, 20 m if also firing).
        local facingMe = horizontalTo > 1e-3 and -(soldier.fwdX * hx + soldier.fwdZ * hz) / horizontalTo or 0
        local threat = facingMe > 0.9 and (soldier.firing and 20 or 10) or 0
        -- Airborne: the bomb carrier first (both teams see who has it; killing it drops the bomb).
        local isCarrier = airborne and Airborne.IsCarrier(soldier.id)
        local score = distance + (1 - cosAngle) * 15 - (isAttacker and 40 or 0) - (isCurrent and 8 or 0) - threat
            - (isCarrier and CARRIER_PRIORITY or 0)
        table.insert(candidates, { soldier = soldier, score = score, distance = distance, peripheral = not inCone, carrier = isCarrier })
    end

    -- Sight checks only for the best few (4 -> 2 by load; checking all is too slow); the first visible one wins.
    table.sort(candidates, function(a, b)
        return a.score < b.score
    end)
    Stats.Add("candidates_team" .. tostring(me.team), #candidates)
    local best = nil
    for i = 1, math.min(#candidates, Governor.LosChecks()) do
        local candidate = candidates[i]
        local soldier = candidate.soldier
        local chest = soldier.position + vector.create(0, Perception.ChestHeight(soldier.pose), 0)
        Stats.Add("sightChecks_team" .. tostring(me.team))
        if Perception.IsShotBlocked(bot, me.eye, chest, alive, soldier) then
            Stats.Add("sightChestBlocked")
            Stats.Add("sightChestBlocked_team" .. tostring(me.team))
            -- (Stat only, one blocked chest in 10: is its head clear?)
            headSample += 1
            if headSample % 10 == 0 then
                Stats.Add("sightHeadChecks")
                local head = soldier.position + vector.create(0, Perception.EyeHeight(soldier.pose) + 0.1, 0)
                if not Perception.IsSightBlocked(me.eye, head) then
                    Stats.Add("sightHeadOnly")
                end
            end
            -- Only its head shows over cover (or gun shield on a stationary emplacement): seen, aimed at the head.
            local headRange = soldier.onGunPost and GUN_POST_HEAD_PEEK_RANGE or HEAD_PEEK_RANGE
            if candidate.distance < headRange then
                local head = soldier.position + vector.create(0, Perception.EyeHeight(soldier.pose), 0)
                if not Perception.IsSightBlocked(me.eye, head)
                    and Perception.TraceLineOfFire(me.eye, head, alive, me.id, me.team, soldier.id) == "none" then
                    Stats.Add("headOnlySights")
                    Stats.Add("headOnlySights_team" .. tostring(me.team))
                    candidate.head = true
                    best = candidate
                    break
                end
            end
            -- The attacker behind foliage or a fence: return fire only at close muzzle-flash range (< 22 m), never through smoke.
            local attacker = combat.attackerTimer > 0 and soldier.id == combat.attackerId
            if not attacker or candidate.distance >= THROUGH_COVER_MAX_RANGE or Perception.IsSmokeBetween(me.eye, chest)
                or Perception.TraceLineOfFire(me.eye, chest, alive, me.id, me.team, soldier.id) ~= "none" then
                continue
            end
            Stats.Add("attackerThroughCover")
        end
        best = candidate
        break
    end

    -- Noticing takes time: longer far away, for a prone target and at the edge of vision; much shorter for someone
    -- shooting at us; slower under suppression. The current target stays engaged while visible.
    local engage = false
    if best then
        local soldier = best.soldier
        if soldier.id == combat.targetId and combat.targetVisible then
            engage = true
        elseif soldier.id == combat.lostTargetId and Clock.now - combat.lostTargetAt < SIGHT_GRACE then
            engage = true -- seen again right after losing sight (a post, a passing soldier): no new notice delay
            Stats.Add("sightGraceReacquires")
        else
            -- Progress per enemy, kept while seen in the last second, so swapping best candidates doesn't restart it.
            if combat.noticeId and combat.noticeId ~= soldier.id then
                Stats.Add("noticeSwitches")
            end
            combat.noticeBy = combat.noticeBy or {}
            local entry = combat.noticeBy[soldier.id]
            if not entry or Clock.now - entry.at > 1.0 then
                entry = { progress = 0 }
                combat.noticeBy[soldier.id] = entry
            end
            entry.progress += scanElapsed
            entry.at = Clock.now
            combat.noticeId = soldier.id
            combat.noticeProgress = entry.progress
            local need = 0.1 + best.distance * 0.008 + (combat.pingSec or 0.055)
            if Perception.IsProne(soldier.pose) then
                need *= 2
            end
            if best.peripheral then
                need *= 1.5
            end
            if combat.attackerTimer > 0 and soldier.id == combat.attackerId then
                if (combat.rearSearchUntil or 0.0) > Clock.now then
                    need *= (audioGear == "headset" and 0.52 or (audioGear == "stereo" and 0.78 or 1.08))
                else
                    need *= 0.35
                end
            end
            -- Plant / defuse modes: a defender near its armed objective expects guards there; one within 15 m of it is noticed twice as fast.
            if plantMode then
                local armed = Mcoms.NearestArmedOwn(me.team, me.feet, 40)
                if armed and (soldier.position.x - armed.position.x) ^ 2 + (soldier.position.z - armed.position.z) ^ 2 < 15 * 15 then
                    need *= 0.5
                    Stats.Add("defenseExpectedNotices")
                end
            end
            if best.carrier then
                need *= 0.5
            end
            need *= 1 + combat.suppression * 0.5
            engage = combat.noticeProgress >= need
            if engage then
                Stats.Add("noticed")
                Stats.Add("noticed_team" .. tostring(me.team))
                Log.Limited("noticed", string.format("%s noticed %s at %.1f m after %.2f s (needed %.2f s%s%s)", bot.name,
                    tostring(soldier.player.name), best.distance, combat.noticeProgress, need, best.peripheral and ", peripheral" or "",
                    Perception.IsProne(soldier.pose) and ", prone" or ""))
            end
        end
    else
        combat.noticeId = nil
        combat.noticeProgress = 0
    end

    if engage then
        target = best.soldier
        combat.targetId = target.id
        combat.targetVisible = true
        combat.aimHead = best.head == true
        combat.noticeId = nil
        combat.noticeBy = nil
        Perception.NoteSpotted(me.team, target)
        if best.carrier then
            Stats.Add("carrierTargetScans") -- (a scan that picked the bomb carrier)
        end
        local p = target.position
        if target.fwdX * (feet.x - p.x) + target.fwdZ * (feet.z - p.z) > 0.9 * math.max(math.sqrt((feet.x - p.x) ^ 2 + (feet.z - p.z) ^ 2), 1e-3) then
            Stats.Add("threatTargets") -- the target chosen faces this bot
        end
    else
        -- Lost an engaged enemy: remember where it was and watch that spot for a few seconds.
        if combat.targetVisible and target then
            combat.lostTargetId = target.id
            combat.lostTargetAt = Clock.now
            combat.lastSeen = target.position
            combat.lastSeenTimer = 2.5 + math.random() * 1.5
            Stats.Add("targetsLost")
        end
        target = bestAny
        combat.targetId = target and target.id or nil
        combat.targetVisible = false
        combat.aimHead = false
        -- Gunfire heard, nothing in sight: watch that way, unless watching a fresher spot. Not while holding an interact
        -- button (the watch would break the arm / defuse / tower / gun hold).
        local rushState = bot.objective and bot.objective.rush
        local holding = rushState ~= nil and (rushState.hold or 0) > 0 and Clock.now - (rushState.holdAt or -1e9) <= 0.5
        if heard and combat.lastSeenTimer <= 0.5 and holding then
            Stats.Add("heardDuringHold")
        end
        -- (Nor for a bot sent to revive: with constant gunfire it would never get there.)
        if heard and combat.lastSeenTimer <= 0.5 and not holding and not bot.revive then
            local hp = heard.position
            combat.lastSeen = vector.create(hp.x + Aiming.Normal(2.0), hp.y, hp.z + Aiming.Normal(2.0))
            combat.lastSeenTimer = 2.0 + math.random()
            Stats.Add("heardShots")
            Log.Limited("heard", string.format("%s heard gunfire %.1f m away (out of sight) - turning toward it", bot.name, heardDistance))
        elseif rearCue and not combat.rearReactPending and combat.lastSeenTimer <= 0.5
            and not holding and not bot.revive then
            local pass = true
            local delay, errScale, hold, searchDur, stat = 0.45, 1.0, 1.6, 1.3, "heardShots"
            if rearCue.kind == "step" then
                stat = "heardFootsteps"
                if audioGear == "headset" then
                    delay = 0.26 + math.random() * 0.24
                    errScale, hold, searchDur = 0.85, 1.6, 1.25
                elseif audioGear == "stereo" then
                    pass = math.random() < 0.70
                    delay = 0.48 + math.random() * 0.34
                    errScale, hold, searchDur = 1.0, 1.5, 1.6
                else
                    delay = 0.55 + math.random() * 0.35
                    errScale, hold, searchDur = 1.1, 1.4, 2.0
                end
            else
                if audioGear == "headset" then
                    delay = 0.28 + math.random() * 0.30
                    errScale, hold, searchDur = 1.05, 1.7, 1.3
                elseif audioGear == "stereo" then
                    pass = math.random() < 0.55
                    delay = 0.62 + math.random() * 0.42
                    errScale, hold, searchDur = 1.15, 1.6, 1.75
                else
                    pass = math.random() < 0.24
                    delay = 1.05 + math.random() * 0.72
                    errScale, hold, searchDur = 1.35, 1.5, 2.3
                end
            end
            if pass then
                local errRad = (combat.rearAngleErr or 0.54) * errScale
                combat.rearReactPending = {
                    spot = makeBearingSpot(feet, rearCue.soldier.position, errRad),
                    readyAt = Clock.now + (combat.pingSec or 0.055) + delay,
                    hold = hold,
                    searchDur = searchDur,
                    stat = stat,
                }
            end
        end
    end
    -- Keep DrawShotError's settle/burst-scaled aim error while actively engaged on the current target.
    if not (combat.targetVisible and combat.engagedId ~= nil and combat.engagedId == combat.targetId) then
        combat.aimErrorTargetYaw = Aiming.Normal(Aiming.AIM_ERROR_SIGMA)
        combat.aimErrorTargetPitch = Aiming.Normal(Aiming.AIM_ERROR_SIGMA)
    end
    return target
end

return Targeting
