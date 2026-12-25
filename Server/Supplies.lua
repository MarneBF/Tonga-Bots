-- Supplies: medics' and supports' pouches and crates (kit slot 2), and every soldier's own med pouch, all via input.
-- The server gives a pouch to whoever is in a 20-degree cone of the view, else the thrower. No gear with an enemy in
-- sight (it blinds the bot for ~2 s), except a support's own low-ammo crate.

local Clock = require('Clock')
local Log = require('Log')
local Stats = require('Stats')
local Steering = require('Movement/Steering')
local Navigator = require('Movement/Navigator')
local BadGoals = require('Movement/BadGoals')
local Aiming = require('Combat/Aiming')
local Perception = require('Combat/Perception')
local Weapon = require('Combat/Weapon')

local Supplies = {}

local SUPPLY_SLOT = 2
local DURATIONS = { pouch = 1.8, crate = 2.0, ownPouch = 0.8 }
local MED_POUCH_RANGE = 14.0
local AMMO_POUCH_RANGE = 12.0
local HUMAN_SQUAD_PRIORITY_M = 10.0 -- (a human squadmate counts this much nearer when a pouch receiver is picked)
local HUMAN_LOW_ROUNDS = 60 -- a human's primary under this is low (a bot has its own lowAmmo)
local SIGHT_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)

local getBot = nil -- player -> Bot (Supplies.Install)

local function isHoldingInteract(bot)
    local rush = bot.objective and bot.objective.rush
    return rush ~= nil and (rush.hold or 0) > 0 and Clock.now - (rush.holdAt or -1e9) <= 0.5
end

function Supplies.Install(findBot)
    getBot = findBot
end

function Supplies.Reset(bot)
    local learned = bot.supplies and bot.supplies.ammoPouchCooldown -- (kept across lives)
    bot.supplies = {
        action = nil,           -- "pouch" / "crate" / "ownPouch" while one runs
        timer = 0.0,
        point = nil,
        targetId = nil,         -- a pouch's receiver (followed until the throw)
        seekTargetId = nil,     -- nearest ammo supplier id currently followed by SeekAmmo
        fired = false,
        firedAt = 0.0,
        pressedGadget = false,
        firedCrate = false,
        switchedBack = false,
        supplyCooldown = 0.0,   -- pouches
        crateCooldown = 0.0,
        ownPouchCooldown = 0.0,
        ammoPouchCooldown = learned or 8.0, -- learned (grows when a pouch refilled nobody)
        verify = nil,           -- { kind, targetId, name, before, best, until, fired }
        crateCheckAt = nil,     -- Clock.now to look for the placed crate's entity (Supplies.ProbeCrate)
    }
end

-- The kind of the bot's slot-2 supply gadget, or nil.
local function supplyKind(bot)
    local name = bot.loadoutNames and bot.loadoutNames[SUPPLY_SLOT]
    if not name then
        return nil
    end
    if name:find("Medical_Pouch", 1, true) then
        return "medPouch"
    elseif name:find("Medical_Crate", 1, true) then
        return "medCrate"
    elseif name:find("Ammo_Pouch", 1, true) then
        return "ammoPouch"
    elseif name:find("Ammo_Crate", 1, true) then
        return "ammoCrate"
    end
    return nil
end

local function healthFraction(entry)
    return Perception.HealthFraction(entry.health, entry.maxHealth)
end

-- Is `entry` (a snapshot soldier) low on primary ammo: a bot by its own low-ammo state, a human under 60 rounds.
local function isLowOnAmmo(entry)
    local other = getBot and entry and entry.player and entry.player.isValid and getBot(entry.player)
    if other and other.combat then
        return other.combat.lowAmmo, other.combat.primaryRounds
    end
    local soldier = entry and entry.soldier
    if not (soldier and soldier.isValid) then
        return false, -1
    end
    local rounds = Weapon.SlotRounds(soldier, 0)
    return rounds >= 0 and rounds < HUMAN_LOW_ROUNDS, rounds
end

