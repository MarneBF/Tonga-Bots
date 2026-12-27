-- Fires the real gun at a visible enemy: reaction delay, sights, bursts or aimed single shots, the game's reload,
-- sidearm / melee when dry, and holding fire past the effective range. Shots are counted from the game's magazine.
-- A gun is automatic once seen in automatic fire (its data's fire logic can be the alternate mode). Also: the pitch
-- trim, the recoil cut and every round handed to the shot tracer.

local Behavior = require('../Behavior')
local Clock = require('../Clock')
local ShotTracer = require('ShotTracer')
local Log = require('../Log')
local Stats = require('../Stats')
local Aiming = require('Aiming')
local Perception = require('Perception')
local Weapon = require('Weapon')
local Melee = require('Melee')
local BadGoals = require('../Movement/BadGoals')

local Firing = {}

local function isFirestormMode()
    local mode = tostring(Game:GetGameMode())
    return mode == "DakarSquad0" or mode == "DakarDuo0" or mode == "DakarSolo0"
end

local REPORT_SHOTS = 300 -- a "real bullets" hit-rate line every this many shots (cumulative)
local SEMI_PAUSE_MIN = 0.12 -- s minimum re-aim pause between semi / bolt shots
local SEMI_PAUSE_SPAN = 0.18 -- s random spread added to semi / bolt re-aim pause

-- Rounds that just left the bot's gun crack past / into its target: suppression on a bot target.
local function nearMiss(target, shots, getBot)
    local victim = getBot and getBot(target.player)
    if victim and victim.combat then
        victim.combat.suppression = math.min(1, victim.combat.suppression + 0.06 * shots)
    end
end

-- Out of rounds: switch to a gun that has some (primary first, else sidearm), then wait 1.5 s for the switch to land
-- (right after the press the game still reports the old gun).
local function switchOutOfAmmo(bot, combat, action, soldier, live)
    local primary, sidearm = Weapon.SlotRounds(soldier, 0), Weapon.SlotRounds(soldier, 1)
    local wantSidearm = primary <= 0 and sidearm > 0
    combat.weaponSwitchTimer = 1.5
    if wantSidearm ~= combat.onSidearm or live.slot ~= (wantSidearm and 1 or 0) then
        combat.onSidearm = wantSidearm
        action.selectWeapon = wantSidearm and 2 or 1
        Stats.Add("outOfAmmo")
        Log.Limited("out of ammo", string.format("%s out of ammo - switching to the %s (primary %d, sidearm %d rounds)", bot.name,
            wantSidearm and "sidearm" or "primary", primary, sidearm))
    end
end

-- Pitch trim: the gun sits a little above the commanded aim (not recoil). From each burst's first round, learn 30% of
-- the gun's pitch error (under 0.1 rad), capped at +-40 mrad; only past TRIM_RANGE, where sights are up. Aiming adds it.
local TRIM_RANGE = Aiming.ADS_RANGE
local TRIM_CAP = 0.04
local function learnTrim(bot, combat, gun, distance)
    local aimPoint = combat.aimPoint
    if not aimPoint then
        return
    end
    local m, f = gun.muzzle, gun.forward
    local mh = math.max(math.sqrt((aimPoint.x - m.x) ^ 2 + (aimPoint.z - m.z) ^ 2), 1e-3)
    local gh = math.max(math.sqrt(f.x * f.x + f.z * f.z), 1e-3)
    local firstError = math.atan2(aimPoint.y - m.y, mh) + combat.aimErrorPitch - math.atan2(f.y, gh)
    if math.abs(firstError) >= 0.1 then
        Stats.Add("pitchTrimSkips")
        return
    end
    combat.pitchTrim = math.clamp((combat.pitchTrim or 0) + firstError * 0.3, -TRIM_CAP, TRIM_CAP)
    Stats.Add("pitchTrimLearns")
    Stats.Add("gunPitchErrorMrad", firstError * 1000)
    if math.abs(combat.pitchTrim) >= TRIM_CAP - 1e-4 then
        Stats.Add("pitchTrimAtCap")
    end
    Log.Limited("pitch trim", string.format("%s at %.0f m: gun %.1f mrad %s the aim on the first round - trim now %.1f mrad", bot.name,
        distance, math.abs(firstError) * 1000, firstError < 0 and "above" or "below", combat.pitchTrim * 1000))
end

-- Rounds left the gun this tick: burst bookkeeping, a new aim error, near misses and the counters.
local function noteShots(bot, combat, action, live, info, target, distance, shots, gun, getBot)
    local automatic = combat.gunAutomatic
    combat.burstShotsLeft -= shots
    combat.burstShotIndex += shots
    if combat.burstShotsLeft <= 0 then
        action.fire = false
        -- Pause between bursts, longer at range so recoil settles; a semi / bolt shooter re-aims a little.
        -- Scaled a little by the bot's temperament (Combat: pace 0.88-1.15).
        combat.burstPause = (automatic and 0.25 + math.random() * 0.25 + distance * 0.008
            or SEMI_PAUSE_MIN + math.random() * SEMI_PAUSE_SPAN) * (combat.pace or 1.0)
    end
    -- (The aim error in effect for these rounds is the one drawn after the last shot - traced before the new draw.)
    ShotTracer.Record(bot, target, distance, shots, combat.burstShotIndex == shots, gun, combat.bulletSpeed,
        combat.bulletGravity, math.sqrt(combat.aimErrorYaw ^ 2 + combat.aimErrorPitch ^ 2) * distance, combat.movedLastTick)
    local addedError = Aiming.DrawShotError(combat, automatic, distance, Behavior.For(bot.player.teamId))
    nearMiss(target, shots, getBot)

    local before = Stats.Get("shots")
    Stats.Add("shots", shots)
    Stats.Add("shots" .. Perception.RangeBucket(distance), shots)
    Stats.Add("shots_team" .. tostring(bot.player.teamId), shots)
    if combat.onSidearm then
        Stats.Add("sidearmShots", shots)
    end
    if math.floor(before / REPORT_SHOTS) ~= math.floor((before + shots) / REPORT_SHOTS) then
        local total, hits = before + shots, Stats.Get("hits")
        Log.Info(string.format("real bullets - %d hit(s) accepted by the server in %d on-target shots (%.1f%%)", hits, total, 100 * hits / total))
    end
    Log.Limited("fired", string.format("%s fired %d round(s) at %.1f m (%s, %d + %d left, added aim error %.2f m)", bot.name, shots,
        distance, automatic and "automatic" or info and info.bolt and "bolt action" or "single shots", live.loaded, live.spare,
        addedError * distance))
end

-- Fires at target for this tick. aim: Aiming.Aim's result; live / info: Weapon.Live / Weapon.Info of the gun in hand.
-- getBot: player -> Bot (near misses on bot targets).
function Firing.Update(bot, combat, action, soldier, target, aim, live, info, deltaTime, getBot)
    local profile = Behavior.For(bot.player.teamId)
    local distance = aim.distance
    local onTarget = Aiming.OnTarget(bot, aim)

    -- A newly seen enemy: react first (0.25-0.6 s, longer far away), then the aim settles over time.
    if combat.engagedId ~= target.id then
        combat.engagedId = target.id
        -- Cover preference combines the user's slider with the selected combat temperament.
        local temperamentCover = combat.temperament == "suppressor" and 1.25 or combat.temperament == "rusher" and 0.75 or 1.0
        local baseCover = combat.temperament == "suppressor" and 0.75 or combat.temperament == "rusher" and 0.45 or 0.6
        local coverChance = math.clamp(baseCover + 0.38 * profile.cover * temperamentCover, 0, 0.99)
        combat.engageCover = not bot.cover.active and distance > 20 and distance < 70 and math.random() < coverChance
        -- Faster up close: 0.20-0.35 s within 8 m, blending into the far timing by 24 m (automatics kill in
        -- 0.25-0.55 s up close).
        local u = math.random()
        local near = math.clamp((distance - 8) / 16, 0, 1)
        combat.reactionTimer = ((0.20 + u * 0.15) * (1 - near) + (0.25 + u * 0.35 + distance * 0.004) * near) *
            (combat.pace or 1.0) * profile.reactionScale
        combat.settleTime = 0
        combat.burstShotsLeft = 0
        combat.burstShotIndex = 0
        combat.burstPause = 0
        combat.targetSpeed = 0
        combat.targetVelX, combat.targetVelZ = 0, 0
        combat.lastTargetPos = target.position
        local liveSlot = live ~= nil and live.slot or nil
        local engageAutomatic = (liveSlot == combat.gunSlot and combat.gunAutomatic)
            or (live ~= nil and live.state == Weapon.STATE_AUTOMATIC_FIRE)
        Aiming.DrawShotError(combat, engageAutomatic, distance, profile)
        combat.aimErrorYaw = combat.aimErrorTargetYaw
        combat.aimErrorPitch = combat.aimErrorTargetPitch
        Stats.Add("targetsAcquired")
        Log.Limited("engage", string.format("%s engaging %s at %.1f m (reaction %.2f s, %s)", bot.name, tostring(target.player.name),
            distance, combat.reactionTimer, combat.onSidearm and "sidearm" or "primary"))
    end
    -- The target's smoothed ground velocity (for lead), skipping a respawn / teleport jump.
    if deltaTime > 1e-4 then
        local last, now = combat.lastTargetPos, target.position
        local moved = math.sqrt((now.x - last.x) ^ 2 + (now.z - last.z) ^ 2)
        local smoothing = math.min(1, deltaTime * 4)
        combat.targetSpeed += (moved / deltaTime - combat.targetSpeed) * smoothing
        if moved < 20 * deltaTime + 0.5 then
            combat.targetVelX += ((now.x - last.x) / deltaTime - combat.targetVelX) * smoothing
            combat.targetVelZ += ((now.z - last.z) / deltaTime - combat.targetVelZ) * smoothing
        end
    end
    combat.lastTargetPos = target.position
    local prevReaction = combat.reactionTimer
    combat.reactionTimer -= deltaTime
    if combat.reactionTimer <= 0 and onTarget then
        local postReaction = prevReaction > 0 and math.max(0, -combat.reactionTimer) or deltaTime
        combat.settleTime += postReaction
    else
        combat.settleTime = 0
    end

    local wasZoomed = combat.zoomActive == true
    local reloading = live ~= nil and live.reloading
    local needReload = live ~= nil and live.loaded <= 0 and live.spare > 0
    -- Sights up past point-blank range (hip fire spreads wide), not while reloading, empty with spare, or reacting.
    if distance > Aiming.ADS_RANGE and not reloading and not needReload and combat.reactionTimer <= 0 then
        action.zoom = true
    end
    -- Raising the sights takes a moment: count only time elapsed after zoom was already output on the prior tick.
    combat.zoomHeld = (action.zoom and wasZoomed) and (combat.zoomHeld + deltaTime) or 0
    combat.zoomActive = action.zoom == true
    local sightsReady = not action.zoom or combat.zoomHeld >= 0.25 * profile.reactionScale

    -- Once per life, on the first on-target tick: the primary's muzzle speed, gravity and falloff end, used all life
    -- for lead, hold-over and effective range (sidearm in hand or not).
    if onTarget and not combat.statsRead then
        combat.statsRead = true
        -- (The first slot whose shot is a bullet: the primary, or the sidearm for a kit without one.)
        local weapons = soldier.weaponsComponent
        local list = weapons and weapons.weapons or {}
        local stats = nil
        for index, weapon in ipairs(list) do
            stats = weapon and Weapon.Info(bot, combat, { slot = index - 1, weapon = weapon }) or nil
            if stats then
                break
            end
        end
        combat.bulletSpeed = stats and stats.speed > 0 and stats.speed or 600
        combat.bulletGravity = stats and stats.gravity > 0 and stats.gravity or 9.81
        combat.falloffEnd = stats and stats.falloffEnd or 0
        combat.loggedOutOfRange = false
        local currentSlot = weapons and weapons.currentWeaponSlot
        if currentSlot == 0 then
            combat.onSidearm = false
        elseif currentSlot == 1 and Weapon.SlotRounds(soldier, 0) <= 0 then
            combat.onSidearm = true
        end
    end

    -- The gun's own aim (shoot space), every tick. Last tick's reading is the gun before this tick's round kicked it.
    -- Used by the shot tracer, the pitch trim and the recoil cut.
    local prevGun = combat.gunReading
    combat.gunReading = nil
    do
        local weapons = soldier.weaponsComponent
        local weapon = weapons and weapons.currentWeapon
        local muzzle, forward = nil, nil
        if weapon then
            muzzle, forward = weapon:GetShootSpace()
        end
        if muzzle then
            combat.gunReading = { muzzle = muzzle, forward = forward }
        end
    end

    if isFirestormMode() then
        action.fire = false
        action.zoom = false
        action.reload = false
        action.throwGrenade = false
        action.gadget1 = false
        action.gadget2 = false
        action.medPouch = false
        action.selectWeapon = 0
        if onTarget then
            Melee.TryFirestormAttack(bot, combat, action, soldier, target, aim, live)
        end
        return
    end
    if not onTarget then
        -- Off target: no burst, but closingIn stays (clearing it here made bots stop and start while walking in).
        combat.burstShotsLeft = 0
        return
    end

    -- live nil: the ammo read failed this tick - no shot count, no reload / bolt / deploy hold; the trigger still goes down.
    local known = live ~= nil
    -- Another gun in hand: learn it afresh (automatic again only once seen in automatic fire).
    local slot = known and live.slot or nil
    if slot ~= combat.gunSlot then
        combat.gunSlot = slot
        combat.prevLoaded = -1
        combat.burstShotsLeft = 0
        combat.gunAutomatic = false
    end
    if known and live.state == Weapon.STATE_AUTOMATIC_FIRE and not combat.gunAutomatic then
        combat.gunAutomatic = true
        Stats.Add("gunsSeenAutomatic")
    end
    local automatic = combat.gunAutomatic
    -- Effective range (Weapon.HoldFireRange); once holding, fire resumes only inside 90% of it (no flicker at the line).
    local effectiveRange = Weapon.HoldFireRange(combat, profile)
    local holdLine = combat.closingIn and effectiveRange * 0.9 or effectiveRange
    -- Ammo saving: an automatic low on ammo closes in rather than trade shots past 40 m (mostly misses), unless that enemy
    -- is shooting it.
    local beingShotByIt = combat.attackerTimer > 0 and combat.attackerId == target.id
    local savingAmmo = automatic and combat.lowAmmo and distance > (combat.closingIn and 36 or 40) * profile.rangeScale and not beingShotByIt
    -- (An unreachable target is never "out of range": closing in can't get there.)
    local outOfRange = ((effectiveRange > 0 and distance > holdLine) or savingAmmo) and not BadGoals.TargetUnreachable(bot, target.position)
    if outOfRange and not combat.closingIn and Clock.now - combat.closingInEndedAt < 3 then
        Stats.Add("closingInFlips") -- back to closing in within 3 s of stopping: flicker at the line
    end
    combat.closingIn = outOfRange
    local shots = (known and combat.prevLoaded >= 0 and live.loaded < combat.prevLoaded) and combat.prevLoaded - live.loaded or 0
    combat.prevLoaded = known and live.loaded or -1

    combat.burstPause -= deltaTime
    combat.weaponSwitchTimer -= deltaTime
    local meleeStarted = false
    if reloading or (known and (live.bolt or live.state <= Weapon.STATE_ALT_DEPLOY)) then -- (state -1, unknown, holds too)
        -- Caught reloading or cycling a bolt at arm's length: strike with melee instead of standing helpless.
        if (reloading or (known and live.bolt)) and Melee.TryAttack(bot, combat, action, soldier, target, aim, live) then
            meleeStarted = true
        elseif live.bolt then
            -- The game is reloading, cycling the bolt or bringing the gun up: hold fire.
            Stats.Add("boltHoldTicks")
        elseif not reloading then
            Stats.Add("deployHoldTicks")
        end
    elseif known and live.loaded <= 0 then
        combat.burstShotsLeft = 0
        if Melee.TryAttack(bot, combat, action, soldier, target, aim, live) then
            meleeStarted = true
        elseif live.spare > 0 then
            action.zoom = false
            combat.zoomActive = false
            combat.zoomHeld = 0
            if not (info and info.reloadNeedsZoomRelease and wasZoomed) then
                action.reload = true -- the game's own reload
            end
            if not combat.loggedReload then
                Stats.Add("reloads")
                Log.Limited("reload", string.format("%s magazine empty (%d spare) - reloading", bot.name, live.spare))
            end
            combat.loggedReload = true
        elseif combat.weaponSwitchTimer <= 0 then
            switchOutOfAmmo(bot, combat, action, soldier, live)
        end
    elseif outOfRange then
        combat.burstShotsLeft = 0
        if not combat.loggedOutOfRange then
            Stats.Add(savingAmmo and "ammoSavingHolds" or "closingIn")
            if savingAmmo then
                Log.Limited("out of range", string.format("%s low on ammo (%d rounds) - not trading shots at %.1f m with an automatic, closing in",
                    bot.name, combat.primaryRounds, distance))
            else
                Log.Limited("out of range", string.format("%s target at %.1f m is beyond the gun's effective range (%.1f m, falloff end %.1f m) - holding fire, closing in",
                    bot.name, distance, effectiveRange, info and info.falloffEnd or 0))
            end
        end
        combat.loggedOutOfRange = true
    elseif combat.reactionTimer <= 0 and Melee.TryAttack(bot, combat, action, soldier, target, aim, live) then
        meleeStarted = true
    -- The first burst waits for the aim to hold 0.2 s (0.1 s within 8 m); past 15 m each new burst waits 0.1 s.
    -- A running burst isn't interrupted.
    elseif combat.reactionTimer <= 0 and combat.burstPause <= 0 and sightsReady
        and (combat.burstShotIndex > 0 or combat.settleTime >= (distance < 8 and 0.1 or 0.2) * profile.reactionScale)
        and (combat.burstShotsLeft > 0 or distance < 15 or combat.settleTime >= 0.1) then
        combat.loggedReload = false
        combat.loggedOutOfRange = false
        if combat.burstShotsLeft <= 0 then
            -- The first rounds of a burst are the accurate ones: 4-8 up close, 2-4 mid range, 1-2 taps beyond 40 m;
            -- a semi / bolt gun fires single aimed shots.
            if automatic then
                local u = math.random()
                combat.burstShotsLeft = distance < 15 and 4 + math.floor(u * 5) or distance < 40 and 2 + math.floor(u * 3) or 1 + math.floor(u * 2)
                -- A suppressor holds the trigger one round longer past 15 m.
                if combat.temperament == "suppressor" and distance >= 15 then
                    combat.burstShotsLeft += 1
                end
            else
                combat.burstShotsLeft = 1
            end
            combat.burstShotIndex = 0
        end
        -- A semi-auto waits for the trigger to be let go between shots (its own state says so).
        action.fire = not (known and live.state == Weapon.STATE_TRIGGER_RELEASE_WAIT)
        if not action.fire then
            Stats.Add("triggerReleaseTicks")
        end
    end

    if shots > 0 then
        if combat.burstShotIndex == 0 and prevGun and distance > TRIM_RANGE then
            learnTrim(bot, combat, prevGun, distance)
        end
        noteShots(bot, combat, action, live, info, target, distance, shots, prevGun or combat.gunReading, getBot)
        if meleeStarted then
            combat.burstShotsLeft = 0
            action.fire = false
            return
        end
        -- Recoil cut: the gun has climbed 30 mrad+ above the aim - end the burst and let it settle, as a player does.
        local gun, aimPoint = combat.gunReading, combat.aimPoint
        if automatic and combat.burstShotsLeft > 0 and gun and aimPoint then
            local m, f = gun.muzzle, gun.forward
            local mh = math.max(math.sqrt((aimPoint.x - m.x) ^ 2 + (aimPoint.z - m.z) ^ 2), 1e-3)
            local gh = math.max(math.sqrt(f.x * f.x + f.z * f.z), 1e-3)
            local gunPitchError = math.atan2(aimPoint.y - m.y, mh) + combat.aimErrorPitch - math.atan2(f.y, gh)
            if gunPitchError < -0.03 then
                combat.burstShotsLeft = 0
                action.fire = false
                combat.burstPause = 0.25 + math.random() * 0.25 + distance * 0.008
                Aiming.DrawShotError(combat, automatic, distance, profile)
                Stats.Add("recoilBurstCuts")
            end
        end
    end
end

return Firing
