-- Infantry against armour: rockets (8-60 m, aimed with the launcher's own missile data and led), AT grenades (6-25 m),
-- lunge mines (charge within 45 m), AT mines on recent enemy armour routes, and spawn beacons near objectives.
-- A loaded launcher with no soldier in sight hunts spotted enemy armour within 120 m or nearby unspotted enemy armour
-- within 75 m, capped to two squads per vehicle. The damage is the game's own.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Vehicles = require('../Vehicles')
local GameMode = require('../Objectives/GameMode')
local Mcoms = require('../Objectives/Mcoms')
local Points = require('../Objectives/Points')
local BotSpawner = require('../BotSpawner')
local Aiming = require('Aiming')
local Perception = require('Perception')
local Weapon = require('Weapon')
local Grenades = require('Grenades')
local ArmourHits = require('ArmourHits')
local Governor = require('../Governor')

local AntiTank = {}

local ROCKET_WINDOW = 8.7  -- at most (the shot ends 1 s after the trigger, or unfired at FIRE_UNTIL)
local FIRE_UNTIL = 7.5
local GADGET_SLOTS = { 2, 5 }
local EYE_HEIGHT = 1.6 -- (fixed standing eye for anti-tank aim and sight)
local HUNT_RANGE = 120.0 -- m max range to hunt spotted enemy armour with a loaded launcher
local UNSPOTTED_HUNT_RANGE = 75.0 -- m close awareness range to hunt nearby unspotted enemy armour (still squad-capped)
local HUNT_STOP = 35.0   -- ...until this near (or nearer, while the tank isn't in sight in rocket range)
local ROCKET_MIN = 8.0   -- the nearest a rocket is fired from
local HUNT_BACK = 15.0   -- a hunter nearer than this backs off to HUNT_BACK_TO
local HUNT_BACK_TO = 20.0
local ROCKET_RANGE = 60.0 -- m max rocket firing range
local ROCKET_COOLDOWN = 6.0 -- s per-bot cooldown after starting a rocket shot
local HUNT_COOLDOWN_READY = 3.0 -- s max remaining rocket cooldown allowed to keep hunting / holding a hunt squad slot
local HUNT_SPOT_CLEAR_DIST = 18.0 -- m from last spotted position at which an unseen stale spot is cleared
local HUNT_SPOT_CLEAR_AGE = 1.5 -- s minimum spot age before an arrival with no sight clears it
local HUNT_STALL_S = 10.0 -- s a hunter may pursue without closing HUNT_PROGRESS_M (or moving after a fleeing spot) before releasing the squad slot
local HUNT_PROGRESS_M = 4.0 -- m closer to spot.pos (or bot displacement while spot moves) required to renew hunt stall progress
local HUNT_STALL_COOLDOWN = 15.0 -- s before a stalled bot retries hunting the same vehicle
local SPOT_RANGE = 120.0 -- m max line-of-sight range to spot enemy armour for team hunt assignment
local SPOT_MEMORY_S = 12.0 -- s an enemy vehicle stays spotted after the last direct sighting
local SPOT_RECHECK_S = 2.0 -- s before another teammate re-checks sight on an already-spotted vehicle
local MAX_SQUADS_PER_VEHICLE = 2 -- max squads concurrently assigned to hunt one enemy vehicle
local SQUAD_ASSIGN_TTL = 6.0 -- s before an unrefreshed squad hunt assignment expires
local MAX_ROCKETS_PER_VEHICLE = 2 -- max bots concurrently aiming/firing rockets at one enemy vehicle
local ROCKET_CLAIM_TTL = 1.0 -- s safety TTL on an active rocket claim if a shooter dies before release
local ROCKET_ABORT_CHECK_S = 1.15 -- s after fire press to confirm ammo drop if target became invalid mid-shot

local targetTypeCache = {} -- controllableType -> bool (never keyed on "" or "?")
local spotted = { {}, {} } -- spotted[team][vehicleId] = { at, pos, entity }
local squadClaims = { {}, {} } -- squadClaims[team][vehicleId][squadKey][botId] = { at, soldier, player }
local rocketClaims = { {}, {} } -- rocketClaims[team][vehicleId][botId] = { at, soldier }
local lastSpotPruneAt = { -1e9, -1e9 }

function AntiTank.Reset()
    targetTypeCache = {}
    spotted = { {}, {} }
    squadClaims = { {}, {} }
    rocketClaims = { {}, {} }
    lastSpotPruneAt = { -1e9, -1e9 }
end

function AntiTank.NewState()
    return {
        rocket = nil,      -- a rocket shot under way
        lunge = nil,       -- a lunge-mine charge under way
        mine = nil,        -- an AT mine placement under way
        mineGoal = nil, mineWalk = 0.0,
        cooldown = 0.0, lungeCooldown = 0.0,
        armourScan = math.random() * 0.25, -- > 0: no armour search (sight rays) this tick; spread over ticks
        mineCooldown = 10 + math.random(0, 19), -- (not the whole team at once after a spawn)
        beaconCooldown = 10 + math.random(0, 19), beaconCheck = nil, -- (a placed beacon looked for 7 s later)
        missile = nil,     -- the launcher's missile data (false: unreadable)
        hunt = nil, hunting = false, -- where it closes in on enemy armour with its launcher (rocket hunt)
    }
end

-- Which of the bot's gadget slots holds what (its loadout names).
local function slotOf(bot, test)
    for _, slot in ipairs(GADGET_SLOTS) do
        local name = bot.loadoutNames and bot.loadoutNames[slot]
        if name and test(name) then
            return slot
        end
    end
    return nil
end

local function isLauncher(name)
    return name:find("Panzerfaust", 1, true) or name:find("Piat", 1, true) or name:find("PIAT", 1, true) or name:find("Bazooka", 1, true)
        or name:find("Launcher_AntiTank", 1, true) or name:find("Type_10", 1, true) or name:find("Fliegerfaust", 1, true)
end

AntiTank.IsLauncher = isLauncher

local function isMine(name)
    return name:find("AntiTank_Mine", 1, true) ~= nil
end

local function isLunge(name)
    return name:find("LungeMine", 1, true) ~= nil
end

local function isBeacon(name)
    return name:find("SpawnBeacon", 1, true) ~= nil
end

-- The launcher's missile, from its own data.
local function readMissile(soldier, slot)
    local weapons = soldier.weaponsComponent
    local weapon = weapons and weapons.weapons and weapons.weapons[slot + 1]
    local container = weapon and weapon.data
    if not container or not container:Is("SoldierWeaponData") then
        return nil
    end
    local firing = SoldierWeaponData(container).WeaponFiring
    local shot = firing and firing.PrimaryFire and firing.PrimaryFire.Shot
    local projectile = shot and shot.ProjectileData
    if not projectile or not projectile:Is("MissileEntityData") then
        return nil
    end
    local missile = MissileEntityData(projectile)
    local launch = shot.InitialSpeed and shot.InitialSpeed.z or 0
    local m = { launch = launch, accel = missile.EngineStrength or 0, maxSpeed = missile.MaxSpeed or 0,
        engineTime = missile.EngineTimeToLive or 0, gravity = math.abs(missile.Gravity or 9.81) }
    if not (m.launch > 1 and m.launch < 1000 and m.maxSpeed > 1 and m.engineTime >= 0 and m.engineTime < 60 and m.gravity < 50) then
        return nil
    end
    return m
end

-- Flies the missile along `pitch` to `distance`: the height there and the flight time.
local function fly(m, pitch, distance)
    local x, y, t = 0.0, 0.0, 0.0
    local vx, vy = m.launch * math.cos(pitch), m.launch * math.sin(pitch)
    local dt = 0.01
    while x < distance and t < 6.0 do
        local speed = math.sqrt(vx * vx + vy * vy)
        if t < m.engineTime and speed < m.maxSpeed and speed > 1e-3 then
            vx += m.accel * (vx / speed) * dt
            vy += m.accel * (vy / speed) * dt
        end
        vy -= m.gravity * dt
        x += vx * dt
        y += vy * dt
        t += dt
    end
    return y, t
end

-- The launch pitch that puts the missile `height` above the muzzle at `distance` (secant steps), and the flight time.
local function missilePitch(m, distance, height)
    local pitch = math.clamp(math.atan2(height, distance), -0.6, 0.9)
    local t = 0.0
    for _ = 1, 6 do
        local y
        y, t = fly(m, pitch, distance)
        pitch = math.clamp(pitch + math.atan2(height - y, distance), -0.6, 0.9)
    end
    return pitch, t
end

AntiTank.ReadMissile, AntiTank.MissilePitch = readMissile, missilePitch

-- A vehicle in sight: the ray stops 3.5 m short of the hull centre (a ray to the centre hits its own armour).
local function inSight(eye, hull)
    local d = hull - eye
    local length = math.sqrt(d.x * d.x + d.y * d.y + d.z * d.z)
    if length <= 4 then
        return true
    end
    return not Perception.IsSightBlocked(eye, eye + d * ((length - 3.5) / length))
end

-- A crewed enemy vehicle anti-tank weapons are for: armour, a transport or a halftrack (rifles can't shoot their
-- gunners: Perception leaves soldiers in vehicles out).
local function enemyTarget(v, teamId)
    if v.crewTeam == 0 or v.crewTeam == teamId then
        return false
    end
    if v.armour then
        return true
    end
    local vtype = v.type
    if not vtype or vtype == "" or vtype == "?" then
        return false
    end
    local cached = targetTypeCache[vtype]
    if cached ~= nil then
        return cached
    end
    local lower = vtype:lower()
    local ok = lower:find("/veh_transport_", 1, true) ~= nil or lower:find("/veh_halftrack_", 1, true) ~= nil
    targetTypeCache[vtype] = ok
    return ok
end

local function squadKeyOfPlayer(player)
    local squadId = player and player.squadId
    if squadId and squadId ~= 0 then
        return squadId
    end
    local id = player and player.id or 0
    if type(id) == "number" then
        return -id - 1
    end
    return "solo:" .. tostring(id)
end

local function squadKeyOf(bot)
    return squadKeyOfPlayer(bot.player)
end

local function noteSpotted(team, vehicleId, position, entity)
    local teamSpots = spotted[team]
    if not teamSpots then
        return
    end
    local rec = teamSpots[vehicleId]
    if rec then
        rec.at = Clock.now
        rec.pos = position
        rec.entity = entity
    else
        teamSpots[vehicleId] = { at = Clock.now, pos = position, entity = entity }
        Stats.Add("armourSpotted")
    end
end

-- Invalidates spotted records whose vehicle left Vehicles.List(), turned empty/friendly, changed entity identity,
-- or exceeded SPOT_MEMORY_S, and drops dead/empty squad and rocket claim buckets. Runs at most once per tick per team.
local function pruneTeamSpots(team)
    local teamSpots = spotted[team]
    local teamSquads = squadClaims[team]
    local teamRockets = rocketClaims[team]
    local hasSpots = teamSpots ~= nil and next(teamSpots) ~= nil
    local hasSquads = teamSquads ~= nil and next(teamSquads) ~= nil
    local hasRockets = teamRockets ~= nil and next(teamRockets) ~= nil
    if not hasSpots and not hasSquads and not hasRockets then
        return
    end
    local now = Clock.now
    if lastSpotPruneAt[team] == now then
        return
    end
    lastSpotPruneAt[team] = now
    if hasSpots then
        for vehId, rec in pairs(teamSpots) do
            local live = Vehicles.Find(vehId)
            local vehicleValid = live ~= nil and enemyTarget(live, team)
                and (rec.entity == nil or live.entity == rec.entity)
            if not vehicleValid then
                teamSpots[vehId] = nil
                if teamSquads then
                    teamSquads[vehId] = nil
                end
            elseif now < rec.at or (now - rec.at) > SPOT_MEMORY_S then
                teamSpots[vehId] = nil
            end
        end
    end
    if hasSquads then
        for vehId, bucket in pairs(teamSquads) do
            local live = Vehicles.Find(vehId)
            if not live or not enemyTarget(live, team) or next(bucket) == nil then
                teamSquads[vehId] = nil
            end
        end
    end
    if hasRockets then
        for vehId, bucket in pairs(teamRockets) do
            local live = Vehicles.Find(vehId)
            if not live or not enemyTarget(live, team) or next(bucket) == nil then
                teamRockets[vehId] = nil
            end
        end
    end
end

local function getSpotted(team, vehicleId)
    local teamSpots = spotted[team]
    local rec = teamSpots and teamSpots[vehicleId]
    if not rec then
        return nil
    end
    if Clock.now < rec.at or (Clock.now - rec.at) > SPOT_MEMORY_S then
        teamSpots[vehicleId] = nil
        return nil
    end
    return rec
end

local function soldierLive(soldier)
    return soldier ~= nil and soldier.isValid and soldier.isAlive ~= false
end

local function memberLive(rec, team, squadKey, now)
    if now < rec.at or (now - rec.at) > SQUAD_ASSIGN_TTL then
        return false
    end
    if not soldierLive(rec.soldier) then
        return false
    end
    local player = rec.player
    if not player or player.isValid == false or player.teamId ~= team or player.inVehicle then
        return false
    end
    return squadKeyOfPlayer(player) == squadKey
end

local function pruneSquadBucket(bucket, team, now)
    local active = 0
    for sKey, members in pairs(bucket) do
        local liveMembers = 0
        for mId, mRec in pairs(members) do
            if not memberLive(mRec, team, sKey, now) then
                members[mId] = nil
            else
                liveMembers += 1
            end
        end
        if liveMembers == 0 then
            bucket[sKey] = nil
        else
            active += 1
        end
    end
    return active
end

local function touchSquadMember(members, botId, player, soldier, now)
    local rec = members[botId]
    if rec then
        rec.at = now
        rec.soldier = soldier
        rec.player = player
    else
        members[botId] = { at = now, soldier = soldier, player = player }
    end
end

local function claimSquadSlot(team, vehicleId, squadKey, botId, player, soldier, assignIfFree)
    local teamMap = squadClaims[team]
    if not teamMap then
        return true
    end
    local bucket = teamMap[vehicleId]
    local now = Clock.now
    if bucket then
        local active = pruneSquadBucket(bucket, team, now)
        local ownMembers = bucket[squadKey]
        if ownMembers then
            if assignIfFree then
                touchSquadMember(ownMembers, botId, player, soldier, now)
            end
            return true
        end
        if active >= MAX_SQUADS_PER_VEHICLE then
            return false
        end
        if not assignIfFree then
            if active == 0 then
                teamMap[vehicleId] = nil
            end
            return true
        end
        bucket[squadKey] = { [botId] = { at = now, soldier = soldier, player = player } }
        Stats.Add("armourSquadAssigned")
        return true
    end
    if not assignIfFree then
        return true
    end
    teamMap[vehicleId] = { [squadKey] = { [botId] = { at = now, soldier = soldier, player = player } } }
    Stats.Add("armourSquadAssigned")
    return true
end

local function ownsSquadMember(team, vehicleId, squadKey, botId, soldier)
    local teamMap = squadClaims[team]
    local bucket = teamMap and teamMap[vehicleId]
    local members = bucket and bucket[squadKey]
    local rec = members and members[botId]
    if not rec then
        return false
    end
    return rec.soldier == soldier and memberLive(rec, team, squadKey, Clock.now)
end

local function hasOtherLiveHunters(team, vehicleId, botId)
    local teamMap = squadClaims[team]
    local bucket = teamMap and teamMap[vehicleId]
    if not bucket then
        return false
    end
    local active = pruneSquadBucket(bucket, team, Clock.now)
    if active == 0 then
        teamMap[vehicleId] = nil
        return false
    end
    for _, members in pairs(bucket) do
        for mId in pairs(members) do
            if mId ~= botId then
                return true
            end
        end
    end
    return false
end

local function clearUnseenSpot(team, vehicleId, botId)
    if hasOtherLiveHunters(team, vehicleId, botId) then
        return
    end
    local teamSpots = spotted[team]
    if teamSpots then
        teamSpots[vehicleId] = nil
    end
end

local function releaseSquadMember(team, vehicleId, squadKey, botId)
    local teamMap = squadClaims[team]
    local bucket = teamMap and vehicleId and teamMap[vehicleId]
    local members = bucket and squadKey ~= nil and bucket[squadKey]
    if not members then
        return
    end
    members[botId] = nil
    if next(members) == nil then
        bucket[squadKey] = nil
        if next(bucket) == nil then
            teamMap[vehicleId] = nil
        end
    end
end

local function clearHunt(s, team, botId)
    if s.huntVehId and s.huntSquadKey ~= nil then
        releaseSquadMember(team, s.huntVehId, s.huntSquadKey, botId)
    end
    s.hunt = nil
    s.huntVehId = nil
    s.huntEntity = nil
    s.huntSquadKey = nil
    s.huntBestDist = nil
    s.huntStallTime = nil
    s.huntSpotPos = nil
    s.huntMovePos = nil
    s.hunting = false
end

local function isHuntSkipped(s, vehicleId, entity)
    local skips = s.huntSkip
    local rec = skips and skips[vehicleId]
    if not rec then
        return false
    end
    if Clock.now >= rec.untilAt or rec.entity ~= entity then
        skips[vehicleId] = nil
        return false
    end
    return true
end

local function markHuntSkipped(s, vehicleId, entity)
    local skips = s.huntSkip
    if not skips then
        skips = {}
        s.huntSkip = skips
    end
    skips[vehicleId] = { untilAt = Clock.now + HUNT_STALL_COOLDOWN, entity = entity }
end

local function ownsRocketClaim(team, vehicleId, botId, soldier)
    local teamMap = rocketClaims[team]
    local bucket = teamMap and teamMap[vehicleId]
    local rec = bucket and bucket[botId]
    if not rec then
        return false
    end
    local now = Clock.now
    return rec.soldier == soldier and soldierLive(soldier) and now >= rec.at and (now - rec.at) <= ROCKET_CLAIM_TTL
end

local function canClaimRocket(team, vehicleId, botId)
    local teamMap = rocketClaims[team]
    local bucket = teamMap and teamMap[vehicleId]
    if not bucket then
        return true
    end
    local now = Clock.now
    local active = 0
    local total = 0
    for id, rec in pairs(bucket) do
        if now < rec.at or (now - rec.at) > ROCKET_CLAIM_TTL or not soldierLive(rec.soldier) then
            bucket[id] = nil
        else
            total += 1
            if id ~= botId then
                active += 1
            end
        end
    end
    if total == 0 then
        teamMap[vehicleId] = nil
    end
    return active < MAX_ROCKETS_PER_VEHICLE
end

local function touchRocketClaim(team, vehicleId, botId, soldier)
    local teamMap = rocketClaims[team]
    if not teamMap then
        return
    end
    local bucket = teamMap[vehicleId]
    if not bucket then
        bucket = {}
        teamMap[vehicleId] = bucket
    end
    local rec = bucket[botId]
    if rec then
        rec.at = Clock.now
        rec.soldier = soldier
    else
        bucket[botId] = { at = Clock.now, soldier = soldier }
    end
end

local function releaseRocketClaim(team, vehicleId, botId)
    local teamMap = rocketClaims[team]
    local bucket = teamMap and teamMap[vehicleId]
    if bucket then
        bucket[botId] = nil
        if next(bucket) == nil then
            teamMap[vehicleId] = nil
        end
    end
end

-- Evaluates all crewed enemy targets in sight within (ROCKET_MIN, ROCKET_RANGE): records team sightings and picks
-- the nearest eligible target passing the per-vehicle concurrent rocket cap (direct firing is not squad-restricted).
-- Returns (eligibleTarget, eligibleDist, anyVisible, blockedByVehicle, firstVisibleId, visibleCount).
local function pickRocketTarget(me, team, botId, vehicles)
    local best, bestD = nil, ROCKET_RANGE
    local visId1, visCount = nil, 0
    local blockedByVehicle = false
    local eye = me.feet + vector.create(0, EYE_HEIGHT, 0)
    for _, v in ipairs(vehicles) do
        if enemyTarget(v, team) then
            local p = v.position
            local d = math.sqrt((p.x - me.feet.x) ^ 2 + (p.z - me.feet.z) ^ 2)
            if d > ROCKET_MIN and d < ROCKET_RANGE and inSight(eye, p + vector.create(0, 1.5, 0)) then
                noteSpotted(team, v.id, p, v.entity)
                visCount += 1
                if visCount == 1 then
                    visId1 = v.id
                end
                if not canClaimRocket(team, v.id, botId) then
                    blockedByVehicle = true
                elseif d < bestD then
                    best, bestD = v, d
                end
            end
        end
    end
    return best, bestD, visCount > 0, blockedByVehicle, visId1, visCount
end

-- The nearest crewed enemy armour or transport in sight between `near` and `far` metres, or nil.
-- Also records team sightings whenever a valid enemy vehicle is seen within sight range.
local function enemyArmour(bot, me, near, far)
    local team = bot.player.teamId
    local best, bestD = nil, far
    local eye = me.feet + vector.create(0, EYE_HEIGHT, 0)
    for _, v in ipairs(Vehicles.List()) do
        if enemyTarget(v, team) then
            local p = v.position
            local d = math.sqrt((p.x - me.feet.x) ^ 2 + (p.z - me.feet.z) ^ 2)
            if d > near and d < bestD and inSight(eye, p + vector.create(0, 1.5, 0)) then
                noteSpotted(team, v.id, p, v.entity)
                best, bestD = v, d
            end
        end
    end
    return best, bestD
end

local function face(bot, me, tx, tz, pitch, rate, deltaTime)
    local th = math.max(math.sqrt(tx * tx + tz * tz), 0.5)
    local facing = (me.fwdX * tx + me.fwdZ * tz) / th
    local cross = (me.fwdX * tz - me.fwdZ * tx) / th
    local steer = bot.steer
    local step = Aiming.TURN_RATE * rate * deltaTime
    steer.viewYaw = Aiming.Wrap(steer.viewYaw + math.clamp(math.atan2(cross, facing), -step, step))
    steer.viewPitch += math.clamp(pitch - steer.viewPitch, -step, step)
    return facing, th
end

AntiTank.Face = face

local function currentSlot(soldier)
    local weapons = soldier.weaponsComponent
    return weapons and weapons.currentWeaponSlot
end

local function press(slot, elapsed)
    -- The gadget key of that slot, a 0.15 s tap every 0.5 s.
    return math.fmod(elapsed, 0.5) < 0.15, slot <= 2
end

-- True while a rocket, lunge or mine action runs (the weapon keeper leaves the gun alone; the action puts it back).
function AntiTank.Busy(bot)
    local s = bot.antiTank
    return s ~= nil and (s.rocket ~= nil or s.lunge ~= nil or s.mine ~= nil)
end

-- True while a canceled or finished launcher slot is equipped (or briefly unreadable after being held), so infantry
-- combat does not fire or reload the launcher before the weapon switch back to primary/sidearm completes.
function AntiTank.PuttingAwayLauncher(bot, soldier)
    local s = bot.antiTank
    local slot = s and s.putAwaySlot
    if slot == nil or (s.rocket ~= nil and s.rocket.slot == slot) then
        return false
    end
    local cur = currentSlot(soldier)
    if cur == slot then
        s.putAwayInHand = true
        return true
    end
    if cur == nil then
        return s.putAwayInHand == true
    end
    s.putAwayInHand = false
    return false
end

-- (Bots don't refill an empty launcher: supplies fill the rifle, and the game won't hold an empty launcher.)

local function clearRocketInputs(bot, action)
    action.fire = false
    action.zoom = false
    action.reload = false
    action.gadget1 = false
    action.gadget2 = false
    action.selectWeapon = bot.combat.onSidearm and 2 or 1
end

local function updateRocketCheck(s, bot, soldier)
    local rc = s.rocketCheck
    if not rc then
        return
    end
    if rc.soldier ~= soldier or not soldierLive(soldier) then
        s.rocketCheck = nil
        return
    end
    local after = Weapon.SlotRounds(soldier, rc.slot)
    local left = after >= 0 and rc.countBefore >= 0 and after < rc.countBefore
    if left or Clock.now >= rc.at then
        Stats.Add(left and "rocketsLeftTube" or "rocketsNotFired")
        if not left then
            s.cooldown = math.max(s.cooldown, 15)
        end
        Log.Limited("rocket result", string.format("%s rocket at %s: %s - slot %d %d -> %d, best facing %.3f, %s",
            bot.name, rc.typeName, left and "it left the tube" or "fire pressed, count unchanged",
            rc.slot, rc.countBefore, after, rc.bestFacing,
            rc.inHandAt and string.format("in hand at %.1f s", rc.inHandAt) or "never in hand"))
        s.rocketCheck = nil
    end
end

local function queueRocketCheck(s, bot, soldier, r)
    s.rocketCheck = {
        slot = r.slot,
        countBefore = r.countBefore,
        at = (r.firedWallAt or Clock.now) + ROCKET_ABORT_CHECK_S,
        typeName = r.typeName,
        bestFacing = r.bestFacing,
        inHandAt = r.inHandAt,
        soldier = soldier,
    }
    updateRocketCheck(s, bot, soldier)
end

-- The rocket in flight to the target: aim (led), draw, reload, sights, fire, check.
-- Returns true while the rocket holds bot control, false when aborted so the caller releases control on the same tick.
local function updateRocket(bot, soldier, me, deltaTime)
    local s, r = bot.antiTank, bot.antiTank.rocket
    local action = bot.action
    local team = bot.player.teamId
    local botId = bot.player.id
    local target = Vehicles.Find(r.vehicleId)
    local validTarget = target ~= nil and enemyTarget(target, team)
        and (r.entity == nil or target.entity == r.entity)
    local sameOwner = r.team == team and r.soldier == soldier and soldierLive(soldier)
    local owns = sameOwner and ownsRocketClaim(team, r.vehicleId, botId, soldier)
    if not owns then
        -- Resumed after revive or pause past ROCKET_CLAIM_TTL: re-verify target and per-vehicle rocket capacity.
        if not sameOwner or r.firedAt or not validTarget then
            clearRocketInputs(bot, action)
            releaseRocketClaim(r.team or team, r.vehicleId, botId)
            s.putAwaySlot = r.slot
            s.putAwayInHand = currentSlot(soldier) == r.slot
            s.rocket = nil
            if sameOwner and r.firedWallAt then
                queueRocketCheck(s, bot, soldier, r)
            end
            return false
        end
        if not canClaimRocket(team, r.vehicleId, botId) then
            clearRocketInputs(bot, action)
            releaseRocketClaim(r.team or team, r.vehicleId, botId)
            s.putAwaySlot = r.slot
            s.putAwayInHand = currentSlot(soldier) == r.slot
            s.rocket = nil
            if r.firedWallAt then
                queueRocketCheck(s, bot, soldier, r)
            end
            Stats.Add("rocketCappedPerVehicle")
            return false
        end
    end
    r.elapsed += deltaTime
    local elapsed = r.elapsed
    -- Stop aiming/firing and release the rocket claim as soon as the target becomes invalid; if fire was already
    -- pressed, confirm whether the round actually left the tube without retrying or holding the vehicle slot.
    if not validTarget then
        clearRocketInputs(bot, action)
        releaseRocketClaim(team, r.vehicleId, botId)
        s.putAwaySlot = r.slot
        s.putAwayInHand = currentSlot(soldier) == r.slot
        s.rocket = nil
        if not r.firedWallAt then
            Log.Limited("rocket abort", string.format("%s aborted rocket at %s - target gone or empty", bot.name, r.typeName))
        else
            queueRocketCheck(s, bot, soldier, r)
        end
        return false
    end
    touchRocketClaim(team, r.vehicleId, botId, soldier)
    -- The target's hull and its vehicle-tracked ground velocity (4 Hz Vehicles.Update, avoiding 30 Hz finite-diff spikes).
    r.velocityX = target.velocityX or 0.0
    r.velocityZ = target.velocityZ or 0.0
    r.point = target.position + vector.create(0, 1.2, 0)
    -- Lead: where the vehicle will be when the missile gets there.
    local aimX, aimZ = r.point.x, r.point.z
    local height = r.point.y - (me.feet.y + EYE_HEIGHT)
    local flight = 0.0
    for _ = 1, 2 do
        local _, t = missilePitch(s.missile, math.max(math.sqrt((aimX - me.feet.x) ^ 2 + (aimZ - me.feet.z) ^ 2), 0.5), height)
        flight = t
        aimX, aimZ = r.point.x + r.velocityX * flight, r.point.z + r.velocityZ * flight
    end
    local pitch = missilePitch(s.missile, math.max(math.sqrt((aimX - me.feet.x) ^ 2 + (aimZ - me.feet.z) ^ 2), 0.5), height)
    local facing = face(bot, me, aimX - me.feet.x, aimZ - me.feet.z, Aiming.PITCH_SIGN * pitch, 1.5, deltaTime)
    bot.move.forward, bot.move.strafe, bot.move.sprint = 0, 0, false

    local slot = r.slot
    local inHand = currentSlot(soldier) == slot
    if inHand and not r.inHandAt then
        r.inHandAt = elapsed
    end
    if not inHand and not r.firedAt and elapsed < FIRE_UNTIL - 1 then
        local tap, first = press(slot, elapsed)
        action.gadget1, action.gadget2 = tap and first, tap and not first
    end
    local weapons = soldier.weaponsComponent
    local launcher = weapons and weapons.weapons and weapons.weapons[slot + 1]
    local loadedNow = launcher and launcher.primaryAmmo or 0
    local reloading = launcher and launcher.isReloading == true
    -- Past the draw: 0.3 s in hand and the launcher's own state past AltDeploy (firing earlier doesn't leave the tube).
    local drawn = launcher and launcher.weaponState and launcher.weaponState > Weapon.STATE_ALT_DEPLOY
    local heldRead = inHand and r.inHandAt and elapsed > r.inHandAt + 0.3
    local loaded = heldRead and drawn and loadedNow > 0 and not reloading
    -- (The reload press needs no draw state: a single press during the draw was lost, so it repeats every 0.5 s.)
    action.reload = heldRead and loadedNow <= 0 and not reloading and math.fmod(elapsed, 0.5) < 0.15
    action.zoom = loaded and elapsed > r.inHandAt + 0.4
    if r.firedAt and elapsed > r.firedAt + 0.6 and elapsed < FIRE_UNTIL and Weapon.SlotRounds(soldier, slot) >= r.countBefore then
        r.firedAt = nil -- pressed, the count didn't drop: again (keep r.firedWallAt for abort settlement)
    end
    if not r.firedAt and elapsed > 1.45 and elapsed < FIRE_UNTIL and facing > 0.995 and loaded then
        r.firedAt = elapsed
        r.firedWallAt = Clock.now
        ArmourHits.NoteShot(bot, "rocket") -- (at the press: at close range it hits within the second)
    end
    action.fire = r.firedAt ~= nil and elapsed < r.firedAt + 0.15
    r.bestFacing = math.max(r.bestFacing, facing)
    local endAt = r.firedAt and r.firedAt + 1.0 or FIRE_UNTIL
    if elapsed >= endAt then
        action.selectWeapon = bot.combat.onSidearm and 2 or 1
    end
    if elapsed >= endAt + 0.15 or elapsed >= ROCKET_WINDOW then
        local after = Weapon.SlotRounds(soldier, slot)
        local left = after >= 0 and r.countBefore >= 0 and after < r.countBefore
        Stats.Add(left and "rocketsLeftTube" or "rocketsNotFired")
        if not left then
            s.cooldown = math.max(s.cooldown, 15)
        end
        Log.Limited("rocket result", string.format("%s rocket at %s: %s - slot %d %d -> %d, best facing %.3f, %s%s", bot.name, r.typeName,
            left and "it left the tube" or (r.firedAt or r.firedWallAt) and "fire pressed, count unchanged" or "never fired (never on the aim and loaded)",
            slot, r.countBefore, after, r.bestFacing, r.inHandAt and string.format("in hand at %.1f s", r.inHandAt) or "never in hand",
            string.format(", last read %d loaded%s", loadedNow, reloading and " (reloading)" or "")))
        releaseRocketClaim(team, r.vehicleId, botId)
        if currentSlot(soldier) == slot then
            s.putAwaySlot = slot
            s.putAwayInHand = true
        end
        s.rocket = nil
    end
    return true
end

local function updateLunge(bot, soldier, me, deltaTime)
    local s, l = bot.antiTank, bot.antiTank.lunge
    local action = bot.action
    l.elapsed += deltaTime
    local elapsed = l.elapsed
    local target = Vehicles.Find(l.vehicleId)
    if target and not enemyTarget(target, bot.player.teamId) then
        target = nil
    end
    -- (Not after it out of the combat area: the game kills the bot as a deserter.)
    if target and Game:IsOutsideCombatArea(target.position, bot.player.teamId) then
        target = nil
        Stats.Add("lungeTargetOutside")
    end
    local countNow = Weapon.SlotRounds(soldier, l.slot)
    local struck = countNow >= 0 and l.countBefore >= 0 and countNow < l.countBefore
    if struck and not l.struckAt then
        l.struckAt = elapsed
    end
    local d = target and math.sqrt((target.position.x - me.feet.x) ^ 2 + (target.position.z - me.feet.z) ^ 2) or 1e9
    local inHand = currentSlot(soldier) == l.slot
    if inHand and not l.inHandAt then
        l.inHandAt = elapsed
    end
    if not inHand and not struck and d < 15 then
        local tap, first = press(l.slot, elapsed)
        action.gadget1, action.gadget2 = tap and first, tap and not first
    end
    local mode, goal = "hold", nil
    if target and not struck and d > 4 then
        mode, goal = "navigate", target.position
    elseif target then
        local facing = face(bot, me, target.position.x - me.feet.x, target.position.z - me.feet.z, Aiming.PITCH_SIGN * -0.15, 2.0, deltaTime)
        bot.move.forward, bot.move.sprint = 0.3, false
        if l.firedAt and not struck and elapsed > l.firedAt + 0.8 then
            l.firedAt = nil
        end
        if not l.firedAt and not struck and inHand and elapsed > l.inHandAt + 0.5 and facing > 0.97 then
            l.firedAt, l.fireDistance = elapsed, d
            ArmourHits.NoteShot(bot, "lunge mine")
        end
    end
    action.fire = l.firedAt ~= nil and elapsed < l.firedAt + 0.2
    if (struck and elapsed > (l.firedAt or l.struckAt) + 1.0) or not target or elapsed > 15 then
        s.lungeCooldown = struck and 5 or 20
        Stats.Add(struck and "lungeStrikes" or "lungeMissed")
        Log.Limited("lunge result", string.format("%s lunge mine at %s: %s - count %d -> %d, %s", bot.name, l.typeName,
            struck and "struck" or not target and "target gone" or "never struck", l.countBefore, countNow,
            l.fireDistance and string.format("struck at %.1f m", l.fireDistance) or string.format("last %.1f m", d)))
        action.selectWeapon = bot.combat.onSidearm and 2 or 1
        s.lunge = nil
        return "hold"
    end
    return mode, goal
end

-- The nearest placed beacon to `feet` and its placer, for the placement log.
local function nearestBeacon(feet)
    local best, bestD = nil, 1e9
    for _, b in ipairs(Vehicles.Beacons()) do
        local d = math.sqrt((b.position.x - feet.x) ^ 2 + (b.position.z - feet.z) ^ 2)
        if d < bestD then
            best, bestD = b, d
        end
    end
    if not best then
        return "none"
    end
    local creator = best.creator and best.creator.isValid and best.creator or nil
    return string.format("%.1f m (%s, team %s)", bestD, tostring(creator and creator.name),
        tostring(creator and creator.teamId))
end

local function updateMine(bot, soldier, me, deltaTime)
    local s, m = bot.antiTank, bot.antiTank.mine
    local action = bot.action
    m.elapsed += deltaTime
    local elapsed = m.elapsed
    local inHand = currentSlot(soldier) == m.slot
    -- A beacon already out when the placement starts is put away and drawn again, so the gadget starts a fresh preview.
    if m.beacon and m.elapsed <= deltaTime + 1e-6 and inHand then
        m.redraw = true
    end
    if m.redraw then
        action.selectWeapon = bot.combat.onSidearm and 2 or 1
        if not inHand or elapsed > 1.5 then
            m.redraw, m.redrawn, m.redrawAt = false, true, elapsed
        end
        inHand = false
    end
    if inHand and not m.inHandAt then
        m.inHandAt = elapsed
    end
    if not inHand and not m.redraw and not m.firedAt and elapsed < (m.redrawAt or 0) + 3 then
        local tap, first = press(m.slot, elapsed)
        action.gadget1, action.gadget2 = tap and first, tap and not first
    end
    bot.move.forward, bot.move.strafe, bot.move.sprint = 0, 0, false
    if m.beacon then
        bot.wantCrouch = true -- (crouch to place it)
    end
    -- A beacon goes to the spot looked at, only if it passes the game's deploy test (flat ground nearby, nothing in
    -- between). After a press that didn't place it, look at another spot: a quarter turn, steeper / shallower in turn.
    local steer = bot.steer
    local lookPitch = m.beacon and (m.presses or 0) % 2 == 1 and -0.95 or -0.6
    steer.viewPitch += math.clamp(Aiming.PITCH_SIGN * lookPitch - steer.viewPitch, -Aiming.TURN_RATE * deltaTime, Aiming.TURN_RATE * deltaTime)
    local countNow = Weapon.SlotRounds(soldier, m.slot)
    if not m.droppedAt and countNow >= 0 and m.countBefore >= 0 and countNow < m.countBefore then
        m.droppedAt = elapsed
    end
    local dropped = m.droppedAt ~= nil
    if m.firedAt and not dropped and elapsed > m.firedAt + 0.8 then
        m.firedAt = nil
        if m.beacon then
            steer.viewYaw = Aiming.Wrap(steer.viewYaw + 1.57)
            m.settleUntil = elapsed + 0.4 -- (the preview moves to the new spot before the next press)
        end
    end
    local pressUntil = m.beacon and 6.5 + (m.redrawAt or 0) or 4
    -- (In hand 0.6 s and drawn - the mine's own state past AltDeploy.)
    local mineWeapon = inHand and soldier.weaponsComponent and soldier.weaponsComponent.currentWeapon
    local drawn = mineWeapon and mineWeapon.weaponState and mineWeapon.weaponState > Weapon.STATE_ALT_DEPLOY
        and (mineWeapon.primaryAmmo or 0) > 0
    if not m.firedAt and not dropped and inHand and drawn and elapsed > m.inHandAt + 0.6 and elapsed < pressUntil
        and elapsed >= (m.settleUntil or 0) then
        m.firedAt = elapsed
        m.presses = (m.presses or 0) + 1
    end
    m.drawnSeen = m.drawnSeen or drawn and true or false
    m.lastState = mineWeapon and mineWeapon.weaponState or m.lastState
    action.fire = m.firedAt ~= nil and elapsed < m.firedAt + 0.2
    local hardTimeout = m.beacon and 10.0 or 6.0
    local endAt = dropped and ((m.droppedAt or m.firedAt or elapsed) + 0.8) or (pressUntil + 0.5)
    if elapsed >= endAt or elapsed >= hardTimeout then
        action.selectWeapon = bot.combat.onSidearm and 2 or 1
    end
    local done = elapsed >= endAt + 0.15 or elapsed >= hardTimeout
    if done and m.beacon then
        s.beaconCooldown = dropped and 60 or 30
        bot.wantCrouch = false
        Stats.Add(dropped and "beaconsPlaced" or "beaconsNotPlaced")
        if dropped then
            s.beaconCheck = { at = Clock.now + 7, where = me.feet }
            Vehicles.NotePlacedBeacon(bot.player.teamId, me.feet)
        end
        Log.Limited("beacon result", string.format("%s spawn beacon %s at [%.1f, %.1f], %.0f m from the nearest objective - count %d -> %d%s%s",
            bot.name, dropped and "placed" or "NOT placed", me.feet.x, me.feet.z, m.mcomDistance, m.countBefore, countNow,
            dropped and string.format(" (on press %d, in hand at %.1f s%s)", m.presses or 1, m.inHandAt or -1,
                m.redrawn and ", redrawn" or "") or "",
            dropped and "" or string.format(" (%s, %s, fire pressed %d time(s), last weapon state %s; nearest beacon %s, pose %s)",
                m.inHandAt and string.format("in hand at %.1f s", m.inHandAt) or "never in hand",
                m.drawnSeen and "drawn" or "never drawn", m.presses or 0, tostring(m.lastState), nearestBeacon(me.feet),
                tostring(soldier.pose))))
        s.mine = nil
    elseif done then
        s.mineCooldown = dropped and 20 or 30
        Stats.Add(dropped and "minesPlaced" or "minesNotPlaced")
        if dropped then
            Vehicles.NoteMine(bot.name, bot.player.teamId, me.feet)
        end
        Log.Limited("mine result", string.format("%s AT mine %s on an enemy armour route at [%.1f, %.1f] - count %d -> %d", bot.name,
            dropped and "placed" or "NOT placed", me.feet.x, me.feet.z, m.countBefore, countNow))
        s.mine = nil
    end
    return true
end

-- Each tick, from Combat.Update. Returns nil (nothing to do), "hold" (an action owns the view and the move) or
-- "navigate", goal, sprint (walking to a mine spot / charging with a lunge mine).
function AntiTank.Update(bot, soldier, combat, me, deltaTime)
    local s = bot.antiTank
    local team = bot.player.teamId
    pruneTeamSpots(team)
    s.cooldown -= deltaTime
    s.lungeCooldown -= deltaTime
    s.mineCooldown -= deltaTime
    if s.rocketCheck then
        updateRocketCheck(s, bot, soldier)
    end
    if s.rocket then
        if updateRocket(bot, soldier, me, deltaTime) then
            return "hold"
        end
    end
    -- (Order: AT grenade, lunge mine, AT mine, beacon, then a new rocket last, so a mine carrier doesn't start a rocket.)
    local reviving = bot.revive ~= nil and bot.revive.started == true
    -- Armour searches cast sight rays, so they run at the target scan's rate (Governor), not every tick.
    s.armourScan -= deltaTime
    local scan = s.armourScan <= 0
    if scan then
        s.armourScan = Governor.ScanInterval()
    end

    -- An AT grenade at armour 6-25 m away (never interrupting an active lunge charge or mine placement).
    if not s.lunge and not s.mine and not reviving and Grenades.CanAntiTank(bot, soldier) then
        local target = scan and enemyArmour(bot, me, 6, 25)
        if target and Grenades.TryAntiTank(bot, soldier, target.position + vector.create(0, 1.0, 0),
            "an AT grenade at " .. (target.type:match("[^/]+$") or target.type)) then
            if s.hunt or s.huntVehId then
                clearHunt(s, team, bot.player.id)
            end
            Stats.Add("atGrenadesAtArmour")
            ArmourHits.NoteShot(bot, "AT grenade")
            Grenades.Update(bot, soldier, me, deltaTime)
            return "hold"
        end
    end

    -- A lunge mine at armour within 45 m.
    local lungeSlot = slotOf(bot, isLunge)
    if scan and not s.lunge and not s.mine and not reviving and lungeSlot and s.lungeCooldown <= 0 and Weapon.SlotRounds(soldier, lungeSlot) > 0 then
        local target, d = enemyArmour(bot, me, 0, 45)
        if target and not Game:IsOutsideCombatArea(target.position, bot.player.teamId) then
            s.lunge = { slot = lungeSlot, vehicleId = target.id, typeName = target.type:match("[^/]+$") or target.type, elapsed = 0.0,
                countBefore = Weapon.SlotRounds(soldier, lungeSlot) }
            Stats.Add("lungeCharges")
            Log.Limited("lunge start", string.format("%s charging %s with a lunge mine, %.0f m away", bot.name, s.lunge.typeName, d))
        end
    end
    if s.lunge then
        if s.hunt or s.huntVehId then
            clearHunt(s, team, bot.player.id)
        end
        local mode, goal = updateLunge(bot, soldier, me, deltaTime)
        return mode, goal, true
    end

    -- An AT mine on an enemy armour route, with nobody in sight.
    local mineSlot = slotOf(bot, isMine)
    if not s.mine and not reviving and mineSlot and s.mineCooldown <= 0 and not combat.targetVisible
        and Weapon.SlotRounds(soldier, mineSlot) > 0 then
        if not s.mineGoal then
            s.mineGoal = Vehicles.MineSpot(bot.player.teamId, me.feet)
            s.mineWalk = 0.0
            if not s.mineGoal then
                s.mineCooldown = 5
            end
        end
        if s.mineGoal then
            s.mineWalk += deltaTime
            local g = s.mineGoal
            local d = math.sqrt((g.x - me.feet.x) ^ 2 + (g.z - me.feet.z) ^ 2)
            if s.mineWalk > 30 then
                s.mineGoal, s.mineCooldown = nil, 15
            elseif d > 2.5 then
                if s.hunt or s.huntVehId then
                    clearHunt(s, team, bot.player.id)
                end
                return "navigate", g, true
            else
                s.mineGoal = nil
                s.mine = { slot = mineSlot, elapsed = 0.0, countBefore = Weapon.SlotRounds(soldier, mineSlot) }
                Stats.Add("minePlacements")
            end
        end
    end
    -- A spawn beacon: nobody in sight, 20-120 m from the nearest live objective, none of its own out - drop it at its feet.
    s.beaconCooldown -= deltaTime
    if s.beaconCheck and Clock.now >= s.beaconCheck.at then
        local beacon = Vehicles.BeaconOf(bot.player)
        Stats.Add(beacon and "beaconsSeen" or "beaconsNotSeen")
        Log.Limited("beacon seen", beacon
            and string.format("%s's spawn beacon is on the level at [%.1f, %.1f], %s deploys left", bot.name, beacon.position.x,
                beacon.position.z, tostring(beacon.entity.isValid and beacon.entity.mobileSpawnsLeft))
            or string.format("%s's spawn beacon (placed at [%.1f, %.1f]) is not among the level's %d beacons", bot.name,
                s.beaconCheck.where.x, s.beaconCheck.where.z, #Vehicles.Beacons()))
        s.beaconCheck = nil
    end
    local beaconSlot = slotOf(bot, isBeacon)
    if not s.mine and not reviving and beaconSlot and s.beaconCooldown <= 0 and not combat.targetVisible
        and Weapon.SlotRounds(soldier, beaconSlot) > 0 then
        s.beaconCooldown = 5
        -- Prefer flank spots 24-125 m from hostile/contested objectives instead of dropping beacons on calm home flags.
        local nearestAny, nearestHostile = 1e9, 1e9
        local hasHostile = false
        local function consider(p, hostile)
            local d = math.sqrt((p.x - me.feet.x) ^ 2 + (p.z - me.feet.z) ^ 2)
            if d < nearestAny then
                nearestAny = d
            end
            if hostile then
                hasHostile = true
                if d < nearestHostile then
                    nearestHostile = d
                end
            end
        end
        if GameMode.HasPlantObjectives() then
            for _, m in ipairs(Mcoms.List()) do
                if m.enabled and not m.destroyed then
                    consider(m.position, m.ownerTeam ~= team or Mcoms.IsArmed(m, team))
                end
            end
        else
            for _, p in ipairs(Points.List()) do
                if Points.IsCapturable(p) and not Points.IsBase(p) then
                    local hostile = not Points.Secured(p, team) or p.contested or Points.Threatened(p, team)
                    consider(p.position, hostile)
                end
            end
        end
        local enemyTooClose = false
        for _, e in ipairs(Perception.Alive()) do
            if e.team ~= team and (e.team == 1 or e.team == 2) and e.feet then
                local dx, dz = e.feet.x - me.feet.x, e.feet.z - me.feet.z
                if dx * dx + dz * dz < 20.0 * 20.0 then
                    enemyTooClose = true
                    break
                end
            end
        end
        local targetDist = hasHostile and nearestHostile or nearestAny
        local minDist = hasHostile and 24.0 or 25.0
        local maxDist = hasHostile and 125.0 or 95.0
        -- (Our policy, not a game rule: no beacon within 13 m of any team's beacon - placements fail near one - or near
        -- an own spawn.)
        local crowded = Vehicles.BeaconNear(nil, me.feet, 13) or BotSpawner.NearOwnSpawn(bot.player.teamId, me.feet, 25)
        if targetDist >= minDist and targetDist <= maxDist and not enemyTooClose and not crowded and not Vehicles.BeaconOf(bot.player) then
            s.mine = { slot = beaconSlot, beacon = true, mcomDistance = targetDist, elapsed = 0.0,
                countBefore = Weapon.SlotRounds(soldier, beaconSlot) }
            Stats.Add("beaconPlacements")
        end
    end
    if s.mine then
        if s.hunt or s.huntVehId then
            clearHunt(s, team, bot.player.id)
        end
        updateMine(bot, soldier, me, deltaTime)
        return "hold"
    end

    -- A rocket at armour ROCKET_MIN-ROCKET_RANGE m away, on the missile's own flight data (unread: the M1A1 Bazooka's).
    -- Non-scan ticks skip all candidate scans and closures, only clearing a stale hunt if combat, cooldown, revive, or
    -- target/squad state ended it.
    local botId = bot.player.id
    if combat.targetVisible or reviving or s.cooldown > HUNT_COOLDOWN_READY then
        if s.hunt or s.huntVehId then
            clearHunt(s, team, botId)
        end
    elseif s.hunt then
        local curSquadKey = squadKeyOf(bot)
        local huntValid = s.huntVehId ~= nil and s.huntSquadKey == curSquadKey
            and ownsSquadMember(team, s.huntVehId, curSquadKey, botId, soldier)
        if huntValid and getSpotted(team, s.huntVehId) == nil then
            local live = Vehicles.Find(s.huntVehId)
            huntValid = live ~= nil and enemyTarget(live, team)
                and (s.huntEntity == nil or live.entity == s.huntEntity)
                and ((live.position.x - me.feet.x) ^ 2 + (live.position.z - me.feet.z) ^ 2)
                    <= UNSPOTTED_HUNT_RANGE * UNSPOTTED_HUNT_RANGE
        end
        if not huntValid then
            clearHunt(s, team, botId)
        end
    end
    if scan then
        local vehicles = Vehicles.List()
        if #vehicles == 0 then
            if s.hunt or s.huntVehId then
                clearHunt(s, team, botId)
            end
            return nil
        end
        local squadKey = squadKeyOf(bot)
        local launcherSlot = slotOf(bot, isLauncher)
        local rounds = launcherSlot and Weapon.SlotRounds(soldier, launcherSlot) or 0
        local rocketTarget, rocketDist = nil, ROCKET_RANGE
        local rocketAnyVisible, rocketBlockedVeh, rocketChecked = false, false, false
        local rocketVisId1, rocketVisCount = nil, 0

        -- (Stat: which condition stops a bot with crewed enemy armour within ROCKET_RANGE from firing, by team.)
        local anyInBand = false
        local anyTooClose = false
        for _, v in ipairs(vehicles) do
            if enemyTarget(v, team) then
                local d = math.sqrt((v.position.x - me.feet.x) ^ 2 + (v.position.z - me.feet.z) ^ 2)
                if d <= ROCKET_MIN then
                    anyTooClose = true
                elseif d < ROCKET_RANGE then
                    anyInBand = true
                end
            end
        end
        if anyInBand or anyTooClose then
            local why
            if not launcherSlot then
                why = "noLauncher"
            elseif rounds <= 0 then
                why = "empty"
            elseif reviving then
                why = "reviving"
            elseif s.cooldown > 0 or s.rocketCheck ~= nil then
                why = "cooldown"
            elseif not anyInBand then
                why = "tooClose"
            else
                rocketChecked = true
                rocketTarget, rocketDist, rocketAnyVisible, rocketBlockedVeh, rocketVisId1, rocketVisCount =
                    pickRocketTarget(me, team, botId, vehicles)
                if rocketTarget then
                    why = "fires"
                elseif not rocketAnyVisible then
                    why = "notInSight"
                elseif rocketBlockedVeh then
                    why = "vehicleCap"
                else
                    why = "notInSight"
                end
            end
            Stats.Add("rocketGate_team" .. team .. "_" .. why)
        end

        if not reviving and launcherSlot and s.cooldown <= 0 and not s.rocketCheck and rounds > 0 then
            if anyInBand and not rocketChecked then
                rocketChecked = true
                rocketTarget, rocketDist, rocketAnyVisible, rocketBlockedVeh, rocketVisId1, rocketVisCount =
                    pickRocketTarget(me, team, botId, vehicles)
            end
            if rocketTarget then
                if not canClaimRocket(team, rocketTarget.id, botId) then
                    Stats.Add("rocketCappedPerVehicle")
                else
                    touchRocketClaim(team, rocketTarget.id, botId, soldier)
                    if s.hunt or s.huntVehId then
                        clearHunt(s, team, botId)
                    end
                    s.putAwaySlot = nil
                    s.putAwayInHand = false
                    local read = readMissile(soldier, launcherSlot)
                    s.missile = read or { launch = 30.0, accel = 62.5, maxSpeed = 150.0, engineTime = 4.0, gravity = 2.45 }
                    local m = s.missile
                    Log.Limited("missile data", string.format("%s launcher slot %d missile%s: %.0f m/s +%.1f m/s2 to %.0f for %.2f s, gravity %.2f",
                        bot.name, launcherSlot, read and "" or " (data not read - defaults)", m.launch, m.accel, m.maxSpeed, m.engineTime, m.gravity))
                    s.cooldown = ROCKET_COOLDOWN
                    s.rocket = { slot = launcherSlot, vehicleId = rocketTarget.id, entity = rocketTarget.entity,
                        team = team, soldier = soldier,
                        typeName = rocketTarget.type:match("[^/]+$") or rocketTarget.type,
                        point = rocketTarget.position + vector.create(0, 1.2, 0), velocityX = rocketTarget.velocityX or 0.0,
                        velocityZ = rocketTarget.velocityZ or 0.0, elapsed = 0.0,
                        countBefore = rounds, bestFacing = -1 }
                    Stats.Add("rocketsStarted")
                    Stats.Add("rocketsStarted_team" .. team)
                    Log.Limited("rocket start", string.format("%s firing a rocket at %s %.0f m away (%d left)", bot.name, s.rocket.typeName, rocketDist,
                        s.rocket.countBefore))
                    if updateRocket(bot, soldier, me, deltaTime) then
                        return "hold"
                    end
                end
            elseif rocketAnyVisible and rocketBlockedVeh then
                Stats.Add("rocketCappedPerVehicle")
            end
        end

        -- A loaded launcher and no soldier in sight: fresh sightings require liveD <= SPOT_RANGE and line of sight;
        -- long-range hunting (up to HUNT_RANGE) uses existing spotted records, while nearby unspotted enemy armour
        -- within UNSPOTTED_HUNT_RANGE can also be hunted directly without broadcasting a team spot. Both paths share
        -- the MAX_SQUADS_PER_VEHICLE squad cap and the stall release if a hunter fails to close in.
        if not combat.targetVisible then
            local prevVehId = s.huntVehId
            local prevEntity = s.huntEntity
            local prevSquadKey = s.huntSquadKey
            local prevBestDist = s.huntBestDist
            local prevStallTime = s.huntStallTime
            local prevSpotPos = s.huntSpotPos
            local prevMovePos = s.huntMovePos
            local wasHunting = s.hunting
            s.hunt = nil
            s.huntVehId = nil
            s.huntEntity = nil
            s.huntSquadKey = nil
            if launcherSlot and not reviving and s.cooldown <= HUNT_COOLDOWN_READY and rounds > 0 then
                local eye = nil
                local bestVeh, bestSpot, bestD, bestSpotted = nil, nil, HUNT_RANGE, false
                for _, v in ipairs(vehicles) do
                    if enemyTarget(v, team) then
                        local liveD = math.sqrt((v.position.x - me.feet.x) ^ 2 + (v.position.z - me.feet.z) ^ 2)
                        local spot = getSpotted(team, v.id)
                        local checkedSight = rocketChecked and liveD > ROCKET_MIN and liveD < ROCKET_RANGE
                        local sawLive = false
                        if liveD <= SPOT_RANGE and not checkedSight
                            and (not spot or liveD <= ROCKET_MIN or (Clock.now - spot.at) >= SPOT_RECHECK_S) then
                            checkedSight = true
                            if not eye then
                                eye = me.feet + vector.create(0, EYE_HEIGHT, 0)
                            end
                            if inSight(eye, v.position + vector.create(0, 1.5, 0)) then
                                noteSpotted(team, v.id, v.position, v.entity)
                                spot = getSpotted(team, v.id)
                                sawLive = true
                            end
                        end
                        local huntPos, huntD, huntSpotted = nil, nil, false
                        if spot then
                            local spotD = math.sqrt((spot.pos.x - me.feet.x) ^ 2 + (spot.pos.z - me.feet.z) ^ 2)
                            -- Reached the last spotted area with no live sight of the target: clear the stale spot.
                            if not sawLive and spotD <= HUNT_SPOT_CLEAR_DIST and (Clock.now - spot.at) >= HUNT_SPOT_CLEAR_AGE then
                                local stillSeen = false
                                if not checkedSight and liveD <= SPOT_RANGE then
                                    checkedSight = true
                                    if not eye then
                                        eye = me.feet + vector.create(0, EYE_HEIGHT, 0)
                                    end
                                    stillSeen = inSight(eye, v.position + vector.create(0, 1.5, 0))
                                end
                                if stillSeen then
                                    noteSpotted(team, v.id, v.position, v.entity)
                                    spot = getSpotted(team, v.id)
                                    spotD = math.sqrt((spot.pos.x - me.feet.x) ^ 2 + (spot.pos.z - me.feet.z) ^ 2)
                                    sawLive = true
                                else
                                    clearUnseenSpot(team, v.id, botId)
                                    spot = nil
                                end
                            end
                            if spot then
                                huntPos, huntD, huntSpotted = spot.pos, spotD, true
                            end
                        end
                        if not huntPos and liveD <= UNSPOTTED_HUNT_RANGE then
                            huntPos, huntD, huntSpotted = v.position, liveD, false
                        end
                        if huntPos and huntD < bestD and not isHuntSkipped(s, v.id, v.entity) then
                            local closeNeed = huntD > HUNT_STOP
                            if not closeNeed then
                                if liveD <= ROCKET_MIN or liveD >= ROCKET_RANGE then
                                    closeNeed = true
                                elseif rocketChecked then
                                    local visThis = false
                                    if rocketAnyVisible then
                                        if rocketVisCount == 1 then
                                            visThis = v.id == rocketVisId1
                                        elseif rocketVisCount >= 2 then
                                            if not eye then
                                                eye = me.feet + vector.create(0, EYE_HEIGHT, 0)
                                            end
                                            visThis = inSight(eye, v.position + vector.create(0, 1.5, 0))
                                        end
                                    end
                                    closeNeed = not visThis
                                elseif sawLive then
                                    closeNeed = false
                                elseif checkedSight then
                                    closeNeed = true
                                else
                                    checkedSight = true
                                    if not eye then
                                        eye = me.feet + vector.create(0, EYE_HEIGHT, 0)
                                    end
                                    if inSight(eye, v.position + vector.create(0, 1.5, 0)) then
                                        noteSpotted(team, v.id, v.position, v.entity)
                                        closeNeed = false
                                    else
                                        closeNeed = true
                                    end
                                end
                            end
                            if closeNeed then
                                if claimSquadSlot(team, v.id, squadKey, botId, bot.player, soldier, false) then
                                    bestVeh, bestSpot, bestD, bestSpotted = v, huntPos, huntD, huntSpotted
                                else
                                    Stats.Add("rocketHuntCapped")
                                end
                            end
                        end
                    end
                end
                if bestVeh and bestSpot then
                    local sameHunt = prevVehId == bestVeh.id and prevSquadKey == squadKey
                        and (prevEntity == nil or prevEntity == bestVeh.entity)
                    local nextBestDist = sameHunt and (prevBestDist or bestD) or bestD
                    local nextStallTime = sameHunt and (prevStallTime or 0.0) or 0.0
                    local nextSpotPos = sameHunt and (prevSpotPos or bestSpot) or bestSpot
                    local nextMovePos = sameHunt and (prevMovePos or me.feet) or me.feet
                    local stalled = false
                    local closed = bestD <= nextBestDist - HUNT_PROGRESS_M
                    local spotChased = false
                    if not closed and sameHunt then
                        local spotMoveSq = (bestSpot.x - nextSpotPos.x) ^ 2 + (bestSpot.z - nextSpotPos.z) ^ 2
                        local botMoveSq = (me.feet.x - nextMovePos.x) ^ 2 + (me.feet.z - nextMovePos.z) ^ 2
                        local progressSq = HUNT_PROGRESS_M * HUNT_PROGRESS_M
                        spotChased = spotMoveSq >= progressSq and botMoveSq >= progressSq
                    end
                    if closed or spotChased then
                        nextBestDist = bestD
                        nextStallTime = 0.0
                        nextSpotPos = bestSpot
                        nextMovePos = me.feet
                    elseif sameHunt and nextStallTime >= HUNT_STALL_S then
                        stalled = true
                        markHuntSkipped(s, bestVeh.id, bestVeh.entity)
                        Stats.Add("rocketHuntStalls")
                    end
                    if not stalled and claimSquadSlot(team, bestVeh.id, squadKey, botId, bot.player, soldier, true) then
                        if prevVehId and (prevVehId ~= bestVeh.id or prevSquadKey ~= squadKey) then
                            releaseSquadMember(team, prevVehId, prevSquadKey, botId)
                        end
                        s.hunt = bestSpot
                        s.huntVehId = bestVeh.id
                        s.huntEntity = bestVeh.entity
                        s.huntSquadKey = squadKey
                        s.huntBestDist = nextBestDist
                        s.huntStallTime = nextStallTime
                        s.huntSpotPos = nextSpotPos
                        s.huntMovePos = nextMovePos
                        -- Too near to see it round a house or fire: back off along the line from it.
                        if bestD < HUNT_BACK then
                            local away = math.max(bestD, 0.5)
                            s.hunt = bestSpot + vector.create((me.feet.x - bestSpot.x) / away * HUNT_BACK_TO, 0,
                                (me.feet.z - bestSpot.z) / away * HUNT_BACK_TO)
                        end
                        if not wasHunting then
                            Stats.Add("rocketHunts")
                            if not bestSpotted then
                                Stats.Add("rocketHuntsUnspotted")
                            end
                            Log.Limited("rocket hunt", string.format("%s hunting %s enemy armour %.0f m away with its launcher",
                                bot.name, bestSpotted and "spotted" or "nearby", bestD))
                        end
                    end
                end
                if not s.hunt and prevVehId and prevSquadKey ~= nil then
                    releaseSquadMember(team, prevVehId, prevSquadKey, botId)
                    s.huntBestDist = nil
                    s.huntStallTime = nil
                    s.huntSpotPos = nil
                    s.huntMovePos = nil
                end
                s.hunting = s.hunt ~= nil
            else
                if prevVehId and prevSquadKey ~= nil then
                    releaseSquadMember(team, prevVehId, prevSquadKey, botId)
                end
                s.huntBestDist = nil
                s.huntStallTime = nil
                s.huntSpotPos = nil
                s.huntMovePos = nil
                s.hunting = false
            end
        end
    end
    if s.hunt then
        s.huntStallTime = (s.huntStallTime or 0.0) + deltaTime
        return "navigate", s.hunt, true
    end
    return nil
end

return AntiTank