local function start(bot, action, point, what)
    local s = bot.supplies
    s.action, s.timer, s.point, s.fired = action, DURATIONS[action], point, false
    s.pressedGadget, s.firedCrate, s.switchedBack = false, false, false
    Stats.Add("gear_" .. action)
    Log.Limited("gear", string.format("%s %s", bot.name, what))
end

-- Primary plus sidearm rounds (the pouch fills the gun in hand first, maybe the pistol). -1 when unreadable.
local function pouchRounds(entry)
    local soldier = entry and entry.soldier
    if not (soldier and soldier.isValid) then
        return -1
    end
    local primary = Weapon.SlotRounds(soldier, 0)
    if primary < 0 then
        return -1
    end
    return primary + math.max(Weapon.SlotRounds(soldier, 1), 0)
end

-- The verification of a pouch: the receiver's health (med) or rounds (ammo) rising within 3.5 / 4 s.
local function updateVerify(bot, alive)
    local v = bot.supplies.verify
    if not v then
        return
    end
    local entry = Perception.Find(alive, v.targetId)
    if entry then
        local value = v.kind == "med" and healthFraction(entry) or pouchRounds(entry)
        v.best = math.max(v.best, value or -1)
    end
    if Clock.now < v.untilTime then
        return
    end
    bot.supplies.verify = nil
    local result
    if not v.fired then
        result = "never thrown (not lined up)"
        Stats.Add(v.kind .. "PouchNotThrown")
    elseif not entry then
        result = "receiver gone"
        Stats.Add(v.kind .. "PouchUnavailable")
    elseif v.before >= 0 and v.best > v.before + (v.kind == "med" and 0.01 or 0) then
        result = v.kind == "med" and string.format("healed %.0f%% -> %.0f%%", v.before * 100, v.best * 100)
            or string.format("refilled %d -> %d rounds", v.before, v.best)
        Stats.Add(v.kind .. "PouchDelivered")
    else
        result = "no change"
        if v.kind == "ammo" then
            -- Not the target - did the game give it to the thrower, or to someone else nearby?
            local gainedBy = nil
            local selfNow = pouchRounds(Perception.Find(alive, bot.player.id))
            if v.selfBefore >= 0 and selfNow > v.selfBefore then
                gainedBy = "the thrower itself"
            end
            for _, near in ipairs(v.nearby) do
                if gainedBy then
                    break
                end
                local now = pouchRounds(Perception.Find(alive, near.id))
                if near.before >= 0 and now > near.before then
                    gainedBy = near.name
                end
            end
            if gainedBy then
                result = "went to " .. gainedBy
                Stats.Add(gainedBy == "the thrower itself" and "ammoPouchToSelf" or "ammoPouchToOther")
            else
                -- Nobody gained: the pouch wasn't there to throw (still recharging) - wait longer next time.
                Stats.Add("ammoPouchNoChange")
                local s = bot.supplies
                s.ammoPouchCooldown = math.min(s.ammoPouchCooldown * 1.6, 60)
                s.supplyCooldown = math.max(s.supplyCooldown, s.ammoPouchCooldown - 4.0)
            end
        else
            Stats.Add("medPouchNoChange")
        end
    end
    Log.Limited("pouch result", string.format("%s's %s pouch for %s: %s", bot.name, v.kind, v.name, result))
end

local function beginVerify(bot, kind, entry, self)
    local before
    if kind == "med" then
        before = healthFraction(entry)
    else
        before = pouchRounds(entry)
    end
    local receiverName = self and "itself" or (entry.player and entry.player.isValid and entry.player.name or "?")
    bot.supplies.verify = { kind = kind, targetId = entry.id, name = receiverName, before = before,
        best = before, untilTime = Clock.now + (kind == "med" and 3.5 or 4.0), fired = false, selfBefore = -1, nearby = {} }
end

