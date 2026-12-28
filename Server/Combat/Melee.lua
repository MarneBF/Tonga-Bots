-- Natural infantry melee and takedown animation protection.
-- Triggers EIAMeleeAttack only at arm's length when a normal gunfight yields naturally to melee (empty mag, mid-reload,
-- bolt cycling, point-blank rear takedown, or nose-to-nose wounded finisher) - never chasing with a knife while loaded.
-- Holds movement, stance, weapon switches, separation, and view briefly during the native swing/takedown animation, and
-- locks a bot victim only on confirmed lethal melee / takedown hits (never on non-lethal slaps or hazard damage).

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')

local Melee = {}

local MELEE_RANGE = 2.2 -- m horizontal reach for emergency melee (empty mag, reloading, bolt cycling)
local MELEE_BACKSTAB_RANGE = 1.9 -- m horizontal reach for point-blank rear takedown
local MELEE_FINISHER_RANGE = 1.8 -- m horizontal reach for finishing a critically wounded enemy
local MELEE_FINISHER_HP = 35.0 -- max target health for a point-blank finisher
local MELEE_MAX_DY = 1.4 -- m max vertical offset so bots do not swing across floors
local MELEE_MAX_YAW_ERROR = 0.75 -- rad (~43 deg) max facing error to trigger melee
local MELEE_BACKSTAB_DOT = 0.50 -- min dot(targetFwd, dirBotToTarget) (~60 deg rear cone) for backstab
local MELEE_SWING_LOCK_S = 1.0 -- s attacker lock for a standard swing (extended on confirmed takedown)
local MELEE_TAKEDOWN_LOCK_S = 2.5 -- s attacker lock when a lethal melee / takedown hit is confirmed
local MELEE_VICTIM_LOCK_S = 2.2 -- s victim lock on a confirmed lethal melee / takedown hit
local MELEE_RETRY_COOLDOWN_S = 1.6 -- s global cooldown after a melee attempt before another tap
local MELEE_SAME_TARGET_COOLDOWN_S = 3.5 -- s retry cooldown against the same target id
local MELEE_DAMAGE_MAX_DIST = 3.8 -- m max attacker-to-victim flat distance for diagnostic unknown-hit logging
local MELEE_DAMAGE_MAX_DY = 2.0 -- m max vertical offset for confirmed melee / takedown damage locks
local MELEE_UNKNOWN_HIGH_DMG = 500.0 -- high on-foot close damage logged diagnostically even if bullet bit is set
local SWIM_CUTOFF_S = 0.25 -- s minimum swim time that disables melee
local POSE_PRONE = 2 -- CharacterPoseType_Prone

local meleeWeaponCache = {} -- weaponUnlockName -> bool
local hazardWeaponCache = {} -- weaponUnlockName -> bool

function Melee.ResetLevel()
    table.clear(meleeWeaponCache)
    table.clear(hazardWeaponCache)
end

function Melee.NewState()
    return {
        lockUntil = 0.0,
        lockStartedAt = 0.0,
        lockReason = nil,
        targetId = nil,
        lastTargetId = nil,
        lastAttemptAt = -1e9,
        cooldownUntil = 0.0,
        viewYaw = nil,
        viewPitch = nil,
        active = false,
    }
end

function Melee.Reset(bot)
    bot.melee = Melee.NewState()
end

-- Clears any active melee lock immediately (death, revive reset, level unload).
function Melee.Clear(bot, onDeath)
    local m = bot and bot.melee
    if not m then
        return
    end
    if m.active or Clock.now < m.lockUntil then
        if onDeath then
            Stats.Add("meleeLockClearsOnDeath")
        end
        Log.Limited("melee end", string.format("%s melee lock cleared after %.2f s (%s%s)", bot.name,
            math.max(0.0, Clock.now - (m.lockStartedAt or Clock.now)), tostring(m.lockReason),
            onDeath and ", killed" or ""))
    end
    m.active = false
    m.lockUntil = 0.0
    m.lockReason = nil
    m.targetId = nil
    m.viewYaw = nil
    m.viewPitch = nil
