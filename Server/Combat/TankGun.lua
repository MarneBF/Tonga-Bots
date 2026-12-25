-- A vehicle crew's guns: target choice, aim and fire for the driver's main gun and for gunner seats (mounted MGs).
-- Aim goes through input:SetVehicleAim as a human's turret camera sends it: hull-relative radians, yaw 0 = hull front.
-- The main gun aims with the engine's aim-at from the seat, moves at a turret's rate within its limits, fires once laid
-- with a clear line, and the tank stops for its target until it has had no shot for DRIVE_ON_AFTER s.

local Behavior = require('../Behavior')
local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Vehicles = require('../Vehicles')
local Perception = require('Perception')
local ArmourHits = require('ArmourHits')

local TankGun = {}

local getBot = nil -- player -> Bot (TankGun.Install)

function TankGun.Install(findBot)
    getBot = findBot
end

-- Each crew's last shot: player id -> { at, target (position), d, name, vehicle, shooter }, matched with where its
-- blast landed (Health:WorldDamage).
local shots = {}
local SHOT_WINDOW = 4.0
local HIT_RADIUS = 5.0

-- Soldier damage lately: { position, giverId, giverTeam, at } - who hit a crew.
local recentDamage = {}

-- Soldier:Damage (Combat's hook): where a soldier was hit, and by whom.
function TankGun.NoteDamage(position, giver)
    if not giver or not position then
        return
    end
    table.insert(recentDamage, { position = position, giverId = giver.id, giverTeam = giver.teamId, at = Clock.now })
    if #recentDamage > 32 then
        table.remove(recentDamage, 1)
    end
end

-- Health:WorldDamage (TONGA): a bot crew's shell going off on anything but a soldier - within HIT_RADIUS of its target a
-- hit, else a miss, with how far off and how high / low. One per shot (a shell's blast damages several parts at once).
function TankGun.OnWorldDamage(position, damage, giver)
    Stats.Add("worldDamageEvents")
    if giver and giver.inVehicle then
        Stats.Add("worldDamageFromVehicles")
    end
    local shot = giver and shots[giver.id]
    -- (Not by isExplosion: that bit marks client hit reports. Damage at the tank itself is its own driving into things.)
    if not shot or Clock.now - shot.at > SHOT_WINDOW
        or math.sqrt((position.x - shot.from.x) ^ 2 + (position.z - shot.from.z) ^ 2) < 8 then
        return
    end
    shots[giver.id] = nil
    local off = math.sqrt((position.x - shot.target.x) ^ 2 + (position.z - shot.target.z) ^ 2)
    local hit = off < HIT_RADIUS
    Stats.Add(hit and "tankShellNear" or "tankShellMissed")
    Log.Limited("tank shell landed", string.format("%s's shell at %s%s (%.0f m) landed %.1f m from it, %.1f m %s its feet, %.0f damage, %.2f s after firing%s",
        shot.shooter, shot.name, shot.vehicle and " (armour)" or "", shot.d, off, math.abs(position.y - shot.target.y),
        position.y >= shot.target.y and "above" or "below", damage, Clock.now - shot.at, hit and " - HIT" or ""))
end

-- A crew's shell hit a soldier (Combat's soldier damage): its shot is settled.
function TankGun.OnSoldierHit(giver)
    if giver and shots[giver.id] then
        shots[giver.id] = nil
        Stats.Add("tankShellNear")
    end
end

local mountLimitsCache = {}
local aaGunCache = {}
local heavyAAGunCache = {}
local cannonEmplacementCache = {}
local stationaryTypeCache = {}
local emplacementForward = {} -- stationary emplacement uniqueId -> initial fixed base forward vector

function TankGun.Reset()
    shots = {}
    recentDamage = {}
    mountLimitsCache = {}
    aaGunCache = {}
    heavyAAGunCache = {}
    cannonEmplacementCache = {}
    stationaryTypeCache = {}
    emplacementForward = {}
end

local SOLDIER_RANGE, ARMOUR_RANGE = 150.0, 250.0  -- targeting, and the main gun's fire
local STOP_SOLDIER, STOP_ARMOUR = 120.0, 200.0    -- the hull stops for a target this close
local GUNNER_FIRE_RANGE = 120.0
local STATIONARY_MG_RANGE = 115.0   -- active suppression range for stationary HMGs
local STATIONARY_PRONE_SPOT_RANGE = 90.0 -- prone soldiers beyond this range are not spotted by stationary HMGs unless firing
-- Gunner team safety: no fire while a teammate or a team-crewed vehicle is near the line to the target, and on a new
-- target none until the gun could have swung onto it.
local GUNNER_TEAM_RADIUS = 1.5      -- metres from the line a teammate holds the fire (the MG's spread on top of a body)
local GUNNER_VEHICLE_RADIUS = 3.5   -- ... a vehicle the team crews
local GUNNER_TRAVERSE = 1.15        -- rad/s assumed traverse for reaction timing (heavy tripod / pintle mount)
local GUNNER_YAW_RATE = 1.20        -- rad/s slewing speed for vehicle MGs
local GUNNER_PITCH_RATE = 0.70
local STATIONARY_YAW_RATE = 1.00    -- rad/s heavy tripod/bunker HMG traverse speed
local STATIONARY_PITCH_RATE = 0.60
local GUNNER_PICK_INTERVAL = 0.50   -- s between gunner target re-picks
local GUNNER_LEAD_SCALE = 0.72      -- partial lead factor on moving infantry
local GUNNER_WOBBLE_BASE = 0.013    -- rad base aim wander for vehicle MGs
local STATIONARY_WOBBLE_BASE = 0.015 -- rad base aim wander for stationary HMGs
local GUNNER_WOBBLE_RANGE_MAX = 0.012 -- extra rad wander added at long range (>= 100 m)
local GUNNER_BURST_MIN = 2.2        -- s minimum MG burst length
local GUNNER_BURST_VAR = 1.2        -- s random extra burst length (2.2-3.4 s total)
local GUNNER_PAUSE_MIN = 0.40       -- s minimum pause between MG bursts
local GUNNER_PAUSE_VAR = 0.35       -- s random extra pause (0.40-0.75 s total)
local GUNNER_WOBBLE_EVERY = 0.40    -- s minimum between new wobble goals
local GUNNER_WOBBLE_EVERY_VAR = 0.35 -- s random extra time between new wobble goals
local GUNNER_WOBBLE_NEAR = 25.0     -- m up to which the wobble has no range part
local GUNNER_WOBBLE_RAMP = 75.0     -- m over which the range part grows to GUNNER_WOBBLE_RANGE_MAX (full at 100 m)
local GUNNER_WOBBLE_FIRING = 1.25   -- wobble multiplier during a burst
local GUNNER_WOBBLE_PITCH = 0.70    -- pitch wobble as a share of the yaw wobble
local GUNNER_RECOIL_CLIMB = 0.003   -- rad added to the pitch goal during a burst
local GUNNER_WOBBLE_SMOOTH = 4.5    -- 1/s rate the wobble follows its goal
local GUNNER_REACT_BASE = 0.50      -- s reaction to a new target, vehicle MG
local STATIONARY_REACT_BASE = 0.70  -- s reaction to a new target, stationary HMG
local GUNNER_REACT_VAR = 0.45       -- s random extra reaction
local GUNNER_REACT_PER_100M = 0.50  -- s extra reaction per 100 m to the target
local GUNNER_ON_AIM = 0.14          -- rad between the sent and the wanted aim (yaw and pitch) under which the MG fires
local GUNNER_LINE_EVERY = 0.2       -- the line is checked this often
local GUNNER_LINE_HEIGHT = 2.5      -- metres above or below the line a teammate still counts as in it
local GUNNER_PAST = 15.0            -- ... and this far past the target
local GUNNER_CONE = 0.1             -- ... and the radius grows this much per metre out (about 6 deg)
-- Main gun: no shell while a teammate is near its line or within SHELL_BLAST_RADIUS of where it lands.
local SHELL_LINE_RADIUS = 2.5
local SHELL_BLAST_RADIUS = 8.0
local SHELL_MIN_RANGE = 12.0        -- minimum range for main-gun shells to avoid self-blast on crew
local GUNNER_MOUNT = 1.0            -- the line starts this far over the seat (the mounted gun, not the eye)
local GUN_HEIGHT = 2.0
local TOWABLE_GUN_HEIGHT = 1.0      -- 6-Pounder / Pak 40 barrel height above vehicle origin (~1 m vs 2 m tank turret)
local EYE_HEIGHT = 1.6
local SHELL_SPEED = 300.0
local GRAVITY = 9.81
local MIN_PITCH, MAX_PITCH = -0.2618, 0.3491
local YAW_RATE, PITCH_RATE = 1.0, 0.5
local ON_AIM = 0.01
local SETTLE = 0.35
local KEEP_TARGET = 4.0
-- A crew picks its target this often, sight-checking at most PICK_SIGHT_CHECKS candidates (raycasts are costly);
-- between picks it follows the last one.
local PICK_INTERVAL = 0.25
local PICK_SIGHT_CHECKS = 4
local ATTACKER_TIME = 8.0
local DRIVE_ON_AFTER = 6.0

local FIXED_TRAVERSE = 0.2094 -- a fixed gun's own traverse, +-12 deg (Churchill Gun Carrier)

-- Anti-air targeting and 3D ballistic lead (stationary/towable AA emplacements and mobile AA tanks).
-- Accuracy ramps smoothly from far to near: wide flak bursts at 350-450 m, tighter tracking at or under 110 m.
local AA_ENGAGE_RANGE = 450.0         -- m 3D max engagement range
local AA_BELOW_MARGIN = 20.0          -- m max target altitude drop below gun
local AA_DEFAULT_SPEED = 700.0        -- m/s fallback AA cannon muzzle speed
local AA_MIN_GUN_SPEED = 200.0        -- m/s minimum valid weapon speed from GetWeapons
local AA_MAX_PLANE_SPEED = 220.0      -- m/s sanity clamp on raw aircraft velocity sample
local AA_MAX_FLIGHT_TIME = 1.2        -- s max ballistic lead flight time
local AA_VEL_SMOOTH = 5.0             -- 1/s aircraft velocity EMA rate
local AA_LEAD_NEAR = 0.88             -- lead fraction at close range (<= AA_WOBBLE_NEAR)
local AA_LEAD_FAR = 0.65              -- lead fraction at max range (AA_ENGAGE_RANGE)
local AA_YAW_RATE = 1.15              -- rad/s turret/mount yaw slew limit
local AA_PITCH_RATE = 0.85            -- rad/s turret/mount pitch slew limit
local AA_ON_AIM = 0.12                -- rad fire-cone tolerance to start firing at an aircraft
local AA_FIRE_OFF_AIM = 0.22          -- rad hysteresis cone to keep an active AA burst firing through wobble
local AA_HEAVY_RELOAD_MIN = 2.40      -- s minimum reload cooldown between heavy single-shot AA shells (Type 10)
local AA_HEAVY_RELOAD_VAR = 0.60      -- s random extra reload spacing for heavy single-shot AA (2.4-3.0 s)
local AA_PICK_INTERVAL = 0.35         -- s aircraft target re-pick period
local AA_PICK_SIGHT_CHECKS = 3        -- max sky sightline raycasts per pick
local AA_LINE_EVERY = 0.30            -- s periodic sky sightline and friendly-plane check
local AA_LOST_TIME = 3.0              -- s blocked or out-of-arc timeout before dropping lock
local AA_TARGET_CLEARANCE = 18.0      -- m sky sight ray stop margin short of aircraft
local AA_RAY_START_OUT = 2.5          -- m ray start offset outside gun geometry
local AA_GUN_HEIGHT = 2.0             -- m approximate barrel origin height above mount
local AA_FRIENDLY_PLANE_RADIUS = 16.0 -- m clearance around friendly planes near line of fire
local AA_KEEP_BONUS = 120.0           -- m score bonus to keep current aircraft lock
local AA_ATTACKER_BONUS = 1000.0      -- m score bonus for an aircraft that recently damaged us
local AA_REACT_BASE = 1.00            -- s base reaction delay on new aircraft lock
local AA_REACT_VAR = 0.80             -- s random reaction jitter on new aircraft lock
local AA_REACT_RANGE = 0.60           -- s extra reaction delay scaled by range fraction
local AA_WOBBLE_NEAR = 110.0          -- m range below which aim spread stays at AA_WOBBLE_BASE
local AA_WOBBLE_RAMP = 340.0          -- m distance span over which spread ramps to full (450 m)
local AA_WOBBLE_BASE = 0.030          -- rad aim spread at close range
local AA_WOBBLE_RANGE_MAX = 0.090     -- rad extra aim spread added at max range
local AA_WOBBLE_FIRING = 1.30         -- spread multiplier while firing a burst
local AA_WOBBLE_EVERY = 0.25          -- s base interval between wobble goal picks
local AA_WOBBLE_EVERY_VAR = 0.20      -- s random jitter on wobble goal interval
local AA_WOBBLE_SMOOTH = 5.0          -- 1/s wobble EMA follow rate
local AA_BURST_MIN = 0.90             -- s minimum AA burst length
local AA_BURST_VAR = 0.80             -- s random extra AA burst length (0.9-1.7 s)
local AA_PAUSE_MIN = 1.30             -- s minimum cooling pause between AA bursts
local AA_PAUSE_VAR = 0.90             -- s random extra cooling pause (1.3-2.2 s)
local AA_PITCH_MARGIN = 0.03          -- rad elevation arc tolerance
local AA_GUN_REREAD = 5.0             -- s interval to retry reading AA ballistics if low tier
local AA_GROUND_DEFEND_RANGE = 150.0  -- m max range to prioritize a recent ground attacker over aircraft
local AA_HULL_STOP_RANGE = 250.0      -- m max aircraft range at which an AA tank halts its hull to fire

local TWO_PI = 2 * math.pi

-- A casemate (fixed-gun, no turret) vehicle: true and the barrel's yaw off the hull's front (the Archer fires backward).
local function fixedGun(typeName)
    typeName = typeName or ""
    if typeName:find("VEH_Tank_Archer", 1, true) then
        return true, math.pi
    end
    for _, name in ipairs({ "VEH_Tank_StugIV", "VEH_Tank_ChurchillGunCarrier", "VEH_Tank_Sturmtiger", "VEH_Tank_GrilleH",
        "VEH_Tank_Hummel", "VEH_Tank_Bishop" }) do
        if typeName:find(name, 1, true) then
            return true, 0.0
        end
    end
    return false, 0.0
end

local function wrapPi(angle)
    angle = math.fmod(angle + math.pi, TWO_PI)
    if angle < 0 then
        angle += TWO_PI
    end
    return angle - math.pi
end

-- Physical traverse and elevation limits (radians, hull-relative) for known restricted stationary/towable emplacements
-- so SetVehicleAim does not twist a tripod MG or AT shield past its mount stops. Unmatched emplacements default to
-- full 360 deg yaw. Cached per vehicle type name to avoid per-tick string scans.
local function mountLimits(typeName)
    local key = typeName or ""
    local cached = mountLimitsCache[key]
    if cached then
        return cached[1], cached[2], cached[3]
    end
    local lower = key:lower()
    local maxYaw, minPitch, maxPitch = math.pi, -0.32, 0.85
    if lower:find("_aa_", 1, true) or lower:find("bofors", 1, true) or lower:find("flak", 1, true)
        or lower:find("type10", 1, true) or lower:find("coastal", 1, true)
        or lower:find("valentineaa", 1, true) or lower:find("wirbelwind", 1, true) or lower:find("ostwind", 1, true) then
        maxYaw, minPitch, maxPitch = math.pi, -0.18, 1.25 -- 360 deg yaw, -10..+72 deg pitch
    elseif lower:find("pak40", 1, true) or lower:find("6pounder", 1, true) then
        maxYaw, minPitch, maxPitch = 0.35, -0.18, 0.28 -- +-20 deg yaw (inside shield stop), -10..+16 deg pitch
    elseif lower:find("_mg_", 1, true) or lower:find("mg34", 1, true) or lower:find("vickers", 1, true)
        or lower:find("browning", 1, true) or lower:find("type93", 1, true) or lower:find("hmg", 1, true) then
        maxYaw, minPitch, maxPitch = 0.90, -0.32, 0.45 -- +-52 deg yaw, -18..+26 deg pitch (tripod/bunker HMG & MG)
    end
    mountLimitsCache[key] = { maxYaw, minPitch, maxPitch }
    return maxYaw, minPitch, maxPitch
end

local function isAAGun(typeName)
    if not typeName or typeName == "" or typeName == "?" then
        return false
    end
    local cached = aaGunCache[typeName]
    if cached ~= nil then
        return cached
    end
    local l = typeName:lower()
    local res = l:find("_aa_", 1, true) ~= nil or l:find("bofors", 1, true) ~= nil or l:find("flak", 1, true) ~= nil
        or l:find("type10", 1, true) ~= nil or l:find("wirbelwind", 1, true) ~= nil
        or l:find("ostwind", 1, true) ~= nil or l:find("valentineaa", 1, true) ~= nil
    aaGunCache[typeName] = res
    return res
end

TankGun.IsAAGun = isAAGun

-- Heavy single-shot dual-purpose AA/coastal cannons (Type 10 120mm): no autocannon overheat pause, uses shell main-gun vs ground.
local function isHeavyAAGun(typeName)
    if not typeName or typeName == "" or typeName == "?" then
        return false
    end
    local cached = heavyAAGunCache[typeName]
    if cached ~= nil then
        return cached
    end
    local l = typeName:lower()
    local res = l:find("type10", 1, true) ~= nil or l:find("coastal", 1, true) ~= nil
    heavyAAGunCache[typeName] = res
    return res
end

-- Heavy cannon emplacements (stationary/towable AT cannons and dual-purpose Type 10) that use TankGun's main-gun shell path.
-- Towable automatic AA guns (Bofors / Flak 38) stay on the rapid-fire gunner path for ground targets.
local function isCannonEmplacement(typeName)
    if not typeName or typeName == "" or typeName == "?" then
        return false
    end
    local cached = cannonEmplacementCache[typeName]
    if cached ~= nil then
        return cached
    end
    local l = typeName:lower()
    local res = isHeavyAAGun(typeName)
        or l:find("pak40", 1, true) ~= nil or l:find("6pounder", 1, true) ~= nil
        or (l:find("/veh_towable_", 1, true) ~= nil and not isAAGun(typeName))
    cannonEmplacementCache[typeName] = res
    return res
end

TankGun.IsCannonEmplacement = isCannonEmplacement

local function isStationaryType(typeName)
    if not typeName or typeName == "" or typeName == "?" then
        return false
    end
    local cached = stationaryTypeCache[typeName]
    if cached ~= nil then
        return cached
    end
    local res = typeName:lower():find("/veh_stationary_", 1, true) ~= nil
    stationaryTypeCache[typeName] = res
    return res
end

-- Frozen base forward for bolted-down stationary emplacements so mount arc checks never drift if the entity transform turns.
local function fixedBaseForward(v)
    if not v or not v.forward then
        return nil
    end
    if isStationaryType(v.type) then
        local cached = emplacementForward[v.id]
        if cached then
            return cached
        end
        local f = v.forward
        if f.x * f.x + f.z * f.z >= 1e-6 then
            local copy = vector.create(f.x, f.y, f.z)
            emplacementForward[v.id] = copy
            return copy
        end
    end
    return v.forward
end

-- Pitch of world direction (ex, ey, ez) relative to the base transform (or hull forward vector if no full transform).
-- Accounts for hull pitch along the aim azimuth (cos(relYaw)) AND hull roll (via transform.up) so aiming sideways
-- or backward (e.g. rotated turret or Archer) on a slope stays accurate.
local function hullRelativePitch(ex, ey, ez, eh, relYaw, forward, transform)
    if transform and transform.up then
        local up = transform.up
        local dLen = math.sqrt(ex * ex + ey * ey + ez * ez)
        if dLen > 1e-3 and up.y > 0.1 then
            return math.asin(math.clamp((ex * up.x + ey * up.y + ez * up.z) / dLen, -1.0, 1.0))
        end
    end
    local fLen = math.sqrt(forward.x * forward.x + forward.z * forward.z)
    local hullPitch = fLen > 1e-3 and math.atan2(forward.y, fLen) or 0.0
    return math.atan2(ey, eh) - hullPitch * math.cos(relYaw)
end

-- True when playerId currently occupies any seat of vehicle entity.
local function vehicleHasPlayer(vehicle, playerId)
    if not playerId or not vehicle or not vehicle.isValid then
        return false
    end
    local count = vehicle.entryCount or 0
    for seat = 0, count - 1 do
        local p = vehicle:GetPlayerInEntry(seat)
        if p and p.id == playerId then
            return true
        end
    end
    return false
end

-- True when `targetPos` lies within `maxYaw` and `[minPitch, maxPitch]` of the emplacement's fixed base `v.forward`.
local function withinMountArc(v, me, targetPos, maxYaw, minPitch, maxPitch)
    local fwd = fixedBaseForward(v)
    if not fwd then
        return true
    end
    local fLen = math.sqrt(fwd.x * fwd.x + fwd.z * fwd.z)
    if fLen < 1e-3 then
        return true
    end
    local ex, ez = targetPos.x - me.x, targetPos.z - me.z
    local eh = math.max(math.sqrt(ex * ex + ez * ez), 0.5)
    local hullYaw = math.atan2(fwd.x, fwd.z)
    local relYaw = wrapPi(math.atan2(ex, ez) - hullYaw)
    if maxYaw < math.pi - 0.01 and math.abs(relYaw) > maxYaw then
        return false
    end
    local ey = (targetPos.y + 1.0) - (me.y + EYE_HEIGHT)
    local vt = v.entity and v.entity.isValid and v.entity.transform or nil
    local relPitch = hullRelativePitch(ex, ey, ez, eh, relYaw, fwd, vt)
    return relPitch >= minPitch - 0.05 and relPitch <= maxPitch + 0.05
end

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
end

-- The gun's state for this crew (reset with the trip).
local function stateOf(bot)
    local g = bot.tankGun
    if not g then
        g = { yaw = 0.0, pitch = 0.0, onAim = 0.0, fireTimer = 0.0, target = nil, engagedId = nil, targetSince = -1e9,
            fightBlocked = 0.0, pitchBlocked = false, attackerId = nil, attackerTimer = 0.0, reaction = 0.0, logTimer = 0.0 }
        bot.tankGun = g
    end
    return g
end

function TankGun.Forget(bot)
    if bot.tankGun then
        bot.input:ClearVehicleAim()
        bot.tankGun = nil
    end
end

-- The main gun's shell for this vehicle: { speed, gravity, tier } (looked up again every 2 s until tier 3).
local function readShell(bot, v, g, deltaTime)
    g.shellTimer = (g.shellTimer or 0) - deltaTime
    -- (Again every 2 s until the gun shows a barrel: a barrel can appear only after ~20 s, and until then the
    -- fastest explosive round may be another loadout's gun.)
    if g.shellVehicle ~= v.id then
        g.shellVehicle, g.shell, g.shellTimer = v.id, nil, 0.0
    end
    if g.shell and (g.shell.tier == 3 or g.shellTimer > 0) then
        return
    end
    g.shellTimer = 2.0
    if not (v.entity and v.entity.isValid) then
        g.shell = g.shell or { speed = SHELL_SPEED, gravity = GRAVITY, tier = 0 }
        return
    end
    local best, bestTier, count = nil, -1, 0
    local raw = {}
    for _, gun in ipairs(v.entity:GetWeapons()) do
        count += 1
        table.insert(raw, string.format("%.0f%s%s w%s t[%s] f[%s]", gun.speed or 0, gun.explosive and "E" or "", gun.position and "B" or "",
            tostring(gun.hasWeapon), gun.rawTrans and string.format("%.1f %.1f %.1f", gun.rawTrans.x, gun.rawTrans.y, gun.rawTrans.z) or "-",
            gun.rawForward and string.format("%.2f %.2f %.2f", gun.rawForward.x, gun.rawForward.y, gun.rawForward.z) or "-"))
        if gun.speed and gun.speed >= 50 then
            local shell = gun.explosive and gun.speed >= 140
            local tier = shell and (gun.position and 3 or 2) or 1
            if tier > bestTier or (tier == bestTier and gun.speed > best.speed) then
                best, bestTier = gun, tier
            end
        end
    end
    Log.Limited("tank guns", string.format("%s's %s at [%.1f, %.1f, %.1f], guns: %s", bot.name, (v.type or "?"):match("[^/]+$") or "?",
        v.position.x, v.position.y, v.position.z, table.concat(raw, " | ")))
    local before = g.shell
    g.shell = best and { speed = best.speed, gravity = best.gravity or GRAVITY, tier = bestTier }
        or { speed = SHELL_SPEED, gravity = GRAVITY, tier = 0 }
    if before and before.tier == g.shell.tier and before.speed == g.shell.speed then
        return
    end
    Log.Limited("tank shell", string.format("%s in %s: shell %s - %.0f m/s, gravity %.2f (%s, tier %d of %d gun(s))", bot.name,
        (v.type or "?"):match("[^/]+$") or "?", best and "read" or "NOT read, assumed", g.shell.speed, g.shell.gravity,
        best and (best.explosive and "explosive" or "not explosive") or "-", bestTier, count))
end

-- A seat's own gun (vehicle:GetWeapons): the not-explosive one whose barrel is nearest the seat, else the first
-- not-explosive one over 100 m/s - { speed, gravity }, or nil.
function TankGun.SeatGun(entity, me)
    if not (entity and entity.isValid) then
        return nil
    end
    local best, bestD, first = nil, 1e9, nil
    for _, gun in ipairs(entity:GetWeapons()) do
        if not gun.explosive and gun.speed and gun.speed > 100 then
            first = first or gun
            if gun.position then
                local d = vector.magnitude(gun.position - me)
                if d < bestD then
                    best, bestD = gun, d
                end
            end
        end
    end
    local gun = best or first
    return gun and { speed = gun.speed, gravity = gun.gravity or GRAVITY } or nil
end

-- Sight from a vehicle's gun: turret height a few metres out to the target's upper hull / chest, ignoring a hit in the
-- last 5 m / 1 m (the target itself). Under 6 m: clear.
local function vehicleSightClear(from, to, targetIsVehicle)
    local dx, dz = to.x - from.x, to.z - from.z
    local length = math.sqrt(dx * dx + dz * dz)
    if length < 6 then
        return true
    end
    local out = math.min(3.5, length * 0.25) / length
    local start = vector.create(from.x + dx * out, from.y + 2.4, from.z + dz * out)
    local finish = vector.create(to.x, to.y + (targetIsVehicle and 1.8 or 1.2), to.z)
    Stats.Add("tankSightChecks")
    local fraction = Perception.SightFraction(start, finish)
    if fraction > 1 then
        return true
    end
    return (1 - fraction) * vector.magnitude(finish - start) < (targetIsVehicle and 5.0 or 1.0)
end

-- Whether a teammate on foot or a vehicle its team crews is near the line `from` -> `to` (and GUNNER_PAST m beyond):
-- the blocker's name, else nil. A shape test, not a ray - a gunner's ray starts inside its own hull.
local function teamInLine(bot, v, from, to, alive, radius)
    radius = radius or GUNNER_TEAM_RADIUS
    local team = bot.player.teamId
    local dx, dy, dz = to.x - from.x, to.y - from.y, to.z - from.z
    local flatSq = math.max(dx * dx + dz * dz, 1e-4)
    -- (A cylinder, not a sphere: the line starts high on the vehicle and passes over teammates near the gun.)
    local beyond = 1.0 + GUNNER_PAST / math.sqrt(flatSq)
    local function near(p, radius)
        local ox, oy, oz = p.x - from.x, p.y - from.y, p.z - from.z
        local t = (ox * dx + oz * dz) / flatSq
        if t <= 0.0 or t >= beyond then
            return false
        end
        local px, pz = ox - dx * t, oz - dz * t
        -- (A cone, not a tube: spread and turret lag put rounds metres to the side far out.)
        local r = math.max(radius, math.sqrt(flatSq) * t * GUNNER_CONE)
        return px * px + pz * pz < r * r and math.abs(oy - dy * t) < GUNNER_LINE_HEIGHT
    end
    for _, entry in ipairs(alive) do
        if entry.team == team and entry.id ~= bot.player.id and not entry.inVehicle
            and near(entry.position + vector.create(0, 1.0, 0), radius) then
            return tostring(entry.player.name)
        end
    end
    for _, entry in ipairs(Perception.Downed()) do
        if entry.team == team and near(entry.position + vector.create(0, 0.3, 0), radius) then
            return tostring(entry.player.name) .. " (downed)"
        end
    end
    for _, other in ipairs(Vehicles.List()) do
        if other.id ~= v.id and other.crewTeam == team and near(other.position + vector.create(0, 1.0, 0), GUNNER_VEHICLE_RADIUS) then
            return (other.type or "?"):match("[^/]+$") or "a vehicle"
        end
    end
    return nil
end

-- A living or revivable downed teammate on foot within SHELL_BLAST_RADIUS of where a main-gun shell lands.
-- Excludes crew inside vehicles (including our own tank gunners).
local function teamNearBlast(bot, at, alive)
    local team = bot.player.teamId
    local function close(p)
        return (p.x - at.x) ^ 2 + (p.z - at.z) ^ 2 < SHELL_BLAST_RADIUS * SHELL_BLAST_RADIUS and math.abs(p.y - at.y) < 4
    end
    for _, entry in ipairs(alive) do
        if entry.team == team and entry.id ~= bot.player.id and not entry.inVehicle and close(entry.position) then
            return tostring(entry.player.name)
        end
    end
    for _, entry in ipairs(Perception.Downed()) do
        if entry.team == team and close(entry.position) then
            return tostring(entry.player.name) .. " (downed)"
        end
    end
    return nil
end

-- This think's target: { id, position (a soldier's feet / a vehicle's origin), vehicle, name, d } or nil.
local function pickTarget(bot, v, g, alive, me, mainGun, fixedMount)
    local team = bot.player.teamId
    local maxYaw, minPitch, maxPitch = math.pi, -1.2, 1.2
    if fixedMount then
        maxYaw, minPitch, maxPitch = mountLimits(v.type)
    end
    local maxSoldierRange = mainGun and SOLDIER_RANGE or (fixedMount and STATIONARY_MG_RANGE or GUNNER_FIRE_RANGE)
    local candidates = {}
    for _, entry in ipairs(alive) do
        if entry.team ~= team and (entry.team == 1 or entry.team == 2) and not entry.inVehicle then
            local d = flat(me, entry.position)
            local isProne = CharacterPoseType ~= nil and entry.pose == CharacterPoseType.CharacterPoseType_Prone
            local isAttacker = g.attackerTimer > 0 and entry.id == g.attackerId
            -- Stationary HMGs do not spot silent prone soldiers beyond STATIONARY_PRONE_SPOT_RANGE.
            local proneHidden = (not mainGun) and fixedMount and isProne and d > STATIONARY_PRONE_SPOT_RANGE and not isAttacker and not entry.firing
            local tooClose = mainGun and fixedMount and flat(v.position, entry.position) < SHELL_MIN_RANGE
            if not proneHidden and not tooClose and d <= maxSoldierRange
                and (not fixedMount or withinMountArc(v, me, entry.position, maxYaw, minPitch, maxPitch)) then
                table.insert(candidates, { id = entry.id, position = entry.position, vehicle = false, d = d, name = entry.player.name,
                    player = entry.player, pose = entry.pose })
            end
        end
    end
    if mainGun then
        local targetTransports = isHeavyAAGun(v.type)
        for _, other in ipairs(Vehicles.List()) do
            local validVeh = other.armour or (targetTransports and other.groundHull)
            if other.id ~= v.id and validVeh and other.crewTeam ~= team and (other.crewTeam == 1 or other.crewTeam == 2) then
                local d = flat(me, other.position)
                local tooClose = fixedMount and flat(v.position, other.position) < SHELL_MIN_RANGE
                if not tooClose and d <= ARMOUR_RANGE and (not fixedMount or withinMountArc(v, me, other.position, maxYaw, minPitch, maxPitch)) then
                    local isAttacker = g.attackerTimer > 0 and vehicleHasPlayer(other.entity, g.attackerId)
                    table.insert(candidates, { id = "v" .. tostring(other.id), position = other.position, vehicle = true, d = d,
                        name = (other.type or "?"):match("[^/]+$") or "?", vehicleId = other.id, isAttacker = isAttacker })
                end
            end
        end
    end
    for _, c in ipairs(candidates) do
        local attacker = g.attackerTimer > 0 and (c.id == g.attackerId or c.isAttacker == true)
        local current = c.id == g.engagedId
        local keep = current and mainGun and Clock.now - g.targetSince < KEEP_TARGET
        local headStart = current and (mainGun and math.max(15, c.d * 0.3) or 15) or 0
        c.score = attacker and -1000 or keep and -500 or ((mainGun and c.vehicle) and c.d * 0.4 or c.d) - headStart
    end
    -- (The best score that is seen: in score order the first one in sight is it.)
    table.sort(candidates, function(a, b) return a.score < b.score end)
    local eye = me + vector.create(0, EYE_HEIGHT, 0)
    for i, c in ipairs(candidates) do
        if i > PICK_SIGHT_CHECKS then
            break
        end
        local chestH = (not c.vehicle and c.pose) and Perception.ChestHeight(c.pose) or 1.0
        local chest = c.position + vector.create(0, chestH, 0)
        if not Perception.IsSmokeBetween(eye, chest) then
            local seen
            if mainGun then
                seen = vehicleSightClear(v.position, c.position, c.vehicle)
            else
                Stats.Add("tankSightChecks")
                seen = not Perception.IsSightBlocked(eye, chest)
            end
            if seen then
                return c
            end
        end
    end
    return nil
end

-- Reads an AA gun's muzzle speed and gravity from GetWeapons (preferring explosive AA cannons).
local function readAAGun(bot, v, g, deltaTime)
    g.aaGunTimer = (g.aaGunTimer or 0.0) - deltaTime
    if g.aaGunVehicle ~= v.id then
        g.aaGunVehicle, g.aaGun, g.aaGunTimer = v.id, nil, 0.0
    end
    if g.aaGun and (g.aaGun.tier == 3 or g.aaGunTimer > 0.0) then
        return
    end
    g.aaGunTimer = AA_GUN_REREAD
    if not (v.entity and v.entity.isValid) then
        g.aaGun = g.aaGun or { speed = AA_DEFAULT_SPEED, gravity = GRAVITY, tier = 0 }
        return
    end
    local best, bestTier = nil, -1
    for _, gun in ipairs(v.entity:GetWeapons()) do
        if gun.speed and gun.speed >= AA_MIN_GUN_SPEED then
            local tier = gun.explosive and (gun.position and 3 or 2) or 1
            if tier > bestTier or (tier == bestTier and gun.speed > best.speed) then
                best, bestTier = gun, tier
            end
        end
    end
    local before = g.aaGun
    g.aaGun = best and { speed = best.speed, gravity = best.gravity or GRAVITY, tier = bestTier }
        or { speed = AA_DEFAULT_SPEED, gravity = GRAVITY, tier = 0 }
    if before and before.tier == g.aaGun.tier and before.speed == g.aaGun.speed then
        return
    end
    Log.Limited("aa gun", string.format("%s in %s: AA shell %s - %.0f m/s, gravity %.2f (tier %d)", bot.name,
        (v.type or "?"):match("[^/]+$") or "?", best and "read" or "assumed", g.aaGun.speed, g.aaGun.gravity, bestTier))
end

-- Clear sky sightline from gun origin toward `targetPos`, stopping AA_TARGET_CLEARANCE short of the aircraft.
local function airSightClear(gunPos, targetPos)
    local dx, dy, dz = targetPos.x - gunPos.x, targetPos.y - gunPos.y, targetPos.z - gunPos.z
    local dist = math.sqrt(dx * dx + dy * dy + dz * dz)
    if dist <= AA_TARGET_CLEARANCE + AA_RAY_START_OUT + 1.0 then
        return true
    end
    local inv = 1.0 / dist
    local s, e = inv * AA_RAY_START_OUT, inv * (dist - AA_TARGET_CLEARANCE)
    Stats.Add("tankSightChecks")
    return Perception.SightFraction(
        vector.create(gunPos.x + dx * s, gunPos.y + dy * s, gunPos.z + dz * s),
        vector.create(gunPos.x + dx * e, gunPos.y + dy * e, gunPos.z + dz * e)
    ) > 1
end

-- True when a friendly aircraft lies within AA_FRIENDLY_PLANE_RADIUS of the line of fire from gunPos through aimPos,
-- out to AA_ENGAGE_RANGE (flak flies on past the aim point).
local function friendlyPlaneInLine(v, team, gunPos, aimPos)
    local dx, dy, dz = aimPos.x - gunPos.x, aimPos.y - gunPos.y, aimPos.z - gunPos.z
    local lenSq = dx * dx + dy * dy + dz * dz
    if lenSq < 1e-2 then
        return false
    end
    local maxT = math.max(1.0, AA_ENGAGE_RANGE / math.sqrt(lenSq))
    local rSq = AA_FRIENDLY_PLANE_RADIUS * AA_FRIENDLY_PLANE_RADIUS
    for _, other in ipairs(Vehicles.List()) do
        if other.airplane and other.id ~= v.id and other.crewTeam == team then
            -- (Live position: the list refreshes every 0.25 s, 25-40 m of flight at plane speeds.)
            local transform = other.entity.isValid and other.entity.transform
            local p = transform and transform.trans or other.position
            local ox, oy, oz = p.x - gunPos.x, p.y - gunPos.y, p.z - gunPos.z
            local t = (ox * dx + oy * dy + oz * dz) / lenSq
            if t > 0.0 and t < maxT then
                local px, py, pz = ox - dx * t, oy - dy * t, oz - dz * t
                if px * px + py * py + pz * pz <= rSq then
                    return true
                end
            end
        end
    end
    return false
end

local function byAirScore(a, b)
    return a.score < b.score
end

-- Picks the best crewed enemy combat aircraft inside range, mount arc, and sky sightline.
local function pickAirTarget(bot, v, g, me, mMaxYaw, mMinPitch, mMaxPitch)
    local team = bot.player.teamId
    local gunPos = vector.create(me.x, me.y + AA_GUN_HEIGHT, me.z)
    local candidates = {}
    for _, other in ipairs(Vehicles.List()) do
        if other.airplane and other.entity.isValid and other.crewTeam ~= team and (other.crewTeam == 1 or other.crewTeam == 2) then
            local pilot = other.entity:GetPlayerInEntry(0)
            local t = pilot and pilot.teamId ~= team and (pilot.teamId == 1 or pilot.teamId == 2) and other.entity.transform
            local pos = t and t.trans
            if pos and pos.y >= me.y - AA_BELOW_MARGIN then
                local dist = vector.magnitude(pos - me)
                if dist <= AA_ENGAGE_RANGE and withinMountArc(v, me, pos, mMaxYaw, mMinPitch, mMaxPitch) then
                    local cid = "v" .. tostring(other.id)
                    local isAttacker = g.attackerTimer > 0 and pilot.id == g.attackerId
                    local isCurrent = g.airTarget ~= nil and g.airTarget.id == cid
                    local score = dist - (isCurrent and AA_KEEP_BONUS or 0.0) - (isAttacker and AA_ATTACKER_BONUS or 0.0)
                    table.insert(candidates, { id = cid, vehicleId = other.id, entity = other.entity, position = pos, d = dist,
                        name = (other.type or "?"):match("[^/]+$") or "plane", vehicle = true, air = true, score = score })
                end
            end
        end
    end
    if #candidates > 1 then
        table.sort(candidates, byAirScore)
    end
    for i, c in ipairs(candidates) do
        if i > AA_PICK_SIGHT_CHECKS then
            break
        end
        if airSightClear(gunPos, c.position) then
            return c
        end
    end
    return nil
end

local function clearAirLock(g)
    g.airTarget, g.airLeadId, g.airLeadPos, g.airBurstActive, g.airLostTimer = nil, nil, nil, false, 0.0
end

-- Anti-air tracking, 3D ballistic lead, and burst firing against enemy aircraft.
-- Returns (handled, stopHull, target). When no aircraft is engageable, returns (false, false, nil) so ground combat runs.
local function updateAntiAir(bot, v, g, deltaTime, me, seat, fixedMount, mMaxYaw, mMinPitch, mMaxPitch, holdFire)
    readAAGun(bot, v, g, deltaTime)
    local team = bot.player.teamId
    local target = g.airTarget
    if target then
        local pilot = target.entity and target.entity.isValid and target.entity:GetPlayerInEntry(0)
        local t = pilot and pilot.teamId ~= team and (pilot.teamId == 1 or pilot.teamId == 2) and target.entity.transform
        local pos = t and t.trans
        local dist = pos and pos.y >= me.y - AA_BELOW_MARGIN and vector.magnitude(pos - me) or nil
        if dist and dist <= AA_ENGAGE_RANGE then
            target.position, target.d = pos, dist
        else
            target = nil
            g.airPickTimer = 0.0
        end
    end
    g.airPickTimer = (g.airPickTimer or 0.0) - deltaTime
    if g.airPickTimer <= 0.0 then
        g.airPickTimer = AA_PICK_INTERVAL
        target = pickAirTarget(bot, v, g, me, mMaxYaw, mMinPitch, mMaxPitch) or target
    end
    if not target then
        clearAirLock(g)
        return false, false, nil
    end
    g.airTarget = target
    local rangeFrac = math.clamp((target.d - AA_WOBBLE_NEAR) / AA_WOBBLE_RAMP, 0.0, 1.0)
    -- 30 Hz smoothed 3D aircraft velocity from live entity transform.
    if g.airLeadId == target.id and g.airLeadPos and deltaTime > 1e-4 then
        local raw = (target.position - g.airLeadPos) / deltaTime
        if vector.magnitude(raw) < AA_MAX_PLANE_SPEED then
            local prev = g.airVel or vector.create(0, 0, 0)
            g.airVel = prev + (raw - prev) * math.min(1.0, deltaTime * AA_VEL_SMOOTH)
        end
    else
        g.airVel = vector.create(0, 0, 0)
        g.airReaction = AA_REACT_BASE + math.random() * AA_REACT_VAR + rangeFrac * AA_REACT_RANGE
        g.airBurstActive, g.airBurstTimer, g.airLineTimer, g.airBlocked, g.airLostTimer = false, 0.0, 0.0, false, 0.0
        g.engagedId = target.id
        Stats.Add("aaAirTargets")
        Log.Limited("aa target", string.format("%s in %s: tracking %s at %.0f m (alt +%.0f m)", bot.name,
            (v.type or "?"):match("[^/]+$") or "?", target.name, target.d, target.position.y - me.y))
    end
    g.airLeadId, g.airLeadPos = target.id, target.position
    local gun = g.aaGun
    local gunPos = vector.create(me.x, me.y + AA_GUN_HEIGHT, me.z)
    local shellSpeed = math.max(gun.speed, AA_MIN_GUN_SPEED)
    local vel = g.airVel or vector.create(0, 0, 0)
    local leadScale = AA_LEAD_NEAR - (AA_LEAD_NEAR - AA_LEAD_FAR) * rangeFrac
    local flight = math.min(target.d / shellSpeed, AA_MAX_FLIGHT_TIME)
    local lead1 = target.position + vel * (flight * leadScale)
    flight = math.min(vector.magnitude(lead1 - gunPos) / shellSpeed, AA_MAX_FLIGHT_TIME)
    local aimAt = target.position + vel * (flight * leadScale) + vector.create(0, 0.5 * gun.gravity * flight * flight, 0)

    -- Compute hull-relative wanted yaw/pitch. On fixedMount emplacements the seat turns with the gun, so use v.forward.
    local rawRel, rawPitch = nil, nil
    if not fixedMount then
        local nativeYaw, nativePitch = bot.player:GetVehicleAimAt(aimAt)
        if nativeYaw then
            rawRel, rawPitch = -wrapPi(nativeYaw), nativePitch
        end
    end
    if not rawRel then
        local baseT = (fixedMount and v.entity and v.entity.isValid and v.entity.transform) or seat
            or (v.entity and v.entity.isValid and v.entity.transform) or nil
        local forward = (fixedMount and fixedBaseForward(v)) or (seat and seat.forward) or v.forward
        local fLen = forward and math.sqrt(forward.x * forward.x + forward.z * forward.z) or 0.0
        if fLen < 1e-3 then
            return true, not fixedMount and target.d <= AA_HULL_STOP_RANGE, target
        end
        local ex, ez = aimAt.x - gunPos.x, aimAt.z - gunPos.z
        local eh = math.max(math.sqrt(ex * ex + ez * ez), 0.5)
        local ey = aimAt.y - gunPos.y
        rawRel = wrapPi(math.atan2(ex, ez) - math.atan2(forward.x, forward.z))
        rawPitch = hullRelativePitch(ex, ey, ez, eh, rawRel, forward, baseT)
    end
    local inArc = (mMaxYaw >= math.pi - 0.01 or math.abs(rawRel) <= mMaxYaw + 0.02)
        and rawPitch >= mMinPitch - AA_PITCH_MARGIN and rawPitch <= mMaxPitch + AA_PITCH_MARGIN
    local targetRel, targetPitch = math.clamp(rawRel, -mMaxYaw, mMaxYaw), math.clamp(rawPitch, mMinPitch, mMaxPitch)

    -- Distance-progressive wobble: wide flak bracketing at 350-450 m, tighter tracking as the plane closes in.
    g.airWobbleTimer = (g.airWobbleTimer or 0.0) - deltaTime
    if g.airWobbleTimer <= 0.0 then
        g.airWobbleTimer = AA_WOBBLE_EVERY + math.random() * AA_WOBBLE_EVERY_VAR
        local spread = (AA_WOBBLE_BASE + rangeFrac * AA_WOBBLE_RANGE_MAX) * (g.airBurstActive and AA_WOBBLE_FIRING or 1.0)
        g.airWobbleGoalYaw = (math.random() * 2.0 - 1.0) * spread
        g.airWobbleGoalPitch = (math.random() * 2.0 - 1.0) * spread
    end
    local wAlpha = math.min(1.0, deltaTime * AA_WOBBLE_SMOOTH)
    g.airWobbleYaw = (g.airWobbleYaw or 0.0) + ((g.airWobbleGoalYaw or 0.0) - (g.airWobbleYaw or 0.0)) * wAlpha
    g.airWobblePitch = (g.airWobblePitch or 0.0) + ((g.airWobbleGoalPitch or 0.0) - (g.airWobblePitch or 0.0)) * wAlpha
    local wantYaw = -math.clamp(targetRel + g.airWobbleYaw, -mMaxYaw, mMaxYaw)
    local wantPitch = math.clamp(targetPitch + g.airWobblePitch, mMinPitch, mMaxPitch)
    g.yaw = wrapPi((g.yaw or wantYaw) + math.clamp(wrapPi(wantYaw - (g.yaw or wantYaw)), -AA_YAW_RATE * deltaTime, AA_YAW_RATE * deltaTime))
    g.pitch = (g.pitch or wantPitch) + math.clamp(wantPitch - (g.pitch or wantPitch), -AA_PITCH_RATE * deltaTime, AA_PITCH_RATE * deltaTime)
    g.sentYaw, g.sentPitch = g.yaw < 0 and g.yaw + TWO_PI or g.yaw, g.pitch
    bot.input:SetVehicleAim(g.sentYaw, g.sentPitch)

    g.airReaction = (g.airReaction or 0.0) - deltaTime
    g.airLineTimer = (g.airLineTimer or 0.0) - deltaTime
    if g.airLineTimer <= 0.0 then
        g.airLineTimer = AA_LINE_EVERY
        g.airBlocked = not airSightClear(gunPos, target.position) or friendlyPlaneInLine(v, team, gunPos, aimAt)
    end
    if inArc and not g.airBlocked then
        g.airLostTimer = 0.0
    else
        g.airLostTimer = (g.airLostTimer or 0.0) + deltaTime
        if g.airLostTimer >= AA_LOST_TIME then
            clearAirLock(g)
            return false, false, nil
        end
    end
    local heavyAA = isHeavyAAGun(v.type)
    local aimCone = (not heavyAA and g.airBurstActive) and AA_FIRE_OFF_AIM or AA_ON_AIM
    local slewedOn = math.abs(wrapPi(wantYaw - g.yaw)) < aimCone and math.abs(wantPitch - g.pitch) < aimCone
    if not holdFire and inArc and slewedOn and g.airReaction <= 0.0 and not g.airBlocked then
        if heavyAA then
            if Clock.now >= (g.shellReadyAt or 0.0) then
                bot.action.fire = true
                g.shellReadyAt = Clock.now + AA_HEAVY_RELOAD_MIN + math.random() * AA_HEAVY_RELOAD_VAR
                Stats.Add("aaHeavyShots")
                Stats.Add("aaAirFireTicks")
            end
        else
            g.airBurstTimer = (g.airBurstTimer or 0.0) - deltaTime
            if g.airBurstTimer <= 0.0 then
                g.airBurstActive = not g.airBurstActive
                g.airBurstTimer = g.airBurstActive and (AA_BURST_MIN + math.random() * AA_BURST_VAR)
                    or (AA_PAUSE_MIN + math.random() * AA_PAUSE_VAR)
            end
            if g.airBurstActive then
                bot.action.fire = true
                Stats.Add("aaAirFireTicks")
            end
        end
    else
        if g.airBurstActive then
            g.airBurstActive = false
            g.airBurstTimer = 0.0
        end
        if not holdFire then
            Stats.Add(not inArc and "aaAirArcBlocked" or (g.airBlocked and "aaAirLineBlocked" or "aaAirSlewWaits"))
        end
    end
    return true, not fixedMount and target.d <= AA_HULL_STOP_RANGE, target
end

-- True when a living ground attacker that this gun can engage recently damaged our vehicle within AA_GROUND_DEFEND_RANGE.
local function hasGroundAttacker(v, g, alive, me, mainGun, fixedMount, mMaxYaw, mMinPitch, mMaxPitch)
    if (g.attackerTimer or 0) <= 0 or not g.attackerId then
        return false
    end
    local entry = Perception.Find(alive, g.attackerId)
    if not entry then
        return false
    end
    local pos = entry.position
    if entry.inVehicle then
        if not mainGun then
            return false
        end
        local veh = entry.player and entry.player.isValid and entry.player.vehicle
        local other = veh and veh.isValid and Vehicles.Find(veh.uniqueId)
        local validVeh = other and (other.armour or (isHeavyAAGun(v.type) and other.groundHull))
        if not validVeh or other.airplane then
            return false
        end
        pos = other.position
    end
    -- (A gun post's ground pick only reaches soldiers within STATIONARY_MG_RANGE when on the MG path.)
    local range = (fixedMount and not mainGun and not entry.inVehicle) and math.min(AA_GROUND_DEFEND_RANGE, STATIONARY_MG_RANGE)
        or AA_GROUND_DEFEND_RANGE
    if flat(me, pos) > range then
        return false
    end
    if mainGun and fixedMount and flat(v.position, pos) < SHELL_MIN_RANGE then
        return false
    end
    return not fixedMount or withinMountArc(v, me, pos, mMaxYaw, mMinPitch, mMaxPitch)
end

-- Each think of a crew: the driver of an armoured vehicle (its main gun), or a rider (gunner = true: the seat's MG).
-- Sets the gun's aim and the fire key. Returns stop, turn - the driver stands for this target (turn: the hull's steering
-- toward it, when the gun can't reach it in elevation), and target (the table, or nil).
-- fixedMount: the seat is a stationary emplacement (MG / AA / AT gun post), not a vehicle seat. Its seat.forward IS the
-- gun the bot is turning, so aiming relative to it feeds back on itself and jitters; aim relative to the fixed base instead.
-- holdFire: optional; when true, aim/track normally and return stop, turn, target, but skip firing and shot bookkeeping.
function TankGun.Update(bot, v, alive, deltaTime, gunner, fixedMount, holdFire)
    local g = stateOf(bot)
    local mainGun = not gunner
    local seat = bot.player.seatTransform
    local me = seat and seat.trans or v.position
    -- Hit while in the vehicle: that shooter first, for 8 s - a crew turning on whoever just fired at them.
    g.attackerTimer -= deltaTime
    do
        local hull = v.position + vector.create(0, 1.0, 0)
        local team = bot.player.teamId
        for i = #recentDamage, 1, -1 do
            local event = recentDamage[i]
            if Clock.now - event.at > 0.6 then
                break
            end
            if event.giverTeam ~= team and event.giverId ~= bot.player.id and vector.magnitude(event.position - hull) < 4.5 then
                if g.attackerId ~= event.giverId or g.attackerTimer <= 0 then
                    Log.Limited("crew hit", string.format("%s in %s was hit - turning on the shooter", bot.name, (v.type or "?"):match("[^/]+$") or "?"))
                end
                g.attackerId, g.attackerTimer = event.giverId, ATTACKER_TIME
                break
            end
        end
    end
    -- A new pick every PICK_INTERVAL; between picks the last target, at its live position (gone: none until the next).
    local mMaxYaw, mMinPitch, mMaxPitch = math.pi, -1.2, 1.2
    if fixedMount then
        fixedBaseForward(v)
        mMaxYaw, mMinPitch, mMaxPitch = mountLimits(v.type)
    end
    if (mainGun or fixedMount) and isAAGun(v.type) then
        if hasGroundAttacker(v, g, alive, me, mainGun, fixedMount, mMaxYaw, mMinPitch, mMaxPitch) then
            if g.airTarget or (g.target and g.target.air) then
                clearAirLock(g)
                g.target = nil
                g.pickTimer = 0.0
                Stats.Add("aaGroundDefends")
            end
        else
            local aaMaxYaw, aaMinPitch, aaMaxPitch = mountLimits(v.type)
            local airHandled, airStop, airTarget = updateAntiAir(bot, v, g, deltaTime, me, seat, fixedMount, aaMaxYaw, aaMinPitch, aaMaxPitch, holdFire)
            if airHandled then
                g.target = airTarget
                return airStop, 0, airTarget
            end
            if g.target and g.target.air then
                g.target = nil
                g.pickTimer = 0.0
            end
        end
    end
    if mainGun then
        readShell(bot, v, g, deltaTime)
    end
    g.pickTimer = (g.pickTimer or 0) - deltaTime
    local target
    if g.pickTimer <= 0 then
        g.pickTimer = gunner and GUNNER_PICK_INTERVAL or PICK_INTERVAL
        target = pickTarget(bot, v, g, alive, me, mainGun, fixedMount)
    elseif g.target then
        target = g.target
        if target.vehicle then
            local other = Vehicles.Find(target.vehicleId)
            target = other and target or nil
            if target then
                target.position = other.position
            end
        else
            local entry = Perception.Find(alive, target.id)
            target = entry and not entry.inVehicle and target or nil
            if target then
                target.position = entry.position
                target.pose = entry.pose
            end
        end
        if target and fixedMount and not withinMountArc(v, me, target.position, mMaxYaw, mMinPitch, mMaxPitch) then
            target = nil
        end
        if target and mainGun and fixedMount and flat(v.position, target.position) < SHELL_MIN_RANGE then
            target = nil
        end
        if target then
            target.d = flat(me, target.position)
        end
    end
    g.target = target

    if gunner then
        if not target then
            if g.burstActive then
                g.burstActive = false
                g.burstTimer = 0.0
            end
            g.lineTimer = 0.0
            g.lineBlocker = nil
            return false, 0, nil
        end
        -- The aim sent directly: hull-relative, 0 = the hull's front, yaw sign -1. On a vehicle seat the seat's forward is
        -- the hull's; on a fixed emplacement it's the moving gun, so use the base (v.forward), which doesn't turn with the aim.
        local baseT = (fixedMount and v.entity and v.entity.isValid and v.entity.transform) or seat
            or (v.entity and v.entity.isValid and v.entity.transform) or nil
        local forward = (fixedMount and fixedBaseForward(v)) or (seat and seat.forward) or v.forward
        local length = math.sqrt(forward.x ^ 2 + forward.z ^ 2)
        if length < 1e-3 then
            return false, 0, target
        end
        -- Led (the target's smoothed velocity over the round's flight, and its drop): the seat's own gun,
        -- re-read every 5 s.
        g.seatGunTimer = (g.seatGunTimer or 0) - deltaTime
        if g.seatGunTimer <= 0 or not g.seatGun then
            g.seatGunTimer = 5.0
            g.seatGun = TankGun.SeatGun(v.entity, me) or { speed = 700.0, gravity = GRAVITY } -- (unread: an MG's ~700 m/s)
        end
        if g.leadId == target.id and g.leadPos and deltaTime > 0 then
            local raw = (target.position - g.leadPos) / deltaTime
            if vector.magnitude(raw) < 15 then -- (a respawn or a teleport isn't a run)
                g.leadVel = g.leadVel + (vector.create(raw.x, 0, raw.z) - g.leadVel) * math.min(1, deltaTime * 3)
            end
        else
            g.leadVel = vector.create(0, 0, 0)
        end
        g.leadId, g.leadPos = target.id, target.position
        local targetDist = vector.magnitude(target.position - me)
        local flight = targetDist / math.max(g.seatGun.speed, 100)
        -- Partial lead on moving targets (GUNNER_LEAD_SCALE).
        local aimAt = target.position + g.leadVel * (flight * GUNNER_LEAD_SCALE)
        local bodyY = target.pose and Perception.ChestHeight(target.pose) or 1.0
        local ex, ez = aimAt.x - me.x, aimAt.z - me.z
        local eh = math.max(math.sqrt(ex * ex + ez * ez), 0.5)
        local ey = (aimAt.y + bodyY + 0.5 * g.seatGun.gravity * flight * flight) - (me.y + EYE_HEIGHT)
        local hullYaw = math.atan2(forward.x, forward.z)
        local rawRel = wrapPi(math.atan2(ex, ez) - hullYaw)
        local rawPitch = hullRelativePitch(ex, ey, ez, eh, rawRel, forward, baseT)
        local inArc = true
        local targetRel = rawRel
        local targetPitch = math.clamp(rawPitch, -1.2, 1.2)
        if fixedMount then
            inArc = math.abs(rawRel) <= mMaxYaw + 0.02 and rawPitch >= mMinPitch - 0.03 and rawPitch <= mMaxPitch + 0.03
            targetRel = math.clamp(rawRel, -mMaxYaw, mMaxYaw)
            targetPitch = math.clamp(rawPitch, mMinPitch, mMaxPitch)
        end
        -- Aim wobble and recoil climb: the aim drifts toward a random offset that grows with range and during a burst,
        -- so rounds spread around the target instead of all on one point.
        g.wobbleTimer = (g.wobbleTimer or 0.0) - deltaTime
        local firingNow = (g.burstActive == true)
        if g.wobbleTimer <= 0 then
            g.wobbleTimer = GUNNER_WOBBLE_EVERY + math.random() * GUNNER_WOBBLE_EVERY_VAR
            local rangeScale = math.clamp((targetDist - GUNNER_WOBBLE_NEAR) / GUNNER_WOBBLE_RAMP, 0.0, 1.0)
            local baseSpread = (fixedMount and STATIONARY_WOBBLE_BASE or GUNNER_WOBBLE_BASE) + rangeScale * GUNNER_WOBBLE_RANGE_MAX
            if firingNow then
                baseSpread *= GUNNER_WOBBLE_FIRING
            end
            g.wobbleGoalYaw = (math.random() * 2.0 - 1.0) * baseSpread
            g.wobbleGoalPitch = (math.random() * 2.0 - 1.0) * (baseSpread * GUNNER_WOBBLE_PITCH) + (firingNow and GUNNER_RECOIL_CLIMB or 0.0)
        end
        local wAlpha = math.min(1.0, deltaTime * GUNNER_WOBBLE_SMOOTH)
        g.wobbleYaw = (g.wobbleYaw or 0.0) + ((g.wobbleGoalYaw or 0.0) - (g.wobbleYaw or 0.0)) * wAlpha
        g.wobblePitch = (g.wobblePitch or 0.0) + ((g.wobbleGoalPitch or 0.0) - (g.wobblePitch or 0.0)) * wAlpha
        local aimedRel = targetRel + g.wobbleYaw
        local aimedPitch = math.clamp(targetPitch + g.wobblePitch, -1.2, 1.2)
        if fixedMount then
            aimedRel = math.clamp(aimedRel, -mMaxYaw, mMaxYaw)
            aimedPitch = math.clamp(aimedPitch, mMinPitch, mMaxPitch)
        end
        -- The sent aim turns toward the wanted aim at the mount's traverse rate, not in one step.
        local wantYaw = -aimedRel
        local yRate = fixedMount and STATIONARY_YAW_RATE or GUNNER_YAW_RATE
        local pRate = fixedMount and STATIONARY_PITCH_RATE or GUNNER_PITCH_RATE
        g.yaw = wrapPi((g.yaw or wantYaw) + math.clamp(wrapPi(wantYaw - (g.yaw or wantYaw)), -yRate * deltaTime, yRate * deltaTime))
        local restrictedArc = fixedMount and mMaxYaw < math.pi - 0.01
        if restrictedArc then
            g.yaw = math.clamp(g.yaw, -mMaxYaw, mMaxYaw)
        end
        g.pitch = (g.pitch or aimedPitch) + math.clamp(aimedPitch - (g.pitch or aimedPitch), -pRate * deltaTime, pRate * deltaTime)
        -- Restricted tripod/shield mounts take signed hull-relative yaw so negative angles stay inside the physical stops.
        g.sentYaw = restrictedArc and g.yaw or (g.yaw < 0 and g.yaw + TWO_PI or g.yaw)
        g.sentPitch = g.pitch
        bot.input:SetVehicleAim(g.sentYaw, g.sentPitch)
        -- A new target: a reaction time (base, random, distance, and the swing from the last aim) and the burst restarts.
        if target.id ~= g.engagedId then
            g.engagedId = target.id
            local swing = g.gunnerYaw and math.abs(wrapPi(targetRel - g.gunnerYaw)) or 0
            local baseReact = fixedMount and STATIONARY_REACT_BASE or GUNNER_REACT_BASE
            g.reaction = baseReact + math.random() * GUNNER_REACT_VAR + (targetDist / 100.0) * GUNNER_REACT_PER_100M + swing / GUNNER_TRAVERSE
            g.reaction *= Behavior.For(bot.player.teamId).reactionScale
            g.burstActive, g.burstTimer = false, 0.0
            g.lineTimer = 0 -- (check the new line now, not the last target's)
            Stats.Add("tankTargets")
        end
        g.gunnerYaw = -g.yaw
        g.reaction -= deltaTime
        g.fireTimer -= deltaTime
        -- The line to the target, every GUNNER_LINE_EVERY: a teammate or a crewed team vehicle near it holds the fire.
        g.lineTimer = (g.lineTimer or 0) - deltaTime
        if g.lineTimer <= 0 then
            g.lineTimer = GUNNER_LINE_EVERY
            g.lineBlocker = teamInLine(bot, v, me + vector.create(0, GUNNER_MOUNT, 0), target.position + vector.create(0, bodyY, 0), alive)
        end
        if g.lineBlocker and g.reaction <= 0 then
            Stats.Add("gunnerTeamHolds")
            Log.Limited("gunner team hold", string.format("%s (gunner) holds fire on %s - %s in the line", bot.name, tostring(target.name),
                g.lineBlocker))
        end
        local maxFireRange = fixedMount and STATIONARY_MG_RANGE or GUNNER_FIRE_RANGE
        local slewedOn = math.abs(wrapPi(wantYaw - g.yaw)) < GUNNER_ON_AIM and math.abs(aimedPitch - g.pitch) < GUNNER_ON_AIM
        if not holdFire and inArc and slewedOn and targetDist < maxFireRange and g.reaction <= 0 and not g.lineBlocker then
            -- Bursts of 2.2-3.4 s with pauses of 0.40-0.75 s.
            g.burstTimer = (g.burstTimer or 0.0) - deltaTime
            if g.burstTimer <= 0 then
                g.burstActive = not g.burstActive
                g.burstTimer = g.burstActive and (GUNNER_BURST_MIN + math.random() * GUNNER_BURST_VAR)
                    or (GUNNER_PAUSE_MIN + math.random() * GUNNER_PAUSE_VAR)
            end
            if g.burstActive then
                bot.action.fire = true
                if g.fireTimer <= 0 then
                    g.fireTimer = 0.1
                    local victim = getBot and target.player and getBot(target.player)
                    if victim and victim.combat then
                        victim.combat.suppression = math.min(1, victim.combat.suppression + 0.06)
                    end
                    Stats.Add("gunnerBursts")
                end
            end
        else
            if g.burstActive then
                g.burstActive = false
                g.burstTimer = 0.0
            end
        end
        return false, 0, target
    end

    -- The hull: stop for the target (armour to 200 m, soldiers to 120 m); the engaged target and its keep start here.
    -- A fixed gun is laid by turning the hull.
    local fixed, fixedRel = fixedGun(v.type)
    local aimGun = not fixed or fixedRel == 0 -- (the Archer's backward gun: its aim's mapping is unknown - the hull only)
    local stop, turn = false, 0
    local hullForward = fixedMount and fixedBaseForward(v) or v.forward
    local hullLength = math.sqrt(hullForward.x ^ 2 + hullForward.z ^ 2)
    g.hullYawError = 10.0
    if target and hullLength > 1e-3 then
        local tx, tz = target.position.x - v.position.x, target.position.z - v.position.z
        local distance = math.sqrt(tx * tx + tz * tz)
        if distance < (target.vehicle and STOP_ARMOUR or STOP_SOLDIER) and distance >= SHELL_MIN_RANGE then
            local fx, fz = hullForward.x / hullLength, hullForward.z / hullLength
            -- The gun's direction: the hull's front turned by where a fixed gun is mounted.
            local gunX, gunZ = fx, fz
            if fixed and fixedRel ~= 0 then
                local gunYaw = math.atan2(fx, fz) + fixedRel
                gunX, gunZ = math.sin(gunYaw), math.cos(gunYaw)
            end
            local yawError = math.atan2(gunX * (tz / distance) - gunZ * (tx / distance), gunX * (tx / distance) + gunZ * (tz / distance))
            g.hullYawError = yawError
            -- No shot at what it sees for 6 s (line of fire blocked, out of the gun's reach): drive on.
            local drivingOn = g.fightBlocked > DRIVE_ON_AFTER
            local layHull = not drivingOn
            -- A fixed gun spins the hull in place: rays to its four corners must be clear first, else keep driving.
            if fixed and layHull and math.abs(yawError) > 0.3 then
                local rightX, rightZ = fz, -fx
                local centre = v.position + vector.create(0, 1, 0)
                for corner = 0, 3 do
                    local along, across = corner < 2 and 3.2 or -3.2, corner % 2 == 0 and 1.6 or -1.6
                    local to = vector.create(v.position.x + fx * along + rightX * across, v.position.y + 1,
                        v.position.z + fz * along + rightZ * across)
                    if Perception.SightFraction(centre, to) <= 1 then
                        g.hullYawError, layHull = 10.0, false
                        Stats.Add("hullNoRoom")
                        break
                    end
                end
            end
            -- A fixed gun off its target for 10 s in a row (no room to swing, or wedged): the crew gets out.
            -- While driving on (shot blocked for > DRIVE_ON_AFTER s), don't count driving alignment toward bailout.
            if fixed then
                if drivingOn then
                    g.fixedUnlaid = 0.0
                else
                    g.fixedUnlaid = math.abs(g.hullYawError) > 0.26 and (g.fixedUnlaid or 0) + deltaTime or 0
                    if g.fixedUnlaid > 10 then
                        g.fixedUnlaid = 0
                        g.bailOut = true
                        Stats.Add("fixedGunBailouts")
                        Log.Limited("fixed gun bail", string.format("%s: fixed gun of %s not on a target for 10 s - getting out", bot.name,
                            (v.type or "?"):match("[^/]+$") or "?"))
                    end
                end
            end
            if layHull then
                stop = true
                -- A fixed gun, or a turret out of elevation, turns the hull toward the target (removes the hull's roll
                -- from the angle); a turret otherwise holds still.
                if (fixed or g.pitchBlocked) and math.abs(yawError) >= 0.03 then
                    local magnitude = math.clamp(math.abs(yawError) * 1.5, 0.25, 1.0)
                    turn = yawError < 0 and -magnitude or magnitude
                end
            end
            if g.engagedId ~= target.id then
                g.targetSince = Clock.now
                g.fightBlocked = 0.0 -- a new target: stop for it again
                Stats.Add("tankTargets")
                Log.Limited("tank target", string.format("%s's %s: engaging %s%s at %.0f m", bot.name, (v.type or "?"):match("[^/]+$") or "?",
                    target.name, target.vehicle and " (armour)" or "", distance))
            end
            g.engagedId = target.id
        else
            g.fixedUnlaid = 0.0
        end
    else
        g.fixedUnlaid = 0.0
    end

    -- Where the aim has to be: the target's bearing and the shell's drop, relative to the hull. No target: back to the
    -- hull's front, as a human driving along.
    local wantYaw, wantPitch, reachable = 0.0, 0.0, false
    local horizontal = 0.0
    if target then
        -- The target's XZ velocity for the main gun's lead: armour's from Vehicles (velocityX / velocityZ), a soldier's
        -- smoothed from its position change.
        if target.vehicle then
            local other = Vehicles.Find(target.vehicleId)
            g.mainLeadVel = other and vector.create(other.velocityX, 0, other.velocityZ) or vector.create(0, 0, 0)
        elseif g.mainLeadId == target.id and g.mainLeadPos and deltaTime > 0 then
            local raw = (target.position - g.mainLeadPos) / deltaTime
            if vector.magnitude(raw) < 15 then
                g.mainLeadVel = (g.mainLeadVel or vector.create(0, 0, 0))
                    + (vector.create(raw.x, 0, raw.z) - (g.mainLeadVel or vector.create(0, 0, 0))) * math.min(1, deltaTime * 3.5)
            end
        else
            g.mainLeadVel = vector.create(0, 0, 0)
        end
        g.mainLeadId, g.mainLeadPos = target.id, target.position

        local tx, tz = target.position.x - v.position.x, target.position.z - v.position.z
        horizontal = math.max(math.sqrt(tx * tx + tz * tz), 0.5)
        local flight = horizontal / math.max(g.shell.speed, 50)
        local lead = (g.mainLeadVel or vector.create(0, 0, 0)) * flight
        -- A soldier past 35 m: aim 0.55 m up (lower torso), so a slightly high shell lands near the feet instead of
        -- passing over.
        local bodyH = target.vehicle and 1.4 or (horizontal > 35.0 and 0.55 or 0.95)
        local aimY = target.position.y + bodyH + 0.5 * g.shell.gravity * flight * flight
        local leadPoint = vector.create(target.position.x + lead.x, aimY, target.position.z + lead.z)
        local point = leadPoint
        local gunHeight = (fixedMount and not isHeavyAAGun(v.type)) and TOWABLE_GUN_HEIGHT or GUN_HEIGHT
        -- The native aim is from the seat; shift the point by the gun's offset (gunHeight up the hull) so the angle is the gun's.
        if seat then
            local hull, up = v.position, seat.up
            point = point - (vector.create(hull.x + up.x * gunHeight, hull.y + up.y * gunHeight, hull.z + up.z * gunHeight) - seat.trans)
        end
        -- (The engine's aim-at only for a turreted vehicle facing forward; on a fixedMount towable gun like the
        -- 6-Pounder / Pak 40 the seat turns with the barrel, so GetVehicleAimAt feeds back and spins the carriage.)
        local yaw, pitch = nil, nil
        if fixedRel == 0 and not fixedMount then
            yaw, pitch = bot.player:GetVehicleAimAt(point)
        end
        if yaw then
            wantYaw, wantPitch = wrapPi(yaw), pitch
        elseif hullLength > 1e-3 then
            local ltx, ltz = leadPoint.x - v.position.x, leadPoint.z - v.position.z
            local leadHoriz = math.max(math.sqrt(ltx * ltx + ltz * ltz), 0.5)
            local lty = leadPoint.y - (v.position.y + gunHeight)
            local hullYaw = math.atan2(hullForward.x, hullForward.z)
            local relYaw = wrapPi(math.atan2(ltx, ltz) - hullYaw)
            local hullT = v.entity and v.entity.isValid and v.entity.transform or nil
            wantYaw = -wrapPi(relYaw - fixedRel)
            wantPitch = hullRelativePitch(ltx, lty, ltz, leadHoriz, relYaw, hullForward, hullT)
        end
        -- (0.03 rad past the limit still counts: the gun at its stop is that close.)
        local effMinPitch = fixedMount and mMinPitch or MIN_PITCH
        local effMaxPitch = fixedMount and mMaxPitch or MAX_PITCH
        local effMaxYaw = fixed and FIXED_TRAVERSE or (fixedMount and mMaxYaw or math.pi)
        local pitchOk = wantPitch >= effMinPitch - 0.03 and wantPitch <= effMaxPitch + 0.03
        g.pitchBlocked = not pitchOk
        reachable = (effMaxYaw >= math.pi - 0.01 or math.abs(wantYaw) <= effMaxYaw + 0.03) and pitchOk
    else
        g.pitchBlocked = false
    end
    local clampMinPitch = fixedMount and mMinPitch or MIN_PITCH
    local clampMaxPitch = fixedMount and mMaxPitch or MAX_PITCH
    if fixed then
        wantYaw = math.clamp(wantYaw, -FIXED_TRAVERSE, FIXED_TRAVERSE)
    elseif fixedMount and mMaxYaw < math.pi - 0.01 then
        wantYaw = math.clamp(wantYaw, -mMaxYaw, mMaxYaw)
    end
    wantPitch = math.clamp(wantPitch, clampMinPitch, clampMaxPitch)
    -- Toward it at a turret's rate, from the last sent aim (the hull's front on entering).
    g.yaw = wrapPi(g.yaw + math.clamp(wrapPi(wantYaw - g.yaw), -YAW_RATE * deltaTime, YAW_RATE * deltaTime))
    local restrictedArc = fixedMount and mMaxYaw < math.pi - 0.01
    if restrictedArc then
        g.yaw = math.clamp(g.yaw, -mMaxYaw, mMaxYaw)
    end
    g.pitch += math.clamp(wantPitch - g.pitch, -PITCH_RATE * deltaTime, PITCH_RATE * deltaTime)
    if aimGun then
        g.sentYaw = restrictedArc and g.yaw or (g.yaw < 0 and g.yaw + TWO_PI or g.yaw)
        g.sentPitch = g.pitch
        bot.input:SetVehicleAim(g.sentYaw, g.sentPitch)
    end
    local onAim = target ~= nil and aimGun and reachable and math.abs(wrapPi(wantYaw - g.yaw)) < ON_AIM
        and math.abs(wantPitch - g.pitch) < ON_AIM
    g.onAim = onAim and g.onAim + deltaTime or 0.0
    if not target then
        g.fightBlocked = 0.0
        return false, 0, nil
    end

    -- Laid: sent aim on the wanted one for SETTLE, in range, line of fire clear. (The Archer: hull within 0.05 rad.)
    local shellReady = Clock.now >= (g.shellReadyAt or 0.0)
    local laid
    if aimGun then
        laid = horizontal < (target.vehicle and ARMOUR_RANGE or SOLDIER_RANGE) and g.onAim > SETTLE
    else
        laid = math.abs(g.hullYawError) < 0.05
    end
    local gunHeight = (fixedMount and not isHeavyAAGun(v.type)) and TOWABLE_GUN_HEIGHT or GUN_HEIGHT
    if not holdFire and laid and aimGun and horizontal >= 8 then
        local ex, ez = (target.position.x - v.position.x) / horizontal, (target.position.z - v.position.z) / horizontal
        local out = math.min(4.0, horizontal * 0.4)
        local from = vector.create(v.position.x + ex * out, v.position.y + gunHeight, v.position.z + ez * out)
        local aimY = target.position.y + (target.vehicle and 1.4 or 1.0)
        local span = flat(target.position, from)
        local reach = span > 1e-3 and math.max(0, span - (target.vehicle and 4.0 or 0.5)) / span or 0
        local to = vector.create(from.x + (target.position.x - from.x) * reach, from.y + (aimY - from.y) * reach,
            from.z + (target.position.z - from.z) * reach)
        if reach > 0 and Perception.SightFraction(from, to) <= 1 then
            laid = false
            Stats.Add("tankLineBlocked")
        end
    end
    -- A teammate near the shell's line or landing spot holds the shot (not counted toward driving on).
    local teamHold = nil
    if not holdFire and laid and shellReady and horizontal < SHELL_MIN_RANGE then
        teamHold = "its own crew (the target is too close for a shell)"
        Stats.Add("tankTooCloseHolds")
    elseif not holdFire and laid and shellReady then
        local gun = v.position + vector.create(0, gunHeight, 0)
        teamHold = teamNearBlast(bot, target.position, alive)
            or teamInLine(bot, v, gun, target.position + vector.create(0, target.vehicle and 1.4 or 1.0, 0), alive, SHELL_LINE_RADIUS)
    end
    if teamHold then
        if horizontal >= SHELL_MIN_RANGE then
            Stats.Add("tankTeamHolds")
        end
        Log.Limited("tank team hold", string.format("%s holds the main gun on %s (%.0f m) - %s", bot.name, target.name, horizontal,
            horizontal < SHELL_MIN_RANGE and teamHold or (teamHold .. " near the line or the blast")))
    end
    -- No shot possible (out of reach, too close for a shell, or on aim but the line blocked): counted toward driving on.
    if not holdFire and not fixedMount then
        local tooClose = horizontal < SHELL_MIN_RANGE
        local lineBlocked = g.onAim > SETTLE and not laid
        local before = g.fightBlocked
        if g.pitchBlocked or lineBlocked or tooClose then
            g.fightBlocked += deltaTime
        elseif laid and not teamHold then
            g.fightBlocked = 0.0
        end
        if before <= DRIVE_ON_AFTER and g.fightBlocked > DRIVE_ON_AFTER then
            Stats.Add("tankDriveOns")
            Log.Limited("tank drive on", string.format("%s: no main-gun shot at %s (%.0f m) for 6 s (%s) - driving on", bot.name, target.name,
                horizontal, tooClose and "target within minimum shell range" or g.pitchBlocked and "beyond the gun's elevation" or "line of fire blocked"))
        end
    end
    if not holdFire and laid and shellReady and not teamHold then
        bot.action.fire = true
        g.shellReadyAt = Clock.now + (isHeavyAAGun(v.type) and (AA_HEAVY_RELOAD_MIN + math.random() * AA_HEAVY_RELOAD_VAR)
            or (2.0 + math.random()))
        shots[bot.player.id] = { at = Clock.now, target = target.position, d = target.d, name = target.name, vehicle = target.vehicle,
            shooter = bot.name, from = v.position }
        if target.vehicle then
            ArmourHits.NoteShot(bot, "tank shell")
        else
            -- The shell's own explosion does the damage; a round landing nearby suppresses a bot.
            local victim = getBot and target.player and getBot(target.player)
            if victim and victim.combat then
                victim.combat.suppression = math.min(1, victim.combat.suppression + 0.4)
            end
        end
        Stats.Add("tankShots")
        Stats.Add(target.vehicle and "tankShotsAtArmour" or "tankShotsAtInfantry")
        Log.Limited("tank fire", string.format("%s fires at %s%s at %.0f m (aim %.3f / %.3f, shell %.0f m/s)", bot.name, target.name,
            target.vehicle and " (armour)" or "", target.d, g.yaw, g.pitch, g.shell.speed))
    end
    g.logTimer -= deltaTime
    if g.logTimer <= 0 then
        g.logTimer = 1.0
        Log.Limited("tank aim", string.format("%s main gun: target %s at %.0f m, wanted %.3f / %.3f%s, sent %.3f / %.3f, on it %.2f s, no shot %.1f s",
            bot.name, target.name, target.d, wantYaw, wantPitch, reachable and "" or " (beyond the gun's pitch limits)", g.yaw, g.pitch,
            g.onAim, g.fightBlocked))
    end
    return stop, turn, target
end

return TankGun