-- An ammo pouch's verification also watches the thrower and up to 8 teammates within 20 m (the game picks the receiver).
local function watchNearby(bot, alive, feet)
    local v = bot.supplies.verify
    if not v or v.kind ~= "ammo" then
        return
    end
    local myId, team = bot.player.id, bot.player.teamId
    v.selfBefore = pouchRounds(Perception.Find(alive, myId))
    for _, entry in ipairs(alive) do
        if #v.nearby >= 8 then
            break
        end
        if entry.team == team and entry.id ~= myId and entry.id ~= v.targetId and not entry.inVehicle
            and entry.player and entry.player.isValid and entry.soldier and entry.soldier.isValid
            and (entry.position.x - feet.x) ^ 2 + (entry.position.z - feet.z) ^ 2 < 400 then
            table.insert(v.nearby, { id = entry.id, name = entry.player.name, before = pouchRounds(entry) })
        end
    end
end

-- The action in progress: view, gadget, fire, back to the gun. True while it runs.
local function act(bot, me, alive, deltaTime)
    local s = bot.supplies
    s.timer -= deltaTime
    local elapsed = DURATIONS[s.action] - s.timer
    local action = bot.action
    -- A pouch follows its receiver (0.8 m up) through the whole action, so the release doesn't use a stale position.
    if s.action == "pouch" and s.targetId then
        local entry = Perception.Find(alive, s.targetId)
        if entry then
            s.point = entry.position + vector.create(0, 0.8, 0)
        end
    end
    local feet = me.feet
    local tx, tz = s.point.x - feet.x, s.point.z - feet.z
    local dist = math.sqrt(tx * tx + tz * tz)
    local th = math.max(dist, 0.5)
    local facing, cross = 1, 0
    if dist > 1e-4 then
        facing = (me.fwdX * tx + me.fwdZ * tz) / dist
        cross = (me.fwdX * tz - me.fwdZ * tx) / dist
    end
    local steer = bot.steer
    local step = Aiming.TURN_RATE * 1.5 * deltaTime
    if s.action ~= "ownPouch" then
        local pitch = s.action == "crate" and -0.6 or Aiming.PITCH_SIGN * math.atan2(s.point.y - (feet.y + me.eyeHeight), th)
        steer.viewYaw = Aiming.Wrap(steer.viewYaw + math.clamp(math.atan2(cross, facing), -step, step))
        steer.viewPitch += math.clamp(pitch - steer.viewPitch, -step, step)
    end
    bot.move.forward, bot.move.sprint = 0, false
    if s.action == "ownPouch" then
        if not s.pressedGadget or elapsed < 0.15 then
            action.medPouch = true
            s.pressedGadget = true
        end
    else
        if not s.pressedGadget or elapsed < 0.15 then
            action.gadget1 = true
            s.pressedGadget = true
        end
        if s.action == "crate" then
            if elapsed > 0.7 and (not s.firedCrate or elapsed < 0.85) then
                action.fire = true
                if not s.fired then
                    s.fired = true
                    s.firedCrate = true
                    s.countBefore = Weapon.SlotRounds(bot.player.soldier, SUPPLY_SLOT)
                    s.crateCheckAt = Clock.now + 1.5
                end
            end
        else
            -- Once, as soon as it faces the receiver within ~8 degrees, 0.6-1.4 s in (the gadget is in hand by then).
            if not s.fired and elapsed > 0.6 and elapsed < 1.4 and facing > 0.99 then
                s.fired, s.firedAt = true, elapsed
                if s.verify then
                    s.verify.fired = true
                end
            end
            action.fire = s.fired and elapsed - s.firedAt < 0.12
        end
        if elapsed > 1.5 and (not s.switchedBack or elapsed < 1.65) then
            action.selectWeapon = bot.combat.onSidearm and 2 or 1
            s.switchedBack = true
        end
    end
    if s.timer <= 0 then
        s.action, s.targetId = nil, nil
    end
    return true
end