end

function Melee.IsLocked(bot)
    local m = bot and bot.melee
    return m ~= nil and Clock.now < m.lockUntil
end

function Melee.Busy(bot)
    return (bot ~= nil and bot.action ~= nil and bot.action.melee == true) or Melee.IsLocked(bot)
end

-- Advances lock expiry and logs clean lock completion once per lock. Returns true while the lock still holds.
function Melee.UpdateLock(bot, combat, deltaTime)
    local m = bot and bot.melee
    if not m then
        return false
    end
    if bot.player and bot.player.inVehicle then
        if m.active or Clock.now < m.lockUntil then
            Melee.Clear(bot, false)
        end
        return false
    end
    if Clock.now < m.lockUntil then
        if combat then
            combat.weaponSwitchTimer = math.max(0.0, (combat.weaponSwitchTimer or 0.0) - deltaTime)
            combat.burstPause = math.max(0.0, (combat.burstPause or 0.0) - deltaTime)
            combat.reactionTimer = math.max(0.0, (combat.reactionTimer or 0.0) - deltaTime)
        end
        return true
    end
    if m.active then
        m.active = false
        Stats.Add("meleeLockEnds")
        Log.Limited("melee end", string.format("%s melee lock ended after %.2f s (%s)", bot.name,
            math.max(0.0, Clock.now - (m.lockStartedAt or Clock.now)), tostring(m.lockReason)))
        m.lockReason = nil
        m.targetId = nil
        m.viewYaw = nil
        m.viewPitch = nil
    end
    return false
end

-- Suppresses movement, stance, weapon switch, gadgets, and aim drift while a melee swing or takedown lock is active.
-- Preserves bot.action.melee only on an attacker's tap tick when `clearMelee` is not set.
function Melee.ApplyInputLock(bot, clearMelee)
    if not Melee.IsLocked(bot) then
        return
    end
    local m = bot.melee
    local move = bot.move
    move.forward = 0
    move.strafe = 0
    move.turn = 0
    move.pitch = 0
    move.roll = 0
    move.sprint = false
    move.jump = false
    move.prone = false
    move.parachute = false
    move.crouch = false
    local action = bot.action
    action.fire = false
    action.zoom = false
    action.reload = false
    action.interact = false
    action.toolbox = false
    action.throwGrenade = false
    action.gadget1 = false
    action.gadget2 = false
    action.medPouch = false
    action.selfRepair = false
    action.countermeasure = false
    action.selectWeapon = 0
    if clearMelee or m.lockReason == "victimTakedown" then
        action.melee = false
    end
    bot.wantCrouch = false
    if bot.steer and m.viewYaw ~= nil then
        bot.steer.viewYaw = m.viewYaw
        if m.viewPitch ~= nil then
            bot.steer.viewPitch = m.viewPitch
        end
    end
end

local function isMeleeWeaponName(name)
    if not name or name == "" or name == "?" then
        return false
    end
    local cached = meleeWeaponCache[name]
    if cached ~= nil then
        return cached
    end
    local lower = name:lower()
    local res = not lower:find("throwing", 1, true)
        and (lower:find("melee", 1, true) ~= nil
            or lower:find("knife", 1, true) ~= nil
            or lower:find("dagger", 1, true) ~= nil
            or lower:find("poignard", 1, true) ~= nil
            or lower:find("sai", 1, true) ~= nil
            or lower:find("bayonet", 1, true) ~= nil
            or lower:find("shovel", 1, true) ~= nil
            or lower:find("spade", 1, true) ~= nil
            or lower:find("club", 1, true) ~= nil
            or lower:find("hatchet", 1, true) ~= nil
            or lower:find("machete", 1, true) ~= nil
            or lower:find("kukri", 1, true) ~= nil
            or lower:find("katana", 1, true) ~= nil
            or lower:find("pickaxe", 1, true) ~= nil
            or lower:find("cricket", 1, true) ~= nil
            or lower:find("bat", 1, true) ~= nil
            or lower:find("cleaver", 1, true) ~= nil
            or lower:find("hammer", 1, true) ~= nil
            or lower:find("bottle", 1, true) ~= nil
            or lower:find("plank", 1, true) ~= nil
            or lower:find("coupcoup", 1, true) ~= nil
            or lower:find("blade", 1, true) ~= nil
            or lower:find("pipe", 1, true) ~= nil
            or lower:find("axe", 1, true) ~= nil
            or lower:find("sword", 1, true) ~= nil)
    meleeWeaponCache[name] = res
    return res
