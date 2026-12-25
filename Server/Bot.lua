-- One bot: its player, its input and its per-life state. Each tick the brain (combat first, then the order) writes
-- bot.move, bot.action and the view, and Bot:ApplyInput turns that into the EntryInput the game reads at PreSim.

local Config = require('../Shared/Config')
local Log = require('Log')
local Stats = require('Stats')
local Steering = require('Movement/Steering')
local LocalNav = require('Movement/LocalNav')
local Navigator = require('Movement/Navigator')
local Bounds = require('Movement/Bounds')
local Combat = require('Combat/Combat')
local Melee = require('Combat/Melee')
local Objectives = require('Objectives')
local Revive = require('Revive')
local Supplies = require('Supplies')
local Driving = require('Movement/Driving')
local Vehicles = require('Vehicles')
local Perf = require('Perf')
local Clock = require('Clock')
local GameMode = require('Objectives/GameMode')
local Sectors = require('Objectives/Sectors')
local Mcoms = require('Objectives/Mcoms')
local Airborne = require('Objectives/Airborne')
local Build = require('Objectives/Build')
local Water = require('Movement/Water')
local Flying = require('Movement/Flying')
local TankDeploys = require('TankDeploys')

local Bot = {}

-- Within this many metres (flat) of its assigned downed teammate, a reviver keeps going with an enemy in view.
local REVIVE_UNDER_FIRE_RANGE = 20.0
-- Short window to defer thinking when Player:Killed arrives before the engine updates soldier.isAlive / snapshot.
local KILL_GUARD_TIME = 0.5
local SWIM_IDLE_INPUT = 0.1 -- maximum combined forward and strafe input for a swim exit from rest
local AIRBORNE_LAND_GROUND_DIST = 3.0 -- meters below feet and horizontal radius to confirm landing after a plane exit
local AIRBORNE_LAND_GROUND_DIST_SQ = AIRBORNE_LAND_GROUND_DIST * AIRBORNE_LAND_GROUND_DIST
local AIRBORNE_LAND_CONFIRM_TIME = 0.15 -- seconds of sustained ground contact before clearing post-exit airborne guard
local AIRBORNE_LAND_SETTLE_TIME = 0.5 -- seconds of level vertical motion before clearing post-exit airborne guard
local AIRBORNE_LAND_MAX_SPEED = 0.5 -- max vertical speed in m/s counted as level ground contact
local AIRBORNE_LAND_CONTACT_MIN_SPEED = -2.5 -- m/s min vertical speed for foot-contact landing confirmation (downhill running)
local AIRBORNE_LAND_FOOT_DIST = 0.5 -- meters below feet and horizontal radius for foot-contact confirmation when descending faster than -1 m/s
local AIRBORNE_LAND_FOOT_DIST_SQ = AIRBORNE_LAND_FOOT_DIST * AIRBORNE_LAND_FOOT_DIST
local airVehicleCache = {} -- controllableType -> boolean cache for aircraft detection

local function isAirVehicleType(controllableType)
    if type(controllableType) ~= "string" or controllableType == "" or controllableType == "?" then
        return false
    end
    local cached = airVehicleCache[controllableType]
    if cached ~= nil then
        return cached
    end
    local lower = controllableType:lower()
    local isAir = lower:find("airplane", 1, true) ~= nil
        or lower:find("/veh_air_", 1, true) ~= nil
        or lower:find("_paraspawn", 1, true) ~= nil
    airVehicleCache[controllableType] = isAir
    return isAir
end

Bot.__index = Bot

