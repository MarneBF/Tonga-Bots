-- Building a fortification with the game's build tool: take it out, aim at the piece and hold fire, like a player.
-- The piece's origin is its base and the ray must meet its build box, so while health doesn't climb the aim steps
-- through AIM_HEIGHTS.

local Clock = require('../Clock')
local Stats = require('../Stats')
local Aiming = require('../Combat/Aiming')
local Perception = require('../Combat/Perception')

local Build = {}

local TOOL_SLOT = 3           -- the build tool's kit slot (U_BuildTool_Shared)
local DRAW_TAP_EVERY = 0.6    -- the tool key, a 0.15 s tap this often until it is in hand
local AIM_HEIGHTS = { 0.4, 1.0, 0.0, 1.6, -0.4, 2.4, 3.2 } -- metres over the piece's origin, tried in turn
local AIM_STEP = 1.5          -- no health gained in this long: the next height
local VEHICLE_AIM_HEIGHTS = { 1.1, 1.6, 0.7, 2.0 } -- metres over a vehicle's origin, tried in turn while repairing
local VEHICLE_REPAIR_STOP_FRAC = 0.98 -- vehicle health fraction considered repaired
local VEHICLE_DRAW_TIMEOUT = 4.0 -- s to wait for the repair tool to reach TOOL_SLOT
local VEHICLE_STALL_TIMEOUT = 6.0 -- s with tool in hand and no health climb before reporting a stall
local VEHICLE_SESSION_GAP = 0.5 -- s without stepping before treating bot.build as a fresh repair session

local aimMe = { feet = nil, eyeHeight = 0, fwdX = 0, fwdZ = 0 }

-- The bot's tool is out for a build (Combat's weapon keeper leaves it in hand).
function Build.Busy(bot)
    return bot.build ~= nil and Clock.now - bot.build.lastStep < 0.3
end

-- Drops the bot's build (another job, or done).
function Build.Stop(bot)
    bot.build = nil
end