end

local function isHazardWeaponName(name)
    if not name or name == "" or name == "?" then
        return false
    end
    local cached = hazardWeaponCache[name]
    if cached ~= nil then
        return cached
    end
    local lower = name:lower()
    local res = lower:find("fire", 1, true) ~= nil
        or lower:find("incendiary", 1, true) ~= nil
        or lower:find("burn", 1, true) ~= nil
        or lower:find("gas", 1, true) ~= nil
        or lower:find("smoke", 1, true) ~= nil
        or lower:find("wire", 1, true) ~= nil
        or lower:find("barbed", 1, true) ~= nil
        or lower:find("roadkill", 1, true) ~= nil
        or lower:find("mine", 1, true) ~= nil
        or lower:find("grenade", 1, true) ~= nil
        or lower:find("frag", 1, true) ~= nil
        or lower:find("veh_", 1, true) ~= nil
        or lower:find("throwing", 1, true) ~= nil
        or lower:find("buildtool", 1, true) ~= nil
        or lower:find("repair", 1, true) ~= nil
        or lower:find("flare", 1, true) ~= nil
        or lower:find("syringe", 1, true) ~= nil
        or lower:find("launcher", 1, true) ~= nil
        or lower:find("rocket", 1, true) ~= nil
        or lower:find("bazooka", 1, true) ~= nil
        or lower:find("piat", 1, true) ~= nil
        or lower:find("panzerfaust", 1, true) ~= nil
        or lower:find("fliegerfaust", 1, true) ~= nil
    hazardWeaponCache[name] = res
    return res
end

local function isBehindTarget(target, aim, horiz)
    if target.fwdX == nil or target.fwdZ == nil or aim.dx == nil or aim.dz == nil or horiz <= 1e-3 then
        return false
    end
    -- aim.dx, aim.dz point from bot to target, so positive dot with target forward means bot is behind target.
    local dot = (target.fwdX * aim.dx + target.fwdZ * aim.dz) / horiz
    return dot >= MELEE_BACKSTAB_DOT
end

local function targetHealth(target)
    local p = target and target.player
    local s = p and p.isValid and p.soldier
    if s and s.isValid then
        return s.health
    end
    return nil
end

local function pickReason(combat, target, aim, live, horiz)
    if horiz > MELEE_RANGE then
        return nil
    end
    -- Only trigger melee when holding primary (0) or sidearm (1); never interrupt active gadgets or toolbox.
    if not live or (live.slot ~= 0 and live.slot ~= 1) then
        return nil
    end
    if live.reloading then
        return "reloading"
    end
    if live.loaded <= 0 then
        return "empty"
    end
    if live.bolt then
        return "bolt"
    end
    if horiz <= MELEE_BACKSTAB_RANGE and isBehindTarget(target, aim, horiz) then
        return "backstab"
    end
    if horiz <= MELEE_FINISHER_RANGE and (not combat.gunAutomatic or (combat.burstPause or 0) > 0) then
        local hp = targetHealth(target)
        if hp and hp > 0 and hp <= MELEE_FINISHER_HP then
            return "finisher"
        end
    end
    return nil
end

local function verticalOffset(soldier, target, aim)
    local myPos = soldier and soldier.worldTransform and soldier.worldTransform.trans
    local targetPos = target and target.position
    if myPos and targetPos then
        return math.abs(targetPos.y - myPos.y)
    end
    return math.abs(aim.dy or 0)