-- Bots with an ammo pouch / crate available, for low-ammo teammates to walk to (stale after 3 s).
-- player id -> { team, position, at }.
local suppliers = {}
local selfPose = { feet = nil, fwdX = 0.0, fwdZ = 0.0, eyeHeight = 1.6 } -- reused per-tick scratch pose table
local SUPPLIER_STALE = 3.0
local SEEK_AMMO_RANGE = 80.0
local SEEK_AMMO_ARRIVE_DIST = 4.0
local SEEK_AMMO_LEAVE_DIST = 6.5 -- m hysteresis exit radius after arriving beside a supplier
local SEEK_AMMO_ARRIVE_HOLD = 3.0 -- s pause before re-entering SeekAmmo on the same supplier after arrival
local SUPPLIER_READY_LEAD = 1.5 -- s cooldown lead allowed when registering an ammo supplier
local SUPPLIER_SWITCH_MARGIN = 3.0 -- m decisively closer required to switch away from a valid sticky ammo supplier
local SUPPLIER_FLOOR_DY = 1.85 -- m vertical band treated as same floor for sticky ammo supplier hysteresis
local SUPPLIER_FLOOR_COST = 3.0 -- m horizontal penalty per m of elevation gap for off-floor ammo suppliers

function Supplies.OnLevelLoaded()
    suppliers = {}
    selfPose.feet = nil
end

-- Did the crate go down: the game's slot count.
local function probeCrate(bot, soldier)
    local s = bot.supplies
    s.crateCheckAt = nil
    local after = Weapon.SlotRounds(soldier, SUPPLY_SLOT)
    local placed = s.countBefore and s.countBefore > 0 and after >= 0 and after < s.countBefore
    Stats.Add(placed and "cratesPlaced" or "cratesNotPlaced")
    Log.Limited("crate placed", string.format("%s crate: %s (count %s -> %d)", bot.name, placed and "placed" or "NOT placed",
        tostring(s.countBefore), after))
end

-- Picks the best reachable friendly ammo supplier for SeekAmmo / NearestSupplier, skipping unreachable targets.
-- When `stopOnArrive == true` (SeekAmmo), same-floor suppliers within SEEK_AMMO_ARRIVE_DIST return nil with arrived=true;
-- when `stopOnArrive == false` (Combat NearestSupplier), same-floor close suppliers remain returned so low-ammo fighters
-- stay beside the supplier instead of oscillating across the 4 m boundary.
local function findSeekSupplier(bot, feet, range, stopOnArrive)
    local myId, team = bot.player.id, bot.player.teamId
    local now = Clock.now
    local best, bestDistance, bestScore, bestId, bestSameFloor = nil, range, math.huge, nil, false
    for id, supplier in pairs(suppliers) do
        if id ~= myId and supplier.team == team and now - supplier.at <= SUPPLIER_STALE then
            local pos = supplier.position
            local dx = pos.x - feet.x
            local dz = pos.z - feet.z
            local d = math.sqrt(dx * dx + dz * dz)
            if d < range then
                local dy = math.abs(pos.y - feet.y)
                local sameFloor = dy <= SUPPLIER_FLOOR_DY
                if not BadGoals.TargetUnreachable(bot, pos) then
                    if stopOnArrive ~= false and sameFloor and d <= SEEK_AMMO_ARRIVE_DIST then
                        return nil, d, id, true, true
                    end
                    local score = d + (sameFloor and 0.0 or dy * SUPPLIER_FLOOR_COST)
                    if score < bestScore then
                        best, bestDistance, bestScore, bestId, bestSameFloor = pos, d, score, id, sameFloor
                    end
                end
            end
        end
    end
    return best, bestDistance, bestId, false, bestSameFloor
end

-- The best reachable friendly ammo supplier within `range` of the bot (not itself):
-- its position, the horizontal distance and its player id, or nil.
function Supplies.NearestSupplier(bot, feet, range)
    local best, bestDistance, bestId = findSeekSupplier(bot, feet, range, false)
    return best, bestDistance, bestId
end

