-- The gun: its game data (ballistics, falloff, fire logic, magazine), live ammo and reload state, effective range,
-- the ammo check and keeping the right gun in hand. Every value is the game's own; no weapon stats of ours.

local Behavior = require('../Behavior')
local Log = require('../Log')
local Stats = require('../Stats')

local Weapon = {}

local function isFirestormMode()
    local mode = tostring(Game:GetGameMode())
    return mode == "DakarSquad0" or mode == "DakarDuo0" or mode == "DakarSolo0"
end

-- FireLogicType values (reflected enums read as integers).
local FIRE_LOGIC_BOLT = 1
local FIRE_LOGIC_AUTOMATIC = 2

-- Reads SoldierWeaponData.WeaponFiring.PrimaryFire (Shot, FireLogic, Ammo). Returns the info table, or nil and why.
local function readData(weapon)
    local container = weapon.data
    if not container or not container:Is("SoldierWeaponData") then
        return nil, "not a SoldierWeaponData"
    end
    local data = SoldierWeaponData(container)
    local firing = data.WeaponFiring
    local primary = firing and firing.PrimaryFire
    if not primary then
        return nil, "no WeaponFiring.PrimaryFire"
    end
    local shot = primary.Shot
    local projectile = shot and shot.ProjectileData
    -- (Typed casts throw on another class; rockets and grenades shoot other projectile data.)
    if not projectile or not projectile:Is("BulletEntityData") then
        return nil, "the shot's projectile is not a BulletEntityData (a gadget)"
    end
    local bullet = BulletEntityData(projectile)
    local start = bullet.StartDamage or 0
    if not (start > 0 and start < 1000) then
        return nil, string.format("bullet StartDamage %s out of range", tostring(bullet.StartDamage))
    end
    local info = { speed = 0, gravity = 0, falloffEnd = 0, fireLogic = -1, automatic = false, bolt = false, boltCycle = 0,
        magazine = 0, reloadNeedsZoomRelease = false }
    -- (350 m/s is the lunge mine's 0-damage tip "bullet", not a gun.)
    local initial = shot.InitialSpeed and shot.InitialSpeed.z or 0
    info.speed = (initial >= 50 and initial <= 3000 and initial ~= 350) and initial or 0
    local gravity = math.abs(bullet.Gravity or 0)
    info.gravity = gravity < 50 and gravity or 0
    local falloffEnd = bullet.DamageFalloffEndDistance or 0
    info.falloffEnd = (falloffEnd >= 5 and falloffEnd <= 1000) and falloffEnd or 0
    local logic = primary.FireLogic
    if logic then
        info.fireLogic = logic.FireLogicType or -1
        info.automatic = info.fireLogic == FIRE_LOGIC_AUTOMATIC
        info.bolt = info.fireLogic == FIRE_LOGIC_BOLT
        local bolt = logic.BoltAction
        if info.bolt and bolt then
            info.boltCycle = (bolt.BoltActionDelay or 0) + (bolt.BoltActionTime or 0)
        end
        info.reloadNeedsZoomRelease = logic.HoldOffReloadUntilZoomRelease == true
    end
    local ammo = primary.Ammo
    info.magazine = ammo and ammo.MagazineCapacity or 0
    return info, nil
end

-- weapon.weaponState values.
Weapon.STATE_ALT_DEPLOY = 1             -- 0 Deploy / 1 AltDeploy: the gun still coming up
Weapon.STATE_TRIGGER_RELEASE_WAIT = 2   -- a semi-auto waits for the trigger to be let go
Weapon.STATE_AUTOMATIC_FIRE = 10        -- in automatic fire: the gun is an automatic

-- The gun in hand, live: { slot, weapon, loaded, spare, reloading, state (weaponState, -1 unknown), bolt (cycling the
-- bolt or in its delay) }, or nil.
function Weapon.Live(soldier)
    if not soldier or not soldier.isValid then
        return nil
    end
    local weapons = soldier.weaponsComponent
    local weapon = weapons and weapons.currentWeapon
    local loaded = weapon and weapon.primaryAmmo
    if not loaded then
        return nil
    end
    return { slot = weapons.currentWeaponSlot, weapon = weapon, loaded = loaded, spare = weapon.secondaryAmmo or 0,
        reloading = weapon.isReloading == true, state = weapon.weaponState or -1, bolt = weapon.isDoingBoltAction == true }
end

-- Rounds (loaded + spare) of the gun in kit slot `slot` (0 primary, 1 sidearm), -1 when there is none.
function Weapon.SlotRounds(soldier, slot)
    if not soldier or not soldier.isValid then
        return -1
    end
    local weapons = soldier.weaponsComponent
    local list = weapons and weapons.weapons
    local weapon = list and list[slot + 1]
    local loaded = weapon and weapon.primaryAmmo
    if not loaded then
        return -1
    end
    return math.max(loaded, 0) + math.max(weapon.secondaryAmmo or 0, 0)
end

-- The game data of the gun in hand (live from Weapon.Live), read once per slot per life and logged. Nil when it
-- couldn't be read (the caller falls back to 600 m/s, 9.81, no falloff, single shots).
function Weapon.Info(bot, combat, live)
    local slot = live.slot or -1
    local cached = combat.weaponInfo[slot]
    if cached == nil then
        local info, why = readData(live.weapon)
        cached = info or false
        combat.weaponInfo[slot] = cached
        if info then
            Log.Limited("ballistics", string.format("%s slot %d ballistics: muzzle speed %.0f m/s, gravity %.2f, damage falloff ends at %.1f m, fire logic %d (%s), magazine %d%s",
                bot.name, slot, info.speed, info.gravity, info.falloffEnd, info.fireLogic, info.automatic and "automatic" or info.bolt and "bolt action" or "single shots",
                info.magazine, info.bolt and string.format(", bolt cycle %.2f s", info.boltCycle) or ""))
        else
            Stats.Add("weaponDataMissing")
            Log.Limited("ballistics", string.format("%s slot %d: weapon data not read (%s) - defaults 600 m/s, 9.81, single shots", bot.name, slot, tostring(why)))
        end
    end
    return cached or nil
end

-- How far the gun in hand should shoot (0 = no limit); beyond it the bot holds fire and closes in on a path.
-- Sidearm 35 m (pistols miss at range); automatics 2x the falloff end, at least 70 m (falloff end is minimum damage,
-- not zero); semi / bolt guns no limit.
function Weapon.HoldFireRange(combat, profile)
    if isFirestormMode() then
        return 2.2
    end
    if combat.onSidearm then
        return 35.0 * profile.rangeScale
    end
    -- (The primary's falloff end, read once per life - Firing.)
    if combat.gunAutomatic and (combat.falloffEnd or 0) > 0 then
        return math.max(70.0, combat.falloffEnd * 2.0) * profile.rangeScale
    end
    return 0.0
end

-- Every 3 s, from the game's slot counts: low = under a quarter of the most the primary carried this life. Rounds going
-- up while low is a resupply (back to the primary from the sidearm).
function Weapon.CheckAmmo(bot, combat, soldier, deltaTime)
    combat.ammoCheckTimer -= deltaTime
    if combat.ammoCheckTimer > 0 then
        return
    end
    combat.ammoCheckTimer = 3.0
    local before = combat.primaryRounds
    combat.primaryRounds = Weapon.SlotRounds(soldier, 0)
    if combat.lowAmmo and before >= 0 and combat.primaryRounds > before then
        Stats.Add("resupplied")
        Log.Limited("resupplied", string.format("%s resupplied: %d -> %d primary rounds", bot.name, before, combat.primaryRounds))
        if combat.onSidearm and combat.primaryRounds > 0 then
            combat.onSidearm = false
        end
    end
    combat.primaryRoundsMax = math.max(combat.primaryRoundsMax, combat.primaryRounds)
    local low = combat.primaryRounds >= 0 and combat.primaryRoundsMax > 0 and combat.primaryRounds < combat.primaryRoundsMax * (0.25 + 0.15 * Behavior.For(bot.player.teamId).supply)
    if low and not combat.lowAmmo then
        Stats.Add("lowAmmo")
        Log.Limited("low ammo", string.format("%s low on ammo: %d of %d primary rounds", bot.name, combat.primaryRounds, combat.primaryRoundsMax))
    end
    combat.lowAmmo = low
end

-- Keeps the primary in hand (the sidearm once the primary is dry); a wrong slot gets one press, rechecked after 0.5 s.
-- While busy (gear, rocket, throw, revive) or a weapon key was pressed this tick, waits 1 s so that switch-back lands.
function Weapon.EnsurePrimary(bot, combat, soldier, action, deltaTime, busy)
    combat.primaryCheckTimer -= deltaTime
    if busy or action.selectWeapon ~= 0 or action.gadget1 or action.gadget2 or action.medPouch then
        combat.primaryCheckTimer = math.max(combat.primaryCheckTimer, 1.0)
        return
    end
    if combat.primaryCheckTimer > 0 then
        return
    end
    combat.primaryCheckTimer = 0.5
    if not soldier or not soldier.isValid then
        return
    end
    local weapons = soldier.weaponsComponent
    local current = weapons and weapons.currentWeaponSlot
    local primary, sidearm = Weapon.SlotRounds(soldier, 0), Weapon.SlotRounds(soldier, 1)
    if primary <= 0 and sidearm <= 0 then
        return
    end
    if combat.onSidearm and primary > 0 then
        combat.onSidearm = false
    elseif not combat.onSidearm and primary <= 0 and sidearm > 0 then
        combat.onSidearm = true
        Stats.Add("sidearmHolds")
        Log.Limited("sidearm hold", string.format("%s primary slot empty (%d rounds) - holding the sidearm (%d rounds)", bot.name, primary, sidearm))
    end
    local wanted = combat.onSidearm and 1 or 0
    if current == wanted then
        return
    end
    if current == nil then
        combat.primaryCheckTimer = 2.0
    else
        Log.Limited("weapon select", string.format("%s had slot %d in hand - selecting the %s", bot.name, current, wanted == 0 and "primary" or "sidearm"))
    end
    action.selectWeapon = wanted + 1
end

return Weapon