end

-- Evaluates whether a natural point-blank melee strike should trigger this tick.
-- Returns true if EIAMeleeAttack was pressed and the attacker lock was started.
function Melee.TryAttack(bot, combat, action, soldier, target, aim, live)
    if bot.rulesMelee == false then
        return false
    end
    local horiz = aim and (aim.horizontal or aim.distance)
    if not horiz or horiz > MELEE_RANGE then
        return false
    end
    if combat and (combat.reactionTimer or 0) > 0 then
        return false
    end
    local m = bot.melee
    if not m then
        m = Melee.NewState()
        bot.melee = m
    end
    if Clock.now < m.lockUntil or Clock.now < m.cooldownUntil then
        return false
    end
    if not target or target.inVehicle or target.onGunPost then
        return false
    end
    if bot.bounds and bot.bounds.outside then
        return false
    end
    if action.interact or (bot.move and bot.move.prone) or (soldier and (soldier.pose or 0) == POSE_PRONE) then
        return false
    end
    local water = bot.steer and bot.steer.water
    if water and (water.swimming or (water.swimTime or 0) >= SWIM_CUTOFF_S) then
        return false
    end
    if verticalOffset(soldier, target, aim) > MELEE_MAX_DY or math.abs(aim.yawError or 0) > MELEE_MAX_YAW_ERROR then
        return false
    end
    if m.lastTargetId == target.id and (Clock.now - m.lastAttemptAt) < MELEE_SAME_TARGET_COOLDOWN_S then
        return false
    end
    local reason = pickReason(combat, target, aim, live, horiz)
    if not reason then
        return false
    end
    action.fire = false
    action.zoom = false
    action.reload = false
    action.selectWeapon = 0
    action.melee = true
    m.active = true
    m.lockStartedAt = Clock.now
    m.lockUntil = Clock.now + MELEE_SWING_LOCK_S
    m.lockReason = reason
    m.targetId = target.id
    m.lastTargetId = target.id
    m.lastAttemptAt = Clock.now
    m.cooldownUntil = Clock.now + MELEE_SWING_LOCK_S + MELEE_RETRY_COOLDOWN_S
    m.viewYaw = bot.steer and bot.steer.viewYaw or nil
    m.viewPitch = bot.steer and bot.steer.viewPitch or nil
    if combat then
        combat.burstShotsLeft = 0
        combat.weaponSwitchTimer = math.max(combat.weaponSwitchTimer or 0.0, MELEE_SWING_LOCK_S)
    end
    Stats.Add("meleeAttempts")
    Stats.Add("meleeAttempts_" .. reason)
    Stats.Add("meleeLockStarts")
    Log.Limited("melee start", string.format("%s melee (%s) at %s (%.1f m, slot %s, %s+%s rounds) - lock %.1f s",
        bot.name, reason, tostring(target.player and target.player.name), horiz,
        tostring(live and live.slot), tostring(live and live.loaded), tostring(live and live.spare), MELEE_SWING_LOCK_S))
    return true
end

