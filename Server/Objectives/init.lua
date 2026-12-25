-- Objective play: what a bot does with nobody to fight - the mode's objectives (flags, MCOMs, sectors, towers ...).
-- Per tick: BeginTick once, then per bot Think before combat (returns where it heads), Commit when an enemy is in
-- view (keep at the objective anyway), and Move when combat leaves the bot to its order.

local Clock = require('../Clock')
local Stats = require('../Stats')
local Log = require('../Log')
local Perception = require('../Combat/Perception')
local Vehicles = require('../Vehicles')
local Navigator = require('../Movement/Navigator')
local Steering = require('../Movement/Steering')
local BadGoals = require('../Movement/BadGoals')
local Water = require('../Movement/Water')
local GameMode = require('GameMode')
local Points = require('Points')
local Mcoms = require('Mcoms')
local Director = require('Director')
local Conquest = require('Conquest')
local Rush = require('Rush')
local Airborne = require('Airborne')
local Outpost = require('Outpost')
local Fortify = require('Fortify')
local RepairVehicles = require('RepairVehicles')
local FinalStand = require('FinalStand')
local SquadLead = require('SquadLead')
local Sectors = require('Sectors')
local Reinforcements = require('Reinforcements')

local Objectives = {}

local HUNT_WATER_DEEP = 1.4 -- m water depth matching Water.IsDeep (EnterSwimStateDepth)
local HUNT_WATER_SUBMERGED = 0.8 -- m below water surface before Water.InWater depth check
local HUNT_WATER_MAX_DEPTH = 8.0 -- m vertical cap matching Water.IsDeep
local HUNT_WATER_MAX_FEET = 6.0 -- m vertical cap matching Water.InWater

-- This tick's counts: assigned[team][flagKey] bots going for a flag, insideByTeam[flagKey][team] of them inside it.
-- relief[flagKey] counts defenders, incoming[playerId] tracks contributors still on the way.
local function newTick()
    return { assigned = {}, insideByTeam = {}, botsById = {}, relief = {}, incoming = {}, localHelp = {} }
end

local tick = newTick()

function Objectives.OnLevelLoaded()
    GameMode.SetFrontlinesPlantPhase(false)
    tick = newTick()
    Points.Reset()
    Mcoms.Reset()
    Director.Reset()
    Conquest.Reset()
    Rush.Reset()
    Airborne.Reset()
    Outpost.Reset()
    Fortify.Reset()
    RepairVehicles.Reset()
    FinalStand.Reset()
    SquadLead.Reset()
    Reinforcements.Reset()
end

-- The flag modes (Conquest, Breakthrough, Domination, Frontlines flag phase): Fortify and Director run here.
local function flagMode()
    return not GameMode.HasPlantObjectives() and not GameMode.IsOutpost()
        and not GameMode.IsFinalStand() and GameMode.Current() ~= "TeamDeathMatch"
end

-- True while the bot is actively holding interact on an MCOM, Airborne gun, or Outpost tower interaction.
function Objectives.IsHoldingInteract(bot)
    local o = bot and bot.objective
    if not o then
        return false
    end
    if GameMode.HasPlantObjectives() and o.rush and o.rush.hold > 0 and o.rush.key ~= nil and (Clock.now - (o.rush.holdAt or 0)) < 0.5 then
        return true
    end
    if GameMode.IsAirborne() and o.carrierHolding and o.carrierHoldAt ~= nil and (Clock.now - o.carrierHoldAt) < 0.5 then
        return true
    end
    if GameMode.IsOutpost() and Outpost.IsHoldingInteract(bot) then
        return true
    end
    return false
end

-- Cancels any pending Rush/Cover push path owned by `bot` (called on bot removal and level unload).
function Objectives.StopPushing(bot)
    Rush.StopPushing(bot)
end