-- One tick of building `piece` (a ReconstructionEntity) from where the bot stands. Returns "drawing" (the tool coming
-- out), "building", "done" (finished, or nothing left to build) or "gone" (the piece went away / can't be built).
function Build.Step(bot, soldier, transform, piece, deltaTime)
    if not piece.isValid then
        bot.build = nil
        return "gone"
    end
    if piece.isConstructed then
        bot.build = nil
        return "done"
    end
    if not piece.isEnabled then
        bot.build = nil
        return "gone"
    end
    local b = bot.build
    if not b or b.kind == "vehicle" or b.id ~= piece.uniqueId then
        local health = piece.currentHealth or 0
        b = { id = piece.uniqueId, started = Clock.now, inHandAt = nil, aim = 1, aimAt = Clock.now, best = health,
            lastHealth = health, hits = 0, lastStep = Clock.now }
        bot.build = b
    end
    b.lastStep = Clock.now
    local weapons = soldier.weaponsComponent
    local slot = weapons and weapons.currentWeaponSlot
    local feet = transform.trans
    local base = piece.transform and piece.transform.trans
    if not base then
        bot.build = nil
        return "gone"
    end
    -- Face the piece at the current aim height (Aiming.Watch aims at standing chest height over the point given).
    local forward = transform.forward
    aimMe.feet = feet
    aimMe.eyeHeight = Perception.EyeHeight(0)
    aimMe.fwdX = forward.x
    aimMe.fwdZ = forward.z
    local height = AIM_HEIGHTS[b.aim]
    Aiming.Watch(bot, aimMe, base + vector.create(0, height - Perception.ChestHeight(0), 0), deltaTime)
    if slot ~= TOOL_SLOT then
        b.inHandAt = nil
        bot.action.toolbox = math.fmod(Clock.now - b.started, DRAW_TAP_EVERY) < 0.15
        return "drawing"
    end
    if not b.inHandAt then
        b.inHandAt = Clock.now
        b.aimAt = Clock.now
    end
    bot.action.fire = true
    local health = piece.currentHealth or 0
    if health < b.best - 0.01 then
        b.best = health
    end
    if health > b.lastHealth + 0.01 then
        b.hits += 1
        b.aimAt = Clock.now
        Stats.Add("buildHits")
    end
    b.lastHealth = health
    if health > b.best + 0.01 then
        b.best, b.aimAt = health, Clock.now
    elseif Clock.now - b.aimAt > AIM_STEP then
        -- Nothing gained at this height: the next one.
        b.aim = b.aim % #AIM_HEIGHTS + 1
        b.aimAt = Clock.now
        Stats.Add("buildAimSteps")
    end
    Stats.Add("buildTicks")
    return "building"
end

-- One tick of repairing a friendly vehicle from where a Support bot stands, using the same slot 3 build/repair tool.
-- Returns (state, hp, maxHp, healed, tickDelta) where state is "drawing", "repairing", "done", "stalled",
-- "drawFailed", or "gone". Terminal exits always clear fire and toolbox inputs before returning control.
function Build.StepVehicle(bot, soldier, transform, vehicleEntry, deltaTime)
    local entity = vehicleEntry and vehicleEntry.entity
    if not entity or not entity.isValid then
        bot.build = nil
        bot.action.fire = false
        bot.action.toolbox = false
        return "gone", 0, 0, 0, 0
    end
    local vehicleTransform = entity.transform
    local base = vehicleTransform and vehicleTransform.trans or vehicleEntry.position
    if not base then
        bot.build = nil
        bot.action.fire = false
        bot.action.toolbox = false
        return "gone", 0, 0, 0, 0
    end
    local hp = entity.health or 0
    local maxHp = entity.maxHealth or 0
    if hp <= 0 or maxHp <= 0 then
        bot.build = nil
        bot.action.fire = false
        bot.action.toolbox = false
        return "gone", hp, maxHp, 0, 0
    end
    local b = bot.build
    local continuing = b ~= nil and b.kind == "vehicle" and b.id == vehicleEntry.id
        and Clock.now >= b.lastStep and (Clock.now - b.lastStep) < VEHICLE_SESSION_GAP
    if hp >= maxHp * VEHICLE_REPAIR_STOP_FRAC then
        local healed = 0
        local tickDelta = 0
        if continuing then
            if b.inHandAt and hp > b.lastHealth + 0.01 then
                tickDelta = hp - b.lastHealth
                b.healed += tickDelta
                Stats.Add("supportVehRepairHpHealed", tickDelta)
            end
            healed = b.healed
        end
        bot.build = nil
        bot.action.fire = false
        bot.action.toolbox = false
        return "done", hp, maxHp, healed, tickDelta
    end
    if not continuing then
        b = {
            kind = "vehicle",
            id = vehicleEntry.id,
            drawStarted = Clock.now,
            inHandAt = nil,
            aim = 1,
            aimAt = Clock.now,
            best = hp,
            lastHealth = hp,
            hits = 0,
            healed = 0.0,
            lastGainAt = nil,
            lastStep = Clock.now,
        }
        bot.build = b
    end
    b.lastStep = Clock.now
    local weapons = soldier.weaponsComponent
    local slot = weapons and weapons.currentWeaponSlot
    local feet = transform.trans
    local forward = transform.forward
    aimMe.feet = feet
    aimMe.eyeHeight = Perception.EyeHeight(0)
    aimMe.fwdX = forward.x
    aimMe.fwdZ = forward.z
    local height = VEHICLE_AIM_HEIGHTS[b.aim]
    Aiming.Watch(bot, aimMe, base + vector.create(0, height - Perception.ChestHeight(0), 0), deltaTime)
    if slot ~= TOOL_SLOT then
        if b.inHandAt then
            b.inHandAt = nil
            b.drawStarted = Clock.now
        end
        if Clock.now - b.drawStarted > VEHICLE_DRAW_TIMEOUT then
            local healed = b.healed
            bot.build = nil
            bot.action.fire = false
            bot.action.toolbox = false
            return "drawFailed", hp, maxHp, healed, 0
        end
        bot.action.fire = false
        bot.action.toolbox = math.fmod(Clock.now - b.drawStarted, DRAW_TAP_EVERY) < 0.15
        return "drawing", hp, maxHp, b.healed, 0
    end
    if not b.inHandAt then
        b.inHandAt = Clock.now
        b.aimAt = Clock.now
        b.lastGainAt = Clock.now
        b.best = hp
        b.lastHealth = hp
    end
    local tickDelta = 0
    if hp < b.best - 0.01 then
        b.best = hp
    end
    if hp > b.lastHealth + 0.01 then
        tickDelta = hp - b.lastHealth
        b.hits += 1
        b.healed += tickDelta
        b.aimAt = Clock.now
        b.lastGainAt = Clock.now
        Stats.Add("supportVehRepairHpHealed", tickDelta)
    end
    b.lastHealth = hp
    if hp > b.best + 0.01 then
        b.best = hp
        b.aimAt = Clock.now
        b.lastGainAt = Clock.now
    elseif Clock.now - b.aimAt > AIM_STEP then
        b.aim = b.aim % #VEHICLE_AIM_HEIGHTS + 1
        b.aimAt = Clock.now
        Stats.Add("supportVehRepairAimSteps")
    end
    if Clock.now - (b.lastGainAt or b.inHandAt) > VEHICLE_STALL_TIMEOUT then
        local healed = b.healed
        bot.build = nil
        bot.action.fire = false
        bot.action.toolbox = false
        return "stalled", hp, maxHp, healed, tickDelta
    end
    bot.action.fire = true
    Stats.Add("supportVehRepairTicks")
    return "repairing", hp, maxHp, b.healed, tickDelta
end

local SIGHT_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)