-- Firestorm infantry start with the Dakar melee slot and must never fall back
-- to a rifle or gadget. This path allows the native melee input even when the
-- current weapon component reports slot 7 or no firearm ammo object.
function Melee.TryFirestormAttack(bot, combat, action, soldier, target, aim, live)
    if bot.rulesMelee == false then
        return false
    end
    local horiz = aim and (aim.horizontal or aim.distance)
    if not horiz or horiz > MELEE_RANGE then
        return false
    end
    if combat and (combat.reactionTimer or 0) > 0 then
        return false
    end
    local m = bot.melee
    if not m then
        m = Melee.NewState()
        bot.melee = m
    end
    if Clock.now < m.lockUntil or Clock.now < m.cooldownUntil then
        return false
    end
    if not target or target.inVehicle or target.onGunPost then
        return false
    end
    if bot.bounds and bot.bounds.outside then
        return false
    end
    if action.interact or (bot.move and bot.move.prone) or (soldier and (soldier.pose or 0) == POSE_PRONE) then
        return false
    end
    local water = bot.steer and bot.steer.water
    if water and (water.swimming or (water.swimTime or 0) >= SWIM_CUTOFF_S) then
        return false
    end
    if verticalOffset(soldier, target, aim) > MELEE_MAX_DY or math.abs(aim.yawError or 0) > MELEE_MAX_YAW_ERROR then
        return false
    end
    if m.lastTargetId == target.id and (Clock.now - m.lastAttemptAt) < MELEE_SAME_TARGET_COOLDOWN_S then
        return false
    end
    action.fire = false
    action.zoom = false
    action.reload = false
    action.selectWeapon = 0
    action.melee = true
    m.active = true
    m.lockStartedAt = Clock.now
    m.lockUntil = Clock.now + MELEE_SWING_LOCK_S
    m.lockReason = "firestorm"
    m.targetId = target.id
    m.lastTargetId = target.id
    m.lastAttemptAt = Clock.now
    m.cooldownUntil = Clock.now + MELEE_SWING_LOCK_S + MELEE_RETRY_COOLDOWN_S
    m.viewYaw = bot.steer and bot.steer.viewYaw or nil
    m.viewPitch = bot.steer and bot.steer.viewPitch or nil
    if combat then
        combat.burstShotsLeft = 0
        combat.weaponSwitchTimer = math.max(combat.weaponSwitchTimer or 0.0, MELEE_SWING_LOCK_S)
    end
    Stats.Add("meleeAttempts")
    Stats.Add("meleeAttempts_firestorm")
    Stats.Add("meleeLockStarts")
    Log.Limited("firestorm melee start", string.format("%s melee at %s (%.1f m, slot %s) - lock %.1f s",
        bot.name, tostring(target.player and target.player.name), horiz,
        tostring(live and live.slot), MELEE_SWING_LOCK_S))
    return true
end

