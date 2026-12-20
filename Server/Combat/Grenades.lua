-- Grenades and smoke: throws at unseen attackers or enemies that ducked into cover (10-32 m), smoke cover, and AT grenades.
-- The arc comes from the grenade's own game data (launch speed, speed-by-pitch keys, gravity, blast), read once per life.
-- A throw faces the point, pitches for the arc and presses the grenade key; never with a teammate near the point.

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Aiming = require('Aiming')
local Perception = require('Perception')
local Weapon = require('Weapon')

local Grenades = {}

local recentSmokes = {} -- teamId -> { { x, z, at }, ... } spatial throttle preventing overlapping smoke walls
local teamSmokeAt = { -1e9, -1e9 }
local TEAM_SMOKE_MIN_GAP = 12.0
local SMOKE_SPATIAL_TTL = 30.0
local SMOKE_SPATIAL_RADIUS_SQ = 32.0 * 32.0
local URGENT_SMOKE_TTL = 10.0
local URGENT_SMOKE_RADIUS_SQ = 18.0 * 18.0

function Grenades.Reset()
    recentSmokes = {}
    teamSmokeAt = { -1e9, -1e9 }
end

local function isAreaAlreadySmoked(point)
    local ok, volumes = pcall(function() return SmokeManager:GetVolumes() end)
    if ok and volumes then
        for _, v in ipairs(volumes) do
            local p = v.position
            if p then
                local r = (v.radius or 5.5) + 3.0
                local dx, dz = point.x - p.x, point.z - p.z
                if dx * dx + dz * dz <= r * r then
                    return true
                end
            end
        end
    end
    return false
end

local function recentSmokeNear(team, point, ttl, radiusSq)
    local list = team and recentSmokes[team]
    if not list then
        return false
    end
    local now = Clock.now
    for i = #list, 1, -1 do
        local s = list[i]
        if now - s.at > SMOKE_SPATIAL_TTL then
            table.remove(list, i)
        elseif now - s.at <= ttl then
            local dx, dz = point.x - s.x, point.z - s.z
            if dx * dx + dz * dz <= radiusSq then
                return true
            end
        end
    end
    return false
end

local function recordSmoke(team, point)
    if not team or not point then
        return
    end
    teamSmokeAt[team] = Clock.now
    local list = recentSmokes[team]
    if not list then
        list = {}
        recentSmokes[team] = list
    end
    table.insert(list, { x = point.x, z = point.z, at = Clock.now })
end

-- True when `team` may deploy another smoke at `point` without blanketing an already-smoked zone.
function Grenades.CanSmokeNear(team, point, urgent)
    if not point or isAreaAlreadySmoked(point) then
        return false
    end
    if urgent then
        return not recentSmokeNear(team, point, URGENT_SMOKE_TTL, URGENT_SMOKE_RADIUS_SQ)
    end
    if team and (Clock.now - (teamSmokeAt[team] or -1e9)) < TEAM_SMOKE_MIN_GAP then
        return false
    end
    return not recentSmokeNear(team, point, SMOKE_SPATIAL_TTL, SMOKE_SPATIAL_RADIUS_SQ)
end

local GRENADE_SLOT = 6
local LAUNCHER_SLOT = 5      -- the medic's smoke rifle-grenade launcher (U_Launcher_AntiPersonnel_Rifle_Smoke)
local THROW_WINDOW = 0.8
local LAUNCHER_WINDOW = 2.95 -- take it out (retries up to 1.65 s), deploy + sights, fire up to 2.15 s, gun back 0.65 s after fire
local GRAVITY = 9.81

function Grenades.NewState()
    return {
        info = nil,          -- the grenade's data (readInfo), false when unreadable
        launcherInfo = nil,  -- the slot-5 launcher's (smoke launcher only)
        cooldown = 0.0,      -- seconds until the next throw may start (15-25 s after one)
        smokeCooldown = 0.0, -- 30 s after a smoke
        timer = 0.0,         -- > 0: throwing
        launcher = false,    -- this throw is the smoke launcher (slot 5), not the grenade key
        point = nil,         -- where to
        pressed = false,
        inHandAt = nil,      -- elapsed time when the smoke launcher entered hand
        firedAt = nil,       -- elapsed time when fire was pressed on the smoke launcher
        countBefore = -1,    -- the game's grenade count when the throw started
        checkAt = nil,       -- Clock.now to check it left the hand
    }
