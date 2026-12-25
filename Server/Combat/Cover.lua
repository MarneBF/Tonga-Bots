-- Cover in a fight: hurt, pinned down or starting a fight at 12-70 m, a bot moves to a nearby spot with something in
-- front of it and peeks over it (waist-high) or side-steps round it (a corner), ducking to reload or when pressed.
-- Done when pushed 2 m off it or after 15 s.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Aiming = require('Aiming')
local Perception = require('Perception')
local Steering = require('../Movement/Steering')
local Water = require('../Movement/Water')
local Rush = require('../Objectives/Rush')

local Cover = {}

-- (Steering.lua's obstacle flags: static geometry and props, not soldiers, water or ragdolls)
local FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)

-- A hit in the last 2% of a probe counts as none.
local PROBE_REACH = 0.98

local function hits(from, to)
    return RaycastManager:RaycastHits(FLAGS, from, to, PROBE_REACH) ~= false
end

local function checkReachable(from, to)
    if not NavMesh or NavMesh.IsReachable == nil then
        return true, false
    end
    local ok, onMesh = NavMesh:IsReachable(from, to)
    if onMesh ~= true then
        return true, false
    end
    return ok == true, true
end

-- Enemy-relative candidate rings spanning 2.0-7.8 m (RING_NEAR when the waist scan hit walls, RING_OPEN on open
-- ground). Candidates are sorted nearest-first and capped at MAX_RAY_EVALS (14) on-mesh cover checks when the waist
-- scan hit walls, #RING_OPEN (9) on open ground: 12 waist rays plus up to 28 two-ray cover checks (40 base ray segments;
-- up to ~104 in the worst case when non-straight clearance and corner-peek probes run).
local RING_NEAR = {
    { r = 2.0, a = 0.00 }, { r = 2.0, a = 1.25 }, { r = 2.0, a = -1.25 }, { r = 2.0, a = 2.60 },
    { r = 3.6, a = 0.45 }, { r = 3.6, a = -0.45 }, { r = 3.6, a = 1.85 }, { r = 3.6, a = -1.85 },
    { r = 5.6, a = 1.25 }, { r = 5.6, a = -1.25 }, { r = 5.6, a = 2.45 }, { r = 5.6, a = -2.45 },
    { r = 7.6, a = 1.55 }, { r = 7.6, a = -1.55 }, { r = 7.6, a = 2.75 }, { r = 7.6, a = -2.75 },
}
local RING_OPEN = {
    { r = 2.2, a = 0.00 }, { r = 2.2, a = 1.45 }, { r = 2.2, a = -1.45 },
    { r = 4.2, a = 1.35 }, { r = 4.2, a = -1.35 }, { r = 4.2, a = 2.85 },
    { r = 6.2, a = 1.75 }, { r = 7.8, a = 2.35 }, { r = 7.8, a = -2.35 },
}
local MAX_RAY_EVALS = 14 -- max on-mesh cover raycast checks (off-mesh snaps do not count toward this cap)
local MAX_SNAPS = 22 -- max NavMesh snaps per search with walls (#RING_OPEN + 4 on open ground)
local MAX_FALLBACK_RAY_EVALS = 4 -- max non-straight reachable-fallback clearance ray pairs per search
local SIDE_SIGNS = { 1.0, -1.0 } -- left/right corner-peek step directions
local DEDUP_DIST_SQ = 1.10 * 1.10
local FALLBACK_REACH_MIN_DIST = 1.55 -- m min post-Snap distance for non-straight cover (above Rush.PushTo 1.5 m prune)
local FALLBACK_REACH_MAX_DIST = 5.0 -- m max post-Snap distance for a reachable non-straight cover fallback
local CLEARANCE_HEAD_Y = 1.5 -- m upper clearance ray height for non-straight cover fallback
local CLEARANCE_WAIST_Y = 0.75 -- m lower clearance ray height for non-straight cover fallback
local COVER_FAIL_BACKOFF = 12.0 -- s to avoid re-picking a timed-out cover spot
local COVER_FAIL_RADIUS_SQ = 1.5 * 1.5 -- m^2 radius around a timed-out cover spot to skip
local COVER_FAIL_MAX_DY = 1.5 -- m vertical tolerance around a timed-out cover spot to skip
local COVER_TIMEOUT_COOLDOWN = 4.0 -- s minimum cooldown after a cover move times out

-- Candidates: 0.7 m behind what waist-high rays in 12 enemy-aligned directions hit within 8 m, interleaved nearest-first
-- with a balanced 4-radius enemy-relative ring, spatially deduplicated and capped at MAX_RAY_EVALS on-mesh checks.
-- Returns spot, sideX, sideZ (unit side-step round a corner; 0, 0 for waist-high cover), or nil.
local function find(feet, enemyChest, failedSpot)
    local x, y, z = feet.x, feet.y, feet.z
    local ex, ez = enemyChest.x - x, enemyChest.z - z
    local el = math.max(math.sqrt(ex * ex + ez * ez), 1e-3)
    local enemyAngle = math.atan2(ez, ex)

    local candidates = {}
    local waist = vector.create(x, y + 0.8, z)
    -- 12 enemy-aligned waist-high rays (every 30 deg, 8 m reach: half the raycasts of 24-ray blind 360 scan).
    local wallHits = 0
    for k = 0, 11 do
        local angle = enemyAngle + k * 0.5236
        local hit = RaycastManager:Raycast(waist, waist + vector.create(math.cos(angle) * 8, 0, math.sin(angle) * 8), FLAGS, PROBE_REACH)
        if hit and hit.normal.y < 0.65 then -- (vertical walls / props / rocks, not gentle walkable slopes)
            wallHits += 1
            local ux, uz = enemyChest.x - hit.position.x, enemyChest.z - hit.position.z
            local ul = math.max(math.sqrt(ux * ux + uz * uz), 1e-3)
            local px, pz = hit.position.x - ux / ul * 0.7, hit.position.z - uz / ul * 0.7
            candidates[#candidates + 1] = { x = px, z = pz, d = (px - x) ^ 2 + (pz - z) ^ 2 }
        end
    end

    -- Add balanced enemy-oriented rings spanning all 4 radii (2.0..7.8 m).
    local ring = wallHits > 0 and RING_NEAR or RING_OPEN
    for ri = 1, #ring do
        local o = ring[ri]
        local ang = enemyAngle + o.a
        local r2 = (o.r + 0.01) * (o.r + 0.01)
        candidates[#candidates + 1] = { x = x + math.cos(ang) * o.r, z = z + math.sin(ang) * o.r, d = r2 }
    end
    table.sort(candidates, function(a, b) return a.d < b.d end)

    local rayLimit = wallHits > 0 and MAX_RAY_EVALS or #RING_OPEN
    local snapLimit = wallHits > 0 and MAX_SNAPS or (#RING_OPEN + 4)
    local tested = {}
    local rayCount, snapCount, fallbackRayCount = 0, 0, 0
    local fallbackSpot, fallbackSideX, fallbackSideZ = nil, 0.0, 0.0

    for i = 1, #candidates do
        if rayCount >= rayLimit or snapCount >= snapLimit then
            break
        end
        local c = candidates[i]
        local cdx, cdz = c.x - x, c.z - z
        local cl = math.sqrt(cdx * cdx + cdz * cdz)
        -- Not far toward the enemy (a sandbag 3 m in front is fine), nor where the bot already stands.
        if cl >= 0.5 and cl <= 8.5 and not ((cdx / cl) * (ex / el) + (cdz / cl) * (ez / el) > 0.5 and cl > 4.0) then
            local dup = false
            for ti = 1, #tested do
                local tx, tz = tested[ti][1] - c.x, tested[ti][2] - c.z
                if tx * tx + tz * tz < DEDUP_DIST_SQ then
                    dup = true
                    break
                end
            end
            if not dup then
                snapCount += 1
                tested[#tested + 1] = { c.x, c.z }
                local spot = NavMesh:Snap(vector.create(c.x, y, c.z))
                local failedSkip = spot ~= nil and failedSpot ~= nil
                    and (spot.x - failedSpot.x) ^ 2 + (spot.z - failedSpot.z) ^ 2 < COVER_FAIL_RADIUS_SQ
                    and math.abs(spot.y - failedSpot.y) < COVER_FAIL_MAX_DY
                if not spot or math.abs(spot.y - y) > 1.2 or (spot.x - c.x) ^ 2 + (spot.z - c.z) ^ 2 > 1.0
                    or Water.IsDeep(spot) then
                    Stats.Add("coverRejectOffMesh")
                elseif not failedSkip then
                    rayCount += 1
                    local spotDist = math.sqrt((spot.x - x) ^ 2 + (spot.z - z) ^ 2)
                    local sx, sy, sz = enemyChest.x - spot.x, enemyChest.y - (spot.y + 1.0), enemyChest.z - spot.z
                    local sl = math.max(math.sqrt(sx * sx + sz * sz), 1e-3)
                    local s3 = math.max(math.sqrt(sx * sx + sy * sy + sz * sz), 1e-3)
                    local coverReach = math.min(2.5, s3)
                    local crouchEye = spot + vector.create(0, 1.0, 0)
                    local standEye = spot + vector.create(0, 1.6, 0)
                    -- Aim foreground crouch check horizontally when enemy is level or uphill (avoids shooting over a
                    -- waist-high wall), and downward along the 3D vector when enemy is downhill.
                    local inFront, overIt = RaycastManager:RaycastHits(FLAGS, crouchEye,
                        crouchEye + vector.create(sx / sl * coverReach, math.min(0.0, sy / s3 * coverReach), sz / sl * coverReach),
                        standEye, enemyChest, PROBE_REACH)
                    if inFront == false then
                        Stats.Add("coverRejectNoCover") -- nothing close in front: not cover
                    else
                        local reachOk, reachKnown = checkReachable(feet, spot)
                        if reachKnown and not reachOk then
                            Stats.Add("coverRejectUnreachable")
                        else
                            local straight = NavMesh:CanGoStraight(feet, spot)
                            local reachableFallback = not straight and not fallbackSpot
                                and fallbackRayCount < MAX_FALLBACK_RAY_EVALS
                                and spotDist >= FALLBACK_REACH_MIN_DIST and spotDist <= FALLBACK_REACH_MAX_DIST
                                and reachKnown and reachOk
                            if reachableFallback then
                                fallbackRayCount += 1
                                local headHit, waistHit = RaycastManager:RaycastHits(FLAGS,
                                    feet + vector.create(0, CLEARANCE_HEAD_Y, 0), spot + vector.create(0, CLEARANCE_HEAD_Y, 0),
                                    feet + vector.create(0, CLEARANCE_WAIST_Y, 0), spot + vector.create(0, CLEARANCE_WAIST_Y, 0), PROBE_REACH)
                                reachableFallback = headHit == false and waistHit == false
                            end
                            if not straight and not reachableFallback then
                                -- Check reachability before spending corner-peek raycasts on fenced or blocked spots.
                                Stats.Add("coverRejectNotStraight")
                            else
                                local sideX, sideZ = 0.0, 0.0
                                local usable = overIt == false
                                if not usable then
                                    -- A wall: a corner if a side-step of 1.2 m (across the line to the enemy) sees round it.
                                    for si = 1, #SIDE_SIGNS do
                                        local sign = SIDE_SIGNS[si]
                                        local px, pz = -sz / sl * sign, sx / sl * sign
                                        local stepEye = standEye + vector.create(px * 1.2, 0, pz * 1.2)
                                        if not hits(standEye, stepEye) and not hits(stepEye, enemyChest)
                                            and NavMesh:CanGoStraight(spot, vector.create(stepEye.x, spot.y, stepEye.z)) then
                                            sideX, sideZ, usable = px, pz, true
                                            break
                                        end
                                    end
                                end
                                if not usable then
                                    Stats.Add("coverRejectNoPeek") -- can't see over it or round it
                                elseif straight then
                                    return spot, sideX, sideZ
                                else
                                    fallbackSpot, fallbackSideX, fallbackSideZ = spot, sideX, sideZ
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    if fallbackSpot then
        Stats.Add("coverFoundReachable")
        return fallbackSpot, fallbackSideX, fallbackSideZ
    end
    return nil
end

-- Walks straight toward point (a cover spot, a side-step) on the body's own rows so the aim stays put. False once there.
local function stepToward(bot, transform, point)
    local feet = transform.trans
    local dx, dz = point.x - feet.x, point.z - feet.z
    local d = math.sqrt(dx * dx + dz * dz)
    local f, r = transform.forward, transform.right
    local rowF, rowR = math.sqrt(f.x * f.x + f.z * f.z), math.sqrt(r.x * r.x + r.z * r.z)
    if d < 0.35 or rowF < 1e-3 or rowR < 1e-3 then
        return false
    end
    if not Water.InWater(feet.x, feet.y, feet.z) and Water.IsWaterAt(point.x, feet.y, point.z) then
        return false -- not into the water
    end
    bot.move.forward = (dx * f.x + dz * f.z) / (d * rowF)
    bot.move.strafe = -(dx * r.x + dz * r.z) / (d * rowR) -- (strafe is against the right row)
    bot.move.sprint = false
    return true
end

function Cover.NewState()
    return { active = false, cooldown = 0.0, spot = nil, sideX = 0.0, sideZ = 0.0, timer = 0.0, stay = 0.0, duck = 0.0, peek = 0.0,
        forFight = false, failedSpot = nil, failedUntil = 0.0 }
end

-- Shared timeout handler for both visible (Cover.Update) and lost-sight (Combat.Update) cover moves.
function Cover.OnTimeout(bot)
    local c = bot.cover
    if not c then
        return
    end
    c.active = false
    c.failedSpot = c.spot
    c.failedUntil = Clock.now + COVER_FAIL_BACKOFF
    c.cooldown = math.max(c.cooldown, COVER_TIMEOUT_COOLDOWN)
    Rush.StopPushing(bot)
    Stats.Add("coverTimeouts")
end

-- Each fighting tick, after firing: overrides move and stance while it has cover. health 0..1; armed: an own Rush
-- objective is armed within 120 m (no new cover, the bot pushes to it). Returns true while in charge.
function Cover.Update(bot, combat, transform, target, aim, health, reloading, armed, deltaTime)
    local c = bot.cover
    c.cooldown -= deltaTime
    if c.failedSpot and Clock.now >= (c.failedUntil or 0.0) then
        c.failedSpot = nil
        c.failedUntil = 0.0
    end
    local feet = transform.trans
    local range = aim.distance
    local pressed = health < 0.6 or combat.suppression > 0.5
    -- Hurt, pinned down, or a new fight (combat.engageCover, set by Firing): get behind cover before trading shots.
    if not c.active and not armed and not bot.move.prone and c.cooldown <= 0 and range > 12 and range < 70
        and (pressed or combat.engageCover) then
        c.cooldown = 4.0
        c.forFight = not pressed
        combat.engageCover = false
        Stats.Add("coverSearches")
        if c.forFight then
            Stats.Add("coverEngageSearches")
        end
        local chest = target.position + vector.create(0, Perception.ChestHeight(target.pose), 0)
        local spot, sideX, sideZ = find(feet, chest, c.failedSpot)
        if spot then
            Stats.Add("coverFound")
            if sideX ~= 0 or sideZ ~= 0 then
                Stats.Add("coverCorners")
            end
            c.active, c.spot, c.sideX, c.sideZ = true, spot, sideX, sideZ
            c.timer, c.stay, c.duck, c.peek = 6.0, 0.0, 0.0, 0.0
        else
            -- Back off slightly longer on open ground with no cover within 8 m to avoid burning rays every 4 s.
            c.cooldown = 6.5
        end
        Log.Limited("cover", string.format("%s %s at %.0f m from its enemy - %s", bot.name,
            health < 0.6 and string.format("hurt (%d%%)", math.floor(health * 100)) or c.forFight and "new fight" or "pinned down", range,
            spot and string.format("taking %s cover %.1f m away", (sideX ~= 0 or sideZ ~= 0) and "corner" or "waist-high",
                math.sqrt((spot.x - feet.x) ^ 2 + (spot.z - feet.z) ^ 2)) or "no cover within 8 m"))
    end
    if not c.active then
        return false
    end
    local toSpot = math.sqrt((c.spot.x - feet.x) ^ 2 + (c.spot.z - feet.z) ^ 2)
    if c.stay <= 0 and toSpot > 0.8 then
        -- Getting there, still aimed at the enemy and firing (the move is short) - on the push's own path.
        c.timer -= deltaTime
        if c.timer <= 0 then
            Cover.OnTimeout(bot)
        else
            Rush.PushTo(bot, transform, c.spot, deltaTime)
        end
        bot.wantCrouch = false
        combat.proneHold = 0
        bot.move.prone = false
        return true
    end
    if toSpot > 2.0 or c.stay > 15 then
        c.active, c.cooldown = false, 6.0 -- pushed off it, or held long enough
        return false
    end
    if c.stay <= 0 then
        Stats.Add("coverReached")
        Rush.StopPushing(bot)
    end
    c.stay += deltaTime
    Stats.Add("coverTicks")
    bot.move.forward, bot.move.strafe, bot.move.prone = 0, 0, false
    combat.proneHold = 0
    Steering.Hold(bot) -- (holding on purpose: not stuck)
    -- Up and fighting (peek) 2-4 s, then down behind it 1.5-3 s - always to reload, and while hurt or pinned down.
    c.peek -= deltaTime
    if c.duck > 0 then
        c.duck -= deltaTime
        bot.action.fire = false
        combat.burstShotsLeft = 0
        if c.duck <= 0 then
            c.peek = 2 + math.random() * 2
            Stats.Add("coverPeeks")
        end
    elseif reloading or (c.peek <= 0 and (health < 0.8 or combat.suppression > 0.3)) then
        c.duck = 1.5 + math.random() * 1.5
        Stats.Add("coverDucks")
    elseif c.peek <= 0 and c.forFight then
        c.peek = 2 + math.random() * 2 -- taken for the fight: another peek while the enemy is in view
    elseif c.peek <= 0 then
        c.active, c.cooldown = false, 6.0
        return false
    end
    local corner = c.sideX ~= 0 or c.sideZ ~= 0
    -- Waist-high: duck = crouch. Corner: duck = step back behind the wall (HoldHidden does the step out).
    bot.wantCrouch = c.duck > 0 and not corner
    if corner and c.duck > 0 then
        stepToward(bot, transform, c.spot)
    end
    return true
end

-- In cover with the enemy out of sight: stay ducked, watch where it was, peek once the duck is over. False when cover
-- is given up (2 m off, 15 s on it, or up 3 s with nothing in view). Keeps a duck from walking the bot out into the open.
function Cover.HoldHidden(bot, combat, transform, me, deltaTime)
    local c = bot.cover
    local feet = transform.trans
    if math.sqrt((c.spot.x - feet.x) ^ 2 + (c.spot.z - feet.z) ^ 2) > 2.0 then
        return false
    end
    c.stay += deltaTime
    local corner = c.sideX ~= 0 or c.sideZ ~= 0
    if c.duck > 0 then
        c.duck -= deltaTime
        if c.duck <= 0 then
            c.peek = 2 + math.random() * 2
            Stats.Add("coverPeeks")
        end
    else
        c.peek -= deltaTime
        if c.peek <= -3 then
            return false -- up a while and still nothing in view: the fight moved on
        end
    end
    -- Waist-high: crouch while ducked (never on the peek tick); corner cover steps behind the wall instead of crouching.
    bot.wantCrouch = c.duck > 0 and not corner
    if c.stay > 15 then
        return false
    end
    if combat.lastSeen then
        Aiming.Watch(bot, me, combat.lastSeen, deltaTime)
    end
    bot.move.forward, bot.move.strafe, bot.move.prone = 0, 0, false
    if corner then
        -- A corner: peek by side-stepping out of it, duck by stepping back in.
        if c.duck > 0 then
            stepToward(bot, transform, c.spot)
        else
            stepToward(bot, transform, c.spot + vector.create(c.sideX * 1.2, 0, c.sideZ * 1.2))
        end
    end
    bot.steer.progressMark = nil -- holding cover is not "stuck"
    Stats.Add("coverHiddenTicks")
    return true
end

return Cover