-- Soldier:Damage hook for melee hit telemetry and lethal takedown animation protection.
-- Non-lethal hits and unconfirmed unknown-source hits never lock either bot.
-- Note: on-foot takedowns in Frostbite may carry high instant-kill damage, damageType == 3, or a melee-weapon bullet
-- bit, so roadkills and giverless barbed wire are excluded via inVehicle / giver ~= nil / hazard checks rather than
-- rejecting all damage >= 3000 or damageType == 3.
function Melee.OnDamage(soldier, info, giverInfo, victim, getBot)
    local damage = info and info.damage or 0
    if damage <= 0 or info.isExplosionDamage then
        return
    end
    local giver = giverInfo and giverInfo.giver
    local victimPlayer = soldier and soldier.player
    if not giver or not victimPlayer or giver == victimPlayer or giver.inVehicle or victimPlayer.inVehicle then
        return
    end
    if giver.teamId == victimPlayer.teamId then
        return
    end
    local attacker = getBot and getBot(giver) or nil
    if not attacker and not victim then
        return
    end
    local weaponName = giverInfo and giverInfo.weaponUnlockName and tostring(giverInfo.weaponUnlockName) or ""
    local namedMelee = isMeleeWeaponName(weaponName)
    if not namedMelee and isHazardWeaponName(weaponName) then
        return
    end
    local isBullet = info.isBulletDamage == true
    local attackerLockedOnVictim = not isBullet and attacker ~= nil and attacker.melee ~= nil
        and attacker.melee.lockReason ~= "victimTakedown"
        and Clock.now < attacker.melee.lockUntil
        and attacker.melee.targetId == victimPlayer.id
    local flatDist = math.huge
    local dy = 0.0
    local hasPositions = false
    local giverSoldier = giver.isValid and giver.soldier
    if giverSoldier and giverSoldier.isValid and giverSoldier.worldTransform and soldier.worldTransform then
        local aPos = giverSoldier.worldTransform.trans
        local vPos = soldier.worldTransform.trans
        flatDist = math.sqrt((aPos.x - vPos.x) ^ 2 + (aPos.z - vPos.z) ^ 2)
        dy = math.abs(aPos.y - vPos.y)
        hasPositions = true
    end
    if hasPositions and dy > MELEE_DAMAGE_MAX_DY then
        return
    end
    local confirmedMelee = namedMelee or attackerLockedOnVictim
    if not confirmedMelee then
        if (not isBullet or damage >= MELEE_UNKNOWN_HIGH_DMG) and flatDist <= MELEE_DAMAGE_MAX_DIST then
            Stats.Add("meleeUnknownCloseHits")
            Log.Limited("melee unknown", string.format("melee unknown close hit: %s -> %s for %.1f dmg (hp %.0f, weapon %s, dmgType %s, bullet %s, %.1f m, dy %.1f m) - not locked",
                tostring(giver.name), tostring(victimPlayer.name), damage, soldier.health or -1,
                weaponName ~= "" and weaponName or "none", tostring(giverInfo and giverInfo.damageType),
                tostring(isBullet), flatDist, dy))
        end
        return
    end
    local health = soldier.health
    local lethal = health ~= nil and damage >= health
    Stats.Add("meleeHits")
    local lockNote = "non-lethal, victim free"
    if lethal then
        local lockedAny = false
        local victimLiving = soldier.isAlive ~= false and not soldier.isInteractiveManDown
        if victimLiving and attacker and attacker.melee and not attacker.inputReleased then
            local am = attacker.melee
            local extendUntil = Clock.now + MELEE_TAKEDOWN_LOCK_S
            if not am.active then
                am.active = true
                am.lockStartedAt = Clock.now
                am.lockReason = "takedown"
                Stats.Add("meleeLockStarts")
                Log.Limited("melee start", string.format("%s melee lock started (attacker takedown on %s) - lock %.1f s",
                    attacker.name, tostring(victimPlayer.name), MELEE_TAKEDOWN_LOCK_S))
            end
            am.lockUntil = math.max(am.lockUntil, extendUntil)
            am.targetId = victimPlayer.id
            if attacker.steer and am.viewYaw == nil then
                am.viewYaw = attacker.steer.viewYaw
                am.viewPitch = attacker.steer.viewPitch
            end
            lockedAny = true
        end
        if victimLiving and victim and not victim.inputReleased then
            local vm = victim.melee
            if not vm then
                vm = Melee.NewState()
                victim.melee = vm
            end
            if not vm.active then
                vm.lockStartedAt = Clock.now
                Stats.Add("meleeLockStarts")
                Log.Limited("melee start", string.format("%s melee lock started (victimTakedown by %s) - lock %.1f s",
                    victim.name, tostring(giver.name), MELEE_VICTIM_LOCK_S))
            end
            vm.active = true
            vm.lockUntil = math.max(vm.lockUntil, Clock.now + MELEE_VICTIM_LOCK_S)
            vm.lockReason = "victimTakedown"
            vm.targetId = giver.id
            if victim.steer and vm.viewYaw == nil then
                vm.viewYaw = victim.steer.viewYaw
                vm.viewPitch = victim.steer.viewPitch
            end
            Melee.ApplyInputLock(victim, true)
            if victim.ApplyInput then
                victim:ApplyInput()
            end
            lockedAny = true
        end
        if lockedAny then
            Stats.Add("meleeTakedownLocks")
            lockNote = "lethal takedown locked"
        else
            lockNote = "lethal, already released"
        end
    else
        Stats.Add("meleeNonLethalHits")
    end
    Log.Limited("melee hit", string.format("melee hit: %s -> %s for %.1f dmg (hp %.0f, lethal %s, weapon %s, dmgType %s, bullet %s, %.1f m) - %s",
        tostring(giver.name), tostring(victimPlayer.name), damage, health or -1, tostring(lethal),
        weaponName ~= "" and weaponName or "none", tostring(giverInfo and giverInfo.damageType),
        tostring(isBullet), flatDist < 1e6 and flatDist or -1, lockNote))
end

return Melee