end

-- The grenade's kind from its asset path: frag, fire, antitank, knife, smoke or other (e.g. a firecracker, never thrown).
-- AT grenades carry a frag's blast too but are only thrown at armour.
local function nameKind(name)
    if name:find("Grenade_AntiPersonal_Frag", 1, true) or name:find("/MK2Frag/", 1, true) or name:find("/Type97Grenade/", 1, true) then
        return "frag"
    end
    if name:find("Grenade_AntiPersonal_Fire", 1, true) then
        return "fire"
    end
    if name:find("Grenade_AntiTank", 1, true) or name:find("Hawkins", 1, true) or name:find("Type99", 1, true) then
        return "antitank"
    end
    if name:find("Throwing_Blade", 1, true) then
        return "knife"
    end
    return name:find("Smoke", 1, true) and "smoke" or "other"
end

-- The grenade's data, or nil and why.
local function readInfo(bot, soldier, slot)
    local weapons = soldier.weaponsComponent
    local list = weapons and weapons.weapons
    local weapon = list and list[slot + 1]
    local container = weapon and weapon.data
    if not container or not container:Is("SoldierWeaponData") then
        return nil, string.format("no slot-%d weapon data", slot)
    end
    local data = SoldierWeaponData(container)
    local firing = data.WeaponFiring
    local primary = firing and firing.PrimaryFire
    local shot = primary and primary.Shot
    if not shot then
        return nil, "no WeaponFiring.PrimaryFire.Shot"
    end
    local name = bot.loadoutNames and bot.loadoutNames[slot] or "?"
    local info = { name = name, forward = 18.0, up = 0.0, keys = {}, gravity = GRAVITY, blastDamage = 0, blastRadius = 0,
        kind = nameKind(name) }
    local speed = shot.InitialSpeed
    if speed and speed.z and speed.z > 1 and speed.z < 100 then
        info.forward, info.up = speed.z, speed.y or 0
    end
    for _, key in ipairs(shot.InitialSpeedScaleByPitch or {}) do
        local scale, pitch = key.InitialSpeedScale, key.Pitch
        if scale and pitch and pitch >= -90 and pitch <= 90 then
            table.insert(info.keys, { pitch = pitch, up = scale.y or 1, forward = scale.z or 1 })
        end
    end
    local projectile = shot.ProjectileData
    if projectile and projectile:Is("GrenadeEntityData") then
        local grenade = GrenadeEntityData(projectile)
        local gravity = math.abs(grenade.Gravity or GRAVITY)
        info.gravity = gravity > 0.1 and gravity < 50 and gravity or GRAVITY
        local explosion = grenade.Explosion
        if explosion and explosion:Is("ExplosionEntityData") then
            local blast = ExplosionEntityData(explosion)
            info.blastDamage = blast.BlastDamage or 0
            info.blastRadius = blast.BlastRadius or 0
        end
    end
    return info, nil
end

-- The data of the grenade (slot 6) or the smoke launcher (slot 5), read once per life.
local function infoOf(bot, soldier, slot)
    local state = bot.grenades
    local field = slot == LAUNCHER_SLOT and "launcherInfo" or "info"
    if state[field] == nil then
        local info, why = readInfo(bot, soldier, slot or GRENADE_SLOT)
        state[field] = info or false
        if info then
            Log.Limited("grenade data", string.format("%s slot %d %s: %s, %.1f m/s forward %.1f up, %d speed-by-pitch key(s), gravity %.2f, blast %.0f in %.1f m",
                bot.name, slot or GRENADE_SLOT, info.name:match("[^/]+$") or info.name, info.kind, info.forward, info.up, #info.keys,
                info.gravity, info.blastDamage, info.blastRadius))
        else
            Log.Limited("grenade data", string.format("%s: slot %d data not read (%s)", bot.name, slot or GRENADE_SLOT, tostring(why)))
        end
    end
    return state[field] or nil
end

-- The launch scale at `pitchDeg` (up, forward), the engine's interpolation between the keys around it.
local function speedScale(info, pitchDeg)
    local below, above = nil, nil
    for _, key in ipairs(info.keys) do
        if pitchDeg < key.pitch then
            if not above or key.pitch < above.pitch then
                above = key
            end
        elseif not below or key.pitch > below.pitch then
            below = key
        end
    end
    if not below and not above then
        return 1, 1
    end
    if not below or not above then
        local key = below or above
        return key.up, key.forward
    end
    local t = (pitchDeg - below.pitch) / (above.pitch - below.pitch)
    return below.up + (above.up - below.up) * t, below.forward + (above.forward - below.forward) * t