local PIECE_SELF = 0.9 -- (Build.EyeLineClear) a solid hit this near the piece's base is the piece itself
local MIN_DISTANCE = 0.9 -- a builder this near a small piece's base stands in its build box: it backs off to its stand spot
-- ... and no further than this (further out the eye is near the tool's 3 m ray length).
local MAX_DISTANCE = 1.8
local MAX_HEIGHT = 2.0  -- ... and within this of its height (not a floor away)
local STAND_FAIL_COOLDOWN = 2.0 -- s initial backoff after all 12 stand-spot probes fail
local STAND_FAIL_MAX_COOLDOWN = 8.0 -- s max backoff on consecutive stand-spot failures in place
local STAND_FAIL_MOVE_DIST = 3.0 -- m horizontal bot move that triggers an immediate stand-spot retry
local STAND_BASE_MOVE_DIST = 0.5 -- m piece base move that invalidates a cached stand-spot failure
local STAND_BEARING_COUNT = 12 -- bearings swept around a piece when searching for a stand spot
local STAND_BEARING_STEP = 0.524 -- rad spacing between staggered stand-spot bearings
local MAX_STAND_PROBES_PER_TICK = 24 -- max snap/sight probe pairs shared by ResolveStandSpot and ProbeStandSpotBudgeted per tick

local scanTickAt = nil
local scanTickProbes = 0

function Build.Reset()
    scanTickAt = nil
    scanTickProbes = 0
    aimMe.feet = nil
end

-- Whether a builder at `feet` is where it builds a small piece from (flat distance `fromBase`): MIN_DISTANCE to
-- MAX_DISTANCE out, on the piece's own level.
function Build.InReach(feet, base, fromBase)
    return fromBase >= MIN_DISTANCE and fromBase <= MAX_DISTANCE and math.abs(feet.y - base.y) <= MAX_HEIGHT
end

-- Ammo / health stations and vehicle repair stations (their ReconstructionCategorization), lower first.
Build.SUPPLY_PRIORITY = { StatsUnlockInfantrySupply = 1, StatsUnlockVehicleSupply = 2 }

-- What a fortification is: its ReconstructionCategorization unlock id (StatsUnlockInfantrySupply, ...), or "".
function Build.Category(data)
    local unlock = data.ReconstructionCategorization
    if unlock and unlock:Is("UnlockAsset") then
        return tostring(UnlockAsset(unlock).DebugUnlockId or "")
    end
    return ""
end

-- True for barbed/razor wire fortifications so bots never build wire that traps their own team,
-- and so Fortify can proactively mark constructed wire as a NavMesh obstacle before bots walk into it.
function Build.IsWire(category, data)
    local lower = string.lower(tostring(category or ""))
    if lower:find("wire", 1, true) or lower:find("barbed", 1, true) or lower:find("razor", 1, true) then
        return true
    end
    local unlock = data and data.ReconstructionCategorization
    if unlock and unlock:Is("UnlockAsset") then
        local name = string.lower(tostring(UnlockAsset(unlock).name or ""))
        if name:find("wire", 1, true) or name:find("barbed", 1, true) or name:find("razor", 1, true) then
            return true
        end
    end
    return false
end

-- Whether the build tool would work on `piece` for `team` (the game's own checks): not locked, build team 0 or ours.
function Build.ToolCanBuild(piece, team)
    local buildTeam = piece.buildTeam or 0
    return not piece.isBuildLocked and (buildTeam == 0 or buildTeam == team)
end

local function isConfirmedUnreachable(from, to)
    if not NavMesh or NavMesh.IsReachable == nil then
        return false
    end
    local ok, onMesh = NavMesh:IsReachable(from, to)
    return onMesh == true and not ok
end

local function clearResolveProbe(job)
    job.standProbeIndex = nil
    job.standProbeAnchor = nil
    job.standProbePiece = nil
    job.standProbeDist = nil
    job.standProbeSoldier = nil
    job.standProbeBaseX = nil
    job.standProbeBaseY = nil
    job.standProbeBaseZ = nil
    job.standProbeFeetX = nil
    job.standProbeFeetZ = nil
end

-- Probes up to STAND_BEARING_COUNT navmesh spots `distance` m from `base` (starting from the bot's side + `turn`, or
-- from `anchorAngle` when supplied) with a clear eye line. Optional `startIndex` (0-based) resumes a split sweep at
-- the exact next staggered bearing so partial chunks never repeat or skip bearings. When `maxProbes` is set, stops
-- after that many bearings and reports whether all bearings through STAND_BEARING_COUNT were checked.
-- When `requireReachable` is true, skips bearings confirmed unreachable from `feet` within the remaining probe budget.
-- Returns (spot, probesUsed, exhausted).
local function probeStandSpot(base, feet, distance, turn, maxProbes, requireReachable, startIndex, anchorAngle)
    local first = startIndex or 0
    if first < 0 then
        first = 0
    end
    if first >= STAND_BEARING_COUNT then
        return nil, 0, true
    end
    local start = anchorAngle ~= nil and anchorAngle or (math.atan2(feet.z - base.z, feet.x - base.x) + (turn or 0))
    local count = STAND_BEARING_COUNT - first
    if maxProbes and maxProbes < count then
        count = maxProbes
    end
    local probes = 0
    for k = first, first + count - 1 do
        probes += 1
        local bearing = start + (k % 2 == 0 and 1 or -1) * math.floor((k + 1) / 2) * STAND_BEARING_STEP
        local p = vector.create(base.x + math.cos(bearing) * distance, base.y, base.z + math.sin(bearing) * distance)
        local snapped = NavMesh:Snap(p)
        if snapped and math.abs(snapped.y - base.y) < 2.0 and math.sqrt((snapped.x - p.x) ^ 2 + (snapped.z - p.z) ^ 2) < 0.8
            and RaycastManager:Raycast(snapped + vector.create(0, 1.6, 0), base + vector.create(0, 0.8, 0), SIGHT_FLAGS, 0.9) == nil
            and (not requireReachable or not isConfirmedUnreachable(feet, snapped)) then
            return snapped, probes, true
        end
    end
    return nil, probes, first + count >= STAND_BEARING_COUNT
end

-- A navmesh spot `distance` m from the piece's base, on the bot's side first (`turn` rad round from it), with a clear
-- line from the eye to it. Optional `startIndex` (0-based) and `anchorAngle` resume a sweep at an exact bearing.
function Build.StandSpot(base, feet, distance, turn, requireReachable, startIndex, anchorAngle)
    local spot = probeStandSpot(base, feet, distance, turn, nil, requireReachable, startIndex, anchorAngle)
    return spot
end

-- Shares Build's per-tick probe budget (MAX_STAND_PROBES_PER_TICK) so Fortify assignment screening cannot exceed it.
-- Optional `maxProbes` caps probes for a single team/slice so one team cannot exhaust the tick budget for the other.
-- Optional `startIndex` (0-based) and `anchorAngle` resume a split sweep without repeating or skipping bearings.
-- Returns (spot, probesUsed, exhausted).
function Build.ProbeStandSpotBudgeted(base, feet, distance, turn, requireReachable, maxProbes, startIndex, anchorAngle)
    if scanTickAt ~= Clock.now then
        scanTickAt = Clock.now
        scanTickProbes = 0
    end
    local remaining = MAX_STAND_PROBES_PER_TICK - scanTickProbes
    if maxProbes and maxProbes < remaining then
        remaining = maxProbes
    end
    if remaining <= 0 then
        return nil, 0, false
    end
    local spot, probes, exhausted = probeStandSpot(
        base, feet, distance, turn, remaining, requireReachable, startIndex, anchorAngle)
    scanTickProbes += probes
    return spot, probes, exhausted
end

-- Resolves and caches `job.stand` with per-job failure backoff and a shared per-tick probe budget so permanently
-- blocked pieces do not scan all 12 bearings every tick. Immediately retries on piece/distance/soldier change, base
-- shift, >= STAND_FAIL_MOVE_DIST bot movement, or backoff expiry. Returns (spot, status) where status is
-- "ok", "cached", "deferred", or "blocked".
function Build.ResolveStandSpot(job, pieceKey, base, feet, distance, soldier, requireReachable)
    if job.stand then
        clearResolveProbe(job)
        return job.stand, "ok"
    end
    local fail = job.standFail
    if fail then
        local sameContext = fail.pieceKey == pieceKey and fail.distance == distance and fail.soldier == soldier
            and (base.x - fail.baseX) ^ 2 + (base.z - fail.baseZ) ^ 2 < STAND_BASE_MOVE_DIST * STAND_BASE_MOVE_DIST
            and math.abs(base.y - fail.baseY) < STAND_BASE_MOVE_DIST
        if sameContext then
            local moved = (feet.x - fail.feetX) ^ 2 + (feet.z - fail.feetZ) ^ 2 >= STAND_FAIL_MOVE_DIST * STAND_FAIL_MOVE_DIST
            if not moved and Clock.now >= fail.at and Clock.now < fail.untilAt then
                Stats.Add("buildStandSpotCacheSkips")
                return nil, "cached"
            end
            if moved then
                job.standFail = nil
                fail = nil
            end
        else
            job.standFail = nil
            fail = nil
        end
    end
    local sameSweep = job.standProbeAnchor ~= nil
        and job.standProbePiece == pieceKey
        and job.standProbeDist == distance
        and job.standProbeSoldier == soldier
        and (base.x - job.standProbeBaseX) ^ 2 + (base.z - job.standProbeBaseZ) ^ 2 < STAND_BASE_MOVE_DIST * STAND_BASE_MOVE_DIST
        and math.abs(base.y - job.standProbeBaseY) < STAND_BASE_MOVE_DIST
        and (feet.x - job.standProbeFeetX) ^ 2 + (feet.z - job.standProbeFeetZ) ^ 2 < STAND_FAIL_MOVE_DIST * STAND_FAIL_MOVE_DIST
    if not sameSweep then
        clearResolveProbe(job)
    end
    if scanTickAt ~= Clock.now then
        scanTickAt = Clock.now
        scanTickProbes = 0
    end
    local remaining = MAX_STAND_PROBES_PER_TICK - scanTickProbes
    if remaining <= 0 then
        Stats.Add("buildStandSpotBudgetDefers")
        return nil, "deferred"
    end
    local startIndex = job.standProbeIndex or 0
    local anchor = job.standProbeAnchor or math.atan2(feet.z - base.z, feet.x - base.x)
    local spot, probes, exhausted = probeStandSpot(
        base, feet, distance, nil, remaining, requireReachable, startIndex, anchor)
    scanTickProbes += probes
    if spot then
        job.stand = spot
        job.standFail = nil
        clearResolveProbe(job)
        return spot, "ok"
    end
    if not exhausted then
        job.standProbeIndex = startIndex + probes
        job.standProbeAnchor = anchor
        job.standProbePiece = pieceKey
        job.standProbeDist = distance
        job.standProbeSoldier = soldier
        job.standProbeBaseX, job.standProbeBaseY, job.standProbeBaseZ = base.x, base.y, base.z
        if job.standProbeFeetX == nil then
            job.standProbeFeetX, job.standProbeFeetZ = feet.x, feet.z
        end
        Stats.Add("buildStandSpotBudgetDefers")
        return nil, "deferred"
    end
    clearResolveProbe(job)
    local delay = (fail and fail.delay) and math.min(STAND_FAIL_MAX_COOLDOWN, fail.delay * 2.0) or STAND_FAIL_COOLDOWN
    if not fail then
        fail = {}
        job.standFail = fail
    end
    fail.pieceKey = pieceKey
    fail.distance = distance
    fail.soldier = soldier
    fail.baseX, fail.baseY, fail.baseZ = base.x, base.y, base.z
    fail.feetX, fail.feetZ = feet.x, feet.z
    fail.at = Clock.now
    fail.delay = delay
    fail.untilAt = Clock.now + delay
    Stats.Add("buildStandSpotBlocked")
    return nil, "blocked"
end

-- Whether the eye at `feet` sees 0.6 m over the piece's base through see-through hits only (the build tool's own
-- line-of-sight rule: every hit must be MfSeeThrough).
function Build.EyeLineClear(feet, base)
    local eye = feet + vector.create(0, Perception.EyeHeight(0), 0)
    local to = base + vector.create(0, 0.6, 0)
    local d = to - eye
    local length = math.sqrt(d.x * d.x + d.y * d.y + d.z * d.z)
    if length < 0.3 then
        return true
    end
    -- (Stops 0.3 m short, inside the piece's own box; a solid hit within PIECE_SELF m of the base is the piece itself.)
    local cast = (length - 0.3) / length
    local hits = RaycastManager:CollisionRaycast(eye, eye + d * cast, 5, MaterialFlags.MfSeeThrough, SIGHT_FLAGS)
    for _, hit in ipairs(hits) do
        if bit32.band(hit.material or 0, MaterialFlags.MfSeeThrough) == 0 then
            local at = eye + d * (cast * (hit.fraction or 0))
            if math.sqrt((at.x - base.x) ^ 2 + (at.z - base.z) ^ 2) > PIECE_SELF then
                return false
            end
        end
    end
    return true
end

-- The aim height that last gained health on this piece, for the log.
function Build.Describe(bot)
    local b = bot.build
    if not b then
        return "no build"
    end
    local heights = b.kind == "vehicle" and VEHICLE_AIM_HEIGHTS or AIM_HEIGHTS
    return string.format("aim %.1f m over the base, %d hit(s), tool in hand %s", heights[b.aim] or 0, b.hits,
        b.inHandAt and string.format("%.1f s", Clock.now - b.inHandAt) or "no")
end

return Build
