-- Planes: a bot deployed into a plane flies it. Takeoff (full throttle, gentle pull once fast), then a probe once
-- AIR_MIN m up of which way EIARoll / EIAYaw turn it, then cruise and attack runs (guns, bombs, air targets).

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Points = require('../Objectives/Points')
local Perception = require('../Combat/Perception')
local Vehicles = require('../Vehicles')
local TankGun = require('../Combat/TankGun')
local VehicleRepair = require('VehicleRepair')

local Flying = {}
local attackTarget -- (below)

-- What each axis does, learned by the pilots of a plane type: type -> { pitch, roll, yaw } signs (nil: not known yet),
-- and the bomb key (bombKey: the one being tried, bombConfirmed, noBombs).
local learned = {}

-- Bombs: which input releases them isn't in the game data, so a pilot tries each key in turn; the bomb weapon's rounds
-- dropping within BOMB_CHECK s settles it per plane type (a blast can't tell: terrain hits aren't reported).
local EXTEND_TIME = 12.0    -- s of cruise after a pass, a release or an overrun
-- (Select-weapon slots only: never probe gadget1/gadget2 which hold repair/smoke on planes without gadget bombs.)
local BOMB_KEYS = { "weapon2", "weapon3" }
local BOMB_SLOT = { weapon2 = 2, weapon3 = 3 }
local SECONDARY_CHECK = 1.0 -- s after the first aimed burst on the second slot: which weapon's rounds dropped
local BOMB_WINDOW = 10.0   -- s a landing is looked for (logged only)
-- (Shorter presses didn't release a bomb bay.)
local BOMB_PRESS = 2.0     -- s a bomb slot is held selected (fire in its last BOMB_FIRE s)
local BOMB_FIRE = 1.5
local BOMB_CHECK = 3.0     -- s after the press began the bomb rack's rounds are compared
local BOMB_GRAVITY = 9.81  -- m/s^2 with no rack's own (bombGravity)
-- (Tighter values made most bomb runs overrun.)
local BOMB_LINEUP = 0.15   -- rad of heading off the target at the release
local drops = {}           -- giver player id -> { bot, flight, key, at, target, lead, height }
local flights = {}         -- plane uniqueId -> its bot's flight (Flying.OnVehicleDamage)
local gunners = {}         -- player id -> when it last worked a plane's gunner seat (Flying.Gunner)
local threats = {}         -- AA that hit a bot plane: { position, team (the gun's), untilT }
local gunnerRefused = {}   -- plane uniqueId -> Clock.now until which squad gunner spawns skip it
local lostOnSpawn = {}     -- TankDeploys spawner key -> Clock.now until which plane deploys skip it
local AA_MEMORY = 90.0     -- s an AA gun's spot is kept
local AA_RADIUS = 350.0    -- m (flat) round it: no runs on targets there
local AIR_ATTACK_MIN = 55.0  -- m (3D): acquire merging/turning fighters down to collision guard (was 200 m flat)
local AIR_BREAK = 58.0       -- m (3D): anti-ramming separation floor (was 60 m)
local AIR_CHASE_MAX_TIME = 25.0 -- s: cap continuous air chase so bombing and strafing runs are not starved
local AIR_CHASE_COOLDOWN = 20.0 -- s: after a capped air chase, prefer ground/bomb runs before re-picking non-revenge air
-- Air-to-air BFM parameters: receding-horizon maneuver scoring, 3D lift-vector flight control,
-- and jerk-damped ballistic lead with LOS angular-rate feedforward.
local BFM_CORNER_SPEED = 76.5    -- m/s: fighter corner speed for tightest sustained turn radius
local BFM_ROLL_KP_LV = 2.99      -- rad^-1: 3D lift-vector roll alignment gain onto maneuver plane
local BFM_ROLL_KD_LV = 0.33      -- s: large-angle roll-rate damping
local BFM_PITCH_PULL = 4.58      -- rad^-1: turn pull gain (full stick for ATA >= 0.22 rad)
local BFM_PITCH_KD = 0.34        -- s: fine-track body-frame pitch-rate damping (fades out above 0.45 rad)
local BFM_GUN_ROLL_KP = 2.51     -- fine gun-track stabilized roll gain
local BFM_GUN_ROLL_KD = 0.62     -- s: fine gun-track roll damping to prevent wing-rock
local BFM_GUN_PITCH_KP = 10.50   -- rad^-1: body-frame gun pitch gain inside weapon envelope
local BFM_GUN_YAW_KP = 9.01      -- rad^-1: body-frame rudder gain inside weapon envelope
local BFM_LOS_FF_GAIN = 1.09     -- LOS angular-rate feedforward gain for turning shots
local BFM_ACCEL_LEAD_K = 0.46    -- peak 2nd-order centripetal lead on steady turns (damped under high jerk)
local BFM_ACCEL_CAP = 62.0       -- m/s^2: max tracked target turn accel (~6.3 G)
local BFM_FIRE_RANGE = 440.0     -- m: air-to-air effective cannon engagement range
local BFM_FIRE_MISS = 12.0       -- m: air gunnery fire-cone miss band (wingspan plus turn lead margin)
local BFM_FIRE_CONE_MAX = 0.072  -- rad (~4.1 deg): air-to-air snapshot fire cone cap
local BFM_FINE_ATA = 0.20        -- rad (~11.5 deg): switch between 3D lift-vector roll and fine gun track
local BFM_EML_DT = 0.50          -- s: per-step rollout timestep (3 steps = 1.5 s lookahead)
local BFM_EML_TURN_RATE = 0.85   -- rad/s: kinematic rollout fighter turn rate
local BFM_EML_WEZ_W = 2.27       -- offensive firing-window score weight
local BFM_EML_ATA_W = 2.29       -- offensive antenna train angle alignment weight
local BFM_EML_AA_W = 0.86        -- offensive tail-aspect (6-o'clock) positioning weight
local BFM_EML_DEF_W = 3.65       -- defensive enemy-WEZ threat avoidance penalty
local BFM_EML_ENG_W = 0.0045     -- specific-energy advantage weight (per meter Es)
local BFM_THREAT_RANGE = 370.0   -- m: proactive 6-o'clock threat radar range
local BFM_THREAT_CONE = 0.50     -- rad (~29 deg): enemy nose cone pointing at our rear hemisphere
local BFM_DEF_HOLD = 1.6         -- s: defensive hold after taking air-to-air hits from rear
local BFM_SCISS_RANGE = 175.0    -- m: close-range attacker triggers throttle-cut rolling scissors option
local BFM_SCISS_THROTTLE = 0.25  -- throttle cut during rolling scissors to force overshoot
local BFM_SCISS_FREQ = 2.65      -- rad/s: rolling-scissors reversal weave frequency
local BFM_ANTI_INVERT_AGL = 230.0 -- m: hard deck below which inverted BFM pull is clamped upright
local BFM_INVERT_MIN_ATA = 0.55   -- rad: minimum off-nose angle before allowing an inverted lift-vector roll
local BFM_INVERT_MAX_DESY = -0.35 -- unit world-up dot: desired direction must point steeply below horizon to allow inversion
local BFM_UPRIGHT_MIN_BUP = 0.15  -- unit body-up dot floor when computing upright lift-vector roll
local BFM_UPRIGHT_MAX_BANK = 1.32 -- rad (~76 deg): world bank cap when staying upright
local BFM_TERRAIN_DECK = 158.0   -- m: minimum AGL / aheadClearance below which BFM biases nose upward
local BFM_SOFT_AREA_R = 840.0    -- m: soft inward combat-area bias inside BFM
local BFM_SOFT_CEILING = 740.0   -- m AGL: softly bias vertical dogfights down without exiting BFM
local BFM_CEILING_MARGIN = 950.0 -- m over AGL_TARGET: hard ceiling during air-to-air BFM
local BFM_BREAK_HOLD = 0.85      -- s: brief anti-ramming offset before immediate re-engagement
local BFM_MERGE_TTC = 0.90       -- s: head-on anti-ramming lead time when closing fast
local BFM_MERGE_BREAK_MAX = 145.0 -- m: cap on closing-scaled head-on break distance
local BFM_THREAT_PERIOD = 0.25   -- s: interval for rear-hemisphere air threat scan (matches 4 Hz Vehicles.List)
local BFM_THREAT_MAX_CHECKS = 3  -- max nearest rear-hemisphere threats checked with heightOverGround per scan
local ZERO_VEC = vector.create(0, 0, 0)
local AHEAD_SIDES = { 0, -0.6, 0.6 }
local airplaneTypeCache = {} -- controllableType -> bool (avoids per-tick :lower():find())
local threatCandidates = {} -- reusable scratch array for findAirThreat
local threatDists = {}      -- reusable scratch distances parallel to threatCandidates
-- Hit by an enemy plane's guns: a break turn toward it, then it's the preferred target (a 3 s break, 9 s apart).
local EVADE_TIME = 3.0
local EVADE_COOLDOWN = 9.0
local EVADE_TURN = 1.5     -- rad off the heading at the break
local EVADE_MIN_AGL = 80.0 -- m: lower, no break turn (the terrain's own pull-up first)
local REVENGE_TIME = 30.0  -- s the attacker stays the preferred target
-- Crewed enemy armour, transports and halftracks as bomb-run targets (ground vehicles ranked over soldiers), ranked at
-- this share of their range.
local ARMOUR_WEIGHT = 0.6
local ARMOUR_BOMB_WINDOW = 10.0 -- s after a release on armour its damage is the bomb's
local BOMBS_EMPTY_TIME = 90.0 -- s without bomb runs after the known bomb key dropped nothing
local BOMB_ALONG = 18.0    -- m: a release's predicted landing at most this far past the aim point (symmetric with -6 m early)
-- A target another bot plane already has counts this much farther for each: several dove on the same soldier.
local CLAIM_PENALTY = 300.0
-- Slow flight: nose down for speed (see the cruise's height hold).
local ESCAPE_HOLD = 250.0  -- m of ground ahead within which a terrain escape keeps turning hard
local WING_HALF = 8.0      -- m out to either side the wingtip look-ahead rays start (a Blenheim spans ~17 m)
local WING_PROBE = 3.0     -- s ahead the wingtip rays reach
local SINK_AHEAD = 4.0     -- s of the present sink...
local SINK_INV_ROLL = 1.1  -- extra s added when banked/inverted (time needed to roll upright before pulling G)
local SINK_FLOOR = 80.0    -- ...that would put a plane under this many m over the ground: pull up
local PULL_LATCH_TIME = 0.6 -- s minimum hold once a terrain pull-up triggers (prevents ridge-edge chatter)
local RISING_GROUND = 20.0 -- m/s the height over the ground falls (smoothed): pull up...
local RISING_GROUND_AGL = 120.0 -- ...under this many m over it
local ROLL_KD = 0.28       -- body-frame roll-rate damping (prevents overbank oscillation and wing-rock)
local PITCH_KD = 0.22      -- body-frame pitch-rate damping outside gun dives (prevents porpoising / stall overshoot)
local STALL_PROTECT_SPEED = 58.0 -- m/s: smoothly unload positive-G pull below this to preserve corner speed
local SLOW_ENTER = 60.0    -- m/s
local SLOW_LEAVE = 70.0
local SLOW_NOSE = -0.12    -- rad
local SLOW_BANK = 0.35     -- rad
-- (Lower let slow planes nose down into rising ground.)
local SLOW_MIN_AGL = 150.0 -- m over the highest ground ahead: lower, the nose only level
-- Bursts by the gun's heat: a plane MG overheats after ~48 rounds (2.9 s at 1000 rpm). Passes fire ~1 s, so this only
-- cuts a long chase; the pause also lets the spread settle.
local BURST_MAX = 2.4      -- s of fire before a pause
local BURST_GAP = 1.0      -- s

-- name -> rounds (loaded + spare) of each of the plane's weapons.
local function weaponRounds(vehicle)
    local rounds = {}
    for _, w in ipairs(vehicle:GetWeaponAmmo()) do
        rounds[w.name] = (rounds[w.name] or 0) + math.max(w.ammo, 0) + math.max(w.spare, 0)
    end
    return rounds
end

-- The plane's first machine gun or cannon (vehicle:GetWeapons: not explosive, over 100 m/s): { speed, gravity }, or nil.
local function gunLine(vehicle)
    for _, w in ipairs(vehicle:GetWeapons()) do
        if not w.explosive and w.speed > 100 then
            return { speed = w.speed, gravity = w.gravity }
        end
    end
    return nil
end

-- (Diagnostics: each gun tick's round traced along the nose against the target's real position when it arrives -
-- how far it passes over / under and right / left of the chest. The game reports only rounds that hit.)
local TRACED_MAX = 500
local shots = {}
local traced = { n = 0, near = 0, idx = 0, up = {}, side = {} }
local lastTrace = {}

function Flying.Reset()
    threats = {}
    lostOnSpawn = {}
    gunnerRefused = {}
    drops = {}
    shots = {}
    gunners = {}
    lastTrace = {}
    flights = {}
    airplaneTypeCache = {}
    threatCandidates = {}
    threatDists = {}
    traced = { n = 0, near = 0, idx = 0, up = {}, side = {} }
end

local function isAirplaneEntry(plane)
    if plane.airplane ~= nil then
        return plane.airplane
    end
    local tName = plane.type
    if type(tName) ~= "string" then
        return false
    end
    local cached = airplaneTypeCache[tName]
    if cached ~= nil then
        return cached
    end
    local res = tName:lower():find("airplane", 1, true) ~= nil
    airplaneTypeCache[tName] = res
    return res
end

-- For a real gun hit (Combat's damage hook): what the tracer said of the pilot's latest arriving round.
function Flying.TraceAtHit(pilotName)
    local last = lastTrace[pilotName]
    if not last or Clock.now - last.at > 0.3 then
        return "no traced round"
    end
    return string.format("tracer: %+.1f m over, %+.1f m right of %s %.2f s ago", last.over, last.side, last.victim, Clock.now - last.at)
end
local function traceShot(bot, f, p, forward, target, gun)
    if #shots < 400 then
        local v = f.velocity
        local speed = gun.speed + math.max(v.x * forward.x + v.y * forward.y + v.z * forward.z, 0)
        local flight = vector.magnitude(target.position - p) / speed
        table.insert(shots, { due = Clock.now + flight, at = Clock.now, p = p, forward = forward, speed = speed,
            gravity = gun.gravity, target = target.id, pilot = bot.name, plane = f.short, range = flight * speed })
    end
end
local function median(list)
    if #list == 0 then
        return 0
    end
    local sorted = table.clone(list)
    table.sort(sorted)
    return sorted[math.floor(#sorted / 2) + 1]
end
local function settleShots()
    local i = 1
    while i <= #shots do
        local s = shots[i]
        if Clock.now >= s.due then
            table.remove(shots, i)
            local entry = Perception.Find(Perception.Alive(), s.target)
            if entry then
                local te = Clock.now - s.at
                local round = s.p + s.forward * (s.speed * te) - vector.create(0, 0.5 * s.gravity * te * te, 0)
                local d = entry.position + vector.create(0, 1.0, 0) - round
                local along = d.x * s.forward.x + d.y * s.forward.y + d.z * s.forward.z
                local miss = d - s.forward * along
                local right = vector.normalize(vector.create(s.forward.z, 0, -s.forward.x))
                -- (d is target minus round: the round passed over it when d points down.)
                local over = -miss.y
                local side = -(miss.x * right.x + miss.z * right.z)
                traced.n += 1
                if vector.magnitude(miss) < 1.5 then
                    traced.near += 1
                end
                traced.idx = (traced.idx or 0) % TRACED_MAX + 1
                traced.up[traced.idx] = over
                traced.side[traced.idx] = side
                lastTrace[s.pilot] = { at = Clock.now, over = over, side = side, victim = entry.player.name }
                -- (No aim trim from these: the tracer's sideways error isn't where rounds really go; a trim cut hits.)
                Log.Limited("plane round", string.format("PlaneTrace: %s's %s round at %.0f m passed %.1f m %s, %.1f m %s of %s",
                    s.pilot, s.plane, s.range, math.abs(over), over >= 0 and "over" or "under", math.abs(side), side >= 0 and "right" or "left", entry.player.name))
                if traced.n % 100 == 0 then
                    Log.Info(string.format("PLANE TRACE: %d rounds traced, %d within 1.5 m (%.1f%%), median %+.1f m over, %+.1f m right",
                        traced.n, traced.near, 100 * traced.near / traced.n, median(traced.up), median(traced.side)))
                end
            end
        else
            i += 1
        end
    end
end

local function isBombWeapon(name)
    local lower = name:lower()
    -- (Plane rockets are named "... Dumbfire Missiles ...".)
    return lower:find("bomb") ~= nil or lower:find("rocket") ~= nil or lower:find("missile") ~= nil
end

-- The target's velocity in f.targetVel (and smoothed centripetal turn accel in f.targetAccel for air targets),
-- smoothed over ~0.3 s (ground only, a plane's climb or sink too).
local function trackTarget(f, target, deltaTime)
    if f.targetSeenId == target.id and f.targetSeenPos and deltaTime > 0 then
        local raw = (target.position - f.targetSeenPos) / deltaTime
        local rawMag = vector.magnitude(raw)
        local prevVel = f.targetVel or vector.create(0, 0, 0)
        if not target.air or rawMag < 165.0 then
            local ease = math.min(1, deltaTime * (target.air and 20 or 3))
            local nextVel = prevVel + (vector.create(raw.x, target.air and raw.y or 0, raw.z) - prevVel) * ease
            if target.air then
                local rawAcc = (nextVel - prevVel) / deltaTime
                local accMag = vector.magnitude(rawAcc)
                if accMag > BFM_ACCEL_CAP then
                    rawAcc = rawAcc * (BFM_ACCEL_CAP / accMag)
                end
                local prevAcc = f.targetAccel or ZERO_VEC
                local jerkRaw = vector.magnitude(rawAcc - prevAcc) / deltaTime
                f.targetJerk = (f.targetJerk or 0.0) + (math.min(jerkRaw, 220.0) - (f.targetJerk or 0.0)) * math.min(1, deltaTime * 4.5)
                f.targetAccel = prevAcc + (rawAcc - prevAcc) * math.min(1, deltaTime * 8.0)
            else
                f.targetAccel = ZERO_VEC
                f.targetJerk = 0.0
            end
            f.targetVel = nextVel
        end
    else
        -- Seed initial air velocity from target nose direction (~78 m/s) so tick-1 lead does not lag at 0 m/s.
        if target.air and target.vehicle and target.vehicle.isValid and target.vehicle.transform then
            f.targetVel = target.vehicle.transform.forward * 78.0
        else
            f.targetVel = ZERO_VEC
        end
        f.targetAccel = ZERO_VEC
        f.targetJerk = 0.0
    end
    f.targetSeenId = target.id
    f.targetSeenPos = target.position
end

-- A loaded bomb rack's fall, m/s^2 (vehicle:GetWeaponAmmo gravity: its BulletEntityData Gravity), or nil with none.
-- Uses this flight's own confirmed bombWeapon when known (stored per plane instance so a second plane of the same type
-- with a different specialization still bombs!), otherwise prefers real "bomb" ordnance over rocket specs.
local function bombGravity(vehicle, f)
    local bestBomb, bestOther = nil, nil
    for _, w in ipairs(vehicle:GetWeaponAmmo()) do
        local rounds = w.ammo + math.max(w.spare, 0)
        if rounds > 0 and (w.gravity or 0) > 0 then
            if f and f.bombWeapon and w.name == f.bombWeapon then
                return w.gravity
            elseif isBombWeapon(w.name) then
                if w.name:lower():find("bomb", 1, true) then
                    if not bestBomb or w.gravity > bestBomb then
                        bestBomb = w.gravity
                    end
                elseif not bestOther or w.gravity > bestOther then
                    bestOther = w.gravity
                end
            end
        end
    end
    if f and f.bombWeapon then
        return nil -- this flight's confirmed bomb rack is empty until resupplied
    end
    return bestBomb or bestOther
end

local function bombKey(f)
    f.bombKey = f.bombKey or 1
    return BOMB_KEYS[f.bombKey]
end

-- The release: the key pressed for 0.4 s (select-weapon 2 then fire for weapon2), the drop noted for the blast check.
local function dropBomb(bot, f, l, target, range, lead, height, miss)
    local key = f.bombConfirmed or bombKey(f)
    if not key then
        -- Every key was ruled out while this run was on (f.noBombs): a gun run instead.
        f.runKind = "guns"
        return
    end
    if l and not l.loadoutLogged and f.vehicle and f.vehicle.GetWeaponAmmo then
        l.loadoutLogged = true
        local parts = {}
        for idx, w in ipairs(f.vehicle:GetWeaponAmmo() or {}) do
            parts[#parts + 1] = string.format("%d:%s(%d+%d,g=%.1f)", idx, tostring(w.name), w.ammo or 0, w.spare or 0, w.gravity or 0)
        end
        Log.Info(string.format("plane loadout: %s - [%s]", f.short, table.concat(parts, " | ")))
    end
    f.press = { key = key, untilT = Clock.now + BOMB_PRESS }
    drops[bot.player.id] = { bot = bot, flight = f, key = key, at = Clock.now, stepAt = Clock.now, target = target.position, lead = lead,
        height = height, typeName = f.typeName, before = weaponRounds(f.vehicle) }
    Stats.Add("planeBombReleases")
    if target.ground then
        Stats.Add("planeArmourBombReleases")
        f.armourBombAt, f.armourBombHit = Clock.now, false
    end
    Log.Limited("plane bomb", string.format("%s's %s: bomb release (%s) at %s%s - %.0f m off, %.0f m over it, %.0f m/s, lead %.0f m, gravity %.1f, %s",
        bot.name, f.short, key, target.ground and ("the " .. target.vehicleType .. " of ") or "", target.player.name, range, height, f.speed, lead,
        f.bombGravity or BOMB_GRAVITY, miss or "?"))
    f.target, f.targetAir, f.targetGround, f.runKind, f.prevAlong, f.extendUntil = nil, nil, nil, nil, nil, Clock.now + EXTEND_TIME
end

-- True if slot 2 may plausibly hold a secondary gun (never probe slot 2 during a gun dive if slot 2 is already known
-- to be bombs/empty, or if the loadout has <= 1 non-bomb gun weapon).
local function slot2MayBeGun(vehicle, f)
    if f.secondary == "gun" then
        return true
    end
    if f.secondary == "bomb" or f.secondary == "none" or f.bombConfirmed == "weapon2" then
        return false
    end
    local gunWeapons = 0
    for _, w in ipairs(vehicle:GetWeaponAmmo() or {}) do
        local name = w.name or ""
        local low = name:lower()
        local util = low:find("repair", 1, true) or low:find("smoke", 1, true)
            or low:find("flare", 1, true) or low:find("counter", 1, true) or low:find("emergency", 1, true)
        if not util and not isBombWeapon(name) then
            gunWeapons += 1
        end
    end
    return gunWeapons >= 2
end

-- The second weapon slot, learned per flight (loadouts are random): "gun" (cannons - every dive fires it), "bomb" or
-- "none", by what the first aimed burst on it spent.
local function settleSecondary(bot, f)
    local probe = f.secondaryProbe
    if not probe or Clock.now - probe.at < SECONDARY_CHECK then
        return
    end
    f.secondaryProbe = nil
    local roundsNow = weaponRounds(f.vehicle)
    local spent, bombed = {}, false
    for name, before in pairs(probe.before) do
        local now = roundsNow[name]
        if now and now < before then
            table.insert(spent, string.format("%s %d", name, before - now))
            bombed = bombed or isBombWeapon(name)
        end
    end
    f.secondary = bombed and "bomb" or #spent > 0 and "gun" or "none"
    -- If slot 2 is a gun, skip trying weapon2 when probing bomb keys so planes with bombs on weapon3 drop on pass 1.
    if f.secondary == "gun" and not f.bombConfirmed and (f.bombKey or 1) == 1 then
        f.bombKey = 2
    end
    Stats.Add("planeSecondary_" .. f.secondary)
    Log.Limited("plane secondary", string.format("%s's %s: the second weapon slot is %s (%s)", bot.name, f.short,
        f.secondary == "gun" and "a gun - strafing on it" or f.secondary == "bomb" and "a bomb" or "empty",
        #spent > 0 and table.concat(spent, ", ") or "no rounds spent"))
end

-- A press cut off (pull-up, ceiling, area turn) before any bomb left says nothing about its key: its drop is forgotten
-- so settleDrops doesn't count it as a key that released nothing.
local function cancelPress(bot, f)
    local drop = drops[bot.player.id]
    if f.press and not f.press.drops and drop and drop.flight == f and not drop.checked then
        drops[bot.player.id] = nil
    end
    f.press = nil
end

local function pressBombKey(bot, f)
    local press = f.press
    local action = bot.action
    action.zoom, action.gadget1, action.gadget2 = false, false, false
    settleSecondary(bot, f)
    if f.holdSecondary and not press then
        f.holdSecondary = false
        f.needGunReturn = true
        action.selectWeapon = 2
        return
    end
    f.holdSecondary = false
    if press and Clock.now > press.untilT then
        f.press = nil
        press = nil
    end
    if not press then
        -- (After a bomb slot or secondary-slot hold: one tap of select-weapon 1, the guns back in hand.)
        if f.needGunReturn then
            f.needGunReturn = false
            action.selectWeapon = 1
        end
        return
    end
    -- The slot selected, then fire held once it's in hand (the press's last BOMB_FIRE s).
    f.needGunReturn = true
    action.selectWeapon = BOMB_SLOT[press.key] or 2
    action.fire = press.untilT - Clock.now < BOMB_FIRE
    -- When each bomb really left, against the press (logged only: the release assumes BOMB_PRESS - BOMB_FIRE).
    local bombs = 0
    for name, rounds in pairs(weaponRounds(f.vehicle)) do
        if isBombWeapon(name) then
            bombs += rounds
        end
    end
    press.bombs = press.bombs or bombs
    if bombs < press.bombs then
        press.bombs = bombs
        press.drops = (press.drops or "") .. string.format(" %.2f", Clock.now - (press.untilT - BOMB_PRESS))
        Log.Limited("plane bomb timing", string.format("%s's %s: a bomb left%s s after the press (%d left)", bot.name, f.short, press.drops, bombs))
    end
end

-- BOMB_CHECK s after a key press: if a bomb weapon's rounds dropped the key works; if not it's ruled out and the next
-- key is pressed at once (one run tries them all).
local function settleDrops()
    for id, drop in pairs(drops) do
        if drop.checked and Clock.now - drop.at > BOMB_WINDOW then
            drops[id] = nil
        elseif not drop.checked and Clock.now - drop.stepAt > BOMB_CHECK then
            drop.checked = true
            local fl = drop.flight
            local plane = fl and fl.vehicle
            -- Skip destroyed or abandoned flights instead of falsely recording planeBombNoDrop or touching fl.press.
            if not plane or not plane.isValid or not fl.vehicleId or flights[fl.vehicleId] ~= fl then
                drops[id] = nil
            else
                local after = weaponRounds(plane)
                local changed, bombed, bombedName = {}, false, nil
                for name, before in pairs(drop.before) do
                    local now = after[name]
                    if now and now < before then
                        table.insert(changed, string.format("%s %d -> %d", name, before, now))
                        if isBombWeapon(name) then
                            bombed = true
                            bombedName = bombedName or name
                        end
                    end
                end
                local short = drop.typeName:match("[^/]+$") or drop.typeName
                Log.Limited("plane bomb check", string.format("%s's %s release (%s): %s", drop.bot.name, short, drop.key,
                    #changed > 0 and table.concat(changed, ", ") or "no weapon's rounds dropped"))
                if not bombed and fl.bombConfirmed == drop.key then
                    -- The known key dropped nothing: this rack is spent (other bomb rounds aboard may not be on it).
                    -- No bomb runs for this flight for a while.
                    fl.bombsEmptyUntil = Clock.now + BOMBS_EMPTY_TIME
                    Stats.Add("planeBombRackEmpty")
                end
                if bombed then
                    Stats.Add("planeBombsReleased")
                    if bombedName and not fl.bombWeapon then
                        fl.bombWeapon = bombedName
                    end
                    if not fl.bombConfirmed then
                        fl.bombConfirmed = drop.key
                        if drop.key == "weapon2" then
                            fl.secondary = "bomb"
                        end
                        Log.Info(string.format("plane bombs: %s - %s releases the bombs (%s)", short, drop.key, table.concat(changed, ", ")))
                    end
                elseif not fl.bombConfirmed and BOMB_KEYS[fl.bombKey] == drop.key then
                    Stats.Add("planeBombNoDrop")
                    Log.Info(string.format("plane bombs: %s - %s released nothing", short, drop.key))
                    fl.bombKey = fl.bombKey + 1
                    if fl.bombKey > #BOMB_KEYS then
                        fl.noBombs = true
                        Log.Info(string.format("plane bombs: %s - no key released a bomb, bomb runs off", short))
                    else
                        -- The next key, now.
                        drop.key, drop.stepAt, drop.before, drop.checked = BOMB_KEYS[fl.bombKey], Clock.now, after, false
                        fl.press = { key = drop.key, untilT = Clock.now + BOMB_PRESS }
                    end
                end
            end
        end
    end
end

-- Health:WorldDamage: a blast from a pilot with a drop pending, away from its plane - where the bomb landed (logged only:
-- the event misses terrain, so it doesn't settle the key).
function Flying.OnWorldDamage(position, damage, giver)
    local drop = giver and drops[giver.id]
    if not drop or drop.landed or Clock.now - drop.at > BOMB_WINDOW then
        return
    end
    local plane = drop.flight.vehicle
    if plane.isValid and vector.magnitude(position - plane.transform.trans) < 30 then
        return
    end
    drop.landed = true
    Stats.Add("planeBombBlasts")
    local off = math.sqrt((position.x - drop.target.x) ^ 2 + (position.z - drop.target.z) ^ 2)
    Log.Limited("plane bomb landed", string.format("%s's bomb (%s) landed %.0f m from its target, %.1f s after the release (%.0f m up, lead %.0f m), %.0f damage",
        drop.bot.name, drop.key, off, Clock.now - drop.at, drop.height, drop.lead, damage))
end

-- (100 was below some mesas; human pilots cruise at ~166 m.)
local AGL_TARGET = 150.0    -- m over the ground
local AIR_MIN = 40.0        -- m over the ground before the roll / yaw probe
-- (Human pilots turn banked 1.1-1.35 rad; less made bots circle their targets.)
local MAX_BANK = 1.25       -- rad
local TURN_PULL = 1.0       -- nose-up input at a full bank, the heading far off
local MAX_CLIMB = 0.25      -- rad (nose up / down)
-- (Steeper descents sank into hills faster than the pull-up could stop; humans descend at 0.1-0.2.)
local MAX_DESCENT = 0.12    -- rad nose down holding the height
local ORBIT_RADIUS = 250.0  -- m round the map's middle before turning back in
local PROBE_MIN = 0.02      -- rad: a smaller change is no answer
local ROTATE_SPEED = 30.0   -- m/s on the runway before the pull
local ATTACK_RANGE = 1500.0 -- m (flat): enemy soldiers on foot a strafing run goes for
local ATTACK_CONE = 0.6     -- rad off the nose a new target may be
-- (The game's plane area isn't a circle: at 1100 m pilots were killed for leaving it.)
local PLANE_AREA_RADIUS = 1000.0 -- m (flat) from the middle: farther out, a plane with no run on turns back
-- (Steeper dives sank too fast to pull out; human strafing dives are 0.1-0.2.)
local MAX_DIVE = 0.35       -- rad nose down on a run
-- (Hits land at ~170-320 m, the wing guns' convergence; closer is cut off by the safe pull-out, farther hits less.)
local FIRE_RANGE = 400.0    -- m
-- (From the 150 m cruise a bomb needs ~440 m of lead, leaving no room to line up; humans bomb from 37-54 m.)
local BOMB_AGL = 60.0       -- m over the ground a bomb run comes down to
local BOMB_GLIDE = 0.22     -- rad: the steepest slope a bomb run is planned on (flown at up to MAX_DESCENT x 1.8)
local AIR_TARGET_AGL = 100.0 -- m over the ground an enemy plane must be for a chase (airInReach)
local SKY_CHECK = 60.0     -- m straight up from a ground target that must be clear (openSky)
local BOMB_ACROSS = 11.5   -- m to the side of the target a release may land (a 500 lb bomb's BlastRadius is 12)
local BOMB_HIGH = 55.0    -- m over BOMB_AGL (over the target) a release may still come
-- (Long enough to outlast a dogfight between bomb picks.)
local BOMB_LOW_TIME = 60.0  -- s after the extension a too-high bomb run's plane cruises at BOMB_LOW_AGL
-- (Lower flew into tall objects thinner than the look-ahead rays; 110 still leaves room to glide down.)
local BOMB_LOW_AGL = 110.0  -- m over the ground
local ATTACK_MIN = 600.0    -- m (flat): closer, the plane can't turn and line up in time
-- (The dive's bank and rudder take the rest; tighter made runs overrun.)
local DIVE_LINEUP = 0.3     -- rad of heading off the target before the dive
local DIVE_MIN = 300.0      -- m (flat): not lined up by then - overrun, come round again
-- (A shallower bank turns too slowly to line up a pass.)
local DIVE_BANK = 0.7       -- rad: the bank limit in the dive
local TERRAIN_FLOOR = 30.0  -- m over the ground: lower, pull up whatever else
-- (Shallower pull-ups still sank into the ground; humans climb at 0.3-0.43.)
local PULL_UP_PITCH = 0.35  -- rad nose up while pulling up
local PULL_UP_MIN_SPEED = 55.0 -- m/s: slower, the pull-up only levels the nose
local OVERBANK = 1.5        -- rad of bank: past it, no pull until the wings come back
local CEILING_MARGIN = 100.0 -- m over AGL_TARGET: higher, level the wings and come down
local CEILING_DIVE = -0.2   -- rad nose down coming back under the ceiling
-- Fire cone: the wider of FIRE_CONE and FIRE_MISS m at the target's range, at most FIRE_CONE_MAX. (A wider cone let the
-- nose sit steadily off target.)
local FIRE_CONE = 0.006     -- rad off the target, heading and pitch
local FIRE_MISS = 2.5       -- m
local FIRE_CONE_MAX = 0.03  -- rad
local TERRAIN_AHEAD = { 250, 500, 750 } -- m along the heading: the cruise height is held over the highest of them
local DIVE_ROLL_LEAD = 0.5  -- s ahead on the heading error's own rate, the dive's bank want
local BOMB_ROLL_LEAD = 1.2  -- s, the same on a bomb run's line-up
local PULL_OUT_AGL = 35.0   -- m over the ground (higher pulled out far short; the terrain look-ahead guards the rest)
-- (Farther cut off the close end of passes; humans strafe down to ~30 m over the ground.)
local PULL_OUT_RANGE = 70.0 -- m (flat) from the target
local GROUND_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)

-- The probe's steps in the air: { input, seconds }, level flight first as the reference. Short pulses, so the plane
-- isn't left in a steep bank. (Pitch only while unknown: an air spawn has no takeoff pull.)
local PROBE = { { "level", 1.5 }, { "pitch", 0.4 }, { "level", 1.5 }, { "roll", 0.6 }, { "level", 1.5 }, { "yaw", 1.0 } }


local function attitude(t)
    local f, r = t.forward, t.right
    return {
        pitch = math.asin(math.clamp(f.y, -1, 1)), -- nose up +
        -- Right wing down +, to +-pi: upside down reads past OVERBANK, so the wings come back before any pull (asin
        -- reads inverted as level, and the pull-up became a split-S into the ground).
        roll = math.atan2(-r.y, t.up.y), -- right wing down +
        inverted = t.up.y < 0,
        heading = math.atan2(f.x, f.z),
    }
end

-- Singularity-free body-frame angular rates (rad/s) from consecutive transform basis vectors:
-- rollRate > 0 matches right-wing-down (+a.roll); noseUpRate > 0 matches nose rotating toward +t.up.
local function updateBodyRates(f, t, deltaTime)
    local rollRate, noseUpRate = 0.0, 0.0
    if f.prevFwd and f.prevUp and deltaTime > 1e-4 and deltaTime < 0.25 then
        local pf, pu = f.prevFwd, f.prevUp
        local nf, nu, nr = t.forward, t.up, t.right
        local dPitch = math.atan2(-(pf.x * nu.x + pf.y * nu.y + pf.z * nu.z), pf.x * nf.x + pf.y * nf.y + pf.z * nf.z)
        local dRoll = math.atan2(-(pu.x * nr.x + pu.y * nr.y + pu.z * nr.z), pu.x * nu.x + pu.y * nu.y + pu.z * nu.z)
        noseUpRate = math.clamp(dPitch / deltaTime, -4.0, 4.0)
        rollRate = math.clamp(dRoll / deltaTime, -5.0, 5.0)
    end
    f.prevFwd = t.forward
    f.prevUp = t.up
    local alpha = math.min(1, math.max(deltaTime, 0.01) * 12.0)
    f.rollRate = (f.rollRate or 0.0) + (rollRate - (f.rollRate or 0.0)) * alpha
    f.noseUpRate = (f.noseUpRate or 0.0) + (noseUpRate - (f.noseUpRate or 0.0)) * alpha
    return f.rollRate, f.noseUpRate
end

local function wrapPi(a)
    a = math.fmod(a + math.pi, 2 * math.pi)
    if a < 0 then
        a += 2 * math.pi
    end
    return a - math.pi
end

-- Height over the ground, cast from 8 m under the plane (higher hits its own body); on the ground the last 9 m are
-- cast again from its origin. Nothing within 1000 m: 1000.
local function heightOverGround(p, onGround)
    local hit = RaycastManager:Raycast(p - vector.create(0, 8, 0), p - vector.create(0, 1000, 0), GROUND_FLAGS)
        or (onGround and RaycastManager:Raycast(p + vector.create(0, 0.5, 0), p - vector.create(0, 9, 0), GROUND_FLAGS))
    return hit and (p.y - hit.position.y) or 1000
end

-- The middle of the map: the capture points' average (nil without any).
local function mapMiddle()
    local sx, sz, n = 0, 0, 0
    for _, p in ipairs(Points.List()) do
        sx, sz, n = sx + p.position.x, sz + p.position.z, n + 1
    end
    return n > 0 and vector.create(sx / n, 0, sz / n) or nil
end

local function endFlight(bot, f, armFall, keepFlight)
    if armFall and not (bot.player and bot.player.inVehicle) then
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
    if keepFlight then
        return
    end
    if f then
        f.target, f.targetAir, f.targetGround = nil, nil, nil
        f.press, f.prevAlong = nil, nil
        if f.vehicleId and flights[f.vehicleId] == f then
            flights[f.vehicleId] = nil
        end
    end
    bot.flight = nil
end

function Flying.Adopt(bot, vehicle)
    Vehicles.Track(vehicle)
    local typeName = tostring(vehicle.controllableType)
    local vehicleId = vehicle.uniqueId
    learned[typeName] = learned[typeName] or {}
    bot.flight = { vehicle = vehicle, vehicleId = vehicleId, typeName = typeName, short = typeName:match("[^/]+$") or typeName, start = Clock.now,
        phase = "takeoff", phaseStart = Clock.now, step = 1, stepStart = Clock.now, samples = {}, logTimer = 0.0, speed = 0.0,
        team = bot.player.teamId, pilot = bot.name }
    Stats.Add("planesFlown")
    flights[vehicleId] = bot.flight
    local weapons = {}
    for _, w in ipairs(vehicle:GetWeaponAmmo()) do
        table.insert(weapons, string.format("%s %d+%d", w.name ~= "" and w.name or "?", w.ammo, w.spare))
    end
    Log.Limited("plane weapons", string.format("%s: %d weapon(s) - %s", typeName:match("[^/]+$") or typeName, #weapons, table.concat(weapons, ", ")))
    local l = learned[typeName]
    Log.Limited("plane", string.format("%s flying the %s (%.0f m over the ground; controls known: pitch %s, roll %s, yaw %s)",
        bot.name, bot.flight.short, heightOverGround(vehicle.transform.trans, true), tostring(l.pitch), tostring(l.roll), tostring(l.yaw)))
end

-- Vehicle:Damage on a bot's plane: kept for the loss line, so a plane shot down tells apart from one flown into the
-- ground. Also counts bot hits on planes and armour, and remembers AA that hit a bot plane.
function Flying.OnVehicleDamage(vehicle, damage, giver, isBullet)
    -- A bot pilot's hit on an enemy plane (a dogfight's, counted here: Combat.lua's planeHits are on soldiers).
    local shooter = giver and giver.inVehicle and giver.vehicle
    local mine = nil
    for _, flight in pairs(flights) do
        if giver and flight.pilot == giver.name and flight.vehicle.isValid then
            mine = flight
        end
    end
    local victimPilot = mine and vehicle and vehicle.isValid and vehicle:GetPlayerInEntry(0)
    if victimPilot and tostring(vehicle.controllableType):lower():find("airplane", 1, true) and victimPilot.teamId ~= giver.teamId then
        Stats.Add("planeAirHits")
        Log.Limited("plane air hit", string.format("%s's %s hit the enemy %s for %.0f", giver.name, mine.short,
            tostring(vehicle.controllableType):match("[^/]+$") or "?", damage))
    end
    -- A bot gunner's hit (a seat past the pilot's) on an enemy plane.
    if not mine and giver and shooter and shooter.isValid and Clock.now - (gunners[giver.id] or -10) < 2 and vehicle and vehicle.isValid
        and tostring(shooter.controllableType):lower():find("airplane", 1, true)
        and tostring(vehicle.controllableType):lower():find("airplane", 1, true) then
        local victim = vehicle:GetPlayerInEntry(0)
        if victim and victim.teamId ~= giver.teamId then
            Stats.Add("planeGunnerAirHits")
            Log.Limited("plane gunner hit", string.format("%s (gunner in the %s) hit the enemy %s for %.0f", giver.name,
                tostring(shooter.controllableType):match("[^/]+$") or "?", tostring(vehicle.controllableType):match("[^/]+$") or "?", damage))
        end
    end
    -- A bomb on armour (the first event after a release on it, then its damage).
    if mine and mine.armourBombAt and Clock.now - mine.armourBombAt < ARMOUR_BOMB_WINDOW and damage >= 5 and vehicle and vehicle.isValid
        and not tostring(vehicle.controllableType):lower():find("airplane", 1, true) then
        local known = Vehicles.Find(vehicle.uniqueId)
        if not known or known.crewTeam ~= giver.teamId then
            Stats.Add("planeArmourBombDamage", damage)
            if not mine.armourBombHit then
                mine.armourBombHit = true
                Stats.Add("planeArmourBombHits")
            end
            Log.Limited("plane armour bomb hit", string.format("%s's %s bomb hit the %s for %.0f (%.1f s after the release%s)", giver.name, mine.short,
                tostring(vehicle.controllableType):match("[^/]+$") or "?", damage, Clock.now - mine.armourBombAt, isBullet and ", a bullet event" or ""))
        end
    end
    local f = vehicle and flights[vehicle.uniqueId]
    if not f then
        return
    end
    -- AA (a non-plane vehicle gun) that hit a bot plane: its spot is kept AA_MEMORY s, runs near it are skipped and the
    -- current run is dropped.
    if shooter and shooter.isValid and giver.teamId ~= f.team and not tostring(shooter.controllableType):lower():find("airplane", 1, true) then
        local at = shooter.transform and shooter.transform.trans
        if at then
            table.insert(threats, { position = at, team = giver.teamId, untilT = Clock.now + AA_MEMORY })
            if #threats > 16 then
                table.remove(threats, 1)
            end
            Stats.Add("planeAAHits")
            if f.target then
                Stats.Add("planeAARunsDropped")
                f.target, f.targetAir, f.targetGround, f.diving, f.runKind, f.prevAlong, f.extendUntil = nil, nil, nil, false, nil, nil, Clock.now + EXTEND_TIME
                f.airChaseStart = nil
            end
            Log.Limited("plane aa", string.format("%s's %s hit by %s's %s (%.0f) at [%.0f, %.0f, %.0f] - runs near it dropped for %.0f s",
                f.pilot or "?", f.short, giver.name, tostring(shooter.controllableType):match("[^/]+$") or "?", damage, at.x, at.y, at.z, AA_MEMORY))
        end
    end
    if shooter and shooter.isValid and giver.teamId ~= f.team and tostring(shooter.controllableType):lower():find("airplane", 1, true) then
        f.planeHitAt, f.planeHitBy, f.planeHitName = Clock.now, shooter, giver.name
        f.revengeId, f.revengeUntil = shooter.uniqueId, Clock.now + REVENGE_TIME
    end
    f.hurt = f.hurt or {}
    table.insert(f.hurt, { at = Clock.now, damage = damage, giver = giver and giver.name or "?", bullet = isBullet })
    if #f.hurt > 20 then
        table.remove(f.hurt, 1)
    end
end

function Flying.Forget(bot)
    -- (Logs how a flight was lost: the game only says "killed himself".)
    local f = bot.flight
    if f and f.last then
        local s = f.last
        Log.Limited("plane lost", string.format("%s's %s flight ended after %.0f s: last %.0f m over the ground, %.0f m/s, pitch %.2f, roll %.2f, phase %s%s%s%s",
            bot.name, f.short, Clock.now - f.start, s.agl, s.speed, s.pitch, s.roll, f.phase, f.diving and ", diving" or "",
            f.pullingUp and ", pulling up" or "", f.overCeiling and ", over the ceiling" or ""))
        Log.Limited("plane lost trace", string.format("%s's %s last 3 s: %s", bot.name, f.short, table.concat(f.trace or {}, " | ")))
        -- (Diagnostics: the ground under the last spot, and the nearest solid thing within 60 m at its height, along
        -- the flight and in 8 directions - for planes lost high with nothing ahead.)
        if s.pos then
            local q = s.pos
            local down = RaycastManager:Raycast(q + vector.create(0, 300, 0), q - vector.create(0, 600, 0), GROUND_FLAGS)
            local nearest, nearestDir = nil, nil
            local dirs = {}
            if s.vel and vector.magnitude(s.vel) > 1 then
                table.insert(dirs, { "along", s.vel / vector.magnitude(s.vel) })
            end
            for k = 0, 7 do
                local h = k * math.pi / 4
                table.insert(dirs, { string.format("%d deg", k * 45), vector.create(math.sin(h), 0, math.cos(h)) })
            end
            for _, entry in ipairs(dirs) do
                local hit = RaycastManager:Raycast(q, q + entry[2] * 60, GROUND_FLAGS)
                local dist = hit and vector.magnitude(hit.position - q)
                if dist and (not nearest or dist < nearest) then
                    nearest, nearestDir = dist, entry[1]
                end
            end
            Log.Limited("plane lost place", string.format("%s's %s lost at [%.0f, %.0f, %.0f]: top surface under it at y %s, nearest solid at its height %s",
                bot.name, f.short, q.x, q.y, q.z, down and string.format("%.0f", down.position.y) or "none",
                nearest and string.format("%.0f m (%s)", nearest, nearestDir) or "none within 60 m"))
        end
        local hits = {}
        for _, h in ipairs(f.hurt or {}) do
            if Clock.now - h.at < 15 then
                table.insert(hits, string.format("%.0f from %s%s %.1f s before", h.damage, h.giver, h.bullet and " (bullet)" or "", Clock.now - h.at))
            end
        end
        Log.Limited("plane lost damage", string.format("%s's %s damage in its last 15 s: %s", bot.name, f.short,
            #hits > 0 and table.concat(hits, ", ") or "none"))
    end
    endFlight(bot, f, false)
end

-- (Run targets are ATTACK_MIN..ATTACK_RANGE m off and within ATTACK_CONE of the nose, kept for the whole run:
-- re-picking switched targets mid-dive, and targets off to the side can't be turned onto in time.)
-- An enemy plane as a target entry (id, position, player, team as Perception's), nil once it's gone or empty.
local function airEntry(vehicle, team)
    local transform = vehicle.isValid and vehicle.transform
    local pilot = transform and vehicle:GetPlayerInEntry(0)
    if not pilot or pilot.teamId == team then
        return nil
    end
    return { id = "air" .. tostring(vehicle.uniqueId), position = transform.trans, player = pilot, team = pilot.teamId, air = true, vehicle = vehicle }
end

-- Crewed enemy armour, a transport or a halftrack (Vehicles.List entry) as a target entry, nil otherwise.
local function groundEntry(v, team)
    local t = v and (v.type or ""):lower() or ""
    if not v or v.crewTeam == 0 or v.crewTeam == team or not v.entity.isValid
        or not (v.armour or t:find("/veh_transport_", 1, true) or t:find("/veh_halftrack_", 1, true)) then
        return nil
    end
    local crew = nil
    for seat = 0, v.entity.entryCount - 1 do
        crew = crew or v.entity:GetPlayerInEntry(seat)
    end
    -- (The live transform: Vehicles.List refreshes every 0.25 s, a step in trackTarget's velocity.)
    local transform = v.entity.transform
    if not crew or not transform then
        return nil
    end
    return { id = "veh" .. tostring(v.id), position = transform.trans, player = crew, team = v.crewTeam, ground = v.id,
        vehicleType = (v.type or "?"):match("[^/]+$") or "?" }
end

-- How many other bot planes have that target now.
local function claimed(id, self)
    local n = 0
    for _, other in pairs(flights) do
        if other ~= self and other.target == id and other.vehicle.isValid then
            n += 1
        end
    end
    return n
end

-- Near a spot an enemy AA gun hit a plane of this team from (threats, AA_MEMORY s).
local function nearAA(position, team)
    for i = #threats, 1, -1 do
        local threat = threats[i]
        if Clock.now > threat.untilT then
            table.remove(threats, i)
        elseif threat.team ~= team and (threat.position.x - position.x) ^ 2 + (threat.position.z - position.z) ^ 2 < AA_RADIUS * AA_RADIUS then
            return true
        end
    end
    return false
end

-- Nothing over a soldier for SKY_CHECK m: a bomb or a strafing pass can reach it (not one indoors).
local function openSky(position)
    local from = position + vector.create(0, 2.0, 0)
    return RaycastManager:Raycast(from, from + vector.create(0, SKY_CHECK, 0), GROUND_FLAGS) == nil
end

local function inPlaneArea(q, middle)
    return not middle or (q.x - middle.x) ^ 2 + (q.z - middle.z) ^ 2 < PLANE_AREA_RADIUS * PLANE_AREA_RADIUS
end

-- An enemy plane worth a chase: minAgl m+ over the ground and, with this plane, inside PLANE_AREA_RADIUS of the middle
-- (low chases met terrain; chases out of the area flew into mountains). Pass onGround=true so planes skimming <= 8 m
-- above terrain/runways hit the near-ground fallback ray instead of falling back to 1000 m.
local function airInReach(position, p, minAgl)
    local middle = mapMiddle()
    return inPlaneArea(position, middle) and inPlaneArea(p, middle) and heightOverGround(position, true) > minAgl
end

function attackTarget(bot, f, p, heading)
    local prevAirChaseStart = f.airChaseStart
    if f.target then
        if f.targetAir and prevAirChaseStart and Clock.now - prevAirChaseStart >= AIR_CHASE_MAX_TIME then
            f.target, f.targetAir, f.targetGround, f.diving, f.runKind, f.prevAlong = nil, nil, nil, false, nil, nil
            f.airChaseStart = nil
            f.extendUntil = Clock.now + EXTEND_TIME
            f.airChaseCooldownUntil = Clock.now + EXTEND_TIME + AIR_CHASE_COOLDOWN
            Stats.Add("planeAirChaseCaps")
            return nil
        end
        local entry = nil
        if f.targetAir then
            entry = airEntry(f.targetAir, bot.player.teamId)
        elseif f.targetGround then
            entry = groundEntry(Vehicles.Find(f.targetGround), bot.player.teamId)
        else
            entry = Perception.Find(Perception.Alive(), f.target)
        end
        -- (A chase dropped once its plane is low or out of the area: see airInReach; lower keep floor for hysteresis.)
        if entry and entry.air and not airInReach(entry.position, p, AIR_TARGET_AGL * 0.60) then
            entry = nil
        end
        if entry and entry.air then
            f.airChaseStart = f.airChaseStart or Clock.now
        end
        if entry then
            return entry
        end
        f.target, f.targetAir, f.targetGround, f.diving, f.runKind, f.prevAlong = nil, nil, nil, false, nil, nil
        f.airChaseStart = nil
    end
    if Clock.now < (f.targetPick or 0) + 1.0 then
        return nil
    end
    f.targetPick = Clock.now
    local best, bestRange, bestReal = nil, ATTACK_RANGE, nil
    local canBomb = not f.noBombs and Clock.now >= (f.bombsEmptyUntil or 0) and bombGravity(f.vehicle, f) ~= nil
    local airOnCooldown = Clock.now < (f.airChaseCooldownUntil or 0)
    -- Enemy planes: fighters without ready bombs get 360-deg BFM awareness; planes with bombs ready keep forward-cone
    -- and armour priority unless retaliating against a revenge attacker, and capped chases cool down before re-engaging.
    -- (Vehicles.List, not Vehicles.Planes: those are Airborne's paratrooper transports.)
    for _, plane in ipairs(Vehicles.List()) do
        local entry = isAirplaneEntry(plane) and airEntry(plane.entity, bot.player.teamId)
        if entry and plane.entity.uniqueId ~= f.vehicle.uniqueId then
            local revenge = f.revengeId == plane.entity.uniqueId and Clock.now < (f.revengeUntil or 0)
            if revenge or not airOnCooldown then
                local dx, dy, dz = entry.position.x - p.x, entry.position.y - p.y, entry.position.z - p.z
                local range = math.sqrt(dx * dx + dy * dy + dz * dz)
                local off = math.abs(wrapPi(math.atan2(dx, dz) - heading))
                local inCone = revenge or not canBomb or off < ATTACK_CONE
                local weight = revenge and 0.25 or (canBomb and 0.75 or 0.50)
                local cost = range * weight + off * 75.0 + CLAIM_PENALTY * claimed(entry.id, f)
                if inCone and cost < bestRange and range > AIR_ATTACK_MIN
                    and airInReach(entry.position, p, AIR_TARGET_AGL) then
                    best, bestRange, bestReal = entry, cost, range
                    if revenge then
                        Stats.Add("planeRevengePicks")
                    end
                end
            end
        end
    end
    -- Crewed enemy vehicles, for a plane with bombs only (guns barely scratch armour).
    if canBomb then
        for _, v in ipairs(Vehicles.List()) do
            local entry = groundEntry(v, bot.player.teamId)
            if entry then
                local range = math.sqrt((entry.position.x - p.x) ^ 2 + (entry.position.z - p.z) ^ 2)
                local off = math.abs(wrapPi(math.atan2(entry.position.x - p.x, entry.position.z - p.z) - heading))
                local cost = range * ARMOUR_WEIGHT + CLAIM_PENALTY * claimed(entry.id, f)
                if cost < bestRange and range > ATTACK_MIN and off < ATTACK_CONE and not nearAA(entry.position, bot.player.teamId)
                    and openSky(entry.position + vector.create(0, 2.0, 0)) then
                    best, bestRange, bestReal = entry, cost, range
                end
            end
        end
    end
    for _, entry in ipairs(Perception.Alive()) do
        if entry.team ~= bot.player.teamId then
            local range = math.sqrt((entry.position.x - p.x) ^ 2 + (entry.position.z - p.z) ^ 2)
            local off = math.abs(wrapPi(math.atan2(entry.position.x - p.x, entry.position.z - p.z) - heading))
            local cost = range + CLAIM_PENALTY * claimed(entry.id, f)
            if cost < bestRange and range > ATTACK_MIN and off < ATTACK_CONE and not nearAA(entry.position, bot.player.teamId)
                and openSky(entry.position) then
                best, bestRange, bestReal = entry, cost, range
            end
        end
    end
    if best and best.id ~= f.target then
        f.prevAlong = nil
        Stats.Add(best.air and "planeAirTargets" or best.ground and "planeArmourTargets" or "planeGroundTargets")
        if claimed(best.id, f) > 0 then
            Stats.Add("planeSharedPicks")
        end
        Log.Limited("plane target", string.format("%s's %s: %s %s, %.0f m off", bot.name, f.short, best.air and "chasing the plane of"
            or best.ground and ("going for the " .. best.vehicleType .. " of") or "strafing", best.player.name, bestReal))
        -- (For the overrun line: how far off the nose and how far away the run began.)
        f.pickAt, f.pickRange = Clock.now, bestReal
        f.pickOff = math.abs(wrapPi(math.atan2(best.position.x - p.x, best.position.z - p.z) - heading))
    end
    f.target, f.targetAir, f.targetGround = best and best.id, best and best.vehicle, best and best.ground
    f.airChaseStart = (best and best.air) and (prevAirChaseStart or Clock.now) or nil
    return best
end

-- A plane's gunner seat: the seat's gun on the nearest crewed enemy plane within GUNNER_RANGE, led by relative velocity,
-- aimed via player:GetVehicleAimAt; fire within GUNNER_FIRE after a 0.3-0.6 s reaction, in BURST_MAX bursts.
-- shortcut: no line-of-sight check (the gun's own arc stops it at the tail).
local GUNNER_RANGE = 450.0
local GUNNER_FIRE = 350.0
function Flying.Gunner(bot, vehicle, deltaTime)
    if not vehicle or not vehicle.isValid then
        return
    end
    local g = bot.planeGunner
    if not g or g.vehicleId ~= vehicle.uniqueId then
        g = { vehicleId = vehicle.uniqueId, tVel = vector.create(0, 0, 0), vel = vector.create(0, 0, 0) }
        bot.planeGunner = g
        Stats.Add("planeGunnerSeats")
        Log.Limited("plane gunner", string.format("%s in seat %s of the %s - working its gun", bot.name, tostring(bot.player.controlledEntryId),
            tostring(vehicle.controllableType):match("[^/]+$") or "?"))
    end
    gunners[bot.player.id] = Clock.now
    local seat = bot.player.seatTransform
    local transform = vehicle.transform
    local me = seat and seat.trans or (transform and transform.trans)
    if not me then
        return
    end
    if g.lastMe and deltaTime > 0 then
        local raw = (me - g.lastMe) / deltaTime
        if vector.magnitude(raw) < 200 then
            g.vel = raw
        end
    end
    g.lastMe = me
    local team = bot.player.teamId
    local target = g.target and g.target.isValid and airEntry(g.target, team) or nil
    g.pickTimer = (g.pickTimer or 0) - deltaTime
    if g.pickTimer <= 0 then
        g.pickTimer = 0.5
        local best, bestD = nil, GUNNER_RANGE
        for _, plane in ipairs(Vehicles.List()) do
            if tostring(plane.type):lower():find("airplane", 1, true) and plane.id ~= vehicle.uniqueId then
                local entry = airEntry(plane.entity, team)
                local d = entry and vector.magnitude(entry.position - me)
                if d and d < bestD then
                    best, bestD = entry, d
                end
            end
        end
        target = best
    end
    g.target = target and target.vehicle or nil
    if not target then
        g.tId = nil
        return
    end
    if g.tId == target.id and g.tPos and deltaTime > 0 then
        local raw = (target.position - g.tPos) / deltaTime
        if vector.magnitude(raw) < 200 then
            g.tVel = g.tVel + (raw - g.tVel) * math.min(1, deltaTime * 3)
        end
    else
        g.tVel, g.since, g.reaction, g.burstStart, g.pauseUntil = vector.create(0, 0, 0), Clock.now, 0.3 + math.random() * 0.3, nil, nil
        Stats.Add("planeGunnerTargets")
        Log.Limited("plane gunner target", string.format("%s (gunner) on the plane of %s, %.0f m off", bot.name, target.player.name,
            vector.magnitude(target.position - me)))
    end
    g.tId, g.tPos = target.id, target.position
    -- The seat's own gun (TankGun.SeatGun: the gun barrel nearest the seat), re-read every 5 s.
    g.gunTimer = (g.gunTimer or 0) - deltaTime
    if g.gunTimer <= 0 or not g.gun then
        g.gunTimer = 5.0
        g.gun = TankGun.SeatGun(vehicle, me) or gunLine(vehicle) or { speed = 700, gravity = 9.81 }
    end
    local gun = g.gun
    local range = vector.magnitude(target.position - me)
    local t = range / math.max(gun.speed, 100)
    local aim = target.position + (g.tVel - g.vel) * t + vector.create(0, 0.5 * gun.gravity * t * t, 0)
    local yaw, pitch = bot.player:GetVehicleAimAt(aim)
    if not yaw and transform then
        -- (Hull-relative, as TankGun's gunner: 0 = the nose, yaw sign -1.)
        local fwd = transform.forward
        local length = math.max(math.sqrt(fwd.x * fwd.x + fwd.z * fwd.z), 1e-3)
        local d = aim - me
        yaw = -wrapPi(math.atan2(d.x, d.z) - math.atan2(fwd.x, fwd.z))
        pitch = math.atan2(d.y, math.max(math.sqrt(d.x * d.x + d.z * d.z), 0.5)) - math.atan2(fwd.y, length)
        Stats.Add("planeGunnerAimFallback")
    end
    if not yaw then
        return
    end
    yaw = wrapPi(yaw)
    bot.input:SetVehicleAim(yaw < 0 and yaw + 2 * math.pi or yaw, math.clamp(pitch, -1.5, 1.5))
    local fire = range < GUNNER_FIRE and Clock.now - g.since > g.reaction and Clock.now >= (g.pauseUntil or 0)
    if fire then
        g.burstStart = g.burstStart or Clock.now
        if Clock.now - g.burstStart > BURST_MAX then
            g.burstStart, g.pauseUntil, fire = nil, Clock.now + BURST_GAP, false
        end
    else
        g.burstStart = nil
    end
    bot.action.fire = fire
    if fire then
        Stats.Add("planeGunnerTicks")
    end
end

-- A squadmate bot's plane in the air with a free seat past the pilot's, for a squad spawn into it (BotSpawner,
-- player:SpawnOnVehicle), or nil. One the game refused is skipped for 60 s.
function Flying.GunnerSeatPlane(player)
    for id, f in pairs(flights) do
        local v = f.vehicle
        if v.isValid and f.phase ~= "takeoff" and Clock.now >= (gunnerRefused[id] or 0) then
            local pilot = v:GetPlayerInEntry(0)
            if pilot and pilot ~= player and pilot.teamId == player.teamId and pilot.squadId == player.squadId then
                for seat = 1, v.entryCount - 1 do
                    if not v:GetPlayerInEntry(seat) then
                        return v
                    end
                end
            end
        end
    end
    return nil
end

function Flying.GunnerSeatRefused(vehicle)
    gunnerRefused[vehicle.uniqueId] = Clock.now + 60
end

-- Deploy spawners (TankDeploys' key) whose plane was gone within 3 s of the spawn -> Clock.now they may be tried again.
-- (Some modes' plane spawners lie outside the area: the plane vanishes at once and the pilot dies as a deserter.)
function Flying.LostOnSpawn(key)
    return Clock.now < (lostOnSpawn[key] or 0)
end

local function setPhase(f, phase)
    f.phase, f.phaseStart = phase, Clock.now
end

-- Module-level zero-allocation helpers for terrain look-ahead in Flying.Update.
local function ignoreDiveTargetGround(f, p, hit)
    if not hit then
        return false
    end
    return f.diving and f.divePoint ~= nil and not f.targetAir
        and hit.position.y < f.divePoint.y + 15
        and vector.magnitude(hit.position - p) > vector.magnitude(f.divePoint - p) - 80
end

local function arcPoint(p, flatSpeed, w, track, vy, s)
    return p + vector.create(flatSpeed / w * (math.cos(track) - math.cos(track + w * s)), vy * s,
        flatSpeed / w * (math.sin(track + w * s) - math.sin(track)))
end

-- Proactive 6-o'clock threat radar: returns the closest reachable enemy plane within BFM_THREAT_RANGE
-- behind/abeam our 3-9 line whose nose points within BFM_THREAT_CONE of us, or nil.
local function findAirThreat(bot, f, p, fwd, minAgl)
    local middle = mapMiddle()
    if not inPlaneArea(p, middle) then
        return nil
    end
    local myId = f.vehicle.uniqueId
    local myTeam = bot.player.teamId
    local cosCone = math.cos(BFM_THREAT_CONE)
    local count = 0
    for _, plane in ipairs(Vehicles.List()) do
        local ent = plane.entity
        if ent and ent.isValid and ent.uniqueId ~= myId and isAirplaneEntry(plane) then
            local entry = airEntry(ent, myTeam)
            if entry and inPlaneArea(entry.position, middle) then
                local rx, ry, rz = entry.position.x - p.x, entry.position.y - p.y, entry.position.z - p.z
                local dist = math.sqrt(rx * rx + ry * ry + rz * rz)
                if dist > 10.0 and dist < BFM_THREAT_RANGE
                    and (count < BFM_THREAT_MAX_CHECKS or dist < threatDists[count]) then
                    local invD = 1.0 / dist
                    local lx, ly, lz = rx * invD, ry * invD, rz * invD
                    local ownDot = lx * fwd.x + ly * fwd.y + lz * fwd.z
                    local ef = ent.transform.forward
                    local enemyAimDot = -(lx * ef.x + ly * ef.y + lz * ef.z)
                    -- Rear hemisphere (behind 3-9 line) with enemy nose pointing at us.
                    if ownDot < -0.18 and enemyAimDot > cosCone then
                        local pos = count < BFM_THREAT_MAX_CHECKS and (count + 1) or count
                        if count < BFM_THREAT_MAX_CHECKS then
                            count = pos
                        end
                        while pos > 1 and dist < threatDists[pos - 1] do
                            threatCandidates[pos] = threatCandidates[pos - 1]
                            threatDists[pos] = threatDists[pos - 1]
                            pos -= 1
                        end
                        threatCandidates[pos] = entry
                        threatDists[pos] = dist
                    end
                end
            end
        end
    end
    local bestEntry = nil
    for i = 1, count do
        local cand = threatCandidates[i]
        local floorAgl = cand.id == f.target and (minAgl * 0.60) or minAgl
        if not bestEntry and heightOverGround(cand.position, true) > floorAgl then
            bestEntry = cand
        end
        threatCandidates[i] = nil
        threatDists[i] = nil
    end
    return bestEntry
end

-- Zero-allocation 1.5 s kinematic rollout scorer for candidate 3D maneuver directions.
-- Scores WEZ alignment, antenna train angle, tail aspect, enemy-WEZ threat, specific energy, and terrain deck.
local function scoreBfmRollout(px, py, pz, fx, fy, fz, spd, bpx, bpy, bpz, bvx, bvy, bvz, bax, bay, baz, mx, my, mz, wantSpd, floorY)
    local sx, sy, sz = px, py, pz
    local sfx, sfy, sfz = fx, fy, fz
    local sv = math.max(spd, 52.0)
    local ex, ey, ez = bpx, bpy, bpz
    local evx, evy, evz = bvx, bvy, bvz
    local dt = BFM_EML_DT
    local maxTurn = BFM_EML_TURN_RATE * dt
    local score = 0.0

    for step = 1, 3 do
        -- Rotate ownship forward vector toward candidate maneuver direction at realistic turn rate
        local cA = math.clamp(sfx * mx + sfy * my + sfz * mz, -1.0, 1.0)
        local ang = math.acos(cA)
        if ang > 1e-3 then
            local fr = math.min(1.0, maxTurn / ang)
            local nx = sfx * (1.0 - fr) + mx * fr
            local ny = sfy * (1.0 - fr) + my * fr
            local nz = sfz * (1.0 - fr) + mz * fr
            local nl = math.max(math.sqrt(nx * nx + ny * ny + nz * nz), 1e-4)
            sfx, sfy, sfz = nx / nl, ny / nl, nz / nl
        end
        -- Kinematic energy exchange (thrust vs gravity climb/dive)
        local aThr = (wantSpd - sv) * 0.48
        local aGrav = -9.81 * sfy * 1.15
        sv = math.clamp(sv + (aThr + aGrav) * dt, 48.0, 120.0)
        sx = sx + sfx * sv * dt
        sy = sy + sfy * sv * dt
        sz = sz + sfz * sv * dt

        -- Advance bandit along its curved turning trajectory (damped accel over 1.5 s)
        local damp = step == 1 and 0.65 or step == 2 and 0.35 or 0.15
        evx = evx + bax * dt * damp
        evy = evy + bay * dt * damp
        evz = evz + baz * dt * damp
        local evm = math.max(math.sqrt(evx * evx + evy * evy + evz * evz), 1.0)
        local evClamp = math.clamp(evm, 50.0, 115.0)
        evx, evy, evz = evx * (evClamp / evm), evy * (evClamp / evm), evz * (evClamp / evm)
        ex, ey, ez = ex + evx * dt, ey + evy * dt, ez + evz * dt
        local efx, efy, efz = evx / evClamp, evy / evClamp, evz / evClamp

        local rx, ry, rz = ex - sx, ey - sy, ez - sz
        local dist = math.max(math.sqrt(rx * rx + ry * ry + rz * rz), 1.0)
        local invD = 1.0 / dist
        local lx, ly, lz = rx * invD, ry * invD, rz * invD

        local ownDot = sfx * lx + sfy * ly + sfz * lz          -- +1 = nose on bandit
        local aspectDot = efx * lx + efy * ly + efz * lz       -- +1 = on bandit's 6-o'clock
        local enemyAimDot = -(efx * lx + efy * ly + efz * lz)  -- +1 = bandit pointing at us

        -- Offensive WEZ and geometry value.
        local rangeScore = dist < 440.0 and (1.0 - math.abs(dist - 210.0) / 340.0) or math.max(0.0, 0.35 - (dist - 440.0) * 0.0005)
        local ownWez = (dist > 65.0 and dist < 430.0 and ownDot > 0.96) and BFM_EML_WEZ_W or 0.0
        -- Defensive enemy-WEZ penalty to spoil enemy gun track.
        local enemyThreat = (dist < 420.0 and enemyAimDot > 0.86) and (BFM_EML_DEF_W * ((enemyAimDot - 0.86) / 0.14) * (1.0 - dist / 460.0)) or 0.0
        -- Anti-ramming collision penalty.
        local ramPen = dist < 62.0 and ((62.0 - dist) * 0.12) or 0.0
        -- Specific energy Es advantage (altitude + v^2 / 2g).
        local esDiff = (sy - ey) + (sv * sv - evClamp * evClamp) / 19.62
        -- Corner speed discipline bonus (peak pitch authority at BFM_CORNER_SPEED).
        local cornerPen = math.abs(sv - BFM_CORNER_SPEED) * 0.015
        -- Hard-deck terrain safety penalty
        local deckPen = (sy < floorY + 95.0) and ((floorY + 95.0 - sy) * 0.15) or 0.0

        local wStep = step == 1 and 0.45 or step == 2 and 0.35 or 0.20
        score += wStep * (ownWez + BFM_EML_ATA_W * ownDot + BFM_EML_AA_W * aspectDot + 0.55 * rangeScore
            + BFM_EML_ENG_W * math.clamp(esDiff, -220.0, 220.0) - enemyThreat - ramPen - cornerPen - deckPen)
    end
    return score
end

-- Zero-allocation candidate evaluator helper for computeAirBfm (no per-tick closure).
local function tryBfmCandidate(px, py, pz, fx, fy, fz, spd, bpx, bpy, bpz, bvx, bvy, bvz, bax, bay, baz,
    cx, cy, cz, cSpd, cMode, prevMode, floorY, bestScore, bestX, bestY, bestZ, bestSpd, bestMode)
    local cl = math.max(math.sqrt(cx * cx + cy * cy + cz * cz), 1e-4)
    local nx, ny, nz = cx / cl, cy / cl, cz / cl
    local sc = scoreBfmRollout(px, py, pz, fx, fy, fz, spd,
        bpx, bpy, bpz, bvx, bvy, bvz, bax, bay, baz,
        nx, ny, nz, cSpd, floorY)
    if cMode == prevMode then
        sc += 0.22
    end
    if sc > bestScore then
        return sc, nx, ny, nz, cSpd, cMode
    end
    return bestScore, bestX, bestY, bestZ, bestSpd, bestMode
end

-- Air-to-air tactical BFM controller: receding-horizon maneuver selection, out-of-plane gun defense,
-- soft area containment, 2-iteration acceleration-compensated gun lead, and LOS angular-rate feedforward.
local function computeAirBfm(bot, f, t, p, agl, middle, away, target, deltaTime)
    trackTarget(f, target, deltaTime)
    local tp = target.position
    local rx, ry, rz = tp.x - p.x, tp.y - p.y, tp.z - p.z
    local gap = math.max(math.sqrt(rx * rx + ry * ry + rz * rz), 1.0)
    local invG = 1.0 / gap
    local lx, ly, lz = rx * invG, ry * invG, rz * invG

    local fwd, right, up = t.forward, t.right, t.up
    local ef = (target.vehicle and target.vehicle.isValid and target.vehicle.transform)
        and target.vehicle.transform.forward or ZERO_VEC
    local tv = f.targetVel or ZERO_VEC
    local ta = f.targetAccel or ZERO_VEC
    local ov = f.velocity or (fwd * math.max(f.speed, 65.0))

    local closing = -((tv.x - ov.x) * lx + (tv.y - ov.y) * ly + (tv.z - ov.z) * lz)
    local ownDot = math.clamp(fwd.x * lx + fwd.y * ly + fwd.z * lz, -1.0, 1.0)
    local enemyAimDot = math.clamp(-(ef.x * lx + ef.y * ly + ef.z * lz), -1.0, 1.0)
    local enemyAta = math.acos(enemyAimDot)
    local aspect = math.acos(math.clamp(ef.x * lx + ef.y * ly + ef.z * lz, -1.0, 1.0))

    -- 2-iteration 3D ballistic and jerk-adaptive centripetal acceleration lead.
    -- Steady turns use full BFM_ACCEL_LEAD_K; high-jerk jinking damps accel lead to 30% so aim stays centered.
    local gun = gunLine(f.vehicle)
    local ax, ay, az = rx, ry, rz
    if gun then
        local ownFwdSpd = math.max(ov.x * fwd.x + ov.y * fwd.y + ov.z * fwd.z, 0.0)
        local rSpd = gun.speed + ownFwdSpd
        local jerkFrac = math.clamp(((f.targetJerk or 0.0) - 35.0) / 110.0, 0.0, 1.0)
        local effAccK = BFM_ACCEL_LEAD_K * (1.0 - 0.70 * jerkFrac)
        local tf = gap / rSpd
        local ak = effAccK * tf * tf
        ax = rx + tv.x * tf + ta.x * ak
        ay = ry + tv.y * tf + ta.y * ak
        az = rz + tv.z * tf + ta.z * ak
        local aimLen = math.sqrt(ax * ax + ay * ay + az * az)
        tf = aimLen / rSpd
        ak = effAccK * tf * tf
        ax = rx + tv.x * tf + ta.x * ak
        ay = ry + tv.y * tf + ta.y * ak + 0.5 * gun.gravity * tf * tf
        az = rz + tv.z * tf + ta.z * ak
    end
    local aimMag = math.max(math.sqrt(ax * ax + ay * ay + az * az), 1e-4)
    local aimX, aimY, aimZ = ax / aimMag, ay / aimMag, az / aimMag
    local aimAta = math.acos(math.clamp(fwd.x * aimX + fwd.y * aimY + fwd.z * aimZ, -1.0, 1.0))

    -- LOS angular velocity in body frame for gun-track feedforward.
    local rvx, rvy, rvz = tv.x - ov.x, tv.y - ov.y, tv.z - ov.z
    f.bfmLosPitchRate = math.clamp((rvx * up.x + rvy * up.y + rvz * up.z) * invG, -1.2, 1.2)
    f.bfmLosYawRate = math.clamp((rvx * right.x + rvy * right.y + rvz * right.z) * invG, -1.2, 1.2)

    -- Horizontal perpendicular vector to LOS (cross(worldUp, los) = (lz, 0, -lx))
    local sl = math.sqrt(lx * lx + lz * lz)
    local sx, sz = sl > 1e-3 and (lz / sl) or right.x, sl > 1e-3 and (-lx / sl) or right.z
    local turnSign = (sx * right.x + sz * right.z) >= 0 and 1.0 or -1.0

    -- Dynamic pursuit speed target:
    --   * Turning hard (aimAta >= 0.38): corner speed (76.5 m/s) for tightest turn radius.
    --   * Closing into WEZ (gap > 205 m, aimAta < 0.38): full throttle (105 m/s) to close on extending targets.
    --   * Saddled on 6-o'clock (gap <= 205 m): match target speed to stay in range without overshooting.
    local pursuitSpd = BFM_CORNER_SPEED
    if aimAta < 0.38 then
        if gap > 205.0 and closing < 15.0 then
            pursuitSpd = 105.0
        elseif gap <= 205.0 and aspect < 1.25 then
            pursuitSpd = math.clamp(f.speed - closing * 0.85, 64.0, 94.0)
        end
    end

    -- Immediate anti-ramming offset inside breakDist (scales with head-on closing speed so 160 m/s merges
    -- break ~0.9 s before impact along a deterministic right-of-way side rather than turning into each other).
    local floorY = p.y - math.min(agl, f.aheadClearance or agl)
    local desX, desY, desZ = aimX, aimY, aimZ
    local wantSpd = pursuitSpd
    local mode = "pursuit"
    local headOnFast = closing > 65.0
    local breakDist = headOnFast and math.max(AIR_BREAK, math.min(closing * BFM_MERGE_TTC, BFM_MERGE_BREAK_MAX)) or AIR_BREAK

    if gap < breakDist or Clock.now < (f.bfmBreakUntil or 0) then
        mode = "merge"
        if gap < breakDist then
            f.bfmBreakUntil = Clock.now + BFM_BREAK_HOLD
            f.bfmBreakSign = f.bfmBreakSign or (headOnFast and 1.0 or turnSign)
        end
        local bSign = f.bfmBreakSign or (headOnFast and 1.0 or turnSign)
        desX = sx * (0.85 * bSign) + lx * 0.25
        desY = 0.24
        desZ = sz * (0.85 * bSign) + lz * 0.25
        wantSpd = BFM_CORNER_SPEED
    else
        f.bfmBreakSign = nil
        -- Hold active firing solution when already aligned inside WEZ.
        local inActiveWez = gap < 430.0 and aimAta < 0.16 and (enemyAimDot < 0.92 or gap < 220.0)
        if not inActiveWez then
            -- Receding-horizon candidate selection (evaluates 1.5 s future geometry for each maneuver).
            local bestScore = -1e9
            local prevMode = f.bfmMode or "pursuit"

            -- 1. Direct Lead-Pursuit (WEZ gun track with dynamic Boyd E-M pursuit/WEP speed)
            bestScore, desX, desY, desZ, wantSpd, mode = tryBfmCandidate(
                p.x, p.y, p.z, fwd.x, fwd.y, fwd.z, f.speed,
                tp.x, tp.y, tp.z, tv.x, tv.y, tv.z, ta.x, ta.y, ta.z,
                aimX, aimY, aimZ, pursuitSpd, "pursuit", prevMode, floorY,
                bestScore, desX, desY, desZ, wantSpd, mode)

            -- 2. High Yo-Yo (trade excess closing speed for altitude & tighter turn radius)
            if aspect < 1.55 and gap < 260.0 and closing > 10.0 then
                bestScore, desX, desY, desZ, wantSpd, mode = tryBfmCandidate(
                    p.x, p.y, p.z, fwd.x, fwd.y, fwd.z, f.speed,
                    tp.x, tp.y, tp.z, tv.x, tv.y, tv.z, ta.x, ta.y, ta.z,
                    lx - ef.x * 0.30, ly - ef.y * 0.30 + 0.50, lz - ef.z * 0.30, BFM_CORNER_SPEED - 9.0, "yoyo", prevMode, floorY,
                    bestScore, desX, desY, desZ, wantSpd, mode)
            end

            -- 3. Low Yo-Yo / Energy Recovery (only when genuinely slow below corner speed or bandit is below)
            if agl > 240.0 and (f.speed < BFM_CORNER_SPEED - 6.0 or (gap > 260.0 and ry < -35.0)) then
                bestScore, desX, desY, desZ, wantSpd, mode = tryBfmCandidate(
                    p.x, p.y, p.z, fwd.x, fwd.y, fwd.z, f.speed,
                    tp.x, tp.y, tp.z, tv.x, tv.y, tv.z, ta.x, ta.y, ta.z,
                    aimX, aimY - 0.22, aimZ, BFM_CORNER_SPEED + 6.0, "yoyo", prevMode, floorY,
                    bestScore, desX, desY, desZ, wantSpd, mode)
            end

            -- 4. Vertical climb / oblique intercept (capped at +0.28 climb to avoid stalling under a high perch).
            if (gap > 220.0 or ry > 45.0) and f.speed > 76.0 and agl < BFM_SOFT_CEILING - 80.0 then
                local climbY = math.min(aimY + 0.18, 0.28)
                bestScore, desX, desY, desZ, wantSpd, mode = tryBfmCandidate(
                    p.x, p.y, p.z, fwd.x, fwd.y, fwd.z, f.speed,
                    tp.x, tp.y, tp.z, tv.x, tv.y, tv.z, ta.x, ta.y, ta.z,
                    aimX, climbY, aimZ, 102.0, "pursuit", prevMode, floorY,
                    bestScore, desX, desY, desZ, wantSpd, mode)
            end

            -- 5. Defensive out-of-plane oblique break-turn into attacker to spoil rear gun track and force overshoots.
            local recentlyHit = f.planeHitAt ~= nil and (Clock.now - f.planeHitAt) < BFM_DEF_HOLD and ownDot < 0.35
            local highBoomThreat = ry > 45.0 and gap < 410.0 and enemyAta < 0.38 and ownDot < 0.72
            local rawRearThreat = (gap < BFM_THREAT_RANGE and enemyAta < BFM_THREAT_CONE and ownDot < 0.12) or highBoomThreat or recentlyHit
            if rawRearThreat then
                f.bfmDefendUntil = math.max(f.bfmDefendUntil or 0, Clock.now + 0.70)
            elseif ownDot > 0.55 then
                f.bfmDefendUntil = 0
            end
            local rearThreat = rawRearThreat or (Clock.now < (f.bfmDefendUntil or 0) and ownDot < 0.45)
            if rearThreat then
                f.bfmJinkPhase = (f.bfmJinkPhase or 0.0) + deltaTime * 3.4
                -- Against a high diving threat: break flat or slightly under to force an overshoot;
                -- against a co-altitude tail threat: modulate vertically to spoil 2nd-order centripetal lead.
                local baseClimb = agl < 220.0 and 0.30 or (highBoomThreat and 0.04 or 0.12)
                local jinkY = baseClimb + (agl > 180.0 and (highBoomThreat and 0.14 or 0.28) * math.sin(f.bfmJinkPhase) or 0.10)
                bestScore, desX, desY, desZ, wantSpd, mode = tryBfmCandidate(
                    p.x, p.y, p.z, fwd.x, fwd.y, fwd.z, f.speed,
                    tp.x, tp.y, tp.z, tv.x, tv.y, tv.z, ta.x, ta.y, ta.z,
                    sx * (0.88 * turnSign) + lx * 0.26, jinkY, sz * (0.88 * turnSign) + lz * 0.26, BFM_CORNER_SPEED, "defend", prevMode, floorY,
                    bestScore, desX, desY, desZ, wantSpd, mode)
                bestScore, desX, desY, desZ, wantSpd, mode = tryBfmCandidate(
                    p.x, p.y, p.z, fwd.x, fwd.y, fwd.z, f.speed,
                    tp.x, tp.y, tp.z, tv.x, tv.y, tv.z, ta.x, ta.y, ta.z,
                    sx * (-0.88 * turnSign) + lx * 0.26, jinkY, sz * (-0.88 * turnSign) + lz * 0.26, BFM_CORNER_SPEED, "defend", prevMode, floorY,
                    bestScore, desX, desY, desZ, wantSpd, mode)
            end

            -- 6. Defensive rolling scissors overshoot trap when a close attacker is closing fast.
            if rearThreat and gap < BFM_SCISS_RANGE and closing > 4.0 and agl > 145.0 then
                f.bfmScissPhase = (f.bfmScissPhase or 0.0) + deltaTime * BFM_SCISS_FREQ
                local scSign = math.sin(f.bfmScissPhase) >= 0 and 1.0 or -1.0
                bestScore, desX, desY, desZ, wantSpd, mode = tryBfmCandidate(
                    p.x, p.y, p.z, fwd.x, fwd.y, fwd.z, f.speed,
                    tp.x, tp.y, tp.z, tv.x, tv.y, tv.z, ta.x, ta.y, ta.z,
                    sx * (0.88 * scSign) + lx * 0.26, 0.28 * math.cos(f.bfmScissPhase), sz * (0.88 * scSign) + lz * 0.26, BFM_CORNER_SPEED - 14.0, "scissors", prevMode, floorY,
                    bestScore, desX, desY, desZ, wantSpd, mode)
            end
        end
    end

    -- Soft inward combat-area boundary inside BFM (turns back smoothly before PLANE_AREA_RADIUS).
    if away > BFM_SOFT_AREA_R and middle then
        local inX, inZ = (middle.x - p.x) / math.max(away, 1.0), (middle.z - p.z) / math.max(away, 1.0)
        local blend = math.clamp((away - BFM_SOFT_AREA_R) / 130.0, 0.0, 0.85)
        desX = desX * (1.0 - blend) + inX * blend
        desZ = desZ * (1.0 - blend) + inZ * blend
    end

    -- Hard-deck terrain awareness and soft ceiling inside BFM.
    local minClear = math.min(agl, f.aheadClearance or agl)
    if minClear < BFM_TERRAIN_DECK then
        local floorBias = math.clamp((BFM_TERRAIN_DECK - minClear) / 60.0, 0.0, 1.0)
        desY = math.max(desY, 0.20 + 0.55 * floorBias)
    elseif agl > BFM_SOFT_CEILING then
        local ceilBias = math.clamp((agl - BFM_SOFT_CEILING) / 140.0, 0.0, 1.0)
        desY = math.min(desY, 0.10 - 0.35 * ceilBias)
    end

    local dm = math.max(math.sqrt(desX * desX + desY * desY + desZ * desZ), 1e-4)
    desX, desY, desZ = desX / dm, desY / dm, desZ / dm

    -- High-Pk dynamic air-to-air firing gate + overheat burst control
    local fireCone = math.min(math.max(BFM_FIRE_MISS / gap, 0.020), BFM_FIRE_CONE_MAX)
    local wantFire = gap < BFM_FIRE_RANGE and aimAta < fireCone
    if wantFire and Clock.now < (f.burstPauseUntil or 0) then
        wantFire = false
    elseif wantFire then
        f.burstStart = f.burstStart or Clock.now
        if Clock.now - f.burstStart > BURST_MAX then
            Stats.Add("planeBurstPauses")
            f.burstStart, f.burstPauseUntil = nil, Clock.now + BURST_GAP
            wantFire = false
        end
    else
        f.burstStart = nil
    end

    -- State transition telemetry counters
    if f.bfmMode ~= mode then
        f.bfmMode = mode
        if mode == "merge" then
            Stats.Add("planeBfmMerge")
        elseif mode == "defend" then
            Stats.Add("planeBfmDefend")
        elseif mode == "scissors" then
            Stats.Add("planeBfmScissors")
        elseif mode == "yoyo" then
            Stats.Add("planeBfmYoYo")
        else
            Stats.Add("planeBfmPursuit")
        end
    end

    return desX, desY, desZ, wantSpd, wantFire, mode, gun
end

-- Singularity-free 3D Body-Frame Lift-Vector Fly-by-Wire Controller for Ace BFM.
-- Respects runtime-learned axis signs (l.roll, l.pitch, l.yaw), hard-deck anti-inversion,
-- corner-speed throttle governor, and STALL_PROTECT_SPEED.
local function applyAirBfmControls(f, t, a, agl, rollRate, noseUpRate, l, move, desX, desY, desZ, wantSpd, mode, deltaTime)
    local fwd, right, up = t.forward, t.right, t.up
    local bFwd = desX * fwd.x + desY * fwd.y + desZ * fwd.z
    local bRight = desX * right.x + desY * right.y + desZ * right.z
    local bUp = desX * up.x + desY * up.y + desZ * up.z
    local ata = math.acos(math.clamp(bFwd, -1.0, 1.0))

    -- Estimate body yaw rate for crisp rudder damping
    local yawRate = 0.0
    if f.bfmPrevFwdX and deltaTime > 1e-4 and deltaTime < 0.25 then
        local dYaw = math.atan2(-(f.bfmPrevFwdX * right.x + f.bfmPrevFwdY * right.y + f.bfmPrevFwdZ * right.z),
            f.bfmPrevFwdX * fwd.x + f.bfmPrevFwdY * fwd.y + f.bfmPrevFwdZ * fwd.z)
        yawRate = math.clamp(dYaw / deltaTime, -2.0, 2.0)
    end
    f.bfmPrevFwdX, f.bfmPrevFwdY, f.bfmPrevFwdZ = fwd.x, fwd.y, fwd.z

    local minClear = math.min(agl, f.aheadClearance or agl)
    local skyNorm = math.sqrt(right.y * right.y + up.y * up.y)
    local skyUp = skyNorm > 0.08 and (up.y / skyNorm) or 1.0
    local rollCmd, pitchUp, yawRight
    if ata > BFM_FINE_ATA then
        -- Large-angle 3D lift-vector roll and turn pull (pitch damping fades out above 0.45 rad).
        -- Stay upright for shallow nose-down angles or below hard deck so small pitch corrections never flip inverted.
        f.pitchI, f.yawI = 0.0, 0.0
        local allowInvert = minClear >= BFM_ANTI_INVERT_AGL and ata > BFM_INVERT_MIN_ATA and desY < BFM_INVERT_MAX_DESY
        local rollUp = allowInvert and bUp or math.max(bUp, BFM_UPRIGHT_MIN_BUP)
        local lvRollErr = math.atan2(bRight, rollUp)
        if not allowInvert and skyNorm > 0.08 then
            local targetBank = a.roll + lvRollErr
            if targetBank > BFM_UPRIGHT_MAX_BANK then
                lvRollErr = BFM_UPRIGHT_MAX_BANK - a.roll
            elseif targetBank < -BFM_UPRIGHT_MAX_BANK then
                lvRollErr = -BFM_UPRIGHT_MAX_BANK - a.roll
            end
        end
        rollCmd = math.clamp(lvRollErr * BFM_ROLL_KP_LV - rollRate * BFM_ROLL_KD_LV, -1.0, 1.0)
        -- Allow turn pull once lift vector is within ~68 deg of target plane.
        local align = math.clamp(math.cos(lvRollErr) * 1.25, 0.0, 1.0)
        local deadlock = bFwd < -0.5 and math.abs(bRight) < 0.25 and math.abs(bUp) < 0.25
        local rawPull = deadlock and 1.0 or math.clamp(ata * BFM_PITCH_PULL, 0.25, 1.0)
        local dampScale = math.clamp((0.45 - ata) / 0.27, 0.0, 1.0)
        if not allowInvert and bUp < 0.0 and math.abs(bRight) < 0.35 then
            pitchUp = math.clamp(bUp * 2.5 - noseUpRate * (BFM_PITCH_KD * dampScale), -0.45, 0.25)
        else
            pitchUp = math.clamp(rawPull * align - noseUpRate * (BFM_PITCH_KD * dampScale), -0.35, 1.0)
        end
        yawRight = math.clamp(bRight * 2.4 - yawRate * 0.28, -1.0, 1.0)
    else
        -- Fine WEZ gun track: keep wings upright with gentle bank alignment and LOS-rate feedforward
        -- instead of lift-vector rolling inverted on small nose-down corrections.
        local pErr = math.atan2(bUp, math.max(bFwd, 0.2))
        local yErr = math.atan2(bRight, math.max(bFwd, 0.2))
        f.pitchI = math.clamp((f.pitchI or 0.0) + pErr * deltaTime, -0.22, 0.22)
        f.yawI = math.clamp((f.yawI or 0.0) + yErr * deltaTime, -0.26, 0.26)
        local fineRoll = bRight * BFM_GUN_ROLL_KP
        if skyUp < 0.45 and skyNorm > 0.08 then
            fineRoll = math.atan2(right.y, up.y) * 2.4
        end
        local ffPitch = (f.bfmLosPitchRate or 0.0) * BFM_LOS_FF_GAIN
        local ffYaw = (f.bfmLosYawRate or 0.0) * BFM_LOS_FF_GAIN
        rollCmd = math.clamp(fineRoll - rollRate * BFM_GUN_ROLL_KD, -1.0, 1.0)
        pitchUp = math.clamp(pErr * BFM_GUN_PITCH_KP + ffPitch + f.pitchI * 7.5 - noseUpRate * (BFM_PITCH_KD * 1.15), -1.0, 1.0)
        yawRight = math.clamp(yErr * BFM_GUN_YAW_KP + ffYaw + f.yawI * 5.0 - yawRate * 0.30, -1.0, 1.0)
    end

    -- Hard-deck terrain protection using singularity-free sky-plane uprightness.
    local steepDiveLow = minClear < 285.0 and fwd.y < -0.42
    if steepDiveLow or (minClear < BFM_ANTI_INVERT_AGL and skyUp < 0.45) then
        local levelErr = skyNorm > 0.08 and math.atan2(right.y, up.y) or 0.0
        rollCmd = math.clamp(levelErr * 3.0 - rollRate * 0.42, -1.0, 1.0)
        local pullGate = skyUp > 0.35 and 1.0 or math.clamp(skyUp * 1.6, 0.0, 1.0)
        pitchUp = math.clamp(1.0 * pullGate - noseUpRate * 0.20, 0.0, 1.0)
    elseif minClear < BFM_TERRAIN_DECK and a.pitch < 0.08 then
        local levelErr = skyNorm > 0.08 and math.atan2(right.y, up.y) or 0.0
        rollCmd = math.clamp(levelErr * 2.4 - rollRate * 0.42, -1.0, 1.0)
        pitchUp = math.clamp(math.max(pitchUp, 0.85 * math.max(skyUp, 0.0)), 0.0, 1.0)
    end

    -- Anticipatory throttle governor: full throttle when climbing while holding corner speed in horizontal turns.
    local thr = math.clamp(0.55 + (wantSpd - f.speed) * 0.05, 0.25, 1.0)
    if mode == "scissors" then
        thr = BFM_SCISS_THROTTLE
    elseif fwd.y > 0.14 and f.speed < 88.0 then
        thr = 1.0
    end
    if f.speed < STALL_PROTECT_SPEED then
        local sf = math.clamp((STALL_PROTECT_SPEED - f.speed) / 12.0, 0.0, 1.0)
        if pitchUp > 0 then
            pitchUp *= (1.0 - 0.72 * sf)
        end
        if a.pitch > 0.22 then
            pitchUp = math.min(pitchUp, -0.20 * sf)
        end
        thr = 1.0
    end

    move.forward = thr
    move.roll = rollCmd * (l.roll or 1)
    move.pitch = math.clamp(pitchUp, -1.0, 1.0) * (l.pitch or -1)
    move.turn = math.clamp(-yawRight, -1.0, 1.0) * (l.yaw or 1)
end

-- One think while bot.flight: writes bot.move (forward = throttle, pitch, roll, turn = yaw). False when the flight is
-- over (out of the plane, or the plane gone).
function Flying.Update(bot, deltaTime)
    local f = bot.flight
    local move = bot.move
    if not f.vehicle.isValid or not bot.player.inVehicle then
        Stats.Add(f.vehicle.isValid and "planeFlightsLeft" or "planeFlightsLost")
        if f.deployKey and not f.vehicle.isValid and Clock.now - f.start < 3 then
            lostOnSpawn[f.deployKey] = Clock.now + 600
            Stats.Add("planesLostOnSpawn")
        end
        Log.Limited("plane end", string.format("%s: the %s flight is over after %.0f s in phase %s (%s)", bot.name, f.short,
            Clock.now - f.start, f.phase, f.vehicle.isValid and "out of it" or "the plane is gone"))
        endFlight(bot, f, true)
        return false
    end
    local t = f.vehicle.transform
    local a = attitude(t)
    local rollRate, noseUpRate = updateBodyRates(f, t, deltaTime)
    local p = t.trans
    if a.inverted and not f.wasInverted and f.phase == "cruise" then
        Stats.Add("planeInverted")
        Log.Limited("plane inverted", string.format("%s's %s upside down (roll %.2f, pitch %.2f) at %.0f m/s - wings back before any pull",
            bot.name, f.short, a.roll, a.pitch, f.speed))
    end
    f.wasInverted = a.inverted
    if f.lastPosition and deltaTime > 0 then
        f.speed = vector.magnitude(p - f.lastPosition) / deltaTime
        f.velocity = (p - f.lastPosition) / deltaTime
    end
    f.lastPosition = p
    local agl = heightOverGround(p, f.phase == "takeoff")
    -- A miss in the air (1000) is mostly the ground within 8 m (the ray starts inside it): carry the last real reading
    -- on, less the height lost since.
    if agl >= 1000 and f.phase ~= "takeoff" and f.lastAgl then
        agl = math.max(f.lastAgl - (f.lastAglY - p.y), 0)
        Stats.Add("planeHeightMisses")
    else
        f.lastAgl, f.lastAglY = agl, p.y
    end
    -- How fast the height over the ground changes, smoothed over ~0.5 s (the escape's hard turn on a rising slope).
    if f.prevAgl and deltaTime > 0 then
        f.aglRate = (f.aglRate or 0) + ((agl - f.prevAgl) / deltaTime - (f.aglRate or 0)) * math.min(deltaTime * 2, 1)
    end
    f.prevAgl = agl
    local l = learned[f.typeName]
    move.forward, move.pitch, move.roll, move.turn = 1.0, 0, 0, 0

    if f.phase == "takeoff" then
        -- Up past AIR_MIN (or an air spawn): on to the probe. Rolling fast enough: pull with the known sign, else -0.6
        -- (EIAPitch + is usually nose down), checked after 0.5 s and reversed if the nose didn't come up.
        if agl > AIR_MIN then
            setPhase(f, (l.pitch and l.roll and l.yaw) and "cruise" or "probe")
            f.step, f.stepStart, f.samples = 1, Clock.now, {}
            return true
        end
        if f.speed >= ROTATE_SPEED or Clock.now - f.phaseStart > 12 then
            local sign = l.pitch or f.trySign or -1
            f.trySign = sign
            f.pullStart = f.pullStart or Clock.now
            f.pullPitch = f.pullPitch or a.pitch
            move.pitch = 0.6 * sign
            if not l.pitch and Clock.now - f.pullStart > 0.5 then
                local change = a.pitch - f.pullPitch
                if change > PROBE_MIN then
                    l.pitch = sign
                    Log.Info(string.format("plane controls: %s pitch %+d (the nose rose %.3f rad on the takeoff pull, %.0f m/s)", f.short, sign, change, f.speed))
                else
                    Log.Limited("plane pull", string.format("%s's %s: pull %+.1f raised the nose %.3f rad at %.0f m/s - the other way", bot.name, f.short,
                        0.6 * sign, change, f.speed))
                    f.trySign, f.pullStart, f.pullPitch = -sign, nil, nil
                end
            end
        end
        if Clock.now - f.phaseStart > 45 then
            Stats.Add("planeTakeoffsFailed")
            Log.Limited("plane takeoff", string.format("%s's %s still on the ground after 45 s (%.0f m up, %.0f m/s) - out", bot.name, f.short, agl, f.speed))
            local left = bot.player:ExitVehicle(true)
            if left or not bot.player.inVehicle then
                endFlight(bot, f, true, true)
            end
        end
        return true
    end

    if f.phase == "probe" then
        while f.step <= #PROBE and PROBE[f.step][1] ~= "level" and l[PROBE[f.step][1]] do
            f.step += 1
        end
        if f.step > #PROBE then
            f.step, f.samples = 1, {}
            if l.pitch and l.roll then
                setPhase(f, "cruise")
            end
            return true
        end
        local step = PROBE[f.step]
        if step[1] ~= "level" then
            move[step[1] == "yaw" and "turn" or step[1]] = 1.0
        end
        -- (The nose held level meanwhile, with the pitch learned on takeoff.)
        if l.pitch and step[1] ~= "pitch" then
            move.pitch = math.clamp((0.1 - a.pitch) * 3.0, -1, 1) * l.pitch
        end
        if Clock.now - f.stepStart >= step[2] then
            f.samples[f.step] = a
            if step[1] ~= "level" then
                local before = f.samples[f.step - 1]
                local change = step[1] == "pitch" and (a.pitch - before.pitch)
                    or step[1] == "roll" and wrapPi(a.roll - before.roll)
                    or -wrapPi(a.heading - before.heading)
                Stats.Add("planeProbeSteps")
                if math.abs(change) >= PROBE_MIN then
                    l[step[1]] = change >= 0 and 1 or -1
                end
                Log.Info(string.format("plane probe: %s, %s +1 for %.1f s -> %s %+.3f rad (%.0f m up, %.0f m/s)%s", f.short, step[1], step[2],
                    step[1] == "pitch" and "nose up" or step[1] == "roll" and "roll" or "turn right", change, agl, f.speed,
                    math.abs(change) >= PROBE_MIN and "" or " - no answer"))
            end
            f.step += 1
            f.stepStart = Clock.now
            if f.step > #PROBE then
                Log.Info(string.format("plane controls: %s pitch %s, roll %s, yaw %s", f.short, tostring(l.pitch), tostring(l.roll), tostring(l.yaw)))
                f.step, f.samples = 1, {}
                if l.pitch and l.roll then
                    setPhase(f, "cruise")
                end
            end
        end
        return true
    end

    -- Cruise: round the map's middle - heading to it beyond ORBIT_RADIUS, else a wide circle; bank for the heading error,
    -- nose for the height error.
    local middle = mapMiddle() or p
    local dx, dz = middle.x - p.x, middle.z - p.z
    local away = math.sqrt(dx * dx + dz * dz)
    -- Hold the release flight-path pitch while an armed bomb bay is opening/detaching (~0.65 s) so pulling up early
    -- does not change vy/fall time and lob the bomb past the target!
    local bombDetaching = f.press ~= nil and Clock.now < (f.press.untilT - BOMB_FIRE + 0.15)
    local wantHeading = (not bombDetaching and away > ORBIT_RADIUS) and math.atan2(dx, dz) or a.heading
    local attackPitch = bombDetaching and (f.bombReleasePitch or math.clamp(a.pitch, -0.15, 0.05)) or nil
    local wasBombLining = f.bombLining
    bot.action.fire = false
    f.bombLining = false
    -- Just hit by an enemy plane: break toward it (the turn that takes it off this plane's tail) for EVADE_TIME s, the
    -- run dropped, at the cruise's height; then it's the preferred target. The terrain pull-up below still wins.
    if f.planeHitAt and Clock.now - f.planeHitAt < 1.0 and Clock.now >= (f.evadeReady or 0) and not f.pullingUp
        and agl > EVADE_MIN_AGL and (not f.diving or agl > 150) and l.roll then
        local by = f.planeHitBy and f.planeHitBy.isValid and f.planeHitBy.transform
        local bearing = by and wrapPi(math.atan2(by.trans.x - p.x, by.trans.z - p.z) - a.heading) or 1
        local side = bearing >= 0 and 1 or -1
        f.evadeUntil, f.evadeReady = Clock.now + EVADE_TIME, Clock.now + EVADE_COOLDOWN
        f.evadeHeading = a.heading + side * EVADE_TURN
        if f.planeHitBy and f.planeHitBy.isValid then
            f.revengeId, f.revengeUntil = f.planeHitBy.uniqueId, Clock.now + REVENGE_TIME
        end
        Stats.Add("planeEvades")
        Log.Limited("plane evade", string.format("%s's %s hit by %s's plane (%s, %.0f m off, bearing %+.2f rad) - breaking %s for %.0f s, %.0f m over the ground, %.0f m/s%s",
            bot.name, f.short, f.planeHitName or "?", by and (tostring(f.planeHitBy.controllableType):match("[^/]+$") or "?") or "gone",
            by and vector.magnitude(by.trans - p) or -1, bearing, side > 0 and "right" or "left", EVADE_TIME, agl, f.speed,
            f.diving and ", dive dropped" or ""))
        f.target, f.targetAir, f.targetGround, f.diving, f.runKind, f.prevAlong = nil, nil, nil, false, nil, nil
        f.airChaseStart = nil
        cancelPress(bot, f)
        bombDetaching = false
        attackPitch = nil
    end
    local evading = Clock.now < (f.evadeUntil or 0)
    if evading then
        wantHeading = f.evadeHeading
    end
    -- Proactive 6-o'clock threat radar (4 Hz) or recent air-to-air hit while not evading.
    -- Periodic radar never interrupts an active ground/bomb run or release in progress; only a fresh hit (newHit) does.
    local bfmActive = false
    local bfmDesX, bfmDesY, bfmDesZ, bfmWantSpd, bfmMode = 0.0, 0.0, 1.0, BFM_CORNER_SPEED, nil
    if not evading and l.pitch and l.roll and not f.pullingUp and agl > EVADE_MIN_AGL then
        local newHit = f.planeHitAt ~= nil and f.planeHitAt ~= f.threatHitSeen
        local scanDue = not f.threatCheckAt or Clock.now - f.threatCheckAt >= BFM_THREAT_PERIOD
        local onAttackRun = f.diving or wasBombLining or bombDetaching or f.press ~= nil
            or f.targetGround ~= nil or (f.target ~= nil and not f.targetAir)
        local allowScan = scanDue and not onAttackRun
            and Clock.now >= (f.extendUntil or 0)
            and Clock.now >= (f.airChaseCooldownUntil or 0)
        if allowScan or newHit then
            if allowScan then
                f.threatCheckAt = Clock.now
            end
            if newHit then
                f.threatHitSeen = f.planeHitAt
            end
            local threat = allowScan and findAirThreat(bot, f, p, t.forward, AIR_TARGET_AGL) or nil
            if not threat and f.planeHitAt and Clock.now - f.planeHitAt < BFM_DEF_HOLD and f.planeHitBy and f.planeHitBy.isValid then
                local hitThreat = airEntry(f.planeHitBy, bot.player.teamId)
                local hitFloor = hitThreat and hitThreat.id == f.target and (AIR_TARGET_AGL * 0.60) or AIR_TARGET_AGL
                if hitThreat and airInReach(hitThreat.position, p, hitFloor) then
                    threat = hitThreat
                end
            end
            if threat and f.target ~= threat.id then
                f.target = threat.id
                f.targetAir = threat.vehicle
                f.targetGround = nil
                f.diving = false
                f.runKind = "guns"
                f.prevAlong = nil
                f.extendUntil = 0
                f.airChaseStart = f.airChaseStart or Clock.now
                cancelPress(bot, f)
                bombDetaching = false
                attackPitch = nil
            end
        end
    end
    local activeTargetPos = nil
    if not evading and l.pitch and l.roll and Clock.now >= (f.extendUntil or 0) then
        local target = attackTarget(bot, f, p, a.heading)
        if target and target.air then
            bfmActive = true
            activeTargetPos = target.position
            local wantFire, gun
            bfmDesX, bfmDesY, bfmDesZ, bfmWantSpd, wantFire, bfmMode, gun = computeAirBfm(bot, f, t, p, agl, middle, away, target, deltaTime)
            wantHeading = math.atan2(bfmDesX, bfmDesZ)
            if wantFire then
                bot.action.fire = true
                Stats.Add("planeAirGunTicks")
                f.fireTime = (f.fireTime or 0) + deltaTime
                if gun and f.velocity then
                    traceShot(bot, f, p, t.forward, target, gun)
                end
            end
        elseif target then
            activeTargetPos = target.position
            local tx, ty, tz = target.position.x - p.x, target.position.y + 1.0 - p.y, target.position.z - p.z
            local range = math.sqrt(tx * tx + tz * tz)
            wantHeading = math.atan2(tx, tz)
            local turnError = math.abs(wrapPi(wantHeading - a.heading))
            -- Line up first at cruise height, then dive wings near level (a banked dive loses height and aim). Not
            -- while the target lies steeper below than the dive can go: the cruise brings the plane down first.
            local truePitch = math.atan2(ty, range)
            local picked = f.runKind == nil
            if picked then
                f.prevAlong = nil
                f.bombGravity = Clock.now >= (f.bombsEmptyUntil or 0) and bombGravity(f.vehicle, f) or nil
                f.runKind = (not f.noBombs and f.bombGravity
                    and (target.ground or math.random() < 0.5 or Clock.now < (f.bombLowUntil or 0))) and "bomb" or "guns"
            end
            local gravity = f.bombGravity or BOMB_GRAVITY
            -- Where a release from BOMB_AGL over the target would be: the glide down to it has to fit before that.
            local lowLead = f.speed * math.sqrt(2 * BOMB_AGL / gravity)
            if picked then
                -- No room for a BOMB_GLIDE slope down to releasable height: away and low first, the next pick from there.
                -- A plane already in its low cruise flies it anyway.
                if f.runKind == "bomb" and Clock.now >= (f.bombLowUntil or 0)
                    and range - lowLead < math.max(-ty - (BOMB_AGL + BOMB_HIGH * 0.6), 0) / math.tan(BOMB_GLIDE) then
                    Stats.Add("planeBombGoLow")
                    Log.Limited("plane bomb low", string.format("%s's %s: %.0f m over %s, %.0f m off - no room to come down, extending low first",
                        bot.name, f.short, -ty, target.player.name, range))
                    f.target, f.targetAir, f.targetGround, f.runKind, f.prevAlong, f.extendUntil = nil, nil, nil, nil, nil, Clock.now + EXTEND_TIME
                    f.bombLowUntil = Clock.now + EXTEND_TIME + BOMB_LOW_TIME
                    target, activeTargetPos = nil, nil
                end
            end
            if not target then
                -- (Extending low.)
            elseif f.runKind == "bomb" then
                -- Fire is held only once the slot is in hand, BOMB_PRESS - BOMB_FIRE s after the press.
                -- Account for altitude lost during that delay so diving bomb releases don't systematically land short!
                local delay = BOMB_PRESS - BOMB_FIRE
                local v = f.velocity or vector.create(0, 0, 0)
                local sink = -v.y
                local dropHeight = math.max(-ty - sink * delay, 1)
                local fall = (math.sqrt(sink * sink + 2 * gravity * dropHeight) - sink) / gravity
                local flat = math.sqrt(v.x * v.x + v.z * v.z)
                local lead = (flat > 1 and flat or f.speed) * fall
                -- At where the target will be when the bomb lands (a runner covers 15-20 m; the blast radius is 12 m).
                trackTarget(f, target, deltaTime)
                local aim = target.position + f.targetVel * (delay + fall)
                local ax, az = aim.x - p.x, aim.z - p.z
                range = math.sqrt(ax * ax + az * az)
                -- The ground track onto the aim, not the nose: the plane crabs a little, enough to miss BOMB_ACROSS.
                local crab = flat > 1 and wrapPi(math.atan2(v.x, v.z) - a.heading) or 0
                wantHeading = math.atan2(ax, az) - crab
                turnError = math.abs(wrapPi(wantHeading - a.heading))
                -- Where a press now would land against that point, along the flight and across it.
                local hx, hz = v.x / math.max(flat, 1), v.z / math.max(flat, 1)
                local ex, ez = p.x + v.x * (delay + fall) - aim.x, p.z + v.z * (delay + fall) - aim.z
                local along, across = ex * hx + ez * hz, ex * hz - ez * hx
                -- Lined up: steered as finely as a gun dive (the cruise's bank alone is too coarse).
                f.bombLining = turnError < DIVE_LINEUP
                -- Down the slope that reaches BOMB_AGL over the target at lowLead out; never under BOMB_AGL over the ground.
                local slope = -math.atan2(-ty - BOMB_AGL, math.max(range - lowLead, 100))
                -- (The floor over the highest ground ahead, as the cruise holds it, not only the ground below.)
                local floorAgl = math.min(agl, f.aheadClearance or agl)
                attackPitch = math.clamp(math.max(slope, (BOMB_AGL - floorAgl) * 0.01), -MAX_DESCENT * 1.8, MAX_CLIMB)
                -- Pressed as the predicted landing point reaches the target: symmetric [-6..BOMB_ALONG] window plus
                -- zero-crossing capture so coarse tick steps never jump over the release point.
                local crossed = f.prevAlong ~= nil and f.prevAlong < 0 and along >= 0 and along < 28.0 and math.abs(across) < 15.0
                local releasing = (math.abs(across) < BOMB_ACROSS and along >= -6.0 and along < BOMB_ALONG) or crossed
                -- (Diagnostics: the drop point passing the target with no release - why.)
                if f.prevAlong and f.prevAlong < 0 and along >= 0 and not releasing then
                    Stats.Add("planeBombWindowMissed")
                    Log.Limited("plane bomb window", string.format("%s's %s: the drop point passed %s with no release - %+.0f m along (%.0f before), %+.0f m across, heading %.3f rad off, %.0f m over it; line-up (err/roll/want/rudderI): %s",
                        bot.name, f.short, target.player.name, along, f.prevAlong, across, turnError, -ty, table.concat(f.bombTrace or {}, " ")))
                end
                f.prevAlong = along
                -- (Not from the low cruise: it is as low as the ground ahead allows, and would loop extending.)
                if releasing and -ty > BOMB_AGL + BOMB_HIGH and Clock.now >= (f.bombLowUntil or 0) then
                    Stats.Add("planeBombTooHigh")
                    -- Too high to hit: straight on and low, the next pass from BOMB_AGL.
                    Log.Limited("plane bomb high", string.format("%s's %s too high for the bomb release on %s: %.0f m over it (%.0f over the ground), %.0f m off - extending low for another pass",
                        bot.name, f.short, target.player.name, -ty, agl, range))
                    f.target, f.targetAir, f.targetGround, f.runKind, f.prevAlong, f.extendUntil = nil, nil, nil, nil, nil, Clock.now + EXTEND_TIME
                    f.bombLowUntil = Clock.now + EXTEND_TIME + BOMB_LOW_TIME
                    activeTargetPos = nil
                elseif releasing and not f.pullingUp then
                    local miss = string.format("lands %+.0f m along, %+.0f m across, target moving %.1f m/s", along, across,
                        vector.magnitude(f.targetVel))
                    f.bombReleasePitch = math.clamp(a.pitch, -0.22, 0.08)
                    dropBomb(bot, f, l, target, range, lead, -ty, miss)
                    activeTargetPos = nil
                elseif range < lead + 120 and turnError > BOMB_LINEUP * 2.5 then
                    -- Not lined up by now (~1.4 s from release and still >21 deg off): convert to guns or go around.
                    Stats.Add("planeBombToGuns")
                    f.runKind, f.prevAlong = "guns", nil
                    -- (Not on a vehicle: the guns barely scratch armour - round again.)
                    if target.ground then
                        f.target, f.targetAir, f.targetGround, f.runKind, f.extendUntil = nil, nil, nil, nil, Clock.now + EXTEND_TIME
                        activeTargetPos = nil
                    end
                elseif range < lead - 40 then
                    Stats.Add("planeBombOverruns")
                    Log.Limited("plane bomb overrun", string.format("%s's %s overran the bomb release on %s: %.0f m off, lead %.0f m, heading %.2f rad off, %.0f m over the ground (%.0f over it), %.0f m/s, a press now lands %+.0f m along, %+.0f m across",
                        bot.name, f.short, target.player.name, range, lead, turnError, agl, -ty, f.speed, along, across))
                    f.target, f.targetAir, f.targetGround, f.runKind, f.prevAlong, f.extendUntil = nil, nil, nil, nil, nil, Clock.now + EXTEND_TIME
                    activeTargetPos = nil
                end
            else
            if not f.diving and turnError < DIVE_LINEUP and range > DIVE_MIN and truePitch > -MAX_DIVE then
                f.diving = true
                f.gunPitchOff, f.gunHeadingOff, f.diveTrace = nil, nil, nil
                -- (Rounds at the dive's start, to log what the run spent.)
                f.runRounds = weaponRounds(f.vehicle)
            elseif not f.diving and range < DIVE_MIN then
                -- Too close to line up: straight on for a while, the target kept, and come round again.
                -- (12 s, ~1 km: shorter brings the plane round inside DIVE_MIN again.)
                f.extendUntil = Clock.now + EXTEND_TIME
                Stats.Add("planeRunsOverrun")
                Log.Limited("plane overrun", string.format("%s's %s overran %s: %.0f m off, heading %.2f rad off (%.2f at the pick %.0f m out, %.1f s ago), roll %.2f, pitch %.2f, %.0f m over the ground, %.0f m/s",
                    bot.name, f.short, target.player.name, range, turnError, f.pickOff or -1, f.pickRange or -1, Clock.now - (f.pickAt or Clock.now),
                    a.roll, a.pitch, agl, f.speed))
            end
            local aimError = turnError
            local gun = nil
            if f.diving then
                f.divePoint = target.position
                attackPitch = math.clamp(truePitch, -MAX_DIVE, MAX_CLIMB)
                -- (Against the target's true angle, not the clamped one: with the clamp, a target far below read in the
                -- cone and the guns fired over it.)
                aimError = math.max(turnError, math.abs(truePitch - a.pitch))
                -- The nose on the bullet's path: a plane gun's round inherits only the plane's speed along the nose
                -- (not its sink or slip) and falls, so the nose points at the target's future spot, raised by the drop.
                -- Lead from the target's smoothed velocity (a runner moves ~2 m in the flight).
                trackTarget(f, target, deltaTime)
                gun = gunLine(f.vehicle)
                if gun and f.velocity then
                    -- (0.2 m over the feet, not the chest: rounds fly ~0.8 m higher than the nose line predicts.)
                    local baseAim = target.position + vector.create(0, 0.2, 0) - p
                    local v, n = f.velocity, t.forward
                    local roundSpeed = gun.speed + math.max(v.x * n.x + v.y * n.y + v.z * n.z, 0)
                    local flight = vector.magnitude(baseAim) / roundSpeed
                    local aim = baseAim + f.targetVel * flight + vector.create(0, 0.5 * gun.gravity * flight * flight, 0)
                    local flat = math.sqrt(aim.x * aim.x + aim.z * aim.z)
                    wantHeading = math.atan2(aim.x, aim.z)
                    turnError = math.abs(wrapPi(wantHeading - a.heading))
                    local wantNose = math.atan2(aim.y, flat)
                    attackPitch = math.clamp(wantNose, -MAX_DIVE, MAX_CLIMB)
                    aimError = math.max(turnError, math.abs(wantNose - a.pitch))
                    f.gunPitchOff, f.gunHeadingOff = wantNose - truePitch, wrapPi(wantHeading - math.atan2(tx, tz))
                end
            end
            -- (Diagnostics: the dive's aim every 0.25 s - range, heading / nose still to go, bank - for the pass line.)
            if f.diving and Clock.now - (f.diveTraceAt or 0) >= 0.25 then
                f.diveTraceAt = Clock.now
                f.diveTrace = f.diveTrace or {}
                table.insert(f.diveTrace, string.format("%.0f:%+.3f/%+.3f/%+.2f", range, wrapPi(wantHeading - a.heading), (attackPitch or a.pitch) - a.pitch, a.roll))
            end
            if aimError < (f.bestAim or 9) then
                f.bestAim, f.bestTurn, f.bestPitch = aimError, turnError, attackPitch and attackPitch - a.pitch or 0
                f.bestGunOff = f.diving and f.gunPitchOff and string.format("bullet-path aim %+.3f pitch / %+.3f heading off the target", f.gunPitchOff, f.gunHeadingOff) or "no gun data"
            end
            -- The dive on the second slot while it may hold a gun, selected from the dive's start (it takes a moment).
            if f.diving and slot2MayBeGun(f.vehicle, f) then
                f.holdSecondary = true
                f.secondaryHeldSince = f.secondaryHeldSince or Clock.now
            else
                f.secondaryHeldSince = nil
            end
            local aimed = f.diving and range < FIRE_RANGE
                and aimError < math.clamp(FIRE_MISS / range, FIRE_CONE, FIRE_CONE_MAX)
            if aimed and Clock.now < (f.burstPauseUntil or 0) then
                aimed = false
            elseif aimed then
                f.burstStart = f.burstStart or Clock.now
                if Clock.now - f.burstStart > BURST_MAX then
                    Stats.Add("planeBurstPauses")
                    f.burstStart, f.burstPauseUntil = nil, Clock.now + BURST_GAP
                end
            else
                f.burstStart = nil
            end
            if aimed then
                bot.action.fire = true
                Stats.Add("planeGunTicks")
                -- (Only once the slot has been held 0.6 s: earlier the switch isn't done and the main guns get counted.)
                if f.secondary == nil and not f.secondaryProbe and f.secondaryHeldSince and Clock.now - f.secondaryHeldSince > 0.6 then
                    f.secondaryProbe = { at = Clock.now, before = weaponRounds(f.vehicle) }
                end
                if gun and f.velocity then
                    traceShot(bot, f, p, t.forward, target, gun)
                end
            end
            -- Pull out: low (PULL_OUT_AGL, or 3 s of the sink), or past the target. Each second of sink margin ends a
            -- dive ~80 m shorter, so 3 s balances safety against firing time with the hard recovery below.
            local sink = f.velocity and math.max(-f.velocity.y, 0) or 0
            -- (Height over the higher of the ground below and 1.5 s ahead: pull-outs bottom out on rising slopes.)
            local diveAgl = agl
            if f.diving and f.velocity then
                local q = p + vector.create(f.velocity.x, 0, f.velocity.z) * 1.5
                local hit = RaycastManager:Raycast(vector.create(q.x, p.y + 100, q.z), vector.create(q.x, p.y - 1000, q.z), GROUND_FLAGS)
                if hit then
                    diveAgl = math.min(agl, p.y - hit.position.y)
                end
            end
            if f.diving and (diveAgl < math.max(PULL_OUT_AGL, sink * 3.0) or range < PULL_OUT_RANGE) then
                Stats.Add("planeAttackRuns")
                if f.speed >= PULL_UP_MIN_SPEED then
                    f.recovering = true
                end
                local spent = {}
                local now = weaponRounds(f.vehicle)
                for name, before in pairs(f.runRounds or {}) do
                    if now[name] and now[name] < before then
                        table.insert(spent, string.format("%s %d", name, before - now[name]))
                    end
                end
                Log.Limited("plane attack", string.format("%s's %s: pass at %s - %.0f m off, %.0f m over the ground, %.1f s of fire this run (rounds spent: %s), best aim %.3f rad (heading %.3f, nose %+.3f to go; %s) - extending",
                    bot.name, f.short, target.player.name, range, agl, f.fireTime or 0, #spent > 0 and table.concat(spent, ", ") or "none",
                    f.bestAim or -1, f.bestTurn or -1, f.bestPitch or 0, f.bestGunOff or "no gun reading"))
                Log.Limited("plane dive trace", string.format("%s's %s dive at %s (range: heading/nose to go/bank): %s",
                    bot.name, f.short, target.player.name, table.concat(f.diveTrace or {}, " ")))
                f.diveTrace = nil
                f.target, f.targetAir, f.targetGround, f.fireTime, f.bestAim, f.diving, f.runKind, f.prevAlong, f.extendUntil = nil, nil, nil, 0, nil, false, nil, nil, Clock.now + EXTEND_TIME
                attackPitch, activeTargetPos = nil, nil
            elseif bot.action.fire then
                f.fireTime = (f.fireTime or 0) + deltaTime
            end
            end
        end
    end
    -- Ground ahead, or under TERRAIN_FLOOR m: wings level and climb, over everything else. Looked for along where the
    -- plane goes, not its nose (a pulled-up nose clears ground the plane still sinks into).
    local path = (f.velocity and f.speed > 20) and f.velocity / f.speed or t.forward
    -- (7 s ahead: a gentle banked turn needs ~320 m; kept identical in BFM for hilly-map safety.)
    local aheadHit = RaycastManager:Raycast(p + path * 10, p + path * (10 + math.max(f.speed, 40) * 7.0), GROUND_FLAGS)
    if ignoreDiveTargetGround(f, p, aheadHit) then
        aheadHit = nil
    end
    -- And from either wingtip, WING_PROBE s out: the middle ray misses thin tall things.
    if not aheadHit then
        local side = vector.create(path.z, 0, -path.x)
        local length = vector.magnitude(side)
        if length > 1e-3 then
            side = side / length * WING_HALF
            local reach = path * (math.max(f.speed, 40) * WING_PROBE)
            local fromL = p + side + path * 10
            local hitL = RaycastManager:Raycast(fromL, fromL + reach, GROUND_FLAGS)
            if hitL and not ignoreDiveTargetGround(f, p, hitL) then
                aheadHit = hitL
                Stats.Add("planeWingProbeHits")
            else
                local fromR = p - side + path * 10
                local hitR = RaycastManager:Raycast(fromR, fromR + reach, GROUND_FLAGS)
                if hitR and not ignoreDiveTargetGround(f, p, hitR) then
                    aheadHit = hitR
                    Stats.Add("planeWingProbeHits")
                end
            end
        end
    end
    -- And along the turn, 1-3 s out at the track's own turn rate: straight rays point past what a turning plane meets.
    local track = math.atan2(path.x, path.z)
    if f.prevTrack and deltaTime > 0 then
        f.trackRate = (f.trackRate or 0) + (wrapPi(track - f.prevTrack) / deltaTime - (f.trackRate or 0)) * math.min(deltaTime * 4, 1)
    end
    f.prevTrack = track
    local w = f.trackRate or 0
    if not aheadHit and math.abs(w) > 0.05 and f.velocity then
        local flatSpeed = math.sqrt(f.velocity.x ^ 2 + f.velocity.z ^ 2)
        local vy = f.velocity.y
        local from = arcPoint(p, flatSpeed, w, track, vy, 0.15)
        for s = 1, 3 do
            local to = arcPoint(p, flatSpeed, w, track, vy, s)
            local hit = RaycastManager:Raycast(from, to, GROUND_FLAGS)
            if hit and not ignoreDiveTargetGround(f, p, hit) then
                aheadHit = hit
                Stats.Add("planeTurnProbeHits")
                break
            end
            from = to
        end
    end
    -- Sinking toward the ground: adds extra roll-upright latency (SINK_INV_ROLL) when banked or inverted so an
    -- upside-down or steep-banked dive rolls upright and pulls out before meeting the ridge.
    local invFrac = t.up.y < 0.40 and math.clamp((0.40 - t.up.y) / 1.40, 0, 1) or 0
    local predSinkSec = SINK_AHEAD + SINK_INV_ROLL * invFrac
    local sinkSpeed = f.velocity and math.max(-f.velocity.y, 0) or 0
    local predAgl = agl - sinkSpeed * predSinkSec
    local sinkingLow = f.runKind ~= "bomb" and sinkSpeed > 1.0
        and ((not f.diving and predAgl < SINK_FLOOR) or (f.diving and predAgl < TERRAIN_FLOOR + 25 and invFrac > 0.25))
    -- Or the ground rising under it faster than RISING_GROUND m/s, under RISING_GROUND_AGL m (a mesa's edge the rays
    -- see too late).
    local risingGround = not f.diving and f.runKind ~= "bomb" and agl < RISING_GROUND_AGL and (f.aglRate or 0) < -RISING_GROUND
    local rawPullTrigger = aheadHit ~= nil or agl < TERRAIN_FLOOR or sinkingLow or risingGround
    -- Hysteresis latch: once a pull-up starts, hold it briefly until clearly climbing out of danger (prevents
    -- ridge-edge chatter where a plane clears a hilltop by a few metres and pitches straight back into the next slope).
    if rawPullTrigger then
        f.pullLatchUntil = Clock.now + PULL_LATCH_TIME
    end
    local pullLatched = f.pullingUp and Clock.now < (f.pullLatchUntil or 0)
        and (agl < TERRAIN_FLOOR + 35 or (f.velocity and f.velocity.y < 2.0))
    if rawPullTrigger or pullLatched then
        if not f.pullingUp then
            Stats.Add(risingGround and not aheadHit and not sinkingLow and agl >= TERRAIN_FLOOR and "planeRisingGroundPullUps"
                or sinkingLow and not aheadHit and agl >= TERRAIN_FLOOR and "planeSinkPullUps" or "planeTerrainPullUps")
            Log.Limited("plane pull up", string.format("%s's %s: %s - pulling up (%.0f m over the ground, %.0f m/s, pitch %.2f)", bot.name, f.short,
                aheadHit and string.format("ground %.0f m ahead", vector.magnitude(aheadHit.position - p))
                or agl < TERRAIN_FLOOR and "too low" or sinkingLow and string.format("sinking %.0f m/s", -f.velocity.y)
                or string.format("ground rising %.0f m/s under it", -(f.aglRate or 0)), agl, f.speed, a.pitch))
        end
        f.pullingUp = true
        f.bombLining = false
        f.prevAlong = nil
        move.forward = 1.0
        if f.diving then
            Stats.Add("planeDivesPulledUp")
            Log.Limited("plane dive pulled up", string.format("%s's %s: dive dropped by the pull-up, %s (%.0f m over the ground, pitch %.2f)",
                bot.name, f.short, aheadHit and string.format("ground %.0f m ahead", vector.magnitude(aheadHit.position - p)) or "too low", agl, a.pitch))
            f.target, f.targetAir, f.targetGround, f.fireTime, f.bestAim, f.diving, f.runKind, f.extendUntil = nil, nil, nil, 0, nil, false, nil, Clock.now + EXTEND_TIME
            activeTargetPos = nil
        end
        cancelPress(bot, f)
        bot.action.fire = false
        -- (Slow planes stall on a hard pull: under 70 m/s a gentle climb, under PULL_UP_MIN_SPEED only as much nose as
        -- stops the sink, at most 0.1. Close terrain ahead with good airspeed pulls harder to clear the ridge.)
        local slowPitch = f.velocity and math.clamp(-f.velocity.y * 0.02, 0, 0.1) or 0.0
        local aheadDist = aheadHit and vector.magnitude(aheadHit.position - p)
        local urgentPitch = (f.speed >= 70 and (agl < 55 or (aheadDist and aheadDist < 220))) and 0.50 or PULL_UP_PITCH
        attackPitch = f.speed < PULL_UP_MIN_SPEED and slowPitch or f.speed < 70 and 0.15 or urgentPitch
        -- Still sinking (or steep/inverted BFM near terrain): full-stick upright recovery first (a gentle pull loses too much height).
        if ((f.velocity and f.velocity.y < -5)
            or (bfmActive and (agl < 135 or (aheadDist and aheadDist < 260) or t.up.y < 0.25)))
            and f.speed >= PULL_UP_MIN_SPEED then
            f.recovering = true
        end
        -- Still blocked after 1.5 s: turn away, to the side whose ray runs farther (heading +-0.8 rad, flat, as far as the
        -- look-ahead). Wings level and straight on before that.
        f.pullStartAt = f.pullStartAt or Clock.now
        -- Ground ahead higher than the plane can climb before it gets there (~15 m/s, 30 m clear): the hard turn at once,
        -- a full bank and pull.
        -- Too slow to climb or turn hard (under PULL_UP_MIN_SPEED) with ground within 250 m and room for the parachute:
        -- bail out (Bot.lua's fall check opens it). Requires measured velocity so tick-1 air spawns never false-bail.
        if aheadDist and aheadDist < 250 and f.velocity and f.speed < PULL_UP_MIN_SPEED and agl > 35 then
            Stats.Add("planeBailOuts")
            Log.Limited("plane bail out", string.format("%s's %s at %.0f m/s, ground %.0f m ahead, %.0f m over the ground - bailing out",
                bot.name, f.short, f.speed, aheadDist, agl))
            local left = bot.player:ExitVehicle(true)
            if left or not bot.player.inVehicle then
                endFlight(bot, f, true, true)
            end
            return true
        end
        -- (~5 m/s under 70 m/s, where the pull-up is the gentle 0.15.)
        local climbRate = f.speed < 70 and 5 or 15
        f.hardTurn = aheadHit ~= nil
            and ((aheadHit.position.y + 30 - p.y) > climbRate * aheadDist / math.max(f.speed, 30)
                -- (Or the ground under it closing faster than 15 m/s while it pulls: a rising slope.)
                or (f.aglRate or 0) < -15)
        -- (Low, a bank slices into the ground: under 30 m wings level and climb; 30-50 m only for a wall it can't
        -- out-climb.)
        f.hardTurn = f.hardTurn and agl > 30
        if f.hardTurn and f.runKind == "bomb" then
            f.target, f.targetAir, f.targetGround, f.runKind, f.prevAlong, f.extendUntil = nil, nil, nil, nil, nil, Clock.now + EXTEND_TIME
            activeTargetPos = nil
        end
        if aheadHit and (agl > 50 or f.hardTurn) and (f.hardTurn or Clock.now - f.pullStartAt > 1.5) then
            -- On the escape heading and still blocked: a new one, further round the same way (reversing the bank
            -- flies into the wall). Within ESCAPE_HOLD m of the ground ahead the heading stays 1.2 rad ahead.
            if f.escapeHeading and f.escapeSide and aheadDist and aheadDist < ESCAPE_HOLD then
                f.escapeHeading = a.heading + f.escapeSide * 1.2
                -- (And the hard turn's full bank: the pull-up's bank cap turns too slowly.)
                f.hardTurn = agl > 30
            elseif f.escapeHeading and math.abs(wrapPi(f.escapeHeading - a.heading)) < 0.2 then
                f.escapeHeading = a.heading + (f.escapeSide or 1) * 1.2
                Stats.Add("planeEscapeRepicks")
            end
            if not f.escapeHeading then
                local reach = math.max(f.speed, 40) * 5
                local function clear(h)
                    local hit = RaycastManager:Raycast(p, p + vector.create(math.sin(h), 0, math.cos(h)) * reach, GROUND_FLAGS)
                    return hit and vector.magnitude(hit.position - p) or reach
                end
                local up, down = clear(a.heading + 0.8), clear(a.heading - 0.8)
                local side = up >= down and 1 or -1
                -- (The goal behind: its side unless that ray is under half the other, so the turn back doesn't reverse.)
                local goalError = wrapPi(wantHeading - a.heading)
                if math.abs(goalError) > 1.5 then
                    local goalSide = f.turnSide or (goalError > 0 and 1 or -1)
                    if (goalSide > 0 and up or down) >= 0.5 * math.max(up, down) then
                        side = goalSide
                    end
                end
                f.escapeHeading, f.escapeSide = a.heading + side * (f.hardTurn and 2.0 or 1.2), side
                Stats.Add("planeTerrainTurns")
                Log.Limited("plane terrain turn", string.format("%s's %s: still blocked after 1.5 s of pulling up (%.0f m over the ground, %.0f m/s) - turning %s",
                    bot.name, f.short, agl, f.speed, side > 0 and "to the higher heading" or "to the lower heading"))
            end
            wantHeading = f.escapeHeading
            -- The round-turn below keeps the side a turn began on: an earlier chase's side flipped the escape's 2.0 rad
            -- turn into the long way round, toward the side it had rejected.
            if f.turnSide and f.escapeSide and f.turnSide ~= f.escapeSide then
                Stats.Add("planeEscapeSideKept")
            end
            f.turnSide = f.escapeSide
        else
            wantHeading = a.heading
        end
    else
        f.pullingUp = false
        f.pullStartAt, f.escapeHeading, f.hardTurn = nil, nil, false
    end
    -- Far over AGL_TARGET (measured over the highest ground ahead, not below): nose down until back, still turning gently
    -- to the goal (unchecked climbs looped planes; held straight on, they flew off the map).
    -- During active air-to-air BFM, raise ceiling margin so vertical energy maneuvers / High Yo-Yos stay unclipped.
    local ceilMargin = bfmActive and BFM_CEILING_MARGIN or CEILING_MARGIN
    local ceiling = not f.pullingUp and not f.diving and math.min(agl, f.aheadClearance or agl) > AGL_TARGET + ceilMargin
    if ceiling then
        if not f.overCeiling then
            Stats.Add("planeCeilings")
        end
        f.bombLining = false
        f.prevAlong = nil
        attackPitch = CEILING_DIVE
        cancelPress(bot, f)
        bot.action.fire = false
    end
    f.overCeiling = ceiling
    -- Past PLANE_AREA_RADIUS with no run on (or the target not ahead / outside the area / while pulling up): back to
    -- the middle. By distance, not the soldiers' combat area: that can be closer than the 600 m a run needs to line up.
    local targetInsideArea = activeTargetPos ~= nil
        and ((activeTargetPos.x - middle.x) ^ 2 + (activeTargetPos.z - middle.z) ^ 2) < PLANE_AREA_RADIUS * PLANE_AREA_RADIUS
    local outside = away > PLANE_AREA_RADIUS
        and not (not f.pullingUp and f.target and targetInsideArea and math.abs(wrapPi(wantHeading - a.heading)) < 0.5)
    if outside and f.target then
        f.target, f.targetAir, f.targetGround, f.fireTime, f.bestAim, f.diving, f.runKind, f.prevAlong = nil, nil, nil, 0, nil, false, nil, nil
        f.airChaseStart = nil
    end
    if outside then
        f.bombLining = false
        f.prevAlong = nil
        if not f.outside then
            Stats.Add("planeLeftArea")
            Log.Limited("plane area", string.format("%s's %s left the combat area at [%.0f, %.0f, %.0f] - back to the middle", bot.name, f.short, p.x, p.y, p.z))
        end
        if not f.pullingUp then
            wantHeading = math.atan2(middle.x - p.x, middle.z - p.z)
            if not ceiling then
                attackPitch = nil
            end
        end
        cancelPress(bot, f)
        bot.action.fire = false
    end
    f.outside = outside
    -- Drive bomb-slot press and defensive countermeasures/self-repair AFTER current-tick pull-up, ceiling, and OOB checks.
    pressBombKey(bot, f)
    bombDetaching = f.press ~= nil and Clock.now < (f.press.untilT - BOMB_FIRE + 0.15)
    if bombDetaching and not attackPitch then
        attackPitch = f.bombReleasePitch or math.clamp(a.pitch, -0.15, 0.05)
    end
    local safeCruise = not f.diving and not bfmActive and not bot.action.fire and not f.press
        and not f.pullingUp and not ceiling and not outside
    VehicleRepair.UpdatePlane(bot, f, safeCruise)
    settleDrops()
    settleShots()
    -- Refresh aheadClearance every 0.5 s for both BFM terrain deck and cruise height hold.
    if Clock.now - (f.aheadGroundAt or 0) >= 0.5 then
        f.aheadGroundAt = Clock.now
        local clearance = agl
        -- (And 0.6 rad either side: valley walls beside the plane catch escape turns.)
        for _, side in ipairs(AHEAD_SIDES) do
            for _, d in ipairs(TERRAIN_AHEAD) do
                local q = p + vector.create(math.sin(a.heading + side), 0, math.cos(a.heading + side)) * d
                local hit = RaycastManager:Raycast(vector.create(q.x, p.y + 600, q.z), vector.create(q.x, p.y - 1000, q.z), GROUND_FLAGS)
                if hit then
                    clearance = math.min(clearance, p.y - hit.position.y)
                end
            end
        end
        f.aheadClearance = clearance
    end
    local headingError = wrapPi(wantHeading - a.heading)
    local wantRoll, wantPitch = a.roll, a.pitch
    if bfmActive and not f.pullingUp and not ceiling and not outside and not f.recovering then
        applyAirBfmControls(f, t, a, agl, rollRate, noseUpRate, l, move, bfmDesX, bfmDesY, bfmDesZ, bfmWantSpd, bfmMode, deltaTime)
    else
    f.bfmPrevFwdX = nil
    if not bfmActive then
        f.bfmMode = nil
    end
    -- Turning round, keep the way the turn began until under 1.0 rad: across +-pi the error's sign flips back and forth.
    if math.abs(headingError) > 1.5 then
        f.turnSide = f.turnSide or (headingError > 0 and 1 or -1)
        if headingError * f.turnSide < 0 then
            headingError += f.turnSide * 2 * math.pi
        end
    elseif math.abs(headingError) < 1.0 then
        f.turnSide = nil
    end
    -- (A rising heading want is roll +, from a recorded human flight.) Steeper the higher over AGL_TARGET (a steeper bank
    -- turns the pull flatter), at most +0.2 (past ~70 deg the pull drives the nose into the ground).
    local bank = (f.diving or ceiling) and DIVE_BANK + (ceiling and 0.05 or 0) or MAX_BANK + math.clamp((agl - AGL_TARGET) / 300, 0, 0.2)
    -- The steep bank only with the nose on or over the horizon, down to 0.7 rad at 0.3 rad nose down (steep banks let
    -- the nose sink; humans hold it at 0..+0.4 in hard turns).
    if not f.diving and not ceiling then
        bank = math.min(bank, 0.7 + math.clamp((a.pitch + 0.3) / 0.3, 0, 1) * (bank - 0.7))
    end
    -- (Pulling up at a full bank turns the plane instead of raising the nose.)
    if f.pullingUp and not f.hardTurn then
        bank = math.min(bank, 0.5)
    end
    -- (At most 0.6 under 100 m over the ground or the ground ahead: steeper banks there met ridges.)
    if math.min(agl, f.aheadClearance or agl) < 100 and not f.hardTurn then
        bank = math.min(bank, 0.6)
    end
    -- (The hard turn at most 1.0, 0.6 low, 0.5 under PULL_UP_MIN_SPEED: steeper banks sink the plane.)
    if f.hardTurn then
        bank = math.min(bank, f.speed < PULL_UP_MIN_SPEED and 0.5 or agl < 50 and 0.6 or 1.0)
    end
    -- (Gain 3 out of a dive: bank hard and roll out, as humans do.) In a dive (or bomb line-up) on the heading error
    -- rollLead s ahead, by the error's own rate: the bank lags its want and would swing the heading through the aim.
    local errorRate = (f.lastHeadingError and deltaTime > 0) and wrapPi(headingError - f.lastHeadingError) / deltaTime or 0
    f.lastHeadingError = headingError
    if f.pullingUp or ceiling or outside then
        f.bombLining = false
    end
    -- (Gain 5 in a dive: at 3 the heading stayed off.)
    local fine = f.diving or f.bombLining
    -- (A longer lead on a bomb line-up: the bank lags its want ~1 s there.)
    local rollLead = f.bombLining and BOMB_ROLL_LEAD or DIVE_ROLL_LEAD
    wantRoll = fine and math.clamp((headingError + errorRate * rollLead) * 5.0, -bank, bank) or math.clamp(headingError * 3.0, -bank, bank)
    -- (Diagnostics for the "bomb window" line: heading error / roll / wanted roll / rudder integral, last 2 s.)
    if f.bombLining then
        if Clock.now - (f.bombTraceAt or 0) >= 0.25 then
            f.bombTraceAt = Clock.now
            f.bombTrace = f.bombTrace or {}
            table.insert(f.bombTrace, string.format("%+.3f/%.2f/%.2f/%.2f", headingError, a.roll, wantRoll, f.yawI or 0))
            if #f.bombTrace > 8 then
                table.remove(f.bombTrace, 1)
            end
        end
    else
        f.bombTrace = nil
    end
    local holdHeight = math.min(agl, f.aheadClearance or agl)
    -- (Low after a bomb run that came in too high, so the next pass starts low enough to release.)
    -- (Down at the bomb run's own MAX_DESCENT x 1.5: the cruise's rate is too slow.)
    local low = Clock.now < (f.bombLowUntil or 0)
    local cruiseAgl = low and BOMB_LOW_AGL or AGL_TARGET
    wantPitch = attackPitch or math.clamp((cruiseAgl - holdHeight) * 0.01, -MAX_DESCENT * (low and 1.5 or 1), MAX_CLIMB)
    -- Slow (under SLOW_ENTER until back over SLOW_LEAVE), with SLOW_MIN_AGL m under it: trade height for speed -
    -- SLOW_NOSE down, a gentle bank and no turn pull (it bleeds speed). The pull-up and the ceiling come first.
    f.slow = f.speed < SLOW_ENTER or (f.slow and f.speed < SLOW_LEAVE)
    local regain = f.slow and not attackPitch and not f.diving and f.phase == "cruise"
    if regain then
        if not f.wasRegaining then
            f.regainStart, f.regainSpeed = Clock.now, f.speed
            Stats.Add("planeSlowRegains")
            Log.Limited("plane slow", string.format("%s's %s slow at %.0f m/s, %.0f m over the ground - nose down for speed", bot.name, f.short,
                f.speed, agl))
        end
        -- No speed from it in 8 s (a damaged plane): the nose level, keeping the height it has.
        local gaining = Clock.now - f.regainStart < 8 or f.speed > f.regainSpeed + 3
        if not gaining and not f.regainFailed then
            Stats.Add("planeSlowNoGain")
            Log.Limited("plane slow no gain", string.format("%s's %s gained no speed nosing down (%.0f -> %.0f m/s) - holding level at %.0f m",
                bot.name, f.short, f.regainSpeed, f.speed, agl))
        end
        f.regainFailed = not gaining
        -- (Over the highest ground ahead, as the cruise holds it, not the ground below.)
        wantPitch = math.min(wantPitch, (holdHeight > SLOW_MIN_AGL and gaining) and SLOW_NOSE or 0.0)
        wantRoll = math.clamp(wantRoll, -SLOW_BANK, SLOW_BANK)
    end
    f.wasRegaining = regain
    local rollKd = fine and (ROLL_KD * 0.65) or ROLL_KD
    move.roll = math.clamp((wantRoll - a.roll) * 2.0 - rollRate * rollKd, -1, 1) * (l.roll or 1)
    -- A banked plane turns by pulling (bank alone circles ~1 km): in a turn the stick only pulls, growing with the bank,
    -- eased off as the nose climbs. Level, the nose follows wantPitch.
    local pitchInput
    if math.abs(a.roll) > OVERBANK then
        -- Past the bank a pull turns round, it pulls the nose down: wings back first (unload gently if diving inverted).
        pitchInput = (a.inverted and a.pitch < -0.15) and -0.25 or 0
    -- (Pull-turn down to 0.1 rad with a target, so the release's tighter line-up is reached; not in a dive, where it
    -- would drop the nose aim.)
    elseif not f.bombLining and math.abs(headingError) > ((f.target and not f.diving) and 0.1 or 0.25) and (not f.pullingUp or f.hardTurn) and not ceiling
        and not regain then
        -- (Eased off past 0.35 rad nose up, as humans turn; past 0.05 on a bomb run or its low cruise, where the pull
        -- would otherwise climb the plane above release height.)
        local ease = ((f.runKind == "bomb" or Clock.now < (f.bombLowUntil or 0)) and not f.hardTurn) and 0.05 or 0.35
        pitchInput = TURN_PULL * math.clamp(math.abs(math.sin(a.roll)) / math.sin(MAX_BANK), 0, 1) - math.max(0, a.pitch - ease) * 3.0
    else
        -- In a dive the stick pulls on the aim as the cockpit sees it: banked, part of the pull turns the heading (roll +
        -- turns it +); the bank alone turns too slowly.
        local pitchError = f.diving and (wantPitch - a.pitch) * math.cos(a.roll) + headingError * math.sin(a.roll) or wantPitch - a.pitch
        -- (Gain 8 on a slow pull-up: its want is only 0.0-0.1, too small to move the nose at 3; gain 5 on urgent pull-up.)
        local slowPull = f.pullingUp and f.speed < PULL_UP_MIN_SPEED
        pitchInput = pitchError * (f.diving and 6.0 or slowPull and 8.0 or f.pullingUp and 5.0 or 3.0)
        -- (The dive's steady pitch error, built up (up to 0.25): otherwise the nose sits just outside the fire cone.)
        if f.diving then
            f.pitchI = math.clamp((f.pitchI or 0) + pitchError * deltaTime, -0.25, 0.25)
            pitchInput += f.pitchI * 8.0
        end
    end
    if not f.diving then
        f.pitchI = nil
        -- Body-frame pitch-rate damping outside gun dives (keeps gun aiming crisp while stopping porpoising/overshoots).
        pitchInput -= noseUpRate * PITCH_KD
    end
    -- Out of a dive: singularity-free sky-plane roll-upright then full-stick positive-G pull-out
    -- (near-vertical dives have cos(pitch) -> 0 where raw t.up.y approaches 0). When f.hardTurn is active
    -- and wings are already upright, keep the escape bank instead of rolling wings level into terrain.
    if f.recovering then
        if bfmActive then
            -- Sky-plane terrain recovery during active BFM.
            local cliffBlocked = f.pullingUp and aheadHit ~= nil
            local clearClimb = cliffBlocked and (f.velocity and f.velocity.y > 14 or a.pitch > 0.45)
                or (not cliffBlocked and ((f.velocity and f.velocity.y > 4) or a.pitch > 0.35))
            if clearClimb or f.diving or f.speed < PULL_UP_MIN_SPEED then
                f.recovering = false
            else
                local skyNorm = math.sqrt(t.right.y * t.right.y + t.up.y * t.up.y)
                local skyUp = skyNorm > 0.08 and (t.up.y / skyNorm) or 1.0
                local uprightGate = skyUp > 0.35 and 1.0 or math.clamp(skyUp * 1.5, 0.0, 1.0)
                if skyUp < -0.25 and a.pitch < -0.15 and t.forward.y > -0.75 then
                    pitchInput = -0.20
                else
                    pitchInput = 1.0 * uprightGate
                end
                if not (f.hardTurn and skyUp > 0.40 and agl > 40) then
                    local levelErr = skyNorm > 0.08 and math.atan2(t.right.y, t.up.y) or 0.0
                    move.roll = math.clamp(levelErr * 3.0 - rollRate * (ROLL_KD * 0.75), -1, 1) * (l.roll or 1)
                end
                if f.velocity and f.velocity.y < -25.0 and f.speed > 78.0 then
                    move.forward = 0.35
                end
            end
        else
            -- Existing CAS/cruise dive recovery (unchanged for ground strafing and cruise).
            if (f.velocity and f.velocity.y > 2) or a.pitch > 0.35 or f.diving or f.speed < PULL_UP_MIN_SPEED then
                f.recovering = false
            else
                local uprightGate = math.clamp(t.up.y * 2.0, 0, 1)
                if a.inverted and a.pitch < -0.15 then
                    pitchInput = -0.25
                else
                    pitchInput = 1.0 * uprightGate - noseUpRate * (PITCH_KD * 0.35)
                end
                if not (f.hardTurn and t.up.y > 0.25 and agl > 40) then
                    move.roll = math.clamp(-a.roll * 2.6 - rollRate * (ROLL_KD * 0.75), -1, 1) * (l.roll or 1)
                end
            end
        end
    end
    -- Smooth anti-stall envelope: below STALL_PROTECT_SPEED, ease positive-G pull and force full throttle so turning or
    -- climbing planes preserve airspeed instead of stalling out (applies during recovery too, and even during terrain
    -- pull-ups below PULL_UP_MIN_SPEED so slow planes never pull full stick into a stall).
    if f.speed < STALL_PROTECT_SPEED and (not f.pullingUp or f.speed < PULL_UP_MIN_SPEED) then
        local sf = math.clamp((STALL_PROTECT_SPEED - f.speed) / 12.0, 0, 1)
        if pitchInput > 0 then
            pitchInput *= (1.0 - 0.72 * sf)
        end
        if a.pitch > 0.22 then
            pitchInput = math.min(pitchInput, -0.20 * sf)
        end
        move.forward = 1.0
    end
    move.pitch = math.clamp(pitchInput, -1, 1) * (l.pitch or -1)
    -- Rudder gain 15 in a dive (lower leaves a steady few-metre miss). The dive's last steady heading error is built up
    -- on the rudder only within 0.05 rad, so the long approach can't wind it up; not on a bomb run, where it overshoots.
    if f.bombLining then
        f.yawI = nil
    elseif fine and math.abs(headingError) < 0.05 then
        f.yawI = math.clamp((f.yawI or 0) + headingError * deltaTime * 20.0, -0.4, 0.4)
    elseif not fine then
        f.yawI = nil
    end
    move.turn = math.clamp(-headingError * (fine and 15.0 or 1.0) - (f.yawI or 0), -1, 1) * (l.yaw or 1)
    end
    -- Not moving in the air: crashed into something that didn't destroy it.
    if f.speed < 3 then
        f.stallStart = f.stallStart or Clock.now
        if Clock.now - f.stallStart > 5 then
            Stats.Add("planeStalls")
            Log.Limited("plane stall", string.format("%s's %s stopped at [%.0f, %.0f, %.0f] for 5 s - out", bot.name, f.short, p.x, p.y, p.z))
            local left = bot.player:ExitVehicle(true)
            if left or not bot.player.inVehicle then
                endFlight(bot, f, true, true)
            end
        end
    else
        f.stallStart = nil
    end
    f.logTimer -= deltaTime
    if f.logTimer <= 0 then
        f.logTimer = 2.0
        Log.Limited("plane flight", string.format("%s's %s at [%.0f, %.0f, %.0f]: %.0f m over the ground, %.0f m/s, pitch %.2f (want %.2f), roll %.2f (want %.2f), heading err %.2f, %.0f m from the middle",
            bot.name, f.short, p.x, p.y, p.z, agl, f.speed, a.pitch, wantPitch, a.roll, wantRoll, headingError, away))
    end
    Stats.Add("planeFlightTicks")
    f.last = { agl = agl, speed = f.speed, pitch = a.pitch, roll = a.roll, pos = p, vel = f.velocity }
    -- The last 3 s, every 0.25 s, for the "plane lost" line.
    if Clock.now - (f.traceAt or 0) >= 0.25 then
        f.traceAt = Clock.now
        f.trace = f.trace or {}
        table.insert(f.trace, string.format("%.0fm %.0fm/s p%.2f r%.2f h%.2f err%.2f vy%.0f ahead%s %s", agl, f.speed, a.pitch, a.roll,
            a.heading, headingError, f.velocity and f.velocity.y or 0, aheadHit and string.format("%.0f", vector.magnitude(aheadHit.position - p)) or "-",
            f.diving and "dive" or f.pullingUp and (f.escapeHeading and "escape" or "pull") or f.overCeiling and "ceil" or "cruise"))
        if #f.trace > 12 then
            table.remove(f.trace, 1)
        end
    end
    return true
end

return Flying
