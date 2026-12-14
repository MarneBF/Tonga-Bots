-- Tonga-Bots: server bots that play like people, on TONGA's VU-style Lua API. This file wires up the events.
-- BotManager keeps the bot list and ticks it, BotSpawner picks kits and spawns, Bot is one bot's input and state;
-- Combat/, Movement/ and Objectives/ hold the brain.

local Log = require('Log')
local BotManager = require('BotManager')
local BotSpawner = require('BotSpawner')
local Combat = require('Combat/Combat')
local Objectives = require('Objectives')
local TestRotation = require('TestRotation')
local Water = require('Movement/Water')
local Doors = require('Movement/Doors')
local Windows = require('Movement/Windows')
local Perf = require('Perf')
local WindowTest = require('WindowTest')
local VehicleTest = require('VehicleTest')
local BuildTest = require('BuildTest')
local StationRaidTest = require('StationRaidTest')
local Supplies = require('Supplies')
local Vehicles = require('Vehicles')
local Driving = require('Movement/Driving')
local Flying = require('Movement/Flying')
local PlaneRecorder = require('PlaneRecorder')
local VehicleTraps = require('Movement/VehicleTraps')
local VehicleRepair = require('Movement/VehicleRepair')
local TankDeploys = require('TankDeploys')
local TankGun = require('Combat/TankGun')
local BadGoals = require('Movement/BadGoals')
local Navigator = require('Movement/Navigator')
local Routes = require('Movement/Routes')
local Steering = require('Movement/Steering')
local Perception = require('Combat/Perception')
local DeathLog = require('DeathLog')
local SquadLead = require('Objectives/SquadLead')

-- Where bot crews' shells land (TONGA's Health:WorldDamage: damage to anything but a soldier, with its position).
Events:Subscribe("Health:WorldDamage", TankGun.OnWorldDamage)
-- (And where bot pilots' bombs land.)
Events:Subscribe("Health:WorldDamage", Flying.OnWorldDamage)
-- Bots' hits on armour (TONGA's Vehicle:Damage).
local ArmourHits = require('Combat/ArmourHits')
ArmourHits.Install(BotManager.GetBot)
Events:Subscribe("Vehicle:Damage", ArmourHits.OnVehicleDamage)
-- (And what hit a bot's plane, for its loss line.)
Events:Subscribe("Vehicle:Damage", Flying.OnVehicleDamage)
-- Vehicle self-repair & smoke/quick-repair damage tracker.
Events:Subscribe("Vehicle:Damage", VehicleRepair.OnVehicleDamage)

-- Counts bots' real bullet hits for TEST SUMMARY and tells a bot who shot it; the damage stays the game's own.
Combat.InstallHooks(BotManager.GetBot)
-- Supplies asks a teammate bot's own low-ammo state.
Supplies.Install(BotManager.GetBot)
-- Airborne leaves a loose bomb to a human attacker near it (who is one of ours).
require('Objectives/Airborne').Install(BotManager.GetBot)
-- Outpost gives tower jobs to bots only.
require('Objectives/Outpost').Install(BotManager.GetBot)

-- The brain runs at the start of each simulation tick (PreSim), where TONGA feeds bot input, so what a bot decides
-- is used in that same tick.
Events:Subscribe("UpdateManager:Update", function(deltaTime, pass)
    if pass == UpdatePass.UpdatePass_PreSim then
        local total = Perf.Start()
        local start = Perf.Start()
        Doors.Update(deltaTime)
        Perf.Stop("doors", start)
        start = Perf.Start()
        Windows.Update(deltaTime)
        Perf.Stop("windows", start)
        start = Perf.Start()
        Vehicles.Update(deltaTime)
        VehicleTraps.Update(deltaTime)
        TankDeploys.Update(deltaTime)
        PlaneRecorder.Update(deltaTime)
        Perf.Stop("vehicles", start)
        BotManager.OnEngineUpdate(deltaTime)
        TestRotation.Update(deltaTime)
        WindowTest.Update(deltaTime)
        VehicleTest.Update(deltaTime)
        BuildTest.Update(deltaTime)
        StationRaidTest.Update(deltaTime)
        Perf.Stop("total", total)
        Perf.EndTick(deltaTime, #BotManager.GetBots())
    end
end)

Events:Subscribe("Level:Loaded", function()
    BotManager.OnLevelLoaded()
    BotSpawner.OnLevelLoaded()
    Objectives.OnLevelLoaded()
    Water.Reset()
    Doors.Reset()
    Windows.Reset()
    Supplies.OnLevelLoaded()
    Vehicles.Reset()
    Driving.Reset()
    VehicleTraps.Reset()
    VehicleRepair.Reset()
    TankDeploys.Reset()
    TankGun.Reset()
    ArmourHits.Reset()
    BadGoals.Reset()
    Navigator.ResetMarks()
    Routes.Reset()
    Steering.ResetLevel()
    Perception.ResetLast()
    WindowTest.Reset()
    VehicleTest.Reset()
    BuildTest.Reset()
    StationRaidTest.Reset()
    TestRotation.OnLevelLoaded()
    SquadLead.Reset()
end)

-- The round's end screen: bots hold still until the next round (TONGA's Server:RoundOver / Server:RoundReset).
Events:Subscribe("Server:RoundOver", function()
    BotManager.SetRoundOver(true)
    TestRotation.OnRoundOver()
end)

Events:Subscribe("Server:RoundReset", function()
    BotManager.SetRoundOver(false)
end)

-- Where each side dies and who killed it (DeathLog.lua).
DeathLog.Install(BotManager.GetBot)
local function releaseBotInput(player)
    local bot = BotManager.GetBot(player)
    if bot then
        bot:ReleaseInput(true)
    end
end

Events:Subscribe("Player:Killed", function(victim, ...)
    releaseBotInput(victim)
    DeathLog.OnKilled(victim, ...)
end)

Events:Subscribe("Player:Created", function(player)
    BotManager.OnPlayerCreated(player)
end)

NetEvents:Subscribe("TongaBots:Loaded", function(player)
    BotManager.OnClientLoaded(player)
end)

-- A human squad leader's order on a flag (TONGA's Player:SquadOrder; Objectives/SquadLead.lua).
Events:Subscribe("Player:SquadOrder", SquadLead.OnSquadOrder)

-- (Older TONGA builds never fire it; a player then counts from their first spawn.)
Events:Subscribe("Player:LevelLoaded", function(player)
    BotManager.OnClientLoaded(player, "the server says it loaded the level")
end)

Events:Subscribe("Player:Left", function(player)
    BotManager.OnPlayerLeft(player)
end)

Events:Subscribe("Extension:Unloading", function()
    BotManager.RemoveAll()
end)

-- `!bots ...` chat commands and the settings saved by them (Commands.lua, Report.lua).
require('Report').Install(BotManager)
require('Commands').Install(BotManager)

Log.Notice("loaded")