-- Low on ammo and nothing to shoot: to the nearest friendly ammo supplier within 80 m, sprinting, while it is more than
-- 4 m away (or on a different floor) and its paths reach it; else on with the objective. True while it walks there.
function Supplies.SeekAmmo(bot, _, transform, deltaTime)
    local combat = bot.combat
    if not combat.lowAmmo then
        bot.supplies.loggedSeek = false
        bot.supplies.seekTargetId = nil
        bot.supplies.seekArrivedId = nil
        bot.supplies.seekArrivedAt = nil
        return false
    end
    local feet = transform.trans
    local position, bestDistance, bestId, arrived, bestSameFloor = findSeekSupplier(bot, feet, SEEK_AMMO_RANGE)
    if arrived then
        bot.supplies.seekTargetId = nil
        bot.supplies.seekArrivedId = bestId
        bot.supplies.seekArrivedAt = Clock.now
        return false
    end
    if not position then
        bot.supplies.seekTargetId = nil
        return false
    end
    if bot.supplies.seekArrivedId == bestId and bestSameFloor and bestDistance <= SEEK_AMMO_LEAVE_DIST
        and bot.supplies.seekArrivedAt ~= nil and (Clock.now - bot.supplies.seekArrivedAt) < SEEK_AMMO_ARRIVE_HOLD then
        bot.supplies.seekTargetId = nil
        return false
    end
    -- Sticky supplier hysteresis: keep the current living, reachable, same-band supplier unless another reachable
    -- supplier is decisively closer by SUPPLIER_SWITCH_MARGIN so side-by-side suppliers do not oscillate targets.
    local currentId = bot.supplies.seekTargetId
    if currentId and currentId ~= bestId then
        local cur = suppliers[currentId]
        if cur and currentId ~= bot.player.id and cur.team == bot.player.teamId
            and Clock.now - cur.at <= SUPPLIER_STALE then
            local curDist = math.sqrt((cur.position.x - feet.x) ^ 2 + (cur.position.z - feet.z) ^ 2)
            local curDy = math.abs(cur.position.y - feet.y)
            local curSameFloor = curDy <= SUPPLIER_FLOOR_DY
            local sameBand = curSameFloor or not bestSameFloor
            local curScore = curDist + (curSameFloor and 0.0 or curDy * SUPPLIER_FLOOR_COST)
            local bestScore = bestDistance + (bestSameFloor and 0.0 or math.abs(position.y - feet.y) * SUPPLIER_FLOOR_COST)
            if curDist <= SEEK_AMMO_RANGE and (curDist > SEEK_AMMO_ARRIVE_DIST or not curSameFloor) and sameBand
                and not BadGoals.TargetUnreachable(bot, cur.position)
                and curScore - bestScore < SUPPLIER_SWITCH_MARGIN then
                position, bestDistance, bestId = cur.position, curDist, currentId
            end
        end
    end
    if not bot.supplies.loggedSeek then
        bot.supplies.loggedSeek = true
        Stats.Add("ammoSeeks")
        Log.Limited("ammo seek", string.format("%s low on ammo (%d of %d primary rounds) - going to bot #%s for ammo, %.0f m away", bot.name,
            combat.primaryRounds, combat.primaryRoundsMax, tostring(bestId), bestDistance))
    end
    bot.supplies.seekTargetId = bestId
    Navigator.NavigateTo(bot, transform, position, deltaTime, true, true, "supplies")
    return true
end

