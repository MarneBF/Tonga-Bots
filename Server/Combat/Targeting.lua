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
local ALWAYS_NOTICE_RANGE = 8.0 -- any direction this close (footsteps, peripheral)
local HEARING_RANGE = 50.0     -- gunfire heard toward the bot's goal; 30 m any way
local SIGHT_GRACE = 0.6        -- seen again this soon after losing sight: still engaged
local CARRIER_PRIORITY = 35.0  -- Airborne: the bomb carrier counts this many metres nearer, and is noticed twice as fast
local HEARD_WATCH_MIN = 1.2 -- s minimum watch duration for out-of-sight gunfire
local HEARD_WATCH_SPAN = 0.8 -- s random spread added to heard-gunfire watch duration
local HEARD_WATCH_COOLDOWN = 6.0 -- s cooldown before another heard-gunfire watch can freeze navigation

-- Damage taken since last tick: adds suppression, records the attacker, and if it isn't the visible target, makes its
-- position the last-seen spot so the bot turns to the fire.
function Targeting.TakeHits(bot, combat, alive, me)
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
            combat.attackerId = hit.attackerId
            combat.attackerTimer = 5.0
            if not (combat.targetVisible and combat.targetId == hit.attackerId) and attacker then
                combat.lastSeen = attacker.position
                combat.lastSeenTimer = math.max(combat.lastSeenTimer, 3.0)
                combat.lastSeenHeard = false
                combat.watchLastPos = nil
                combat.watchStallTimer = 0.0
                combat.watchWallBlocked = false
                combat.watchWallProbed = false
                combat.watchLastTick = nil
                Stats.Add("unseenHitReactions")
                local p = attacker.position
                Log.Limited("unseen hit", string.format("%s hit by an enemy it can't see %.1f m away (%.0f damage) - turning toward the fire",
                    bot.name, math.sqrt((p.x - me.feet.x) ^ 2 + (p.z - me.feet.z) ^ 2), hit.damage))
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
        -- Gunfire heard: within 30 m any way, 50 m toward the bot's goal. No 50 m in Rush: bots heading to the MCOM
        -- turned to gunfire constantly and stopped to watch.
        local towardObjective = false
        if objective and horizontalTo > 1e-3 and not plantMode then
            local ox, oz = objective.x - feet.x, objective.z - feet.z
            towardObjective = hx * ox + hz * oz > 0.5 * horizontalTo * math.max(math.sqrt(ox * ox + oz * oz), 1e-3)
        end
        if soldier.firing and horizontalTo < (towardObjective and HEARING_RANGE or 30) and horizontalTo < heardDistance then
            heard, heardDistance = soldier, horizontalTo
        end
        if not inCone and horizontalTo > ALWAYS_NOTICE_RANGE and not isAttacker and not isCurrent then
            continue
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
            -- The attacker behind foliage or a fence: shoot back if bullets get through, but never through smoke.
            local attacker = combat.attackerTimer > 0 and soldier.id == combat.attackerId
            if not attacker or Perception.IsSmokeBetween(me.eye, chest)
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
            local need = 0.1 + best.distance * 0.008
            if Perception.IsProne(soldier.pose) then
                need *= 2
            end
            if best.peripheral then
                need *= 1.5
            end
            if combat.attackerTimer > 0 and soldier.id == combat.attackerId then
                need *= 0.3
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
            combat.lastSeenHeard = false
            combat.watchLastPos = nil
            combat.watchStallTimer = 0.0
            combat.watchWallBlocked = false
            combat.watchWallProbed = false
            combat.watchLastTick = nil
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
        -- (Nor for a bot sent to revive: with constant gunfire it would never get there. Cooldown stops urban
        -- background gunfire behind walls from endlessly refreshing the hold and freezing objective movement.)
        if heard and combat.lastSeenTimer <= 0.5 and not holding and not bot.revive
            and Clock.now >= (combat.heardWatchCooldownAt or 0) then
            combat.lastSeen = heard.position
            combat.lastSeenTimer = HEARD_WATCH_MIN + math.random() * HEARD_WATCH_SPAN
            combat.lastSeenHeard = true
            combat.heardWatchCooldownAt = Clock.now + HEARD_WATCH_COOLDOWN
            combat.watchLastPos = nil
            combat.watchStallTimer = 0.0
            combat.watchWallBlocked = false
            combat.watchWallProbed = false
            combat.watchLastTick = nil
            Stats.Add("heardShots")
            Log.Limited("heard", string.format("%s heard gunfire %.1f m away (out of sight) - turning toward it", bot.name, heardDistance))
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