-- Per-life objective state (bot.objective). previous: the last life's, preserving only cross-life strategic draws while
-- resetting all per-life transient fields and cancelling any pending Rush push path request.
function Objectives.NewState(previous)
    local rush = Rush.NewState()
    if previous and previous.rush then
        local push = previous.rush.push
        if push and push.request and push.request ~= 0 then
            NavMesh:CancelPath(push.request)
            push.request = 0
        end
        previous.rush.push = nil
        rush.split = previous.rush.split
        rush.role = previous.rush.role
        rush.ringBearing = previous.rush.ringBearing
        rush.ringRadius = previous.rush.ringRadius
    end
    return {
        flag = Conquest.NewState(),
        rush = rush,
        point = nil,            -- the flag chosen this tick (Points entry) or nil
        escort = nil,
        roleAssigned = previous and previous.roleAssigned or false,
        defenderRole = previous and previous.defenderRole or false, -- garrison role (a fifth of the bots; the director's guards once it runs)
        directorKey = previous and previous.directorKey or nil,
        directorRole = previous and previous.directorRole or 0,
        directorBest = math.huge,
        directorProgressAt = Clock.now,
        retreating = false, retreatTimer = 0.0, retreatPickTimer = 0.0, retreatTo = nil,
        outside = false, outsideTimer = 0.0,
        rushCommitting = false,
        sweepPhase = previous and previous.sweepPhase or nil,
        guardRadius = previous and previous.guardRadius or nil,
        pressRadius = previous and previous.pressRadius or nil,
        why = "starting",       -- why it goes where it goes, for !bots objectives
        activity = "",          -- what it is doing there
    }
end

-- Once per simulation tick, before the bots think. alive: this tick's soldier snapshot (cheaper than asking the game).
function Objectives.BeginTick(bots, deltaTime, alive)
    Points.Update(deltaTime)
    -- Frontlines: its objectives are read all round; the end phase is on while a team may arm one.
    if GameMode.IsFrontlines() then
        Mcoms.Update(deltaTime)
        local arming = Mcoms.ArmingTeam()
        if (arming ~= 0) ~= GameMode.HasPlantObjectives() then
            Stats.Add(arming ~= 0 and "frontlinesPlantPhases" or "frontlinesPlantPhaseEnds")
            Log.Info(arming ~= 0 and string.format("frontlines: the plant phase - team %d may arm the objectives", arming)
                or "frontlines: the plant phase is over")
            if arming ~= 0 then
                Fortify.Reset()
            end
        end
        GameMode.SetFrontlinesPlantPhase(arming ~= 0)
    end
    tick.alive = alive
    table.clear(tick.botsById)
    table.clear(tick.relief)
    table.clear(tick.incoming)
    table.clear(tick.localHelp)
    local plantMode = GameMode.HasPlantObjectives()
    if plantMode and not GameMode.IsFrontlines() then -- (Frontlines read them above)
        Mcoms.Update(deltaTime)
    end
    if GameMode.IsAirborne() then
        Airborne.Update(deltaTime, alive)
    elseif GameMode.IsOutpost() then
        Outpost.Update(deltaTime, alive)
    elseif GameMode.IsFinalStand() then
        FinalStand.Update(deltaTime)
    elseif flagMode() then
        for _, bot in ipairs(bots) do
            tick.botsById[bot.player.id] = bot
        end
        Fortify.Update(deltaTime, alive, tick.botsById)
    end
    local assigned, insideByTeam = { {}, {} }, {}
    for _, bot in ipairs(bots) do
        local o = bot.objective
        local team = bot.player.teamId
        local key = o and o.flag.key
        -- (Crews count too, or a driver's own flag would count -1.)
        if key and assigned[team] and (Perception.Find(alive, bot.player.id) or Vehicles.CrewPosition(bot)) then
            assigned[team][key] = (assigned[team][key] or 0) + 1
            local p = Points.Get(key)
            if p and Points.IsInside(p, bot.player) then
                insideByTeam[key] = insideByTeam[key] or { 0, 0 }
                insideByTeam[key][team] += 1
            end
        end
    end
    tick.assigned, tick.insideByTeam = assigned, insideByTeam
    tick.reinf = Reinforcements
    -- Update squad reinforcements before Director so live bot/human smoke, artillery, and V-1 call-ins
    -- immediately inform the team commander and infantry combined-arms surge on the same tick.
    Reinforcements.Update(bots, deltaTime, alive, SquadLead)
    if flagMode() then -- (the flag director: Conquest and the sector flag phases only)
        Director.Update(bots, deltaTime, alive, Reinforcements, Conquest.ReachableAnchor)
    end
end

-- Before combat: the retreat check and the flag choice. Returns where the bot heads (Targeting hears gunfire toward it
-- further), or nil.
function Objectives.Think(bot, transform, deltaTime)
    local o = bot.objective
    Sectors.NoteRetreat(bot, deltaTime)
    -- Airborne: its guns and bombs only (its A-D capture points are the guns' markers, not flags to take).
    if GameMode.IsAirborne() then
        o.point = nil
        o.escort = nil
        return Airborne.Hint(bot, transform)
    end
    -- Outpost: its towers only (its A-D capture points are the towers' markers, built - not taken by standing on them).
    if GameMode.IsOutpost() then
        o.point = nil
        o.escort = nil
        return Outpost.Hint(bot)
    end
    if GameMode.IsRushLike() then
        o.point = nil
        o.escort = nil
        return Rush.Hint(bot, transform)
    end
    -- In a human-led squad: the leader's flag, else with the leader (SquadLead; not in the plant modes or Final Stand).
    local leaderGoal = nil
    if not GameMode.HasPlantObjectives() and not GameMode.IsFinalStand() then
        leaderGoal = SquadLead.Think(bot, Reinforcements)
    else
        o.escort = nil
    end
    if o.escort then
        Conquest.ClearFlag(bot, tick)
        o.point = nil
        return leaderGoal
    end
    if not flagMode() then
        o.point = nil
        Conquest.ClearFlag(bot, tick)
        return nil
    end
    o.point = Conquest.Choose(bot, transform.trans, deltaTime, tick)
    local station = Fortify.Hint(bot)
    if station then
        return station
    end
    return o.point and Conquest.Hint(bot, o.point) or nil
end

-- Combat owns the bot this tick. True when the objective takes it over anyway (keep arming / defusing, building),
-- then the fight's trigger, sights and stance are let go. A defender with its objective armed within 120 m defuses first.
function Objectives.Commit(bot, transform, deltaTime, alive)
    local combat = bot.combat
    -- Outpost: a bot at its tower job (building, or holding a plant / defuse / upgrade) keeps at it with an enemy in view.
    if GameMode.IsOutpost() then
        local enemy = combat.targetVisible and Perception.Find(alive, combat.targetId) or nil
        if not Outpost.Commit(bot, transform, enemy) then
            return false
        end
        local move, action = bot.move, bot.action
        move.forward, move.strafe, move.sprint, move.prone = 0, 0, false, false
        action.fire, action.zoom, action.reload = false, false, false
        bot.wantCrouch = false
        local taken = Outpost.Move(bot, transform, deltaTime)
        if taken and enemy then
            Stats.Add("outpostCommitTicks")
        end
        return taken
    end
    -- Flag modes: a bot building a station by a held flag keeps at it while the enemy in view is far (Fortify.Commit).
    if flagMode() then
        local enemy = combat.targetVisible and Perception.Find(alive, combat.targetId) or nil
        if not Fortify.Commit(bot, transform, enemy) then
            return false
        end
        local move, action = bot.move, bot.action
        move.forward, move.strafe, move.sprint, move.prone = 0, 0, false, false
        action.fire, action.zoom, action.reload = false, false, false
        bot.wantCrouch = false
        local taken = Fortify.Move(bot, transform, deltaTime)
        if taken then
            Stats.Add("fortifyCommitTicks")
        end
        return taken
    end
    if not GameMode.HasPlantObjectives() then
        return false
    end
    local enemy = combat.targetVisible and Perception.Find(alive, combat.targetId) or nil
    local holdingInteract = Objectives.IsHoldingInteract(bot)
    if GameMode.IsAirborne() then
        -- (As Rush below, with Airborne's rules for who goes in; also keep active interact holds unbroken.)
        if enemy then
            if not Airborne.Commit(bot, transform, enemy) then
                return false
            end
        elseif not holdingInteract and not Mcoms.NearestArmedOwn(bot.player.teamId, transform.trans, 120) then
            return false
        else
            combat.lastSeenTimer = 0
        end
        local move, action = bot.move, bot.action
        local forward, strafe, sprint, prone = move.forward, move.strafe, move.sprint, move.prone
        local fire, zoom, reload, crouch = action.fire, action.zoom, action.reload, bot.wantCrouch
        move.forward, move.strafe, move.sprint, move.prone = 0, 0, false, false
        action.fire, action.zoom, action.reload = false, false, false
        bot.wantCrouch = false
        local taken = Airborne.Move(bot, transform, deltaTime, alive)
        if taken and enemy then
            Stats.Add("airborneCommitTicks")
        elseif not taken then
            -- (Not taken: the fight's input for this tick - reload, zoom, crouch - goes back.)
            move.forward, move.strafe, move.sprint, move.prone = forward, strafe, sprint, prone
            action.fire, action.zoom, action.reload = fire, zoom, reload
            bot.wantCrouch = crouch
        end
        return taken
    end
    -- (A bot that yields the button still enters the MCOM task, as a guard.)
    if enemy then
        if not Rush.Commit(bot, transform, enemy) then
            return false
        end
    elseif not holdingInteract and not Mcoms.NearestArmedOwn(bot.player.teamId, transform.trans, 120) then
        return false
    else
        combat.lastSeenTimer = 0 -- (holding interact or an armed own objective within 120 m: nothing is watched)
    end
    -- Clear the fight's input for the MCOM task; put it back if the task doesn't take the bot.
    local move, action = bot.move, bot.action
    local forward, strafe, sprint, prone = move.forward, move.strafe, move.sprint, move.prone
    local fire, zoom, reload, crouch = action.fire, action.zoom, action.reload, bot.wantCrouch
    move.forward, move.strafe, move.sprint, move.prone = 0, 0, false, false
    action.fire, action.zoom, action.reload = false, false, false
    bot.wantCrouch = false
    local taken
    if enemy or holdingInteract then
        taken = Rush.Update(bot, transform, deltaTime, alive)
        if taken and enemy then
            Stats.Add("mcomCommitTicks")
        end
    else
        taken = Rush.DefuseFirst(bot, transform, deltaTime, alive)
    end
    if not taken then
        move.forward, move.strafe, move.sprint, move.prone = forward, strafe, sprint, prone
        action.fire, action.zoom, action.reload = fire, zoom, reload
        bot.wantCrouch = crouch
    end
    return taken
end

-- Nothing to fight: the objective moves the bot this tick. False when there is no objective (the caller hunts / roams).
function Objectives.Move(bot, transform, deltaTime, alive)
    local o = bot.objective
    o.activity = ""
    if GameMode.IsAirborne() then
        if Airborne.Move(bot, transform, deltaTime, alive) then
            Stats.Add("objectiveTicks")
            return true
        end
        return false
    end
    if GameMode.IsOutpost() then
        if Outpost.Move(bot, transform, deltaTime) then
            Stats.Add("objectiveTicks")
            return true
        end
        return false
    end
    if GameMode.IsRushLike() then
        o.point = nil
        o.escort = nil
        if o.rushCommitting then
            o.rushCommitting = false
        end
        -- (The armed own objective - Rush.DefuseFirst - has already had its turn this tick: Objectives.Commit.)
        return Rush.Update(bot, transform, deltaTime, alive)
    elseif GameMode.HasSectors() and Sectors.UpdateRetreat(bot, transform, deltaTime) then
        RepairVehicles.Release(bot)
        return true
    end
    if SquadLead.Move(bot, transform, deltaTime, Navigator, Steering) then
        RepairVehicles.Release(bot)
        Stats.Add("objectiveTicks")
        return true
    end
    if GameMode.IsFinalStand() and FinalStand.Move(bot, transform, deltaTime, Navigator) then
        RepairVehicles.Release(bot)
        Stats.Add("objectiveTicks")
        return true
    end
    if not GameMode.IsFinalStand() and RepairVehicles.Move(bot, transform, deltaTime) then
        Stats.Add("objectiveTicks")
        return true
    end
    if flagMode() and Fortify.Move(bot, transform, deltaTime) then
        Stats.Add("objectiveTicks")
        return true
    end
    if o.point then
        Conquest.Move(bot, transform, o.point, deltaTime, tick)
        Stats.Add("objectiveTicks")
        return true
    end
    return false
end

local function canHuntPosition(pos, team)
    if Game and Game.IsOutsideCombatArea and team ~= nil and Game:IsOutsideCombatArea(pos, team) then
        return false
    end
    if NavMesh and NavMesh.GetWaterSurface then
        local surface = NavMesh:GetWaterSurface(pos)
        if surface ~= nil then
            local under = surface - pos.y
            if under >= HUNT_WATER_DEEP and under < HUNT_WATER_MAX_DEPTH then
                return false
            end
            if under > HUNT_WATER_SUBMERGED and under < HUNT_WATER_MAX_FEET
                and RaycastManager and RaycastManager.Raycast and Water and Water.InWater
                and Water.InWater(pos.x, pos.y, pos.z) then
                return false
            end
        end
    end
    return true
end

-- No objective: hunt the nearest enemy on a navmesh path. True when there was one.
function Objectives.Hunt(bot, transform, deltaTime, alive)
    local enemy = Perception.Find(alive, bot.combat.targetId)
    if not enemy then
        return false
    end
    local enemyName = tostring(enemy.player and enemy.player.name)
    local team = bot.player and bot.player.teamId
    if not canHuntPosition(enemy.position, team) then
        bot.objective.activity = string.format("holding - %s is outside bounds or in deep water", enemyName)
        return false
    end
    bot.objective.why = "no objective - hunting the nearest enemy"
    bot.objective.activity = string.format("hunting %s", enemyName)
    -- (Not up onto a roof its paths just said it can't reach: it holds where it is.)
    if BadGoals.TargetUnreachable and BadGoals.TargetUnreachable(bot, enemy.position) then
        bot.objective.activity = string.format("holding - %s stands where no path reaches", enemyName)
        return true
    end
    Stats.Add("huntTicks")
    Navigator.NavigateTo(bot, transform, enemy.position, deltaTime, true, true, "hunt")
    return true
end

return Objectives