-- Each tick (Bot:Update, after combat): timers, a running action, and a new one when there is something to do.
-- fighting: an enemy in sight. Returns true while an action runs (it owns the view and the move).
function Supplies.Update(bot, soldier, transform, alive, fighting, deltaTime)
    local s = bot.supplies
    s.supplyCooldown -= deltaTime
    s.crateCooldown -= deltaTime
    s.ownPouchCooldown -= deltaTime
    updateVerify(bot, alive)
    if s.crateCheckAt and Clock.now >= s.crateCheckAt then
        probeCrate(bot, soldier)
    end
    local fwdX, fwdZ = Steering.EnsureView(bot, transform)
    if not fwdX then
        return false
    end
    local feet = transform.trans
    selfPose.feet = feet
    selfPose.fwdX = fwdX
    selfPose.fwdZ = fwdZ
    local me = selfPose
    local combat = bot.combat

    if s.action then
        -- Shot at mid-action: drop it and fight (the action blinds the bot). Not its own pouch.
        if s.action ~= "ownPouch" and combat.suppression > 0.4 and not combat.lowAmmo then
            Stats.Add("gearAborts")
            s.action, s.targetId = nil, nil
            bot.action.selectWeapon = combat.onSidearm and 2 or 1
            return false
        end
        return act(bot, me, alive, deltaTime)
    end
    -- (No new action once a revive has started or while holding an objective interact.)
    if (bot.revive and bot.revive.started) or isHoldingInteract(bot) then
        return false
    end

    local myEntry = Perception.Find(alive, bot.player.id)
    local myHealth = myEntry and healthFraction(myEntry) or 1
    -- (Logs the health read for hurt bots, to confirm it isn't stuck at full.)
    if myEntry and myHealth < 1 then
        Log.Limited("health read", string.format("%s health read: %s / %s (%.0f%%)", bot.name,
            tostring(myEntry.health), tostring(myEntry.maxHealth), myHealth * 100))
    end
    -- Own pouch: under half health, nobody in sight.
    if not fighting and myHealth < 0.5 and s.ownPouchCooldown <= 0 then
        s.ownPouchCooldown = 25
        start(bot, "ownPouch", feet, string.format("healing itself with its own pouch (%.0f%% health)", myHealth * 100))
        return act(bot, me, alive, deltaTime)
    end
    -- Smoke cover next: Supplies.Smoke (set by Combat; true when it started a throw or a launch).
    if Supplies.Smoke and Supplies.Smoke(bot, soldier, me, deltaTime) then
        return true
    end
    -- Teammate pouches / crates: looked for every 0.5 s (the ray scan is costly). A running action still goes every tick.
    s.considerTimer = (s.considerTimer or math.random() * 0.5) - deltaTime
    if s.considerTimer > 0 then
        return false
    end
    s.considerTimer = 0.5

    local kind = supplyKind(bot)
    if not kind then
        return false
    end
    local charges = Weapon.SlotRounds(soldier, SUPPLY_SLOT)
    local isPouch = kind == "medPouch" or kind == "ammoPouch"
    -- Pouches recharge with no count to read (-1 accepted); a crate needs one left.
    local available = isPouch and charges ~= 0 or charges > 0
    -- An ammo supplier with one available and ready (or nearly ready): teammates low on ammo come to it (Supplies.SeekAmmo).
    if kind == "ammoPouch" or kind == "ammoCrate" then
        local cd = kind == "ammoPouch" and s.supplyCooldown or s.crateCooldown
        local ready = available and cd <= SUPPLIER_READY_LEAD
        suppliers[bot.player.id] = ready and { team = bot.player.teamId, position = feet, at = Clock.now } or nil
    end
    local ahead = feet + vector.create(fwdX * 1.5, 0, fwdZ * 1.5)

    -- A support low on ammo drops a crate for itself, even mid-fight.
    if kind == "ammoCrate" and available and s.crateCooldown <= 0 and combat.lowAmmo then
        s.crateCooldown = 30 + math.random() * 10
        start(bot, "crate", ahead, string.format("placing an ammo crate - own ammo low (%d of %d rounds, %d crate(s))",
            combat.primaryRounds, combat.primaryRoundsMax, charges))
        return act(bot, me, alive, deltaTime)
    end
    if fighting or not available or (combat.suppression > 0.4 and not combat.lowAmmo) then
        return false
    end

    -- Its own pouch on itself: thrown up at the open sky (nobody in the cone - the game gives it to the thrower).
    if s.supplyCooldown <= 0 and ((kind == "ammoPouch" and combat.lowAmmo) or (kind == "medPouch" and myHealth < 0.6)) then
        local ammo = kind == "ammoPouch"
        s.supplyCooldown = ammo and s.ammoPouchCooldown or 6
        if myEntry then
            beginVerify(bot, ammo and "ammo" or "med", myEntry, true)
        end
        start(bot, "pouch", feet + vector.create(fwdX * 2, me.eyeHeight + 12, fwdZ * 2),
            ammo and "throwing its ammo pouch up (self-supply)" or "throwing its med pouch up (self-heal)")
        return act(bot, me, alive, deltaTime)
    end

    -- Teammates around: who needs a pouch (in sight), and how many are close for a crate.
    local medic = kind == "medPouch" or kind == "medCrate"
    local eye = feet + vector.create(0, me.eyeHeight, 0)
    local nearest, nearestDistance, nearestSquadHuman, close, someoneHurt, lowTeammate = nil, math.huge, false, 0, false, nil
    local range = kind == "medPouch" and MED_POUCH_RANGE or AMMO_POUCH_RANGE
    for _, entry in ipairs(alive) do
        if entry.team == bot.player.teamId and entry.id ~= bot.player.id
            and entry.player and entry.player.isValid and entry.soldier and entry.soldier.isValid then
            local p = entry.position
            local d = math.sqrt((p.x - feet.x) ^ 2 + (p.z - feet.z) ^ 2)
            if d < 12 then
                close += 1
                someoneHurt = someoneHurt or healthFraction(entry) < 0.9
                if kind == "ammoCrate" and not lowTeammate and isLowOnAmmo(entry) then
                    lowTeammate = entry
                end
            end
            -- A human squadmate first: HUMAN_SQUAD_PRIORITY_M nearer for the pick, and needy from 85% health, not 75%.
            local squadHuman = entry.player.onlineId ~= 0 and bot.player.squadId ~= 0 and entry.player.squadId == bot.player.squadId
            local rank = squadHuman and d - HUMAN_SQUAD_PRIORITY_M or d
            if isPouch and d <= range and rank < nearestDistance then
                local needy
                if medic then
                    needy = healthFraction(entry) <= (squadHuman and 0.85 or 0.75)
                else
                    needy = isLowOnAmmo(entry)
                end
                -- The game must accept them too (its check alone is too permissive, so both). -1: can't ask, our rule only.
                local target = needy and entry.player.soldier
                if target and target.isValid and soldier:CanSupply(target, medic) == 0 then
                    needy = false
                    Stats.Add("pouchNativeRefused")
                end
                local chest = p + vector.create(0, 1.0, 0)
                if needy and RaycastManager:Raycast(eye, chest, SIGHT_FLAGS, 0.97) == nil then
                    nearest, nearestDistance, nearestSquadHuman = entry, rank, squadHuman
                end
            end
        end
    end
    if isPouch and nearest and s.supplyCooldown <= 0 then
        local ammo = kind == "ammoPouch"
        s.supplyCooldown = ammo and s.ammoPouchCooldown or 6
        s.targetId = nearest.id
        if nearestSquadHuman then
            Stats.Add("pouchToSquadHuman")
        end
        beginVerify(bot, ammo and "ammo" or "med", nearest, false)
        watchNearby(bot, alive, feet)
        start(bot, "pouch", nearest.position + vector.create(0, 0.8, 0), string.format("throwing %s pouch to %s, %.0f m away",
            ammo and "an ammo" or "a med", nearest.player.name,
            math.sqrt((nearest.position.x - feet.x) ^ 2 + (nearest.position.z - feet.z) ^ 2)))
        return act(bot, me, alive, deltaTime)
    end
    if kind == "ammoCrate" and s.crateCooldown <= 0 and lowTeammate then
        s.crateCooldown = 30 + math.random() * 10
        start(bot, "crate", ahead, string.format("placing an ammo crate for %s (%d teammate(s) within 12 m)",
            lowTeammate.player.name, close))
        return act(bot, me, alive, deltaTime)
    end
    if (kind == "medCrate" or kind == "ammoCrate") and s.crateCooldown <= 0 and close >= 2 and (kind == "ammoCrate" or someoneHurt) then
        s.crateCooldown = 60 + math.random() * 30
        start(bot, "crate", ahead, string.format("placing %s crate (%d teammate(s) within 12 m)", medic and "a med" or "an ammo", close))
        return act(bot, me, alive, deltaTime)
    end
    return false
end

return Supplies