-- A bot around player, a player made with PlayerManager:CreatePlayer.
function Bot.new(player)
    local self = setmetatable({}, Bot)
    self.player = player
    self.id = player.id
    self.name = player.name
    self.input = EntryInput()
    self.input.flags = EntryInputFlags.AuthoritativeAiming
    player.input = self.input
    self.kit = nil          -- the VeniceSoldierCustomizationAsset it spawns with
    self.deadTime = 0.0     -- seconds since its soldier died (or since it was created without one)
    self.downTime = 0.0     -- seconds its soldier has been downed (man-down), waiting for a revive
    -- What it is told to do: objective (the mode's objectives) / roam / goto (position) / stop.
    self.order = { kind = Config.DefaultOrder }
    self.objective = nil    -- Objectives state (per life; a few draws are kept per bot)
    self:ResetLife()
    return self
end

-- Per-life state, reset whenever the bot gets a new soldier.
function Bot:ResetLife()
    self.lifeTime = 0.0
    -- turn: a vehicle's steering (EIAYaw, Movement/Driving.lua), 0 on foot; pitch / roll: a plane's (Movement/Flying.lua).
    self.move = { forward = 0, strafe = 0, turn = 0, pitch = 0, roll = 0, sprint = false, jump = false, prone = false, parachute = false, crouch = false }
    -- Gun and hands this tick: fire / zoom (sights) / reload / melee / interact (use an MCOM) held, selectWeapon a
    -- one-tick press (1 primary, 2 sidearm, 0 none).
    -- toolbox: the fortification tool's key (EIAToolbox, a tap).
    self.action = { fire = false, zoom = false, reload = false, melee = false, interact = false, selectWeapon = 0,
        throwGrenade = false, gadget1 = false, gadget2 = false, medPouch = false, selfRepair = false, countermeasure = false, toolbox = false }
    self.wantCrouch = false
    self.poseTimer = 0.0
    self.fall = nil
    self.wasInAirVehicle = nil
    self.airborne = nil
    self.build = nil
    self.idle = nil
    self.untrackedVehicle = nil
    self.shipBorneFrom = nil
    self.boatLandedAt = nil
    self.reviveStandWindow = nil
    self.lastReviveStandWindow = 0.0
    self.planeGunner = nil
    self.calm = false
    self.wantsVehicle = math.random() < 0.35 -- (drawn once per life - Movement/Driving.lua)
    self.avoidVehicleId = nil
    self.roamGoal = nil
    self.roamTries = 0
    self.defenseLast = nil -- (Heat's DEFENSE report: a respawn is a new arrival, not a walker that went back)
    self.killedSoldier = nil
    self.killedGuardUntil = 0.0
    self.inputReleased = false
    Steering.Reset(self)
    Navigator.Reset(self)
    Bounds.Reset(self)
    Combat.Reset(self)
    Revive.Reset(self)
    Supplies.Reset(self)
    Driving.Forget(self)
    Flying.Forget(self)
    self.objective = Objectives.NewState(self.objective)
    self:ReleaseInput()
end

-- A new level: everything the bot carried from life to life is dropped, then a fresh start.
function Bot:ForgetLevel()
    for k in pairs(airVehicleCache) do
        airVehicleCache[k] = nil
    end
    Navigator.Reset(self) -- (cancels a pending search)
    Objectives.StopPushing(self)
    TankDeploys.Forget(self)
    self.nav, self.steer, self.combat, self.cover, self.grenades, self.antiTank, self.melee = nil, nil, nil, nil, nil, nil, nil
    self.supplies, self.objective = nil, nil
    self.reviveIgnoreId, self.reviveIgnoreUntil = nil, nil
    self.build, self.idle, self.untrackedVehicle, self.shipBorneFrom, self.shipBorneAt, self._pendingSpawnBoat = nil, nil, nil, nil, nil, nil
    self.boatLandedAt, self.reviveStandWindow, self.planeGunner, self.loadoutNames = nil, nil, nil, nil
    self.calm = false
    -- (Clear any developer-test overrides so a mid-test map change never leaves a bot locked.)
    self.passive, self.buildTest, self.vehicleTestDrive = nil, nil, nil
    self.order = { kind = Config.DefaultOrder }
    -- (The old map's: its last inside spot, a deploy on a gone spawner, Final Stand / Outpost / plane state.)
    self.bounds, self.tankDeploy, self.finalStand, self.outpostHold, self.airborne = nil, nil, nil, nil, nil
    self.spawnedOnLevel = nil
    self:ResetLife()
end

function Bot:IsValid()
    return self.player ~= nil and self.player.isValid
end

function Bot:Soldier()
    if not self:IsValid() then
        return nil
    end
    local soldier = self.player.soldier
    return soldier and soldier.isValid and soldier.isAlive and not soldier.isInteractiveManDown and soldier or nil
end

function Bot:IsHoldingFire()
    return self.sentLevels ~= nil and self.sentLevels[EntryInputActionEnum.EIAFire] == 1
end

-- Same-soldier revive out of man-down (may not run ResetLife): clear active escape/input history and re-anchor.
function Bot:OnRevived()
    self.wantCrouch = false
    self.lastReviveStandWindow = self.reviveStandWindow or 0.0
    if Steering.OnRevive then
        Steering.OnRevive(self)
    end
end

-- Called from Player:Killed: release all inputs immediately and guard the killed soldier briefly in case the kill
-- event arrives before the engine updates soldier.isAlive or Perception.Snapshot.
function Bot:OnKilled()
    local wasReleased = self.inputReleased == true
    local holdingFire = self:IsHoldingFire()
    Melee.Clear(self, true)
    self:ReleaseInput()
    local soldier = self:IsValid() and self.player.soldier or nil
    self.killedSoldier = soldier
    self.killedGuardUntil = soldier and (Clock.now + KILL_GUARD_TIME) or 0.0
    if not wasReleased or holdingFire then
        Stats.Add("deadInputReleases")
    end
    if holdingFire then
        Stats.Add("deadFireReleases")
    end
end

-- A random walk goal: a navmesh point 20-80 m from the bot, inside the team's combat area (the navmesh runs past the
-- border). Nil while none was found (tried again next tick).
local function pickRoamGoal(feet, teamId)
    local angle = math.random() * 2 * math.pi
    local distance = 20 + math.random() * 60
    local goal = NavMesh:Snap(feet + vector.create(math.cos(angle) * distance, 2, math.sin(angle) * distance))
    if goal and (Bounds.IsOutside(goal, teamId) or Water.IsDeep(goal)) then
        Stats.Add("roamGoalsOutside")
        return nil
    end
    return goal
end

-- A roam goal (a random navmesh point 20-80 m away, re-picked on arrival), or nil while none was found.
function Bot:RoamGoal(feet)
    if self.roamGoal and math.sqrt((self.roamGoal.x - feet.x) ^ 2 + (self.roamGoal.z - feet.z) ^ 2) < 3 then
        Stats.Add("roamArrivals")
        self.roamGoal = nil
    end
    if not self.roamGoal and NavMesh:IsAvailable() then
        self.roamGoal = pickRoamGoal(feet, self.player.teamId)
        self.roamTries += 1
        if self.roamGoal then
            self.roamTries = 0
        elseif self.roamTries == 20 then
            Log.Limited("no roam goal", string.format("%s: no navmesh point found around [%.1f, %.1f, %.1f] in 20 tries", self.name, feet.x, feet.y, feet.z))
        end
    end
    return self.roamGoal
end

-- OrderGoal: where the order sends the bot this tick, or nil to stand still (objectives choose here, before combat).
-- Driving.Consider, timed for TEST PERF ("driveConsider"): every bot on foot asks it every tick.
function Bot:TimedConsider(feet, goal)
    local start = Perf.Start()
    local taken = Driving.Consider(self, feet, goal)
    Perf.Stop("driveConsider", start)
    return taken
end

function Bot:OrderGoal(transform, deltaTime)
    local order = self.order
    local feet = transform.trans
    if order.kind == "objective" then
        return Objectives.Think(self, transform, deltaTime)
    elseif order.kind == "goto" then
        return order.position
    elseif order.kind == "roam" then
        return self:RoamGoal(feet)
    end
    return nil
end

local function clearCombatInputState(bot)
    local combat = bot.combat
    if combat then
        combat.zoomActive = false
        combat.zoomHeld = 0.0
        combat.settleTime = 0.0
        combat.movedLastTick = false
    end
end

-- Every PreSim tick while the bot has a living soldier. alive: this tick's soldier snapshot (Perception.Snapshot).
-- Exactly one side turns the view: combat ("hold") or the Navigator ("navigate" / "order"); objectives may take over.
function Bot:Update(deltaTime, soldier, alive)
    self.lifeTime += deltaTime
    local move, action = self.move, self.action
    move.forward, move.strafe, move.turn, move.pitch, move.roll = 0, 0, 0, 0, 0
    move.sprint, move.jump, move.prone, move.parachute, move.crouch = false, false, false, false, false
    action.fire, action.zoom, action.reload, action.melee, action.interact, action.selectWeapon = false, false, false, false, false, 0
    action.throwGrenade, action.gadget1, action.gadget2, action.medPouch, action.selfRepair, action.countermeasure, action.toolbox = false, false, false, false, false, false, false
    self.wantCrouch = false

    -- In the build test (BuildTest.lua sets it): the test drives the bot.
    if self.buildTest then
        clearCombatInputState(self)
        self.buildTest.drive(self, soldier, soldier.worldTransform, deltaTime)
        self:ApplyInput()
        return
    end
    -- In the vehicle test (VehicleTest.lua sets it): throttle only.
    if self.vehicleTestDrive then
        clearCombatInputState(self)
        move.forward = 1.0
        self:ApplyInput()
        return
    end
    local start = Perf.Start()
    local transform = soldier.worldTransform
    -- Clear any infantry melee lock, foot path/request, or stale water-crossing/swim state before any vehicle
    -- early-return path (Airborne, Flying, Driving/Riding).
    if self.player.inVehicle or self.flight or (self.drive and self.drive.phase ~= "walking" and self.drive.phase ~= "swimming") then
        Melee.Clear(self, false)
        local nav = self.nav
        local steer = self.steer
        local w = steer and steer.water
        local hasWater = w ~= nil and (w.crossing or w.swimming or (w.swimTime or 0) > 0 or w.exit ~= nil or w.lastDryY ~= nil)
        if w then
            w.swimming = false
            w.swimTime = 0.0
            w.lastDryY = nil
            w.exit = nil
            w.exitWetAt = nil
            w.exitSurfaceY = nil
        end
        if steer then
            steer.windowTimer = 0.0
            steer.windowWall = nil
            steer.windowKey = nil
            steer.windowInfo = nil
            steer.backtrackTimer = 0.0
            steer.backtrackTo = nil
            steer.backtrackFrom = nil
            steer.backtrackIsCrumb = false
            steer.backtrackWater = false
            steer.backtrackStartX = nil
            steer.backtrackStartZ = nil
            steer.lastBacktrackCrumb = nil
            steer.lastBacktrackFrom = nil
            steer.lastBacktrackEndAt = -1e9
            steer.swimBacktrackUntil = nil
            steer.dropVaultTimer = 0.0
            steer.dropVaultFailPos = nil
            steer.dropVaultFailUntil = 0.0
            steer.vaultHoldTimer = 0.0
            steer.viewYawKnown = false
            if Steering.ResetPhysicalProgress then
                Steering.ResetPhysicalProgress(self)
            end
        end
        if (nav and (nav.request ~= 0 or (nav.path and #nav.path > 0)
            or nav.doorExit ~= nil or nav.areaBypass ~= nil or nav.dryApproachActive == true)) or hasWater then
            Navigator.Reset(self)
        end
    end
    -- In a vehicle (Movement/Driving.lua): a bot with no trip takes the vehicle over once listed, else gets out after 4 s.
    -- A paratroop plane (Airborne) is not a vehicle to drive or ride: the bot sits until it jumps.
    if self.player.inVehicle and Airborne.InPlane(self, transform) then
        clearCombatInputState(self)
        self:ApplyInput()
        return
    end
    -- A plane it was deployed into (Movement/Flying.lua): its own controls, no ground route.
    if self.flight then
        self.wasInAirVehicle = true
        if Flying.Update(self, deltaTime) then
            clearCombatInputState(self)
            Perf.Stop("driving", start)
            self:ApplyInput()
            return
        end
    end
    -- (A swim ashore - Driving's "swimming" - is on foot: combat first, as a walk to a vehicle.)
    if self.player.inVehicle or (self.drive and self.drive.phase ~= "walking" and self.drive.phase ~= "swimming") then
        clearCombatInputState(self)
        local vehBefore = self.player.inVehicle and self.player.vehicle or nil
        local vTypeBefore = vehBefore and vehBefore.isValid ~= false and vehBefore.controllableType or nil
        if isAirVehicleType(vTypeBefore) then
            self.wasInAirVehicle = true
        end
        local goal = self:OrderGoal(transform, deltaTime)
        if not self.drive and self.player.inVehicle then
            if Driving.TakeOver(self) then
                self.untrackedVehicle = 0.0
            else
                self.untrackedVehicle = (self.untrackedVehicle or 0) + deltaTime
                if self.untrackedVehicle > 4 then
                    self.untrackedVehicle = 0.0
                    self.wantsVehicle = false
                    self.player:ExitVehicle(true)
                end
            end
        end
        if self.drive then
            Driving.Update(self, transform, goal, deltaTime, alive)
        end
        -- At the vehicle's own position: some seats' soldier transform is hundreds of metres from the hull.
        local hull = self.drive and Vehicles.Find(self.drive.vehicleId)
        -- ("air" in a plane: they fly outside the soldiers' area - Bounds keeps its crews in their seats.)
        local air = hull and hull.type and hull.type:find("VEH_Airplane", 1, true) ~= nil
        if self.player.inVehicle then
            local veh = self.player.vehicle
            local vType = veh and veh.isValid ~= false and veh.controllableType or nil
            if air or isAirVehicleType(vType) then
                self.wasInAirVehicle = true
            elseif type(vType) == "string" and vType ~= "" and vType ~= "?" then
                self.wasInAirVehicle = nil
                self.fall = nil
                self.airborne = nil
            end
        end
        Bounds.Update(self, hull and { trans = hull.position, forward = hull.forward or transform.forward, right = hull.right or transform.right } or transform,
            deltaTime, air and "air" or true)
        Perf.Stop("driving", start)
        self:ApplyInput()
        return
    end
    self.steer.moveDecision = nil
    local feet = transform.trans
    if (self.reviveStandWindow or 0.0) > (self.lastReviveStandWindow or 0.0) then
        if Steering.OnRevive then
            Steering.OnRevive(self)
        end
    end
    self.lastReviveStandWindow = self.reviveStandWindow or 0.0
    if Steering.SettlePhysicalProgress then
        Steering.SettlePhysicalProgress(self, soldier, feet)
    end
    local phys = self.steer and self.steer.phys
    if phys then
        local preMeleeLocked = Melee ~= nil and Melee.IsLocked ~= nil and Melee.IsLocked(self) == true
        local preBuildBusy = Build ~= nil and Build.Busy ~= nil and Build.Busy(self) == true
        phys.unwedgeBlocked = preMeleeLocked or preBuildBusy or (self.revive ~= nil and self.revive.started == true)
    end
    start = Perf.Start()
    local goal = self:OrderGoal(transform, deltaTime)
    Perf.Stop("orderGoal", start)
    start = Perf.Start()
    local objectiveOrder = self.order.kind == "objective"
    -- Systems Combat.Update calls at fixed points of its own order.
    local owner = {
        -- A pouch / crate / own-pouch action, under way or new (UpdateGear): it has the bot for ~2 s.
        gear = function()
            if self.bounds and self.bounds.outside then
                return false
            end
            local prevBlocked = phys and phys.unwedgeBlocked
            if phys then
                phys.unwedgeBlocked = true
            end
            local busy = Supplies.Update(self, soldier, transform, alive, self.combat.targetVisible == true, deltaTime)
            if not busy and phys then
                phys.unwedgeBlocked = prevBlocked
            end
            if busy and self.revive and not self.revive.started then
                self.revive.stallSupplying = (self.revive.stallSupplying or 0) + deltaTime -- (Revive's stall reason)
            end
            return busy
        end,
        -- Close to a downed teammate (within 20 m) or already reviving: finish the job with an enemy in view - otherwise
        -- a reviver in a firefight never arrives and the teammate bleeds out.
        reviveUnderFire = function()
            if self.bounds and self.bounds.outside then
                if self.revive and self.revive.started then
                    Revive.Reset(self)
                end
                return false
            end
            local r = self.revive
            if not r then
                return false
            end
            if not r.started and (r.position.x - feet.x) ^ 2 + (r.position.z - feet.z) ^ 2 >= REVIVE_UNDER_FIRE_RANGE ^ 2 then
                r.stallFighting = (r.stallFighting or 0) + deltaTime -- (fighting, the teammate too far: Revive's stall reason)
                return false
            end
            r.stallUnderFire = (r.stallUnderFire or 0) + deltaTime
            local prevBlocked = phys and phys.unwedgeBlocked
            if phys then
                phys.unwedgeBlocked = true
            end
            if Revive.Update(self, soldier, transform, deltaTime) then
                Stats.Add("reviveUnderFireTicks")
                return true
            end
            if phys then
                phys.unwedgeBlocked = prevBlocked
            end
            return false
        end,
        -- No enemy in view: to the downed teammate before the armed objective, a throw, the cover hold or the watch.
        revive = function()
            if self.bounds and self.bounds.outside then
                if self.revive and self.revive.started then
                    Revive.Reset(self)
                end
                return false
            end
            if self.revive then
                local prevBlocked = phys and phys.unwedgeBlocked
                if phys then
                    phys.unwedgeBlocked = true
                end
                if Revive.Update(self, soldier, transform, deltaTime) then
                    Stats.Add("reviveFirstTicks")
                    return true
                end
                if phys then
                    phys.unwedgeBlocked = prevBlocked
                end
            end
            return false
        end,
        -- Rush: the hold at the button / the defuse run with an enemy in view; the armed own objective with none.
        commit = function()
            if not objectiveOrder then
                return false
            end
            local prevBlocked = phys and phys.unwedgeBlocked
            if phys then
                phys.unwedgeBlocked = true
            end
            local ok = Objectives.Commit(self, transform, deltaTime, alive)
            if not ok and phys then
                phys.unwedgeBlocked = prevBlocked
            end
            return ok
        end,
    }
    -- A bot in a movement test (WindowTest) doesn't fight: it only walks its order.
    local mode, combatGoal, sprint = "order", nil, false
    if not self.passive then
        mode, combatGoal, sprint = Combat.Update(self, deltaTime, soldier, transform, alive, goal, owner)
    else
        clearCombatInputState(self)
    end
    Perf.Stop("combat", start)
    start = Perf.Start()
    -- Who has the bot this tick (the idle report). Outside the combat area comes first (so Steering.Steer runs at most
    -- once per tick); otherwise combat, a vehicle, low ammo to a supplier, the objective, the hunt, else it stands.
    local branch
    local outside = Bounds.IsOutsideOnFoot(self)
    if outside and mode ~= "owned" then
        if phys then
            phys.unwedgeBlocked = true
        end
        if (mode == "order" or mode == nil) and objectiveOrder and not self.passive and GameMode.HasSectors()
            and not GameMode.IsRushLike() and Sectors.UpdateRetreat(self, transform, deltaTime) then
            branch = "retreat"
        else
            local boundsStart = Perf.Start()
            Bounds.SteerBack(self, transform, deltaTime)
            Perf.Stop("bounds", boundsStart)
            branch = "back into the combat area"
        end
        Stats.Add("movingTicks")
    elseif mode == "owned" then
        branch = combatGoal
        Stats.Add("movingTicks")
    elseif mode == "hold" then
        if phys then
            phys.unwedgeBlocked = true
        end
        branch = "combat hold" -- (a fight or a watch: no stuck state is touched)
    elseif mode == "navigate" then
        branch = "combat navigate"
        Navigator.NavigateTo(self, transform, combatGoal, deltaTime, sprint, true, self.combat)
        Stats.Add("movingTicks")
    elseif objectiveOrder and not self.passive
        and (self.drive or (not (self.steer.water and self.steer.water.crossing) and self:TimedConsider(feet, goal)))
        and Driving.Update(self, transform, goal, deltaTime) then
        -- Walking to a vehicle to drive or ride (Movement/Driving.lua), without cancelling an active water crossing.
        branch = "driving"
        Stats.Add("movingTicks")
    elseif not self.passive and not (self.steer.water and self.steer.water.crossing)
        and Supplies.SeekAmmo(self, soldier, transform, deltaTime) then
        -- Low on ammo: to a supplier (Supplies.lua), without cancelling an active water crossing.
        branch = "seek ammo"
        Stats.Add("movingTicks")
    elseif objectiveOrder then
        local objectiveStart = Perf.Start()
        if Objectives.Move(self, transform, deltaTime, alive) or Objectives.Hunt(self, transform, deltaTime, alive) then
            branch = "objective"
            Stats.Add("movingTicks")
        else
            branch = "nothing" -- (no objective and no enemy known: it stands)
        end
        Perf.Stop("objectiveMove", objectiveStart) -- (TEST PERF: inside "movement"; its navigation also in "navigator")
    elseif goal then
        branch = "order"
        Navigator.NavigateTo(self, transform, goal, deltaTime, true, false, self.order)
        Stats.Add("movingTicks")
    else
        branch = "nothing"
    end
    -- Zero input can also mean a deliberate stop at the boundary or a steer that reached its exit.
    if not self.steer.moveDecision and not self.passive and not outside
        and mode ~= "owned" and not Melee.IsLocked(self) and not (mode == "hold" and self.combat and self.combat.targetVisible)
        and math.abs(move.forward) + math.abs(move.strafe) <= SWIM_IDLE_INPUT
        and (self.steer.water.swimming or Water.InWater(feet.x, feet.y, feet.z)) then
        if phys then
            phys.unwedgeBlocked = true
        end
        local escapeGoal = (self.nav and self.nav.goal) or goal or (self.bounds and self.bounds.lastInside) or feet
        Steering.Steer(self, transform, escapeGoal, deltaTime, true, false, nil)
        branch = "swim exit"
        Stats.Add("waterHoldEscapes")
    end
    local separationStart = Perf.Start()
    if self.steer.moveDecision ~= "boundaryHold" then
        self:ApplySeparation(transform, alive)
    end
    Perf.Stop("separation", separationStart)
    self:UpdateFall(transform, deltaTime)
    -- Periodic combat-area check (Bounds.SteerBack handled movement above when already outside).
    local boundsStart = Perf.Start()
    Bounds.Update(self, transform, deltaTime, false)
    Perf.Stop("bounds", boundsStart)
    local tailStart = Perf.Start()
    Water.Sample(self, self.steer.water, transform.trans, deltaTime) -- (the 0.25 s swim sample, after bounds)
    Steering.DoorStep(self, transform, deltaTime)
    Perf.Stop("waterDoors", tailStart)
    tailStart = Perf.Start()
    self:NoteIdle(transform, branch, mode, deltaTime, alive)
    Perf.Stop("idleReport", tailStart)
    -- (What it did this tick, for Heat's DEFENSE report.)
    self.lastBranch, self.lastActivity = branch, self.objective and self.objective.activity
    Perf.Stop("movement", start) -- objectives, navigation and steering
    start = Perf.Start()
    Combat.AfterMovement(self, soldier, deltaTime)
    Melee.ApplyInputLock(self, false)
    local steer = self.steer
    local doorJustActed = steer ~= nil and steer.doorActionAt ~= nil and Clock.now >= steer.doorActionAt
        and (Clock.now - steer.doorActionAt) < 0.35
    local sepYielded = self.separationYield ~= nil and Clock.now >= self.separationYield
        and (Clock.now - self.separationYield) < 0.35
    local meleeLocked = Melee ~= nil and Melee.IsLocked ~= nil and Melee.IsLocked(self) == true
    local buildBusy = Build ~= nil and Build.Busy ~= nil and Build.Busy(self) == true
    local unwedgeAllowed = not outside and mode ~= "owned" and mode ~= "hold"
        and not meleeLocked and not self.action.interact
        and not (self.revive and self.revive.started) and not buildBusy
        and not (steer and steer.water and (steer.water.swimming or steer.water.crossing))
        and not (self.nav and self.nav.doorExit ~= nil) and not doorJustActed
        and not (self.fall and ((self.fall.time or 0.0) > 0.3 or self.fall.airborneExit == true))
        and self.move.prone ~= true
    if not unwedgeAllowed then
        if Steering.CancelUnwedge then
            Steering.CancelUnwedge(self, false)
        end
    elseif Steering.CheckUnwedgeConflict then
        Steering.CheckUnwedgeConflict(self, transform)
    end
    self:ApplyPose(soldier, deltaTime)
    self:ApplyInput()
    if Steering.RecordExecutedMove then
        local validFootMove = unwedgeAllowed and not sepYielded
            and (steer == nil or (steer.trafficStuckStreak or 0) == 0)
        Steering.RecordExecutedMove(self, soldier, transform, deltaTime, validFootMove, true, unwedgeAllowed)
    end
    if phys then
        phys.unwedgeBlocked = false
    end
    Perf.Stop("inputPose", start)
end

-- Context-aware personal space (1.35 m doorways, 2.5 m streets, 3.2 m live fire lines) to stop urban clumping and
-- teammate line-of-fire blocking without jamming narrow doors.
function Bot:ApplySeparation(transform, alive)
    if self.action.interact or (self.revive and self.revive.started) or Build.Busy(self)
        or Melee.IsLocked(self)
        or self.move.prone or (self.cover and self.cover.active and self.cover.stay > 0)
        or self.order.kind == "stop" then
        return
    end
    local feet = transform.trans
    local space = LocalNav.SeparationRadius(self, feet)
    local pushX, pushZ, nearest, yieldAhead = LocalNav.ComputeSeparationPush(self, feet, space, alive)
    local f, r = transform.forward, transform.right
    local rowF, rowR = math.sqrt(f.x * f.x + f.z * f.z), math.sqrt(r.x * r.x + r.z * r.z)
    if (pushX == 0 and pushZ == 0) or rowF < 1e-3 or rowR < 1e-3 then
        return
    end
    local move = self.move
    local alongRight = -(pushX * r.x + pushZ * r.z) / rowR
    local alongForward = (pushX * f.x + pushZ * f.z) / rowF
    local strafeGain = space > 2.0 and 1.35 or 2.0
    move.strafe = math.clamp(move.strafe + alongRight * strafeGain, -1, 1)
    Stats.Add("separationTicks")
    if space > 2.0 then
        Stats.Add("navAntiClumpPushes")
    end
    self.separationYield = alongForward < 0 and yieldAhead and Clock.now or self.separationYield
    if alongForward < 0 and yieldAhead and nearest < 1.6 then
        if move.forward > 0 then
            move.forward = math.max(move.forward + alongForward * 2.0, 0) -- someone right in front: ease off
        end
        if nearest < 0.9 then
            move.forward = math.min(move.forward, -0.5) -- body to body: step back to make room (a sidestep alone does nothing in a doorway)
        end
        Stats.Add("separationYields")
    end
end

-- Idle report: a bot that hasn't moved 0.5 m in 6 s without an enemy in view - its branch, objective, combat / cover /
-- revive / path state. Counted per branch (idle_<branch>) and logged (capped).
local IDLE_SECONDS = 6.0
local IDLE_PROBE_FLAGS = bit32.bor(RayCastFlags.CheckDetailMesh, RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll,
    RayCastFlags.DontCheckCharacter, RayCastFlags.DontCheckPhantoms)

-- Near a live MCOM, what is around an idle bot: nearest teammate and enemy, whether it gave way in the last second, its
-- stuck streak, and a waist-high ray 1.5 m ahead (a wall or door the navmesh walks through).
local function surroundings(bot, transform, alive)
    local feet = transform.trans
    local mate, mateD, enemy, enemyD = nil, math.huge, nil, math.huge
    for _, other in ipairs(alive or {}) do
        if other.id ~= bot.player.id and not other.inVehicle then
            local d = math.sqrt((other.position.x - feet.x) ^ 2 + (other.position.z - feet.z) ^ 2)
            if other.team == bot.player.teamId then
                if d < mateD then
                    mate, mateD = other, d
                end
            elseif d < enemyD then
                enemy, enemyD = other, d
            end
        end
    end
    local f = transform.forward
    local fl = math.max(math.sqrt(f.x * f.x + f.z * f.z), 1e-3)
    local waist = feet + vector.create(0, 1.0, 0)
    local wall = RaycastManager:Raycast(waist, waist + vector.create(f.x / fl * 1.5, 0, f.z / fl * 1.5), IDLE_PROBE_FLAGS) ~= nil
    return string.format("; nearest teammate %s, enemy %s; gave way %s; stuck streak %d; wall 1.5 m ahead %s",
        mate and string.format("%.1f m", mateD) or "none", enemy and string.format("%.1f m%s", enemyD,
            bot.combat.targetId == enemy.id and " (its target, not visible)" or "") or "none",
        bot.separationYield and Clock.now - bot.separationYield < 1.0 and "yes" or "no",
        bot.steer and bot.steer.stuckStreak or 0, tostring(wall))
end

function Bot:NoteIdle(transform, branch, mode, deltaTime, alive)
    local feet = transform.trans
    local idle = self.idle
    if not idle or (idle.at.x - feet.x) ^ 2 + (idle.at.z - feet.z) ^ 2 > 0.25 or self.combat.targetVisible then
        self.idle = { at = feet, time = 0.0, reported = false }
        return
    end
    idle.time += deltaTime
    if idle.time < IDLE_SECONDS or idle.reported then
        return
    end
    idle.reported = true
    local key = branch:gsub("[^%w]", "")
    Stats.Add("idle_" .. key)
    local o, c, combat, nav, r = self.objective, self.cover, self.combat, self.nav, self.revive
    -- Within 15 m of a live MCOM: its own log cap (so spawn-exit idles don't use it up), and what is around it.
    local nearMcom, extra = nil, ""
    for _, m in ipairs(Mcoms.List()) do
        if m.enabled and (m.position.x - feet.x) ^ 2 + (m.position.z - feet.z) ^ 2 < 15 * 15 then
            nearMcom = m
        end
    end
    if nearMcom then
        Stats.Add("idleNearMcom")
        extra = surroundings(self, transform, alive) .. string.format("; MCOM [%.0f, %.0f] %.1f m away", nearMcom.position.x,
            nearMcom.position.z, math.sqrt((nearMcom.position.x - feet.x) ^ 2 + (nearMcom.position.z - feet.z) ^ 2))
    end
    Log.Limited(nearMcom and ("idle at mcom team" .. self.player.teamId) or "idle", string.format("%s IDLE %.0f s at [%.1f, %.1f, %.1f] (team %d): %s, combat mode %s; objective: %s / %s; lastSeen %.1f s%s, cover %s, revive %s, path %d waypoint(s) (at %d, failed %d, request %s, stuck %s), move fwd %.2f strafe %.2f, crouch %s",
        self.name, idle.time, feet.x, feet.y, feet.z, self.player.teamId, branch, tostring(mode), tostring(o and o.activity),
        tostring(o and o.why), combat.lastSeenTimer, combat.attackerTimer > 0 and ", shot at" or "",
        c and c.active and string.format("on (stay %.1f, duck %.1f, peek %.1f)", c.stay, c.duck, c.peek) or "off",
        r and string.format("%s %s", r.started and "running" or "walking", tostring(r.name)) or "none",
        nav and #nav.path or 0, nav and nav.index or 0, nav and nav.failed or 0, nav and nav.request ~= 0 and "pending" or "none",
        tostring(nav and nav.stuck), self.move.forward, self.move.strafe, tostring(self.wantCrouch)) .. extra)
end

-- Nothing going on this think: no enemy seen, heard or shooting at it, and no throw, revive, gear action, swim, window or
-- drop vault under way - only walking its order. A calm bot thinks every other time (BotManager); its last input
-- carries on in between.
function Bot:IsCalm()
    local combat, steer = self.combat, self.steer
    return combat ~= nil and steer ~= nil and not combat.targetVisible and combat.lastSeenTimer <= 0 and combat.attackerTimer <= 0
        and combat.suppression <= 0.1 and not (self.grenades and self.grenades.timer > 0) and not self.wireBackoff
        and not (self.supplies and self.supplies.action) and not (self.revive and self.revive.started)
        and not (self.objective and self.objective.rush and (self.objective.rush.hold or 0) > 0 and Clock.now - (self.objective.rush.holdAt or -1e9) <= 0.5)
        and not (self.bounds and self.bounds.outside)
        and not (self.antiTank and (self.antiTank.rocket or self.antiTank.lunge or self.antiTank.mine))
        and not Melee.IsLocked(self)
        and steer.windowTimer <= 0 and steer.dropVaultTimer <= 0 and (steer.vaultHoldTimer or 0) <= 0 and not steer.water.swimming and not self.passive
        and not (steer.phys and steer.phys.unwedge and steer.phys.unwedge.active)
        and not self.flight and not self.player.inVehicle
        and not (self.drive and (self.drive.phase == "driving" or self.drive.phase == "riding" or self.drive.phase == "manning"))
        and not self.buildTest and not self.vehicleTestDrive
end

-- Lets go of every key (the view stays where it is): the round's end screen, death, or going man-down.
function Bot:ReleaseInput()
    Melee.Clear(self, false)
    local move, action = self.move, self.action
    move.forward, move.strafe, move.turn, move.pitch, move.roll = 0, 0, 0, 0, 0
    move.sprint, move.jump, move.prone, move.parachute, move.crouch = false, false, false, false, false
    for key, value in pairs(action) do
        if type(value) == "boolean" then
            action[key] = false
        else
            action[key] = 0
        end
    end
    self.wantCrouch = false
    if Steering.CancelUnwedge then
        Steering.CancelUnwedge(self)
    end
    clearCombatInputState(self)
    if self.sentLevels and not self.inputReleased then
        -- Force a fresh EIAFire = 0 write on release transition even if cached state drifted.
        self.sentLevels[EntryInputActionEnum.EIAFire] = nil
    end
    self:ApplyInput()
    self.inputReleased = true
end

-- Falling, after the think's own input: open the parachute in a long drop and roll on landing. The fall speed is the
-- feet's height change; "ground" is a ray straight down.
--  - parachute: falling faster than 5 m/s for 0.6 s with no ground within 12 m - the key held 0.15 s, and once more
--    0.6 s later if still falling faster than 9 m/s;
--  - landing roll: 0.7 s into a fall at more than 9 m/s with ground within 3 m - the crouch key (not prone).
local FALL_FLAGS = bit32.bor(RayCastFlags.DontCheckWater, RayCastFlags.DontCheckRagdoll, RayCastFlags.DontCheckCharacter,
    RayCastFlags.DontCheckPhantoms)
function Bot:UpdateFall(transform, deltaTime)
    local fall = self.fall
    if not fall then
        fall = { prevY = nil, time = 0.0, press = 0.0, retry = 0.0, tried = false }
        self.fall = fall
    end
    if (self.airborne ~= nil or self.wasInAirVehicle == true) and not (self.player and self.player.inVehicle) then
        -- External ejection or exit from an aircraft: keep airborne guard active until ground contact is confirmed.
        self.airborne = nil
        self.wasInAirVehicle = nil
        fall.prevY = nil
        fall.airborneExit = true
        fall.contactTime = 0.0
        fall.groundedTime = 0.0
    end
    local feet = transform.trans
    local hadPrev = fall.prevY ~= nil
    local speed = (hadPrev and deltaTime > 1e-4) and (feet.y - fall.prevY) / deltaTime or 0.0
    fall.prevY = feet.y
    if speed >= -5.0 then
        fall.time = 0.0
        fall.press = 0.0
        fall.retry = 0.0
        if speed > -1.0 then
            fall.tried = false -- landed (or floating on the parachute)
        end
        if fall.airborneExit then
            if hadPrev and speed > AIRBORNE_LAND_CONTACT_MIN_SPEED then
                local slowFall = speed > -1.0
                local maxGroundDist = slowFall and AIRBORNE_LAND_GROUND_DIST or AIRBORNE_LAND_FOOT_DIST
                local maxGroundDistSq = slowFall and AIRBORNE_LAND_GROUND_DIST_SQ or AIRBORNE_LAND_FOOT_DIST_SQ
                local from = feet + vector.create(0, 0.2, 0)
                local nearGround = RaycastManager ~= nil and RaycastManager.RaycastHits ~= nil
                    and RaycastManager:RaycastHits(FALL_FLAGS, from, feet - vector.create(0, maxGroundDist, 0), 0.98) ~= false
                local onNavMesh = false
                if not nearGround and NavMesh and NavMesh.IsAvailable and NavMesh:IsAvailable() and NavMesh.Snap then
                    local snapped = NavMesh:Snap(feet)
                    if snapped then
                        local dx = snapped.x - feet.x
                        local dz = snapped.z - feet.z
                        onNavMesh = math.abs(snapped.y - feet.y) <= maxGroundDist
                            and (dx * dx + dz * dz) <= maxGroundDistSq
                    end
                end
                local inWater = slowFall and not nearGround and not onNavMesh and Water and Water.InWater
                    and Water.InWater(feet.x, feet.y, feet.z) == true
                if nearGround or onNavMesh or inWater then
                    fall.contactTime = (fall.contactTime or 0.0) + deltaTime
                    if fall.contactTime >= AIRBORNE_LAND_CONFIRM_TIME then
                        fall.airborneExit = false
                        fall.contactTime = 0.0
                        fall.groundedTime = 0.0
                    end
                else
                    fall.contactTime = 0.0
                end
                if fall.airborneExit then
                    if math.abs(speed) < AIRBORNE_LAND_MAX_SPEED then
                        fall.groundedTime = (fall.groundedTime or 0.0) + deltaTime
                        if fall.groundedTime >= AIRBORNE_LAND_SETTLE_TIME then
                            fall.airborneExit = false
                            fall.contactTime = 0.0
                            fall.groundedTime = 0.0
                        end
                    else
                        fall.groundedTime = 0.0
                    end
                end
            else
                fall.contactTime = 0.0
                fall.groundedTime = 0.0
            end
        end
        return
    end
    fall.contactTime = 0.0
    fall.groundedTime = 0.0
    fall.time += deltaTime
    local move = self.move
    local from = feet + vector.create(0, 0.2, 0)
    if fall.press > 0 then
        fall.press -= deltaTime
        move.parachute = true
    end
    if not fall.tried and fall.time > 0.6
        and RaycastManager:RaycastHits(FALL_FLAGS, from, feet - vector.create(0, 12.0, 0), 0.98) == false then -- (RaycastHitsMaskUnsafe's < 0.98)
        move.parachute = true
        fall.press, fall.retry, fall.tried = 0.15, 0.6, true
        Stats.Add("parachutes")
        Log.Limited("parachute", string.format("%s falling at %.1f m/s with no ground within 12 m - parachute pressed", self.name, -speed))
    end
    if fall.tried and fall.retry > 0 then
        fall.retry -= deltaTime
        if fall.retry <= 0 and speed < -9.0 then
            fall.press = 0.15 -- still free-falling: press again once
        end
    end
    -- (Only after a real drop: short "falls" are the bots' own vault jumps.)
    if fall.time > 0.7 and speed < -9.0 and RaycastManager:RaycastHits(FALL_FLAGS, from, feet - vector.create(0, 3.0, 0), 0.98) ~= false then
        move.crouch = true
        move.prone = false
        Stats.Add("landingRollTicks")
    end
end

-- Sustained crouch through the game's pose setter every 0.25 s - a held crouch button turns into prone in BFV.
function Bot:ApplyPose(soldier, deltaTime)
    if Melee.IsLocked(self) then
        return
    end
    self.reviveStandWindow = (self.reviveStandWindow or 0) - deltaTime
    self.lastReviveStandWindow = math.max(self.reviveStandWindow, 0.0)
    local u = self.steer and self.steer.phys and self.steer.phys.unwedge
    if u and u.wantPoseEdge then
        u.wantPoseEdge = false
        self.poseTimer = 0.0
    end
    self.poseTimer -= deltaTime
    if self.poseTimer > 0 then
        return
    end
    self.poseTimer = 0.25
    -- Never while prone is held; crouch only from standing, stand only from a crouch.
    if self.move.prone then
        return
    end
    local pose = soldier.pose
    -- Stand up after a revive (a revived soldier comes back prone): only in the seconds after leaving man-down
    -- (BotManager sets the window) - forcing Stand at any other time cuts into the engine's own movement states.
    if pose == CharacterPoseType.CharacterPoseType_Prone and self.reviveStandWindow > 0 then
        soldier:SetPose(CharacterPoseType.CharacterPoseType_Stand, true, true)
        self.reviveStandWindow = 0
        Stats.Add("stoodUpAfterRevive")
        return
    end
    if self.wantCrouch and pose == CharacterPoseType.CharacterPoseType_Stand then
        soldier:SetPose(CharacterPoseType.CharacterPoseType_Crouch, true, true)
    elseif not self.wantCrouch and pose == CharacterPoseType.CharacterPoseType_Crouch then
        soldier:SetPose(CharacterPoseType.CharacterPoseType_Stand, true, true)
    end
end

-- bot.move and the view into the EntryInput, as a human's keys send them; the view is the authoritative aim.
-- One input level, sent to the game only when it changed (the EntryInput keeps it; the calls are costly).
function Bot:SetLevel(action, value)
    local sent = self.sentLevels
    if sent[action] ~= value then
        sent[action] = value
        self.input:SetLevel(action, value)
    end
end

function Bot:ApplyInput()
    if self.inputReleased then
        return
    end
    local input, move = self.input, self.move
    if not self.sentLevels then
        self.sentLevels = {}
    end
    self:SetLevel(EntryInputActionEnum.EIAThrottle, move.forward)
    -- Back sends EIABrake with throttle -1, as a human's key does: a vehicle reverses on the brake, not on throttle alone.
    self:SetLevel(EntryInputActionEnum.EIABrake, move.forward < 0 and -move.forward or 0)
    self:SetLevel(EntryInputActionEnum.EIAStrafe, move.strafe)
    -- A vehicle's steering: ground vehicles steer with EIAYaw (Movement/Driving.lua).
    self:SetLevel(EntryInputActionEnum.EIAYaw, move.turn)
    self:SetLevel(EntryInputActionEnum.EIAPitch, move.pitch or 0)
    self:SetLevel(EntryInputActionEnum.EIARoll, move.roll or 0)
    local sprint = move.sprint and 1 or 0
    self:SetLevel(EntryInputActionEnum.EIASprint, sprint)
    self:SetLevel(EntryInputActionEnum.EIABreathControl, sprint)
    local jump = move.jump and 1 or 0
    self:SetLevel(EntryInputActionEnum.EIAJump, jump)
    self:SetLevel(EntryInputActionEnum.EIAVault, jump)
    self:SetLevel(EntryInputActionEnum.EIAToggleParachute, (move.jump or move.parachute) and 1 or 0)
    -- Prone is held through its button; a sustained crouch goes through ApplyPose. The crouch key (EIAClutch) is only
    -- the landing roll's short press.
    self:SetLevel(EntryInputActionEnum.EIAProne, move.prone and 1 or 0)
    self:SetLevel(EntryInputActionEnum.EIAClutch, move.crouch and 1 or 0)
    local action = self.action
    self:SetLevel(EntryInputActionEnum.EIAFire, action.fire and 1 or 0)
    -- Aim down sights: the server zooms from input.zoomLevel; the EIAZoom button alone does nothing there.
    self:SetLevel(EntryInputActionEnum.EIAZoom, action.zoom and 1 or 0)
    local zoom = action.zoom and 1 or 0
    if self.sentZoom ~= zoom then
        self.sentZoom = zoom
        input.zoomLevel = zoom
    end
    self:SetLevel(EntryInputActionEnum.EIAReload, action.reload and 1 or 0)
    self:SetLevel(EntryInputActionEnum.EIAMeleeAttack, action.melee and 1 or 0)
    -- The grenade key: the game takes the grenade-slot gadget out and throws it along the view.
    self:SetLevel(EntryInputActionEnum.EIAThrowGrenade, action.throwGrenade and 1 or 0)
    -- The slot-2 gadget (pouch / crate) and a soldier's own med pouch.
    self:SetLevel(EntryInputActionEnum.EIADynamicGadget1, action.gadget1 and 1 or 0)
    self:SetLevel(EntryInputActionEnum.EIADynamicGadget2, action.gadget2 and 1 or 0)
    self:SetLevel(EntryInputActionEnum.EIAMedPouch, action.medPouch and 1 or 0)
    -- Vehicle countermeasure pulse and hold-to-self-repair (X): both EIAFireCountermeasure, the Action of the
    -- InputQueryEntity in Gameplay/Vehicles/Prefabs/PF_VEH_SelfRepair_Refactor (0x5048b09c).
    local cmEIA = EntryInputActionEnum.EIAFireCountermeasure
    if cmEIA then
        self:SetLevel(cmEIA, (action.countermeasure or action.selfRepair) and 1 or 0)
    end
    self:SetLevel(EntryInputActionEnum.EIAToolbox, action.toolbox and 1 or 0)
    -- An MCOM's arm / defuse reads EIAInteract alone.
    self:SetLevel(EntryInputActionEnum.EIAInteract, action.interact and 1 or 0)
    self:SetLevel(EntryInputActionEnum.EIASelectWeapon1, action.selectWeapon == 1 and 1 or 0)
    self:SetLevel(EntryInputActionEnum.EIASelectWeapon2, action.selectWeapon == 2 and 1 or 0)
    -- (Plane bomb/rocket racks can sit on weapon slots 3, 4, or 5 depending on loadout/specialization.)
    self:SetLevel(EntryInputActionEnum.EIASelectWeapon3, action.selectWeapon == 3 and 1 or 0)
    if EntryInputActionEnum.EIASelectWeapon4 then
        self:SetLevel(EntryInputActionEnum.EIASelectWeapon4, action.selectWeapon == 4 and 1 or 0)
    end
    if EntryInputActionEnum.EIASelectWeapon5 then
        self:SetLevel(EntryInputActionEnum.EIASelectWeapon5, action.selectWeapon == 5 and 1 or 0)
    end
    if action.fire then
        Stats.Add("fireTicks")
    end
    if self.steer then
        input.authoritativeAimingYaw = self.steer.viewYaw
        input.authoritativeAimingPitch = self.steer.viewPitch
    end
    -- In a vehicle seat, no soldier view: the gun follows the vehicle aim (input:SetVehicleAim) alone; with the view
    -- also sent, vehicle guns don't aim.
    local seated = (self.drive ~= nil and self.drive.phase ~= "walking" and self.drive.phase ~= "swimming") or self.flight ~= nil
    local flags = seated and 0 or EntryInputFlags.AuthoritativeAiming
    if self.sentFlags ~= flags then
        self.sentFlags = flags
        input.flags = flags
    end
    if move.jump then
        Stats.Add("jumps")
    end
end

return Bot
