-- On-foot combat, each tick before movement: hits taken, target choice, then the fight (aim, fire, stance, cover) or,
-- with no enemy in sight, watching where one was last seen or heard. Also the Soldier:Damage hook (hit counting).
-- Combat.Update returns "order" (the order moves the bot), "hold" (combat turned the view and wrote bot.move on the
-- soldier's axes) or "navigate", goal, sprint (the Navigator steers along a path, no aiming).

local Clock = require('../Clock')
local Log = require('../Log')
local Stats = require('../Stats')
local Steering = require('../Movement/Steering')
local LocalNav = require('../Movement/LocalNav')
local Water = require('../Movement/Water')
local BadGoals = require('../Movement/BadGoals')
local Perception = require('Perception')
local Targeting = require('Targeting')
local Aiming = require('Aiming')
local Weapon = require('Weapon')
local Firing = require('Firing')
local Grenades = require('Grenades')
local AntiTank = require('AntiTank')
local Melee = require('Melee')
local TankGun = require('TankGun')
local Cover = require('Cover')
local ShotTracer = require('ShotTracer')
local GameMode = require('../Objectives/GameMode')
local Points = require('../Objectives/Points')
local Rush = require('../Objectives/Rush')
local Airborne = require('../Objectives/Airborne')
local Build = require('../Objectives/Build')
local Mcoms = require('../Objectives/Mcoms')
local Supplies = require('../Supplies')

local function isHoldingInteract(bot)
    local rush = bot.objective and bot.objective.rush
    return rush ~= nil and (rush.hold or 0) > 0 and Clock.now - (rush.holdAt or -1e9) <= 0.5
end

-- Smoke cover inside the gear step, after the own pouch.
Supplies.Smoke = function(bot, soldier, me, deltaTime)
    if Grenades.TrySmoke(bot, soldier, bot.combat, me) then
        Grenades.Update(bot, soldier, me, deltaTime)
        return true
    end
    return false
end

local Combat = {}

-- Steering's obstacle probe flags: the waist-high cover test before a crouch.
local OBSTACLE_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)
local FLAG_ATTACK_PUSH_MIN_ENEMY = 22.0 -- m minimum enemy range to keep pushing an unsecured flag while fighting
local FLAG_ATTACK_PUSH_STOP_DIST = 12.0 -- m distance from flag goal where combat push stops
local FLAG_PRONE_SUPPRESSION_MIN = 0.60 -- minimum suppression before a flag attacker drops prone
local RUSH_ATTACK_PUSH_HYSTERESIS = 2.0 -- m exit margin below Rush.ATTACKER_PUSH_MIN_RANGE for the same target
-- Objective momentum: an attacker with a flag to take or an MCOM to arm.
--   * Between bursts, at long range, not under fire: a short sprint toward the objective (sights down first, so the
--     next shot settles again as #55 designed). Steering's own turn and stairs limits still decide the sprint itself.
--   * A lost enemy's spot is watched only briefly, and gunfire is only turned to when it's close; then on the move.
local DASH_MIN_RANGE = 45.0       -- m: no dash with the enemy nearer than this
local DASH_STOP_RANGE = 38.0      -- m: a dash ends once the enemy is this near
local DASH_MAX_SUPPRESSION = 0.25 -- no dash while being shot at this much
local OBJECTIVE_WATCH_MIN = 1.0   -- s an objective attacker watches where it lost an enemy (also covers the 1.2 s burst)
local OBJECTIVE_WATCH_SPAN = 0.5
local OBJECTIVE_HEARD_MAX = 40.0  -- m: gunfire further than this doesn't stop an objective attacker
local WATCH_STALL_ABORT = 0.75 -- s of blocked forward edging in watchLastSeen before yielding back to Navigator
local WATCH_STALL_MIN_MOVE = 0.25 -- m horizontal displacement needed during watchLastSeen edging
local WATCH_WALL_PROBE = 1.6 -- m chest-height wall probe when edging toward an out-of-sight heard shot
local WATCH_WALL_PROBE_HEIGHT = 1.2 -- m height above feet for the watchLastSeen wall probe
local WATCH_WALL_PROBE_REACH = 0.98 -- fraction of probe distance treated as a blocking hit
local WATCH_WALL_GLANCE = 0.45 -- s max glance time when a wall directly blocks a heard-gunfire watch
local WATCH_WALL_MAX_NORMAL_Y = 0.65 -- max hit normal.y treated as a vertical wall (ignores walkable slopes)
local WATCH_EDGE_MIN_DIST = 6.0 -- m minimum horizontal distance before edging toward lastSeen
local WATCH_GAP_RESET = 0.5 -- s gap between watchLastSeen ticks that clears stale watch progress
local SWIM_TURN_RATE = 4.0 -- rad/s turn rate toward a swim exit (matches Steering)
local SWIM_SPRINT_FACING = 0.7 -- min cos(angle) toward a swim exit to sprint-swim
local SWIM_EXIT_VAULT_DIST = 2.0 -- m horizontal distance from a swim exit to vault onto the ledge
local SWIM_CLOSE_IN_DEEP = 1.4 -- m water depth matching Water.IsDeep (EnterSwimStateDepth)
local SWIM_CLOSE_IN_SUBMERGED = 0.8 -- m below water surface before running Water.InWater depth check
local SWIM_CLOSE_IN_MAX_DEPTH = 8.0 -- m vertical cap matching Water.IsDeep
local SWIM_CLOSE_IN_MAX_FEET = 6.0 -- m vertical cap matching Water.InWater
local TWO_PI = 2 * math.pi

local getBot = nil -- player -> Bot, set by Combat.InstallHooks

local function wrapYaw(angle)
    if Aiming.Wrap then
        return Aiming.Wrap(angle)
    end
    return angle % TWO_PI
end

local function canCloseInTo(bot, team, targetPos)
    if BadGoals.TargetUnreachable and BadGoals.TargetUnreachable(bot, targetPos) then
        return false
    end
    if Game and Game.IsOutsideCombatArea and team ~= nil and Game:IsOutsideCombatArea(targetPos, team) then
        return false
    end
    if NavMesh and NavMesh.GetWaterSurface then
        local surface = NavMesh:GetWaterSurface(targetPos)
        if surface ~= nil then
            local under = surface - targetPos.y
            if under >= SWIM_CLOSE_IN_DEEP and under < SWIM_CLOSE_IN_MAX_DEPTH then
                return false
            end
            if under > SWIM_CLOSE_IN_SUBMERGED and under < SWIM_CLOSE_IN_MAX_FEET
                and RaycastManager and RaycastManager.Raycast and Water.InWater
                and Water.InWater(targetPos.x, targetPos.y, targetPos.z) then
                return false
            end
        end
    end
    return true
end

local function cancelAntiTankForCrossing(bot, soldier)
    if AntiTank.Cancel then
        AntiTank.Cancel(bot, soldier)
        return
    end
    local at = bot.antiTank
    if not at then
        return
    end
    at.rocket = nil
    at.lunge = nil
    at.mine = nil
    at.mineGoal = nil
    at.mineWalk = 0.0
    at.hunt = nil
    at.huntVehId = nil
    at.huntIsBackoff = false
    at.hunting = false
end

-- Moves toward point on the body's own rows (forward / strafe), so the view - the aim - stays where it is. False once
-- within 0.35 m (as Cover's stepToward).
local function moveOnRows(bot, transform, point)
    local feet = transform.trans
    local dx, dz = point.x - feet.x, point.z - feet.z
    local d = math.sqrt(dx * dx + dz * dz)
    local f, r = transform.forward, transform.right
    local rowF, rowR = math.sqrt(f.x * f.x + f.z * f.z), math.sqrt(r.x * r.x + r.z * r.z)
    if d < 0.35 or rowF < 1e-3 or rowR < 1e-3 then
        return false
    end
    bot.move.forward = (dx * f.x + dz * f.z) / (d * rowF)
    bot.move.strafe = -(dx * r.x + dz * r.z) / (d * rowR)
    bot.move.sprint = false
    return true
end

-- Per-life temperament, so a squad doesn't react, pause and shoot in lockstep. Each scales #55's timing by a small
-- pace factor (reaction and burst pauses, see Firing) and shapes stance and footwork:
--   "rusher" (~38%): a little quicker, crouches least, strafes most
--   "skirmisher" (~37%): the middle
--   "suppressor" (~25%): a little slower, takes cover and crouches most, holds still more, one round longer bursts
local function rollTemperament()
    local r = math.random()
    if r < 0.38 then
        return "rusher", 0.88 + math.random() * 0.12
    elseif r < 0.75 then
        return "skirmisher", 0.95 + math.random() * 0.13
    end
    return "suppressor", 1.02 + math.random() * 0.13
end

local CROUCH_CHANCE_SCALE = { rusher = 0.5, skirmisher = 1.0, suppressor = 1.6 }
local STRAFE_RATE = { rusher = 0.75, skirmisher = 0.6, suppressor = 0.35 } -- strafe taps per second between bursts
local STRAFE_SIDE_KEEP = 0.7 -- share of strafe taps toward the bot's current side (the rest counter-strafe)
local STRAFE_CLEARANCE = 2.4 -- m free to that side, else the other side

-- Per-life combat state (bot.combat).
local function newState()
    local temperament, pace = rollTemperament()
    return {
        -- Perception / target choice (Targeting).
        targetId = nil,           -- player id of the target (visible or the nearest enemy)
        targetVisible = false,
        aimHead = false,          -- the target shows only its head over cover: aim there (Targeting / Aiming)
        scanStaggered = false,
        rescanTimer = 0.0,
        noticeId = nil,           -- enemy being noticed (not yet engaged)
        noticeProgress = 0.0,
        lostTargetId = nil,       -- the engaged enemy it last lost sight of, and when (Clock.now)
        lostTargetAt = -1e9,
        lastSeen = nil,           -- where the engaged (or heard) enemy was last seen
        lastSeenTimer = 0.0,      -- > 0: watch / edge toward lastSeen
        lastSeenHeard = false,    -- true when lastSeen came from out-of-sight gunfire rather than a lost target or hit
        heardWatchCooldownAt = 0.0, -- Clock.now before another heard-gunfire watch can pause navigation
        watchLastPos = nil,       -- progress anchor while watchLastSeen edges forward
        watchStallTimer = 0.0,    -- s spent edging forward in watchLastSeen without moving WATCH_STALL_MIN_MOVE
        watchWallBlocked = false, -- true when the initial heard-shot wall probe hit a solid obstacle ahead
        watchWallProbed = false,  -- true once the single heard-shot wall probe has run for the current watch
        watchLastTick = nil,      -- Clock.now of the previous watchLastSeen tick (resets stale state across gaps)
        attackerId = nil,         -- who hit this bot most recently
        attackerTimer = 0.0,
        suppression = 0.0,        -- 0..1, from hits and near misses; decays 0.35 / s
        pendingHits = {},         -- { attackerId, damage } queued by the Soldier:Damage hook
        -- Aim (Aiming).
        aimErrorYaw = 0.0,        -- the added aim error in effect, easing toward the target draw
        aimErrorPitch = 0.0,
        pitchTrim = 0.0,          -- radians added past Aiming.ADS_RANGE so the gun itself sits on the aim (Firing's learnTrim)
        aimPoint = nil,           -- this tick's aim point in the world (Aiming), what the trim is learned against
        gunReading = nil,         -- the gun's shoot space last aiming tick: { muzzle, forward }
        aimErrorTargetYaw = 0.0,  -- drawn per scan and per shot
        aimErrorTargetPitch = 0.0,
        bulletSpeed = 600.0,      -- the gun in hand's muzzle speed and gravity (Weapon.Info; these defaults otherwise)
        bulletGravity = 9.81,
        falloffEnd = 0,
        -- Engagement (Firing).
        engagedId = nil,          -- the target the reaction / settle timers belong to
        reactionTimer = 0.0,      -- > 0: still reacting to a newly seen enemy (no fire)
        settleTime = 0.0,         -- seconds continuously on target
        lastTargetPos = nil,
        targetSpeed = 0.0,
        targetVelX = 0.0,         -- the engaged target's smoothed ground velocity (lead)
        targetVelZ = 0.0,
        burstShotsLeft = 0,
        burstShotIndex = 0,
        burstPause = 0.0,
        gunAutomatic = false,     -- the gun in hand was seen in automatic fire (weaponState 10)
        zoomActive = false,       -- zoom was output on the previous fighting tick
        zoomHeld = 0.0,           -- how long the sights have been up
        gunSlot = -1,             -- the slot the shot count belongs to
        prevLoaded = -1,          -- rounds loaded last on-target tick (a drop = shots fired)
        loggedReload = false,
        loggedOutOfRange = false,
        closingIn = false,        -- the target is beyond the gun's effective range: path toward it
        closingInEndedAt = -1e9,
        dashTimer = 0.0,          -- s left of a sprint toward the objective between bursts (Objective momentum)
        dashCooldown = 0.0,       -- s until the next dash may start
        watchCap = 0.0,           -- s this watch may last for an objective attacker (0: not capped)
        watchStartedAt = -1e9,
        prevLastSeenTimer = 0.0,
        weaponInfo = {},          -- slot -> Weapon.Info (false: unreadable)
        -- Ammo and weapons (Weapon).
        onSidearm = false,        -- the primary ran dry: fighting with the sidearm
        weaponSwitchTimer = 0.0,
        primaryCheckTimer = 0.0,
        ammoCheckTimer = 1.0,
        primaryRounds = -1,
        primaryRoundsMax = 0,
        lowAmmo = false,
        -- Stance and movement while engaged.
        proneHold = 0.0,          -- > 0: stay prone while fighting
        crouchHold = 0.0,         -- > 0: stay crouched while fighting
        crouchRest = 0.0,         -- > 0: stay standing (a crouch just ended) - no stance bobbing
        movedLastTick = false,    -- walked / strafed last tick (aim error)
        suppressFireTime = 0.0,   -- seconds of suppressive fire at a just-lost target's spot
        temperament = temperament, -- per life (rollTemperament)
        pace = pace,              -- reaction / burst-pause scale of the temperament (0.88-1.15)
        strafeSide = 1,           -- the side strafe taps favour (-1 left, 1 right)
        strafeSideTimer = 0.0,    -- s until the favoured side is rolled again
        flagPush = false,
        rushPush = false,
        rushPushTarget = nil,
        rushPushObjective = nil,
    }
end

-- Clears edging progress on short interrupts (gear, revive, cover, grenades) without re-arming the wall probe.
local function clearWatchState(combat)
    combat.watchLastPos = nil
    combat.watchStallTimer = 0.0
end

-- Fully clears watch tracking on life reset, visible engagement, watch expiry, or stall abort.
local function resetWatchState(combat)
    combat.watchLastPos = nil
    combat.watchStallTimer = 0.0
    combat.watchWallBlocked = false
    combat.watchWallProbed = false
    combat.watchLastTick = nil
end

-- A new soldier: reset all per-life combat state, timers and targets; only cross-life cooldowns (grenade / rocket /
-- lunge) carry over.
function Combat.Reset(bot)
    local combat = bot.combat
    if not combat then
        bot.combat = newState()
        bot.cover = Cover.NewState()
        bot.grenades = Grenades.NewState()
        bot.antiTank = AntiTank.NewState()
        bot.melee = Melee.NewState()
        return
    end
    -- The gun is read again at the new life's first on-target tick (Firing: statsRead); a fresh life's ammo.
    combat.weaponInfo, combat.gunAutomatic, combat.prevLoaded, combat.gunSlot = {}, false, -1, -1
    combat.primaryRounds, combat.primaryRoundsMax, combat.lowAmmo, combat.ammoCheckTimer = -1, 0, false, 1.0
    combat.statsRead = false
    combat.loggedReload, combat.loggedOutOfRange = false, false
    -- A new life has no target, no old suppression / attacker / last-seen state, and starts on the primary.
    combat.targetId, combat.targetVisible, combat.engagedId, combat.noticeId = nil, false, nil, nil
    combat.noticeProgress, combat.aimHead, combat.engageCover = 0.0, false, false
    combat.suppression = 0.0
    combat.attackerId, combat.attackerTimer = nil, 0.0
    combat.lastSeen, combat.lastSeenTimer = nil, 0.0
    combat.lastSeenHeard, combat.heardWatchCooldownAt = false, 0.0
    resetWatchState(combat)
    combat.lostTargetId, combat.lostTargetAt = nil, -1e9
    combat.onSidearm = false
    combat.weaponSwitchTimer = 0.0
    combat.pitchTrim, combat.gunReading, combat.aimPoint = 0.0, nil, nil
    combat.bulletSpeed, combat.bulletGravity, combat.falloffEnd = 600.0, 9.81, 0
    combat.burstShotsLeft, combat.burstShotIndex, combat.burstPause = 0, 0, 0.0
    combat.reactionTimer, combat.settleTime = 0.0, 0.0
    combat.zoomActive, combat.zoomHeld, combat.suppressFireTime = false, 0.0, 0.0
    combat.proneHold, combat.crouchHold, combat.crouchRest = 0.0, 0.0, 0.0
    combat.movedLastTick = false
    combat.temperament, combat.pace = rollTemperament()
    combat.strafeSide, combat.strafeSideTimer = (math.random() < 0.5) and -1 or 1, 0.0
    combat.closingIn, combat.flagPush = false, false
    combat.dashTimer, combat.dashCooldown = 0.0, 0.0
    combat.watchCap, combat.watchStartedAt, combat.prevLastSeenTimer = 0.0, -1e9, 0.0
    combat.rushPush, combat.rushPushTarget, combat.rushPushObjective = false, nil, nil
    combat.pendingHits = {} -- (the old soldier's)
    combat.humanHit = nil
    -- A new life isn't behind the old one's cover.
    bot.cover.active, bot.cover.cooldown = false, 0.0
    bot.cover.failedSpot, bot.cover.failedUntil = nil, 0.0
    bot.wireBackoff = nil
    Melee.Reset(bot)
    -- The grenade and launcher are the new loadout's; the shared 15-25 s throw cooldown is kept.
    local grenades, fresh = bot.grenades, Grenades.NewState()
    fresh.cooldown = grenades.cooldown
    bot.grenades = fresh
    -- Rockets, mines and lunge mines are the new loadout's; release any live shared claims and keep cooldowns.
    local antiTank = bot.antiTank
    if AntiTank.Cancel then
        AntiTank.Cancel(bot, false)
    end
    local freshAntiTank = AntiTank.NewState()
    freshAntiTank.cooldown, freshAntiTank.lungeCooldown = antiTank.cooldown, antiTank.lungeCooldown
    bot.antiTank = freshAntiTank
end

local function flagAttackGoal(bot, team, feet)
    if GameMode.IsRushLike() then
        return nil
    end
    local o = bot.objective
    local flag = o and o.flag
    if not flag or not flag.key or not o.rush then
        return nil
    end
    -- Yield to combined-arms blast retreat / V-1 staging so combat flagPush and #70 objectiveDash
    -- never march artillery/V-1 callers or staging teammates back into their own blast radius.
    if flag.reinfRetreating or (flag.reinfStaging ~= nil and flag.reinfStaging == flag.key) then
        return nil
    end
    local p = Points.Get(flag.key)
    if not p or not Points.IsCapturable(p) or Points.IsBase(p) or Points.Secured(p, team) then
        return nil
    end
    -- (flag.goal is only this flag's while goalFor says so: after a flag switch it still holds the old one.)
    local goal = (flag.goalFor == flag.key and flag.goal) or p.position
    if not goal then
        return nil
    end
    local dx = goal.x - feet.x
    local dz = goal.z - feet.z
    if dx * dx + dz * dz <= FLAG_ATTACK_PUSH_STOP_DIST * FLAG_ATTACK_PUSH_STOP_DIST then
        return nil
    end
    return goal
end

-- Where an attacker with an objective is going: the MCOM to arm (Rush-like modes) or the flag to take, else nil.
local function objectivePushGoal(bot, team, feet)
    if GameMode.IsRushLike() then
        local mcom = Rush.AttackTarget(bot, feet)
        return mcom and mcom.position or nil
    end
    return flagAttackGoal(bot, team, feet)
end

-- Stop a dash (the fight takes over again from the next tick).
local function endDash(combat)
    if combat.dashTimer > 0 then
        combat.dashTimer = 0.0
        combat.dashCooldown = 3.0 + math.random() * 2.0
    end
end

-- Stance while fighting: prone past 45 m (unless pushing an unsecured flag) or under heavy suppression (3-6 s);
-- crouch at 15-45 m only behind waist-high cover (4-8 s, then 6-10 s standing), via the pose setter, never the button.
-- Hold position; strafe taps only between bursts (moving widens the gun's spread). The temperament sets how often a
-- bot crouches and strafes, and strafe taps keep to one side for a few seconds (cutting an angle) unless a wall is there.
local function updateStance(bot, combat, me, aim, deltaTime, attackingFlag)
    local move = bot.move
    local range = aim.distance
    local temperament = combat.temperament or "skirmisher"
    if combat.proneHold <= 0 and combat.reactionTimer <= 0 then
        local openProne = not attackingFlag and range > 45 and math.random() < 0.12 * deltaTime
        local suppressedProne = combat.suppression > FLAG_PRONE_SUPPRESSION_MIN and math.random() < 0.6 * deltaTime
        if openProne or suppressedProne then
            combat.proneHold = 3 + math.random() * 3
            Stats.Add("proneHolds")
            Log.Limited("prone", string.format("%s going prone for %.1f s at %.1f m (suppression %.2f)", bot.name, combat.proneHold, range, combat.suppression))
        end
    end
    local wasCrouching = combat.crouchHold > 0
    combat.crouchHold -= deltaTime
    if wasCrouching and combat.crouchHold <= 0 then
        combat.crouchRest = 6 + math.random() * 4
    end
    combat.crouchRest -= deltaTime
    local prone = combat.proneHold > 0
    if not prone and combat.crouchHold <= 0 and combat.crouchRest <= 0 and combat.reactionTimer <= 0 then
        local coverAhead = false
        if range > 15 and range < 45 and math.random() < 0.15 * (CROUCH_CHANCE_SCALE[temperament] or 1.0) * deltaTime then
            local waist = me.feet + vector.create(0, 0.8, 0)
            local out = waist + vector.create(aim.dx / aim.horizontal * 2.5, 0, aim.dz / aim.horizontal * 2.5)
            coverAhead = RaycastManager:Raycast(waist, out, OBSTACLE_FLAGS, 0.98) ~= nil
            if not coverAhead then
                Stats.Add("crouchNoCover")
            end
        end
        if coverAhead then
            combat.crouchHold = 4 + math.random() * 4
            Stats.Add("crouches")
            Log.Limited("crouch", string.format("%s crouching behind cover for %.1f s at %.1f m", bot.name, combat.crouchHold, range))
        end
    end
    -- Out of the gun's effective range: stand up - the next tick paths in.
    if combat.closingIn then
        combat.proneHold = 0
        prone = false
    end
    bot.wantCrouch = not prone and combat.crouchHold > 0
    move.prone = prone
    move.forward = 0
    combat.strafeSideTimer -= deltaTime
    if combat.strafeSideTimer <= 0 then
        combat.strafeSide = (math.random() < 0.5) and -1 or 1
        combat.strafeSideTimer = 2.5 + math.random() * 3.0
    end
    if not prone and not bot.action.fire and combat.burstShotsLeft <= 0
        and math.random() < (STRAFE_RATE[temperament] or 0.6) * deltaTime then
        local side = math.random() < STRAFE_SIDE_KEEP and combat.strafeSide or -combat.strafeSide
        -- A wall or rock that side: the other side. (A positive strafe moves along -right, as moveOnRows.)
        local r = me.transform.right
        local rowR = math.sqrt(r.x * r.x + r.z * r.z)
        local from = me.feet + vector.create(0, 0.9, 0)
        local to = rowR > 1e-3 and from + vector.create(-r.x / rowR * side * STRAFE_CLEARANCE, 0, -r.z / rowR * side * STRAFE_CLEARANCE)
        if to and RaycastManager:Raycast(from, to, OBSTACLE_FLAGS, 0.98) ~= nil then
            side = -side
            combat.strafeSide = side
            Stats.Add("strafeFlips")
        end
        move.strafe = side * 0.8
        Stats.Add("strafes")
    end
end

-- Stat: a bot hit by a human either takes it on ("engaged") or, after HUMAN_HIT_CHECK s, logs why not ("ignored").
local HUMAN_HIT_CHECK = 3.0
local function checkHumanHit(bot, combat, alive, me, target, visible)
    local hit = combat.humanHit
    if not hit then
        return
    end
    local human = Perception.Find(alive, hit.id)
    local distance = human and math.sqrt((human.position.x - me.feet.x) ^ 2 + (human.position.z - me.feet.z) ^ 2) or -1
    if visible and target.id == hit.id then
        combat.humanHit = nil
        Stats.Add("humanAttackerEngaged")
        Log.Limited("human hit engaged", string.format("%s hit by %s (%.0f) took it on after %.1f s at %.0f m", bot.name, tostring(hit.name),
            hit.damage, Clock.now - hit.at, distance))
    elseif Clock.now - hit.at > HUMAN_HIT_CHECK then
        combat.humanHit = nil
        Stats.Add("humanAttackerIgnored")
        local o = bot.objective
        Log.Limited("human hit ignored", string.format("%s hit by %s (%.0f) didn't take it on in %.0f s: human %s at %.0f m, target %s%s, last seen %.1f s, suppression %.2f, order %s / %s",
            bot.name, tostring(hit.name), hit.damage, HUMAN_HIT_CHECK, human and "alive" or "not in the snapshot", distance,
            target and tostring(target.id) or "none", visible and " (visible)" or "", combat.lastSeenTimer, combat.suppression,
            tostring(o and o.why), tostring(o and o.activity)))
    end
end

local function clearZoom(combat)
    combat.zoomActive = false
    combat.zoomHeld = 0.0
end

-- A visible enemy: close in on a path past the gun's effective range, else aim, fire and hold position.
local function fight(bot, combat, soldier, me, target, deltaTime, alive, objective)
    local water = bot.steer and bot.steer.water
    local isSwimming = water ~= nil and (water.swimTime or 0) >= 1.0
    -- Active water crossing toward a static objective: the gun is down in deep water, so yield back to Navigator /
    -- Steering instead of cancelling water.crossing and backpedaling toward the old bank while aiming at a shore enemy.
    if isSwimming and water.crossing and water.crossingGoal ~= nil and objective ~= nil then
        combat.closingIn = false
        endDash(combat)
        combat.burstShotsLeft = 0
        combat.burstShotIndex = 0
        combat.engagedId = nil
        combat.prevLoaded = -1
        combat.gunReading = nil
        combat.settleTime = 0.0
        combat.lastTargetPos = nil
        combat.proneHold = 0.0
        combat.crouchHold = 0.0
        combat.flagPush = false
        combat.rushPush, combat.rushPushTarget, combat.rushPushObjective = false, nil, nil
        bot.cover.active = false
        bot.cover.cooldown = math.max(0.0, (bot.cover.cooldown or 0.0) - deltaTime)
        Rush.StopPushing(bot)
        clearZoom(combat)
        bot.action.fire = false
        bot.action.zoom = false
        bot.move.prone = false
        bot.wantCrouch = false
        combat.movedLastTick = false
        Stats.Add("swimCrossingYields")
        return "order"
    end

    local live = Weapon.Live(soldier)
    local info = live and Weapon.Info(bot, combat, live) or nil

    -- Beyond the gun's effective range: close in on a navmesh path (walking straight at it hits walls). Back inside
    -- 90% of the range: aim and fire again.
    if isSwimming then
        combat.closingIn = false
        endDash(combat)
    elseif combat.closingIn then
        local feet, p = me.feet, target.position
        local range = math.sqrt((p.x - feet.x) ^ 2 + (p.z - feet.z) ^ 2
            + ((p.y + Perception.ChestHeight(target.pose)) - (feet.y + me.eyeHeight)) ^ 2)
        local effectiveRange = Weapon.HoldFireRange(combat)
        local beingShotByIt = combat.attackerTimer > 0 and combat.attackerId == target.id
        local savingAmmo = combat.gunAutomatic and combat.lowAmmo and range > 36 and not beingShotByIt
        -- (Not toward a target in deep water, outside our combat area, or unreachable: closing in can't get there.)
        if ((effectiveRange > 0 and range > effectiveRange * 0.9) or savingAmmo) and canCloseInTo(bot, me.team, p) then
            combat.burstShotsLeft = 0
            clearZoom(combat)
            combat.flagPush = false
            combat.rushPush, combat.rushPushTarget, combat.rushPushObjective = false, nil, nil
            if bot.cover and bot.cover.active then
                bot.cover.active = false
            end
            Rush.StopPushing(bot)
            -- Primary dry or saving ammo: go for a reachable supplier within 80 m instead.
            if (combat.onSidearm or savingAmmo) and combat.lowAmmo then
                local supplier = Supplies.NearestSupplier(bot, feet, 80.0)
                if supplier and not BadGoals.TargetUnreachable(bot, supplier) then
                    Stats.Add("closingInToSupplierTicks")
                    return "navigate", supplier, true
                end
            end
            -- A Rush attacker with an MCOM to arm walks to that instead.
            local mcom = GameMode.IsRushLike() and Rush.AttackTarget(bot, feet) or nil
            if mcom then
                Stats.Add("closingInToMcomTicks")
                return "navigate", mcom.position, true
            end
            Stats.Add("closingInTicks")
            return "navigate", target.position, false
        end
        combat.closingIn = false
        combat.closingInEndedAt = Clock.now
        Log.Limited("back in range", string.format("%s back within the effective range (%.1f of %.1f m) - aiming again", bot.name, range, effectiveRange))
    end

    -- A dash toward the objective in progress: on until its time is up, the enemy is near, or it shoots at this bot.
    if combat.dashTimer > 0 then
        combat.dashTimer -= deltaTime
        local p = target.position
        local range = math.sqrt((p.x - me.feet.x) ^ 2 + (p.z - me.feet.z) ^ 2)
        local goal = combat.dashTimer > 0 and range > DASH_STOP_RANGE and combat.attackerTimer <= 0
            and combat.suppression < DASH_MAX_SUPPRESSION and objectivePushGoal(bot, me.team, me.feet) or nil
        if goal then
            bot.action.fire = false
            bot.action.zoom = false
            Stats.Add("objectiveDashTicks")
            return "navigate", goal, true
        end
        endDash(combat)
    end
    combat.dashCooldown = math.max(0.0, combat.dashCooldown - deltaTime)

    local prevYaw = bot.steer.viewYaw
    local aim = Aiming.Aim(bot, combat, me, target, deltaTime)
    if not aim then
        clearZoom(combat)
        return "hold"
    end
    Stats.Add("fightTicks")
    if isSwimming then
        -- The weapon is holstered while swimming; clear fire/zoom and engagement tracking so ADS does not slow
        -- swim escape and climbing ashore starts a fresh aim/ammo baseline.
        bot.action.fire = false
        bot.action.zoom = false
        clearZoom(combat)
        combat.burstShotsLeft = 0
        combat.burstShotIndex = 0
        combat.engagedId = nil
        combat.prevLoaded = -1
        combat.gunReading = nil
        combat.settleTime = 0.0
        combat.lastTargetPos = nil
        combat.proneHold = 0.0
        combat.crouchHold = 0.0
    elseif AntiTank.PuttingAwayLauncher and AntiTank.PuttingAwayLauncher(bot, soldier) then
        bot.action.fire = false
        bot.action.zoom = false
        clearZoom(combat)
    else
        Firing.Update(bot, combat, bot.action, soldier, target, aim, live, info, deltaTime, getBot, canCloseInTo)
        if Melee.IsLocked(bot) then
            return "hold"
        end
    end
    -- Plant / defuse modes, own objective armed within 120 m: keep moving to it while fighting, or the fuse runs out.
    local armed = GameMode.HasPlantObjectives() and Mcoms.NearestArmedOwn(me.team, me.feet, 120) or nil
    -- An attacker with an MCOM to arm pushes on: an aggressive one leaves cover, the others finish theirs first.
    local attackTarget = not armed and GameMode.IsRushLike() and Rush.AttackTarget(bot, me.feet) or nil
    local flagGoal = (not armed and not attackTarget) and flagAttackGoal(bot, me.team, me.feet) or nil
    -- Then, each overriding the last one's move: stance, objective push, cover, swimming.
    local move = bot.move
    if not isSwimming then
        updateStance(bot, combat, me, aim, deltaTime, flagGoal ~= nil)
        if move.prone then
            armed = nil
        end
    end
    -- Swimming a second or more: the gun is down, so skip land push/cover path requests (which this branch would
    -- immediately cancel on the same tick), keep cover cooldown ticking, and swim for land or toward the enemy.
    if isSwimming then
        combat.flagPush = false
        combat.rushPush, combat.rushPushTarget, combat.rushPushObjective = false, nil, nil
        bot.cover.active = false
        bot.cover.cooldown = math.max(0.0, (bot.cover.cooldown or 0.0) - deltaTime)
        Rush.StopPushing(bot)
        if bot.bounds and bot.bounds.outside then
            -- Outside combat area: let Bounds.SteerBack call Steering.Steer / Water.Steer once without double-ticking.
            move.prone = false
            bot.wantCrouch = false
        else
            local exit = Water.Steer(bot, water, me.feet, target.position, deltaTime)
            move.forward, move.strafe, move.prone = 0, 0, false
            bot.wantCrouch = false
            bot.steer.jumpCooldown -= deltaTime -- (Steering counts it down only while it steers)
            local toward = exit or target.position
            local f = me.transform.forward
            local ex, ez = toward.x - me.feet.x, toward.z - me.feet.z
            local fl, el = math.sqrt(f.x * f.x + f.z * f.z), math.sqrt(ex * ex + ez * ez)
            if el > 0.1 and fl > 1e-3 then
                moveOnRows(bot, me.transform, toward)
                local facing = (f.x * ex + f.z * ez) / (fl * el)
                if exit then
                    -- Face the chosen shore while swimming so forward swim speed and sprint apply instead of backpedaling.
                    local step = SWIM_TURN_RATE * deltaTime
                    if prevYaw ~= nil then
                        local cross = (f.x * ez - f.z * ex) / (fl * el)
                        bot.steer.viewYaw = wrapYaw(prevYaw + math.clamp(math.atan2(cross, facing), -step, step))
                    end
                    if bot.steer.viewPitch ~= nil then
                        bot.steer.viewPitch += math.clamp(-bot.steer.viewPitch, -step, step)
                    end
                    if el >= SWIM_EXIT_VAULT_DIST and facing > SWIM_SPRINT_FACING then
                        move.sprint = true
                    elseif el < SWIM_EXIT_VAULT_DIST and bot.steer.jumpCooldown <= 0
                        and Water.ExitJump(water, me.feet, facing) then
                        move.jump = true -- jump + vault: the game's own climb onto the ledge
                        bot.steer.jumpCooldown = 1.0
                    end
                end
            end
            Stats.Add("swimFightTicks")
        end
    else
        -- A margin each way (2 m, 0.05 suppression), so the flag push doesn't flip on and off at the thresholds and
        -- cancel / re-request its path every tick.
        local wasFlagPush = combat.flagPush
        combat.flagPush = flagGoal ~= nil and not bot.cover.active
            and aim.distance > FLAG_ATTACK_PUSH_MIN_ENEMY + (wasFlagPush and -2.0 or 0.0)
            and combat.suppression < FLAG_PRONE_SUPPRESSION_MIN + (wasFlagPush and 0.05 or -0.05)
        local rushTargetKey = attackTarget and attackTarget.key or nil
        local sameRushTarget = combat.rushPush and combat.rushPushTarget ~= nil
            and combat.rushPushTarget == target.id and combat.rushPushObjective == rushTargetKey
        local rushMinRange = Rush.ATTACKER_PUSH_MIN_RANGE - (sameRushTarget and RUSH_ATTACK_PUSH_HYSTERESIS or 0.0)
        combat.rushPush = attackTarget ~= nil and aim.distance > rushMinRange
            and (not bot.cover.active or Rush.IsAggressiveAttacker(bot))
        combat.rushPushTarget = combat.rushPush and target.id or nil
        combat.rushPushObjective = combat.rushPush and rushTargetKey or nil
        -- Between bursts at long range, not under fire: a short sprint toward the objective (Objective momentum). The
        -- sights come down first (clearZoom), so the next shot settles again; the target is kept.
        local dashGoal = (combat.rushPush and attackTarget and attackTarget.position) or (combat.flagPush and flagGoal) or nil
        if dashGoal and not armed and combat.dashCooldown <= 0 and aim.distance >= DASH_MIN_RANGE
            and combat.burstShotsLeft <= 0 and combat.burstPause > 0.1 and not bot.action.fire
            and combat.attackerTimer <= 0 and combat.suppression < DASH_MAX_SUPPRESSION
            and not move.prone and (bot.steer.water.swimTime or 0) <= 0 then
            combat.dashTimer = 1.2 + math.random() * 0.6
            clearZoom(combat)
            bot.action.fire = false
            bot.action.zoom = false
            bot.cover.active = false
            combat.crouchHold = 0
            bot.wantCrouch = false
            Rush.StopPushing(bot)
            Stats.Add("objectiveDashes")
            Log.Limited("dash", string.format("%s dashing %.1f s toward its objective between bursts (enemy %.0f m)",
                bot.name, combat.dashTimer, aim.distance))
            return "navigate", dashGoal, true
        end
        local pushing = false
        if armed then
            bot.cover.active = false
            combat.crouchHold = 0
            bot.wantCrouch = false
            -- (Airborne, the group retake still gathering: to its rally spot, not into the attackers on the gun.)
            local rally = GameMode.IsAirborne() and Airborne.RetakeGoal(bot, armed, me.feet)
            if rally then
                if Rush.PushTo(bot, me.transform, rally, deltaTime) then
                    Stats.Add("retakeRallyPushTicks")
                end
            elseif Rush.PushWhileFighting(bot, me.transform, deltaTime) then
                Stats.Add("defusePushTicks")
            end
        elseif combat.rushPush then
            bot.cover.active = false
            pushing = Rush.AttackerPush(bot, me.transform, deltaTime)
            if pushing then
                -- On its feet, walking while it fights.
                combat.proneHold = 0
                move.prone = false
                combat.crouchHold = 0
                bot.wantCrouch = false
            end
        elseif combat.flagPush then
            pushing = Rush.PushTo(bot, me.transform, flagGoal, deltaTime)
            if pushing then
                combat.proneHold = 0
                move.prone = false
                combat.crouchHold = 0
                bot.wantCrouch = false
                Stats.Add("flagAttackPushTicks")
            end
        elseif not bot.cover.active then
            Rush.StopPushing(bot)
        end
        -- Cover. None new while an own objective is armed, nor while pushing to the MCOM (aggressive attackers never hide,
        -- the others only at 40% health or less).
        local health = Perception.HealthFraction(soldier.health, soldier.maxHealth)
        local noNewCover = armed ~= nil or (pushing and ((attackTarget ~= nil and Rush.IsAggressiveAttacker(bot)) or health > 0.4))
        Cover.Update(bot, combat, me.transform, target, aim, health, live ~= nil and live.reloading, noNewCover, deltaTime)
    end
    combat.movedLastTick = math.abs(move.forward) > 0.1 or math.abs(move.strafe) > 0.1
    return "hold"
end

-- No enemy in sight, one just lost or heard: aim at where it was and edge toward it. Within 1.2 s of losing one 8-60 m
-- away, an automatic with ammo fires one short suppressing burst there (never through a teammate). True while watching.
local function watchLastSeen(bot, combat, soldier, me, alive, deltaTime, swimmingWater)
    -- Reset stale watch progress and wall-probe state after non-combat gaps (vehicle rides, revives, or >0.5 s
    -- interrupts) so resuming re-probes for a blocking wall instead of edging into it unguarded.
    if combat.watchLastTick ~= nil and (Clock.now < combat.watchLastTick
        or (Clock.now - combat.watchLastTick) > WATCH_GAP_RESET) then
        combat.watchLastPos = nil
        combat.watchStallTimer = 0.0
        combat.watchWallBlocked = false
        combat.watchWallProbed = false
    end
    combat.watchLastTick = Clock.now
    -- Enemy ducked into cover within grenade range: flush it out (not on tick-1 heard gunfire, wall-blocked, or swimming).
    if not swimmingWater and not combat.lastSeenHeard and not combat.watchWallBlocked
        and Grenades.Flush(bot, soldier, combat, me, alive, deltaTime) then
        clearWatchState(combat)
        Grenades.Update(bot, soldier, me, deltaTime)
        return true
    end
    -- While swimming, keep input at zero and hold fire/zoom without rotating viewYaw toward lastSeen so Bot's swim exit
    -- steers cleanly ashore instead of having Aiming.Watch cancel out Steering.Steer's turn step.
    if swimmingWater then
        local move, action = bot.move, bot.action
        move.forward = 0
        action.fire = false
        action.zoom = false
        combat.suppressFireTime = 0
        clearWatchState(combat)
        Stats.Add("lastSeenTicks")
        return true
    end
    local facing, distance = Aiming.Watch(bot, me, combat.lastSeen, deltaTime)
    if not facing then
        return false
    end
    local move, action = bot.move, bot.action
    move.forward = (distance > WATCH_EDGE_MIN_DIST and facing > 0.7) and 0.4 or 0
    Stats.Add("lastSeenTicks")
    local justLost = combat.lostTargetId ~= nil and Clock.now - combat.lostTargetAt < 1.2
    if not justLost then
        combat.suppressFireTime = 0
        -- Avoid pushing blindly into a wall during watchLastSeen: check once for a wall right ahead on heard shots,
        -- and abort the watch back to Navigator if forward edging stalls without making progress.
        if move.forward > 0 then
            if combat.watchWallBlocked then
                move.forward = 0
                return true
            elseif combat.watchLastPos == nil then
                combat.watchLastPos = me.feet
                combat.watchStallTimer = 0.0
                if combat.lastSeenHeard and not combat.watchWallProbed
                    and RaycastManager and RaycastManager.RaycastHits then
                    combat.watchWallProbed = true
                    local dx, dz = combat.lastSeen.x - me.feet.x, combat.lastSeen.z - me.feet.z
                    local inv = distance > 1e-3 and (WATCH_WALL_PROBE / distance) or 0
                    if inv > 0 then
                        local chestFrom = vector.create(me.feet.x, me.feet.y + WATCH_WALL_PROBE_HEIGHT, me.feet.z)
                        local chestTo = vector.create(me.feet.x + dx * inv, me.feet.y + WATCH_WALL_PROBE_HEIGHT, me.feet.z + dz * inv)
                        local wallNormalY = RaycastManager:RaycastHits(OBSTACLE_FLAGS, chestFrom, chestTo, WATCH_WALL_PROBE_REACH)
                        if wallNormalY and (type(wallNormalY) ~= "number" or wallNormalY < WATCH_WALL_MAX_NORMAL_Y) then
                            move.forward = 0
                            combat.watchWallBlocked = true
                            combat.lastSeenTimer = math.min(combat.lastSeenTimer, WATCH_WALL_GLANCE)
                            Stats.Add("watchWallAborts")
                            return true
                        end
                    end
                end
            else
                local mdx = me.feet.x - combat.watchLastPos.x
                local mdz = me.feet.z - combat.watchLastPos.z
                if mdx * mdx + mdz * mdz >= WATCH_STALL_MIN_MOVE * WATCH_STALL_MIN_MOVE then
                    combat.watchLastPos = me.feet
                    combat.watchStallTimer = 0.0
                else
                    combat.watchStallTimer += deltaTime
                    if combat.watchStallTimer >= WATCH_STALL_ABORT then
                        combat.lastSeenTimer = 0.0
                        combat.lastSeenHeard = false
                        resetWatchState(combat)
                        move.forward = 0
                        Stats.Add("watchStallAborts")
                        return false
                    end
                end
            end
        elseif combat.lastSeenHeard and distance <= WATCH_EDGE_MIN_DIST then
            combat.lastSeenTimer = math.min(combat.lastSeenTimer, WATCH_WALL_GLANCE)
        end
        return true
    end
    if AntiTank.PuttingAwayLauncher and AntiTank.PuttingAwayLauncher(bot, soldier) then
        action.fire = false
        action.zoom = false
        return true
    end
    if not (combat.gunAutomatic and not combat.lowAmmo and distance > 8 and distance < 60 and facing > 0.995
        and combat.suppressFireTime < 0.35 and Weapon.SlotRounds(soldier, 0) > 5) then
        return true
    end
    local spot = combat.lastSeen + vector.create(0, Perception.ChestHeight(0), 0)
    if Perception.TraceLineOfFire(me.eye, spot, alive, me.id, me.team, combat.lostTargetId) == "teammate" then
        Stats.Add("suppressTeammateHolds")
        return true
    end
    action.zoom = true
    action.fire = true
    move.forward = 0
    combat.suppressFireTime += deltaTime
    -- Not aimed shots at a target: forget the last magazine read so these rounds don't enter the hit rate.
    combat.prevLoaded = -1
    Stats.Add("suppressFireTicks")
    if combat.suppressFireTime <= deltaTime + 1e-4 then
        Log.Limited("suppressing", string.format("%s lost sight of its target %.1f m away - suppressing where it went", bot.name, distance))
    end
    return true
end

-- Combat for this tick (modes in the header; "owned", what: another system took the bot and already moved it).
-- objective: where the order sends the bot, or nil. owner (Bot.lua): outside systems run inside this order -
--   gear() pouch / crate actions; reviveUnderFire() / revive() with / without an enemy in view; commit() Rush objective.
function Combat.Update(bot, deltaTime, soldier, transform, alive, objective, owner)
    local combat = bot.combat
    local player = bot.player
    local feet = transform.trans
    local eyeHeight = Perception.EyeHeight(soldier.pose or 0)
    Weapon.CheckAmmo(bot, combat, soldier, deltaTime)
    if Melee.UpdateLock(bot, combat, deltaTime) then
        clearWatchState(combat)
        return "hold"
    end
    local fwdX, fwdZ = Steering.EnsureView(bot, transform)
    if not fwdX then
        -- (No forward to steer by: empty input.)
        clearZoom(combat)
        clearWatchState(combat)
        bot.move.forward, bot.move.strafe, bot.move.sprint = 0, 0, false
        return "hold"
    end
    local me = { id = player.id, team = player.teamId, feet = feet, eyeHeight = eyeHeight,
        eye = feet + vector.create(0, eyeHeight, 0), fwdX = fwdX, fwdZ = fwdZ, transform = transform }
    local water = bot.steer and bot.steer.water
    local swimmingWater = water ~= nil and (water.swimming == true or (water.swimTime or 0) >= 1.0)
    local crossingWater = water ~= nil and (water.swimTime or 0) >= 1.0 and water.crossing == true
        and water.crossingGoal ~= nil and objective ~= nil
    if swimmingWater and bot.grenades and (bot.grenades.timer or 0) > 0 then
        bot.grenades.timer = 0.0
    end

    -- A grenade throw in progress owns the view and holds still - before scan, interact holds, gear and anti-tank.
    if Grenades.Update(bot, soldier, me, deltaTime) then
        clearZoom(combat)
        clearWatchState(combat)
        return "hold"
    end
    -- Decay combat timers, consume damage hits, and refresh targeting first so interact holds (rush.hold),
    -- gear actions and AntiTank always see fresh enemy visibility, suppression and hits.
    combat.suppression = math.max(0, combat.suppression - 0.35 * deltaTime)
    combat.attackerTimer -= deltaTime
    combat.lastSeenTimer -= deltaTime
    combat.proneHold -= deltaTime
    Targeting.TakeHits(bot, combat, alive, me)
    local target = Targeting.Update(bot, combat, deltaTime, alive, me, objective)
    -- A new watch (Targeting just set lastSeenTimer up: an enemy lost, or gunfire heard): its cap is decided below.
    if combat.lastSeenTimer > combat.prevLastSeenTimer + 0.01 then
        combat.watchStartedAt = Clock.now
        combat.watchCap = -1
    end
    combat.prevLastSeenTimer = combat.lastSeenTimer
    local visible = target ~= nil and combat.targetVisible == true
    checkHumanHit(bot, combat, alive, me, target, visible)
    -- An active objective interact hold (isHoldingInteract: rush.hold, i.e. arming or defusing through Rush.lua; not
    -- Outpost's outpostHold) goes on before gear, anti-tank or revives (dropping interact restarts the timer).
    local commitChecked = false
    if isHoldingInteract(bot) then
        commitChecked = true
        if owner.commit() then
            clearZoom(combat)
            clearWatchState(combat)
            if GameMode.IsAirborne() and Rush.HoldingDefuse(bot) then
                Stats.Add("defuseHoldKeptTicks")
            end
            return "owned", "objective hold"
        end
    end
    -- Gear (own pouch, smoke, crates and pouches); sees fresh target visibility, suppression and pendingHits.
    if crossingWater or (swimmingWater and bot.supplies ~= nil) then
        if bot.supplies and bot.supplies.action then
            bot.supplies.action, bot.supplies.targetId = nil, nil
        end
    elseif owner.gear() then
        clearZoom(combat)
        clearWatchState(combat)
        return "owned", "gear action"
    end
    -- Infantry against armour (AntiTank.lua): runs after Targeting so hunting / mine walks yield to visible infantry.
    if swimmingWater then
        cancelAntiTankForCrossing(bot, soldier)
    else
        local mode, goal, sprint = AntiTank.Update(bot, soldier, combat, me, deltaTime)
        if mode then
            clearZoom(combat)
            clearWatchState(combat)
            return mode, goal, sprint
        end
    end
    if visible then
        combat.lastSeenHeard = false
        resetWatchState(combat)
        -- Close to a downed teammate (or already reviving): finish the job even with an enemy in view.
        if owner.reviveUnderFire() then
            clearZoom(combat)
            return "owned", "revive under fire"
        end
        -- Rush: a defender going in on its armed objective smokes it first (thrown from the next tick)...
        if not swimmingWater and GameMode.HasPlantObjectives() then
            Rush.DefuseSmoke(bot, soldier, feet, target)
        end
        -- ...and a hold at the button or a defuse run goes on with an enemy in view.
        if not commitChecked and owner.commit() then
            clearZoom(combat)
            return "owned", "objective commit"
        end
        return fight(bot, combat, soldier, me, target, deltaTime, alive, objective)
    end

    combat.engagedId = nil -- seen again later: react again
    clearZoom(combat)
    combat.movedLastTick = false
    combat.burstShotsLeft = 0
    combat.burstShotIndex = 0
    combat.crouchHold = 0
    combat.crouchRest = 0
    combat.closingIn = false
    endDash(combat) -- (a dash is only between bursts at a visible enemy; out of sight, the order runs on its own)
    -- (No enemy in view: the walking path takes over - except on the way to unreached cover, kept below.)
    if not (bot.cover.active and bot.cover.stay <= 0) then
        Rush.StopPushing(bot)
    end
    combat.flagPush = false
    combat.rushPush, combat.rushPushTarget, combat.rushPushObjective = false, nil, nil
    if owner.revive() then
        clearWatchState(combat)
        return "owned", "revive"
    end
    -- Rush, own objective armed within 120 m: the rally and the defuse come before watching where an enemy was.
    if GameMode.HasPlantObjectives() then
        if not commitChecked and owner.commit() then
            clearWatchState(combat)
            return "owned", "defuse first"
        end
    end
    -- Stepping back off barbed wire it just walked into (onDamage), so it doesn't stand in it taking repeated hits.
    if bot.wireBackoff then
        local wb = bot.wireBackoff
        if Clock.now >= wb.untilAt then
            bot.wireBackoff = nil
        else
            clearWatchState(combat)
            local dx, dz = me.feet.x - wb.point.x, me.feet.z - wb.point.z
            local wd = math.sqrt(dx * dx + dz * dz)
            local ax, az = wd > 0.1 and dx / wd or -me.fwdX, wd > 0.1 and dz / wd or -me.fwdZ
            moveOnRows(bot, transform, vector.create(wb.point.x + ax * 3.5, me.feet.y, wb.point.z + az * 3.5))
            return "hold"
        end
    end
    if not swimmingWater and Grenades.Consider(bot, soldier, combat, me, alive, deltaTime) then
        clearWatchState(combat)
        Grenades.Update(bot, soldier, me, deltaTime)
        return "hold"
    end
    -- In cover and ducked out of sight: stay behind it and peek again, rather than edge out like the watch below.
    -- Unreached cover: keep walking to it while its timer runs - a cover spot blocks the enemy's view, so the enemy is
    -- usually lost just before the bot gets there; arriving there counts as reaching it.
    local cover = bot.cover
    if cover.active and (bot.steer.water.swimTime or 0) >= 1.0 then
        Rush.StopPushing(bot)
        cover.active = false
    elseif cover.active and cover.stay <= 0 then
        cover.timer -= deltaTime
        local toSpot = math.sqrt((cover.spot.x - me.feet.x) ^ 2 + (cover.spot.z - me.feet.z) ^ 2)
        if toSpot <= 0.8 then
            Rush.StopPushing(bot)
            Stats.Add("coverReached")
            cover.stay = deltaTime
        elseif cover.timer > 0 then
            clearWatchState(combat)
            Rush.PushTo(bot, transform, cover.spot, deltaTime)
            return "hold"
        else
            Cover.OnTimeout(bot)
        end
    end
    if cover.active then
        if Cover.HoldHidden(bot, combat, transform, me, deltaTime) then
            clearWatchState(combat)
            return "hold"
        end
        cover.active, cover.cooldown = false, 6.0
    end
    -- An attacker with an objective: a lost enemy's spot is watched 1.0-1.5 s, and gunfire heard more than 40 m away
    -- isn't turned to at all; then the order (the objective, at a run when Steering allows) takes over again.
    if not crossingWater and combat.lastSeenTimer > 0 and combat.lastSeen and not bot.cover.active
        and objectivePushGoal(bot, me.team, me.feet) then
        if combat.watchCap < 0 then
            local justLost = combat.lostTargetAt ~= nil and Clock.now - combat.lostTargetAt < 0.05
            local heardFar = not justLost
                and math.sqrt((combat.lastSeen.x - me.feet.x) ^ 2 + (combat.lastSeen.z - me.feet.z) ^ 2) > OBJECTIVE_HEARD_MAX
            combat.watchCap = heardFar and 0.0001 or OBJECTIVE_WATCH_MIN + math.random() * OBJECTIVE_WATCH_SPAN
            if heardFar then
                Stats.Add("objectiveFarGunfireIgnored")
            end
        end
        if combat.watchCap > 0 and Clock.now - combat.watchStartedAt >= combat.watchCap then
            combat.lastSeenTimer = 0
            combat.watchCap = 0
            Stats.Add("objectiveWatchesCut")
        end
    end
    if not crossingWater and combat.lastSeenTimer > 0 and combat.lastSeen
        and watchLastSeen(bot, combat, soldier, me, alive, deltaTime, swimmingWater) then
        return "hold"
    end
    combat.lastSeenHeard = false
    resetWatchState(combat)
    return "order"
end

-- After movement: keep the right gun in hand (after combat, so a switch the fight pressed lands first).
function Combat.AfterMovement(bot, soldier, deltaTime)
    if bot.combat and bot.move then
        bot.combat.movedLastTick = math.abs(bot.move.forward) > 0.1 or math.abs(bot.move.strafe) > 0.1
    end
    -- Busy: a grenade or gadget out, a revive, or interact held (a weapon switch cancels an MCOM arm / defuse hold).
    local busy = bot.grenades.timer > 0 or AntiTank.Busy(bot) or (bot.supplies ~= nil and bot.supplies.action ~= nil)
        or (bot.revive ~= nil and bot.revive.started == true) or bot.action.interact
        or Melee.Busy(bot)
        or Build.Busy(bot) -- (the build tool out for a fortification: Objectives/Build.lua)
    Weapon.EnsurePrimary(bot, bot.combat, soldier, bot.action, deltaTime, busy)
end

-- Bullet hits: one per round (a shotgun shell's pellets each come in as a damage event in the same tick), by range
-- from the shooter to where the bullet landed, for the TEST SUMMARY. And damage a bot took, queued for its next tick.
-- The damage itself is the game's - nothing here changes it.
local lastHitAt = {} -- giver player id -> Clock.now of its last counted hit
local lastHitPruneAt = 0.0
local roundOver = false -- (BotManager.SetRoundOver: the round's end screen - its blasts aren't the bots')

function Combat.SetRoundOver(over)
    roundOver = over
    lastHitAt = {}
    lastHitPruneAt = 0.0
end
local function onDamage(soldier, info, giverInfo)
    local damage = info.damage or 0
    local giver = giverInfo and giverInfo.giver
    local victimPlayer = soldier and soldier.player
    local victim = victimPlayer and getBot(victimPlayer)
    -- (Hit = in combat for a few seconds: no squadmate deploys on it - Perception.InCombat, BotSpawner.)
    if damage > 0 and victimPlayer then
        Perception.NoteHurt(victimPlayer.id)
        if not roundOver then
            Melee.OnDamage(soldier, info, giverInfo, victim, getBot)
        end
    end
    -- (Who hit a soldier and where: a crew turns on whoever just hit it - TankGun.)
    if giver and damage > 0 and soldier and victimPlayer ~= giver then
        TankGun.NoteDamage(soldier.worldTransform.trans, giver)
        -- (A bot pilot's hits.)
        local pilot = getBot(giver)
        if pilot and pilot.flight and pilot.flight.vehicle.isValid then
            Stats.Add("planeHits")
            -- (Bomb hits apart: StatsUnlockVWepBmb500kg / ...Bmb1000lb.)
            if tostring(giverInfo.weaponUnlockName):find("Bmb") then
                Stats.Add("planeBombHits")
            end
            Log.Limited("plane hit", string.format("%s's %s hit %s for %.1f (%s, bullet %s, explosion %s), %.0f m away; %s",
                pilot.name, pilot.flight.short, tostring(victimPlayer and victimPlayer.name), damage,
                tostring(giverInfo.weaponUnlockName), tostring(info.isBulletDamage), tostring(info.isExplosionDamage),
                vector.magnitude(soldier.worldTransform.trans - pilot.flight.vehicle.transform.trans),
                require('../Movement/Flying').TraceAtHit(pilot.name)))
        end
    end
    -- A bot hit by a human: kept for the check in Combat.Update (did it take the human on within HUMAN_HIT_CHECK s?).
    local friendlyGiver = giver ~= nil and victimPlayer ~= nil and giver.teamId == victimPlayer.teamId
    if victim and victim.combat and damage > 0 then
        if not giver then
            -- (Stat: hits with no giver, by weapon - they can't set combat.attackerId.)
            local weapon = giverInfo and giverInfo.weaponUnlockName or "none"
            Stats.Add("botHitsNoGiver")
            Stats.Add("botHitsNoGiver_" .. tostring(weapon))
            local at = soldier.worldTransform.trans
            -- Barbed wire (damage type 3, no bullet or blast): hard-block the spot for paths for 5 minutes, mark it for
            -- local steering, step back off it for 0.65 s and re-path, so the bot goes round it instead of standing in it.
            -- Not for a builder at its piece: it builds from there.
            if giverInfo and giverInfo.damageType == 3 and not info.isBulletDamage and not info.isExplosionDamage
                and not Build.Busy(victim) and Clock.now - (victim.wireMarkAt or -1e9) > 1.0 then
                victim.wireMarkAt = Clock.now
                LocalNav.NoteWireSpot(at, 300.0)
                victim.wireBackoff = { point = at, untilAt = Clock.now + 0.65 }
                NavMesh:MarkHardBlocked(at, 2.2, 300)
                if victim.nav then
                    victim.nav.stuck = true
                end
                Stats.Add("wireBlocks")
            end
            Log.Limited("no giver hit", string.format("%s hit for %.1f with no giver at [%.0f, %.0f, %.0f]: weapon %s, damage type %s, bullet %s, explosion %s, giverInfo %s",
                tostring(victimPlayer and victimPlayer.name), damage, at.x, at.y, at.z, tostring(weapon), tostring(giverInfo and giverInfo.damageType),
                tostring(info.isBulletDamage), tostring(info.isExplosionDamage), giverInfo and "yes" or "nil"))
        elseif not friendlyGiver and not getBot(giver) and giver ~= victimPlayer then
            Stats.Add("botHitsByHuman")
            if not victim.combat.humanHit then
                victim.combat.humanHit = { id = giver.id, name = giver.name, at = Clock.now, damage = damage }
            end
        end
    end
    -- (Not giverless events with neither bullet nor explosion, e.g. spurious HQ damage after a spawn: no suppression.
    -- Ignore friendly-fire splash so teammates aren't recorded as attackers.)
    if victim and victim.combat and damage > 0 and not friendlyGiver and (giver or info.isBulletDamage or info.isExplosionDamage) then
        -- (Past 8 queued events the rest fold into the last one, its attacker the latest non-nil.)
        local hits = victim.combat.pendingHits
        if #hits < 8 then
            table.insert(hits, { attackerId = giver and giver.id or nil, damage = damage })
        else
            local last = hits[#hits]
            last.damage += damage
            last.attackerId = giver and giver.id or last.attackerId
        end
    end
    -- A bot crew's gun hitting a soldier (any damage type: most shell damage lacks the explosion bit).
    if giver and damage > 0 and victimPlayer and victimPlayer ~= giver and getBot(giver) and giver.inVehicle then
        local team = victimPlayer.teamId == giver.teamId
        -- 3000+ with neither bit is the vehicle running a soldier over, not its gun.
        if damage >= 3000 and not info.isBulletDamage and not info.isExplosionDamage then
            Stats.Add(team and "roadkillsTeam" or "roadkillsEnemy")
            return
        end
        local gunnerSeat = (giver.controlledEntryId or 0) ~= 0
        Stats.Add(gunnerSeat and (team and "gunnerHitsTeam" or "gunnerHitsEnemy") or (team and "tankHitsTeam" or "tankHitsEnemy"))
        -- A teammate hit from a vehicle gun: log where the victim was against the gunner's target, and the gun's state.
        if team then -- (both kinds: seat 0 is the main gun)
            local shooterBot = getBot(giver)
            local g = shooterBot and shooterBot.tankGun
            local seat = giver.seatTransform
            local from = seat and seat.trans
            local at = soldier.worldTransform.trans
            local off, targetText = -1, "no target"
            if from and g and g.target then
                local tp = g.target.position
                local a1 = math.atan2(tp.x - from.x, tp.z - from.z)
                local a2 = math.atan2(at.x - from.x, at.z - from.z)
                off = math.abs(math.deg((a2 - a1 + math.pi) % (2 * math.pi) - math.pi))
                targetText = string.format("target %s at %.0f m", tostring(g.target.name), math.sqrt((tp.x - from.x) ^ 2 + (tp.z - from.z) ^ 2))
            end
            Stats.Add(g and g.target and "gunnerTeamHitsWithTarget" or "gunnerTeamHitsNoTarget")
            Log.Limited("gunner team hit", string.format("gunner team hit: %s (seat %d) hit %s (%s, %.1f m %s the gun) for %.0f, %.1f m from the seat, %.0f deg off its %s, reaction %.2f, line blocker %s, fire key %s",
                tostring(giver.name), giver.controlledEntryId or -1, tostring(victimPlayer.name),
                victimPlayer.inVehicle and ("in a vehicle, seat " .. tostring(victimPlayer.controlledEntryId)) or "on foot",
                from and math.abs(at.y - from.y) or -1, from and at.y < from.y and "below" or "above", damage,
                from and math.sqrt((at.x - from.x) ^ 2 + (at.y - from.y) ^ 2 + (at.z - from.z) ^ 2) or -1, off, targetText,
                g and g.reaction or -1, tostring(g and g.lineBlocker), tostring(shooterBot and shooterBot.action.fire)))
        end
        TankGun.OnSoldierHit(giver)
        Log.Limited("tank soldier hit", string.format("%s's vehicle gun hit %s%s for %.0f (flags: bullet %s, explosion %s)",
            tostring(giver.name), tostring(victimPlayer.name), team and " (teammate)" or "", math.min(damage, 9999),
            tostring(info.isBulletDamage), tostring(info.isExplosionDamage)))
    end
    -- A bot's blast (its grenades) hitting a soldier, by side.
    if giver and info.isExplosionDamage and damage > 0 and victimPlayer and victimPlayer ~= giver and getBot(giver) then
        local team = victimPlayer.teamId == giver.teamId
        -- (Team blasts after the round's end aren't counted: the end screen's blasts aren't the bots'.)
        if team and roundOver then
            return
        end
        -- From a vehicle: a tank's shell (Combat/TankGun).
        local fromVehicle = giver.inVehicle
        Stats.Add(team and "explosionHitsTeam" or "explosionHitsEnemy")
        local weapon = tostring(giverInfo and giverInfo.weaponUnlockName or "?"):match("[^/]+$") or "?"
        if team then
            Stats.Add("explosionHitsTeam_" .. weapon)
            -- (Log the victim's distance from the thrower and from its last grenade point.)
            local at = soldier.worldTransform.trans
            local shooter = giver.soldier and giver.soldier.worldTransform.trans
            local thrower = getBot(giver)
            local aimed = thrower and thrower.grenades and thrower.grenades.point
            Log.Limited("team blast", string.format("team blast: %s's %s hit %s for %.0f - %.1f m from the thrower, %s from its grenade point, victim %s",
                tostring(giver.name), weapon, tostring(victimPlayer.name), damage,
                shooter and math.sqrt((at.x - shooter.x) ^ 2 + (at.z - shooter.z) ^ 2) or -1,
                aimed and string.format("%.1f m", math.sqrt((at.x - aimed.x) ^ 2 + (at.z - aimed.z) ^ 2)) or "no",
                Perception.Find(Perception.Downed(), victimPlayer.id) and "downed" or "up"))
        end
        Log.Limited("blast hit", string.format("%s's %s hit %s%s for %.0f", tostring(giver.name), fromVehicle and "shell" or "blast",
            tostring(victimPlayer.name), team and " (teammate)" or "", damage))
    end
    if not giver or giver.inVehicle or not info.isBulletDamage or damage <= 0 or friendlyGiver or not getBot(giver) then
        return
    end
    local now = Clock.now
    if now - lastHitPruneAt > 60.0 then
        lastHitPruneAt = now
        for id, at in pairs(lastHitAt) do
            if now - at > 60.0 then
                lastHitAt[id] = nil
            end
        end
    end
    if lastHitAt[giver.id] == now then
        Stats.Add("pelletHits")
        return
    end
    lastHitAt[giver.id] = now
    Stats.Add("hits")
    Stats.Add("hits_team" .. tostring(giver.teamId))
    ShotTracer.OnHit(giver.id)
    local shooter = giver.soldier
    local at = info.position
    local distance = -1
    if shooter and at then
        local from = shooter.worldTransform.trans
        distance = math.sqrt((at.x - from.x) ^ 2 + (at.z - from.z) ^ 2)
        Stats.Add("hits" .. Perception.RangeBucket(distance))
        local weapons = shooter.weaponsComponent
        if weapons and weapons.currentWeaponSlot == 1 then
            Stats.Add("sidearmHits")
        end
    end
    Log.Limited("bullet hit", string.format("%s hit %s for %.1f at %.1f m", tostring(giver.name), tostring(victimPlayer and victimPlayer.name), damage, distance))
end

-- Installs the pass-through Soldier:Damage hook. findBot: player -> Bot or nil (BotManager.GetBot).
function Combat.InstallHooks(findBot)
    getBot = findBot
    TankGun.Install(findBot)
    -- No hook:Return / Pass: the engine's damage goes on unchanged (errors are logged by the hook runner).
    Hooks:Install("Soldier:Damage", 0, function(hook, soldier, info, giverInfo)
        onDamage(soldier, info, giverInfo)
    end)
end

return Combat