end

-- The lowest pitch whose arc reaches `distance` at `height` above the hand (45 degrees when out of reach).
local function throwPitch(info, distance, height)
    if distance < 0.5 then
        return 0.785
    end
    info = info or { forward = 18.0, up = 0.0, keys = {} } -- (unread: 18 m/s fallback)
    for pitch = -0.6, 1.3, 0.005 do
        local scaleUp, scaleForward = speedScale(info, math.deg(pitch))
        local forward, up = info.forward * scaleForward, info.up * scaleUp
        local c, s = math.cos(pitch), math.sin(pitch)
        local vh, vv = forward * c - up * s, forward * s + up * c
        if vh > 0.1 then
            local t = distance / vh
            if vv * t - 0.5 * GRAVITY * t * t >= height then -- (9.81, not the data's gravity)
                return pitch
            end
        end
    end
    return 0.785
end

local TEAM_CLEAR = 7.0
local IMPACT_SELF_CLEAR = 8.0 -- (an impact grenade: no teammate this near the thrower)
local SELF_CLEAR = 5.0        -- (any other: no teammate this near the thrower - a throw that bounces back lands there)
local THROW_CLEAR = 6.0       -- metres of the throw's line that must be clear

-- Launch pitch for a 55 m/s round under real gravity, the low solution (0.6 rad out of reach).
local function rocketPitch(distance, height)
    local v2 = 55.0 * 55.0
    local disc = v2 * v2 - GRAVITY * (GRAVITY * distance * distance + 2.0 * height * v2)
    if disc < 0 then
        return 0.6
    end
    return math.atan2(v2 - math.sqrt(disc), GRAVITY * distance)
end

-- Starts an attack throw at `point` (a world position on the ground) when the bot has a frag or fire grenade left, the
-- cooldown is over, it isn't reviving and no teammate is within 7 m of the point. True when it started.
local function tryAttack(bot, soldier, point, reason, alive)
    local state = bot.grenades
    if state.timer > 0 or state.cooldown > 0 or (bot.revive and bot.revive.started) then
        return false
    end
    local info = infoOf(bot, soldier)
    if not info or (info.kind ~= "frag" and info.kind ~= "fire") then
        return false
    end
    local count = Weapon.SlotRounds(soldier, GRENADE_SLOT)
    if count <= 0 then
        return false
    end
    local team, myId = bot.player.teamId, bot.player.id
    local feet = soldier.worldTransform.trans
    -- An impact grenade goes off on the first thing it touches, so it needs a clear line to within 3 m of the point
    -- and no teammate within IMPACT_SELF_CLEAR of the thrower.
    local impact = info.name:find("Impact", 1, true) ~= nil
    local eye = feet + vector.create(0, 1.6, 0)
    local target = point + vector.create(0, 0.5, 0)
    local length = vector.magnitude(target - eye)
    local fraction = Perception.SightFraction(eye, target)
    if impact and fraction <= 1 and fraction * length < length - 3 then
        Stats.Add("grenadeImpactPathHolds")
        return false
    end
    -- Any grenade: a clear start, or it bounces back among the thrower's squad.
    if fraction <= 1 and fraction * length < math.min(THROW_CLEAR, length * 0.8) then
        Stats.Add("grenadePathHolds")
        return false
    end
    local selfClear = impact and IMPACT_SELF_CLEAR or SELF_CLEAR
    local function holds(entry)
        local p = entry.position
        if (p.x - point.x) ^ 2 + (p.z - point.z) ^ 2 < TEAM_CLEAR * TEAM_CLEAR then
            return true
        end
        return (p.x - feet.x) ^ 2 + (p.z - feet.z) ^ 2 < selfClear * selfClear
    end
    for _, entry in ipairs(alive) do
        if entry.team == team and entry.id ~= myId and not entry.inVehicle and holds(entry) then
            Stats.Add("grenadeTeamHolds")
            return false
        end
    end
    -- (Downed teammates too - not in the alive list.)
    for _, entry in ipairs(Perception.Downed()) do
        if entry.team == team and holds(entry) then
            Stats.Add("grenadeTeamHolds")
            return false
        end
    end
    state.timer, state.point, state.pressed = THROW_WINDOW, point, false
    state.launcher, state.smoke = false, false
    state.countBefore = count
    state.checkAt = Clock.now + 2.5
    state.cooldown = 15 + math.random() * 10
    Stats.Add("grenadeThrowsStarted")
    Stats.Add("grenadeThrows_" .. info.kind)
    Log.Limited("grenade throw", string.format("%s throws %s (%s) - %s, %.0f m away, %d left", bot.name,
        info.name:match("[^/]+$") or info.name, info.kind, reason,
        math.sqrt((point.x - feet.x) ^ 2 + (point.z - feet.z) ^ 2), count))
    return true
end

-- The bot carries an AT grenade and may throw it now.
function Grenades.CanAntiTank(bot, soldier)
    local state = bot.grenades
    if state.timer > 0 or state.cooldown > 0 then
        return false
    end
    local info = infoOf(bot, soldier, GRENADE_SLOT)
    return info ~= nil and info.kind == "antitank" and Weapon.SlotRounds(soldier, GRENADE_SLOT) > 0
end

-- An AT grenade thrown at armour at `point` (AntiTank picks it). True when it started.
function Grenades.TryAntiTank(bot, soldier, point, reason)
    if not Grenades.CanAntiTank(bot, soldier) then
        return false
    end
    local state = bot.grenades
    local info = infoOf(bot, soldier, GRENADE_SLOT)
    state.timer, state.point, state.pressed = THROW_WINDOW, point, false
    state.launcher, state.smoke = false, false
    state.countBefore = Weapon.SlotRounds(soldier, GRENADE_SLOT)
    state.checkAt = Clock.now + 2.5
    state.cooldown = 15 + math.random() * 10
    Stats.Add("grenadeThrowsStarted")
    Stats.Add("grenadeThrows_antitank")
    Log.Limited("grenade throw", string.format("%s throws %s (antitank) - %s, %d left", bot.name,
        info.name:match("[^/]+$") or info.name, reason, state.countBefore))
    return true
end

-- Each tick: timers, the throw in progress (aim the arc, press, hold still) and its outcome by the game's own count.
-- me: Combat's { feet, eyeHeight, fwdX, fwdZ }.
function Grenades.Update(bot, soldier, me, deltaTime)
    local state = bot.grenades
    state.cooldown -= deltaTime
    state.smokeCooldown -= deltaTime
    if state.checkAt and Clock.now >= state.checkAt then
        state.checkAt = nil
        local slot = state.launcher and LAUNCHER_SLOT or GRENADE_SLOT
        local after = Weapon.SlotRounds(soldier, slot)
        local left = state.countBefore > 0 and after >= 0 and after < state.countBefore
        local prefix = state.smoke and "smoke" or "grenade"
        Stats.Add(prefix .. (left and "ThrowsLeftHand" or state.pressed and "ThrowsPressedNotThrown" or "ThrowsNeverPressed"))
        Log.Limited("grenade outcome", string.format("%s %s: %s (slot %d count %d -> %d)", bot.name,
            state.launcher and "smoke launcher" or state.smoke and "smoke throw" or "throw",
            left and "it left" or state.pressed and "pressed, but the count didn't drop" or "never pressed (not facing in time)",
            slot, state.countBefore, after))
    end
    if state.timer <= 0 then
        return false
    end
    state.timer -= deltaTime
    local info = infoOf(bot, soldier, state.launcher and LAUNCHER_SLOT or GRENADE_SLOT)
    local feet = me.feet
    local tx, tz = state.point.x - feet.x, state.point.z - feet.z
    local th = math.max(math.sqrt(tx * tx + tz * tz), 0.5)
    local facing = (me.fwdX * tx + me.fwdZ * tz) / th
    local cross = (me.fwdX * tz - me.fwdZ * tx) / th
    local steer = bot.steer
    local step = Aiming.TURN_RATE * 1.5 * deltaTime
    local height = state.point.y - (feet.y + 1.6) -- (standing eye height)
    local pitch = Aiming.PITCH_SIGN * (state.launcher and rocketPitch(th, height) or throwPitch(info, th, height))
    steer.viewYaw = Aiming.Wrap(steer.viewYaw + math.clamp(math.atan2(cross, facing), -step, step))
    steer.viewPitch += math.clamp(pitch - steer.viewPitch, -step, step)
    local action = bot.action
    if state.launcher then
        -- The smoke launcher: out with the slot-5 key (retried if not drawn yet), sights up, fire only once deployed, gun back.
        local elapsed = LAUNCHER_WINDOW - state.timer
        local weapons = soldier.weaponsComponent
        local inHand = weapons ~= nil and weapons.currentWeaponSlot == LAUNCHER_SLOT
        if inHand then
            state.inHandAt = state.inHandAt or elapsed
        elseif not state.firedAt then
            state.inHandAt = nil
        end
        if not inHand and not state.firedAt and elapsed < 1.65 then
            action.gadget2 = math.fmod(elapsed, 0.5) < 0.15
        end
        local launcherWeapon = inHand and (weapons.currentWeapon or (weapons.weapons and weapons.weapons[LAUNCHER_SLOT + 1]))
        local weaponState = launcherWeapon and launcherWeapon.weaponState
        local ready = inHand and state.inHandAt ~= nil and (elapsed - state.inHandAt) >= 0.45
            and (weaponState == nil or weaponState > Weapon.STATE_ALT_DEPLOY)
        action.zoom = inHand and elapsed > 0.6 and elapsed < 2.15 and (not state.firedAt or elapsed < state.firedAt + 0.15)
        if ready and not state.firedAt and elapsed > 1.1 and elapsed < 2.15 and facing > 0.97 then
            state.firedAt = elapsed
        end
        local fire = inHand and state.firedAt ~= nil and elapsed < state.firedAt + 0.15
        action.fire = fire
        state.pressed = state.pressed or fire
        local backSlot = (bot.combat and bot.combat.onSidearm) and 2 or 1
        local backAt = state.firedAt and (state.firedAt + 0.65) or 2.50
        action.selectWeapon = (elapsed >= backAt and elapsed < backAt + 0.15) and backSlot or action.selectWeapon
        if elapsed >= backAt + 0.15 then
            state.timer = 0
        end
        return true
    end
    -- Press once facing the point, in the first ~0.35 s of the window.
    local press = state.timer > THROW_WINDOW - 0.35 and facing > 0.9
    action.throwGrenade = press
    state.pressed = state.pressed or press
    return true
end

-- What the bot can smoke with now: grenade (a smoke grenade, throw cooldown over, not reviving), launcher (the rifle
-- smoke launcher in slot 5 with a round). Returns the two booleans.
local function smokeSources(bot, soldier)
    local state = bot.grenades
    local grenadeName = bot.loadoutNames and bot.loadoutNames[GRENADE_SLOT] or ""
    local grenade = grenadeName:find("Smoke", 1, true) ~= nil and Weapon.SlotRounds(soldier, GRENADE_SLOT) > 0
        and state.cooldown <= 0 and state.timer <= 0 and not (bot.revive and bot.revive.started)
    local launcherName = bot.loadoutNames and bot.loadoutNames[LAUNCHER_SLOT] or ""
    local launcher = launcherName:find("Rifle_Smoke", 1, true) ~= nil and Weapon.SlotRounds(soldier, LAUNCHER_SLOT) ~= 0
    return grenade, launcher
end

-- Starts a smoke at point from source ("grenade" / "launcher"): the throw or the launcher shot runs in Grenades.Update.
-- A smoke grenade is a throw (the 15-25 s throw cooldown); the launcher is a gear action.
local function startSmoke(bot, soldier, point, source)
    local state = bot.grenades
    local launcher = source == "launcher"
    state.timer = launcher and LAUNCHER_WINDOW or THROW_WINDOW
    state.launcher, state.smoke, state.point, state.pressed, state.inHandAt, state.firedAt = launcher, true, point, false, nil, nil
    state.countBefore = Weapon.SlotRounds(soldier, launcher and LAUNCHER_SLOT or GRENADE_SLOT)
    state.checkAt = Clock.now + (launcher and 3.2 or 2.5)
    if not launcher then
        state.cooldown = 15 + math.random() * 10
    end
    Stats.Add(launcher and "smokeLaunches" or "smokeThrows")
end

-- Rush: a defender going in on its armed objective smokes the objective itself, blocking the guards' sight.
-- The caller limits it to one per objective every 15 s. True when one started.
function Grenades.SmokeAt(bot, soldier, point, why)
    if bot.grenades.timer > 0 then
        return false
    end
    -- (The grenade ignores the smoke cooldown; the launcher needs it over, and restarts it.)
    local grenade, launcher = smokeSources(bot, soldier)
    local source = grenade and "grenade" or (launcher and bot.grenades.smokeCooldown <= 0) and "launcher" or nil
    if not source then
        return false
    end
    if source == "launcher" then
        bot.grenades.smokeCooldown = 36
    end
    recordSmoke(bot.player and bot.player.teamId, point)
    startSmoke(bot, soldier, point, source)
    Log.Limited("smoke use", string.format("%s %s - %s", bot.name, source == "launcher" and "firing its smoke launcher" or "throwing smoke", why))
    return true
end

-- Smoke cover: an enemy seen lately and pinned down (suppression over 0.7) or reviving within 20 m - smoke half way
-- toward the enemy (8 m at most). Throttled per-team and spatially so fights stay readable. True when one started.
function Grenades.TrySmoke(bot, soldier, combat, me)
    local state = bot.grenades
    if state.timer > 0 or state.smokeCooldown > 0 or not combat.lastSeen or combat.lastSeenTimer <= 0 then
        return false
    end
    local revive = bot.revive
    local reviving = revive ~= nil and (revive.position.x - me.feet.x) ^ 2 + (revive.position.z - me.feet.z) ^ 2 < 400
    if combat.suppression <= 0.7 and not reviving then
        return false
    end
    -- The smoke grenade first (a throw: its cooldown and the revive rule apply), else the launcher; 40 s either way.
    local grenade, launcherReady = smokeSources(bot, soldier)
    local source = grenade and "grenade" or launcherReady and "launcher" or nil
    if not source then
        return false
    end
    local launcher = source == "launcher"
    local anchor = reviving and revive.position or me.feet
    local dx, dz = combat.lastSeen.x - anchor.x, combat.lastSeen.z - anchor.z
    local d = math.max(math.sqrt(dx * dx + dz * dz), 1.0)
    local out = math.min(8.0, d * 0.5) / d
    local point = vector.create(anchor.x + dx * out, me.feet.y, anchor.z + dz * out)
    if not Grenades.CanSmokeNear(me.team, point, reviving) then
        state.smokeCooldown = 10
        return false
    end
    state.smokeCooldown = 40
    recordSmoke(me.team, point)
    startSmoke(bot, soldier, point, source)
    Log.Limited("smoke use", string.format("%s %s - %s (suppression %.2f), %.0f m out toward the enemy", bot.name,
        launcher and "firing its smoke launcher" or "throwing smoke", reviving and "covering a revive" or "pinned down",
        combat.suppression, math.min(8.0, d * 0.5)))
    return true
end

-- Attack trigger with no enemy in sight: hit in the last second by an unseen attacker 10-32 m away, 1.5 chances a second
-- (thrown toward it, ~2 m off).
function Grenades.Consider(bot, soldier, combat, me, alive, deltaTime)
    if combat.attackerTimer > 4.0 and combat.attackerId then
        local attacker = Perception.Find(alive, combat.attackerId)
        if attacker and not attacker.inVehicle then
            local p = attacker.position
            local d = math.sqrt((p.x - me.feet.x) ^ 2 + (p.z - me.feet.z) ^ 2)
            if d > 10 and d < 32 and math.random() < 1.5 * deltaTime then
                local point = vector.create(p.x + Aiming.Normal(2.0), p.y, p.z + Aiming.Normal(2.0))
                if tryAttack(bot, soldier, point, "unseen attacker in cover", alive) then
                    return true
                end
            end
        end
    end
    return false
end

-- During the last 2 s of the last-seen watch: a grenade at the watched spot 10-32 m away, 0.9 chances a second.
function Grenades.Flush(bot, soldier, combat, me, alive, deltaTime)
    local p = combat.lastSeen
    local d = math.sqrt((p.x - me.feet.x) ^ 2 + (p.z - me.feet.z) ^ 2)
    return d > 10 and d < 32 and combat.lastSeenTimer < 2.0 and math.random() < 0.9 * deltaTime
        and tryAttack(bot, soldier, p, "enemy in cover, at its last known position", alive)
end

return Grenades
