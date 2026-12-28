-- Bot tanks and planes from the vehicle spawners, deployed the way a human does: crew kit, select a spawner and bundle,
-- wait for spawner.vehicleReady, SpawnInVehicle, then Driving/Flying adopts it. Up to TANKS_PER_TEAM bot tanks a team.
-- A spawner that refuses a team is skipped for that team for 60 s; with nothing to deploy, the team pauses 20 s.

local Behavior = require('Behavior')
local Clock = require('Clock')
local Log = require('Log')
local Stats = require('Stats')
local GameMode = require('Objectives/GameMode')
local Vehicles = require('Vehicles')
local Driving = require('Movement/Driving')
local Flying = require('Movement/Flying')
local TankGun = require('Combat/TankGun')
local ServerRules = require('ServerRules')
local Loadout = require('Loadout')

local TankDeploys = {}

local TANKS_PER_TEAM = 3
-- Sector modes expose every sector's plane spawners at once without a per-sector pilot limit.
local SECTOR_PLANE_LIMIT = 3 -- Breakthrough / Frontlines / Rush pilot slots per team, including humans
local planeSlotsByTeam = { [1] = 0, [2] = 0 }

local PILOT_KITS = { "Gameplay/Kits/GERPilot", "Gameplay/Kits/UKPilot", "Gameplay/Kits/JPNPilot", "Gameplay/Kits/USPacificPilot" }
local READY_TIMEOUT = 14.0 -- (then the team's deploys pause 20 s)
local MIN_WAIT = 4.0       -- (clients stream the bundle before the vehicle appears)
local SCAN = 5.0

-- (Fixed-gun tanks and squad call-ins: fixed guns aim by turning the hull and wedge in streets.)
local NO_BOT = { "StugIV", "ChurchillGC", "ChurchillGunCarrier", "Archer", "Sturmtiger", "GrilleH", "Hummel", "Bishop",
    "ChurchillCrocodile", "Sherman_Calliope" }
-- Mobile AA tanks: deployed conditionally only when enemy aircraft are active, capped at AA_TANKS_PER_TEAM per team.
local AA_TANKS = { "Vehicle_Tank_ValentineAA", "Vehicle_Tank_Wirbelwind" }
local AA_TANKS_PER_TEAM = 1

-- Tanker kits (only a crew kit gets a vehicle); SelectUnlockAssets refuses the other team's.
local TANKER_KITS = { "Gameplay/Kits/GERTanker", "Gameplay/Kits/UKTanker", "Gameplay/Kits/JPNTanker", "Gameplay/Kits/USPacificTanker" }

-- Squad call-ins: a spawner offering one isn't a deploy-screen spawner.
local CALL_INS = { "Sturmtiger", "ChurchillCrocodile", "Sherman_Calliope" }

local spawners = {}       -- VehicleSpawnerEntity handles, from the last scan
local seenSpawners = {}   -- uniqueId -> logged
local scanTimer = 0.0
local refused = {}        -- spawner uniqueId .. ":" .. team -> Clock.now it may be tried again
local pauseUntil = {}     -- team -> Clock.now
local pending = {}        -- bot -> "tank" / "plane" while its deploy is under way
local pendingAA = {}      -- bot -> true while an AA tank deploy is under way (cleared after Driving.Adopt)
local deployedAATanks = {} -- vehicle uniqueId -> teamId (counts uncrewed/abandoned AA tanks until destroyed)
local presentAAIds = {}   -- scratch set for pruning destroyed deployedAATanks entries
local planeTypeCache = {} -- controllableType -> bool (memoizes isPlane on the 64-player loop)
local occupied            -- (below)
local collect, start      -- (below)
local lastSpawners = nil
local isBotFn = nil

local levelStart = 0.0 -- (Clock.now at the level load: the refusal log's "s into the level")

function TankDeploys.Reset()
    spawners, scanTimer, refused, pauseUntil, pending, pendingAA, deployedAATanks, seenSpawners = {}, 0.0, {}, {}, {}, {}, {}, {}
    planeTypeCache = {}
    lastSpawners = nil
    planeSlotsByTeam = { [1] = 0, [2] = 0 }
    levelStart = Clock.now
end

local function isPlane(typeName)
    if not typeName or typeName == "" or typeName == "?" then
        return false
    end
    local cached = planeTypeCache[typeName]
    if cached ~= nil then
        return cached
    end
    local res = typeName:lower():find("airplane", 1, true) ~= nil
    planeTypeCache[typeName] = res
    return res
end

local function isHalftrack(typeName)
    return (typeName or ""):lower():find("halftrack", 1, true) ~= nil
end

local function allowedPlane(name)
    return name:lower():find("/vehicle_airplane_", 1, true) ~= nil
end

-- A plane's weapon parts by unlock name, best first (unmatched parts stay random). Fighters take cannons (light MGs
-- barely hurt planes); bombers take bombs, then cannons.
local FIGHTERS = { "spitfire", "bf-109", "corsair", "mustang", "zero" }
local FIGHTER_WEAPONS = { "4x20MM", "4xHispano", "2xHispanos", "MG151", "2x20MM", "MK108", "6xHMG", "4xHMG", "HMG" }
local BOMBER_WEAPONS = { "Bombs_4x500", "Bombs_8x250", "Bombs_4x50", "Bombs_500", "Bombs_2x1000", "Bombs_250", "250kg_Bomb", "Bombs",
    "4xHispano", "4x20MM", "2x20MM", "1x20mm", "HMG" }

local function planeWeapons(bundle)
    local name = (bundle or ""):lower()
    if not isPlane(name) then
        return nil
    end
    for _, fighter in ipairs(FIGHTERS) do
        if name:find(fighter, 1, true) then
            return FIGHTER_WEAPONS
        end
    end
    return BOMBER_WEAPONS
end

local function botTanks(team, isBot)
    local count = 0
    for _, v in ipairs(Vehicles.List()) do
        local mine = v.armour or isHalftrack(v.type)
        local driver = mine and v.entity.isValid and v.entity:GetPlayerInEntry(0)
        if driver and driver.teamId == team and isBot(driver) then
            count += 1
        end
    end
    for bot, pendingKind in pairs(pending) do
        if not bot.player.isValid then
            pending[bot] = nil -- (a removed bot)
        elseif bot.player.teamId == team and pendingKind == "tank" then
            count += 1
        end
    end
    return count
end

local function pilotingPlane(player)
    local vehicle = player.vehicle
    if not vehicle or not vehicle.isValid or player.controlledEntryId ~= 0 then
        return false
    end
    local typeName = vehicle.controllableType
    if not typeName or typeName == "" or typeName == "?" then
        local tracked = Vehicles.Find(vehicle.uniqueId)
        typeName = tracked and tracked.type
    end
    -- Vehicles.IsPlane identifies Airborne's transport spawns.
    return isPlane(typeName) and not Vehicles.IsPlane(typeName)
end

-- A successful deploy leaves pending before Vehicles.List refreshes. Read live pilot seats
-- during the existing player scan so the next bot in the same tick sees the occupied slot.
local function planesOpenFor(team, continuing)
    local free = planeSlotsByTeam[team] or 0
    if free <= 0 then
        return false
    end
    local hasHuman = false
    local humanFlying = false
    for _, player in ipairs(PlayerManager:GetPlayers()) do
        if player.isValid and player.teamId == team then
            local human = player.onlineId ~= 0
            hasHuman = hasHuman or human
            if pilotingPlane(player) then
                free -= 1
                humanFlying = humanFlying or human
            end
        end
    end
    -- A human pilot already occupies the reserved slot.
    if hasHuman and not humanFlying then
        free -= 1
    end
    for bot, kind in pairs(pending) do
        if not bot.player.isValid then
            pending[bot] = nil
            pendingAA[bot] = nil
        elseif bot ~= continuing and kind == "plane" and bot.player.teamId == team then
            free -= 1
        end
    end
    return free > 0
end

local function rescan(deltaTime)
    scanTimer -= deltaTime
    if scanTimer > 0 then
        return
    end
    scanTimer = SCAN
    spawners = {}
    local iterator = EntityManager:GetIterator("ServerBFSoldierSpawnEntity")
    local entity = iterator:Next()
    while entity do
        local spawner = VehicleSpawnerEntity(entity)
        if spawner and spawner.offersVehicles then
            -- A spawner offering a squad call-in is skipped whole.
            local all = spawner:GetVehicleBundles()
            local callIn = false
            for _, name in ipairs(all) do
                for _, mark in ipairs(CALL_INS) do
                    callIn = callIn or name:find(mark, 1, true) ~= nil
                end
            end
            if not callIn then
                table.insert(spawners, spawner)
            end
            if not seenSpawners[spawner.uniqueId] then
                seenSpawners[spawner.uniqueId] = true
                local short = {}
                for _, name in ipairs(all) do
                    table.insert(short, name:match("[^/]+$") or name)
                end
                Log.Limited("vehicle spawner", string.format("tank deploys: spawner %s%s offers %d: %s", tostring(spawner.uniqueId),
                    callIn and " (squad call-in, skipped)" or "", #all, table.concat(short, ", ")))
            end
        end
        entity = iterator:Next()
    end
    local count = { [1] = 0, [2] = 0 }
    local openCount = { [1] = 0, [2] = 0 }
    for _, spawner in ipairs(spawners) do
        if spawner.isValid then
            local asSpawn = SpawnEntity(spawner)
            local team = asSpawn and asSpawn.team
            -- Bundles identify factions, not owners. A deployed plane can disable its own spawner.
            if team == 1 or team == 2 then
                for _, name in ipairs(spawner:GetVehicleBundles(team) or {}) do
                    if allowedPlane(name) then
                        count[team] += 1
                        if asSpawn.isEnabled and spawner.canGiveVehicle then
                            openCount[team] += 1
                        end
                        break
                    end
                end
            end
        end
    end
    local owned1, owned2 = count[1], count[2]
    if GameMode.HasSectors() then
        for team = 1, 2 do
            count[team] = math.min(count[team], SECTOR_PLANE_LIMIT)
        end
    end
    if count[1] ~= planeSlotsByTeam[1] or count[2] ~= planeSlotsByTeam[2] then
        Log.Notice(string.format("plane slots: team 1 has %d, team 2 has %d (owned %d/%d, open %d/%d)",
            count[1], count[2], owned1, owned2, openCount[1], openCount[2]))
    end
    planeSlotsByTeam = count
    if #spawners ~= lastSpawners then
        lastSpawners = #spawners
        Log.Limited("vehicle spawners", string.format("tank deploys: %d spawner(s) offer vehicles", #spawners))
    end
end

local function isAATankBundle(name)
    for _, aa in ipairs(AA_TANKS) do
        if name:find(aa, 1, true) then
            return true
        end
    end
    return false
end

local function enemyPlaneActive(team)
    for _, v in ipairs(Vehicles.List()) do
        if v.airplane and v.crewTeam == 3 - team then
            return true
        end
    end
    return false
end

local function botAATanks(team)
    for k in pairs(presentAAIds) do
        presentAAIds[k] = nil
    end
    local count = 0
    for _, v in ipairs(Vehicles.List()) do
        if v.armour and TankGun.IsAAGun(v.type) then
            presentAAIds[v.id] = true
            if v.crewTeam == team or (v.crewTeam == 0 and deployedAATanks[v.id] == team) then
                count += 1
            end
        end
    end
    for id in pairs(deployedAATanks) do
        if not presentAAIds[id] then
            deployedAATanks[id] = nil
        end
    end
    for bot in pairs(pendingAA) do
        if not bot.player.isValid then
            pendingAA[bot] = nil
        elseif bot.player.teamId == team then
            count += 1
        end
    end
    return count
end

local function allowed(name)
    local lower = name:lower()
    if not (lower:find("/vehicle_tank_", 1, true) or lower:find("/vehicle_halftrack_", 1, true)) then
        return false
    end
    if isAATankBundle(name) then
        return false
    end
    for _, no in ipairs(NO_BOT) do
        if name:find(no, 1, true) then
            return false
        end
    end
    return true
end

local function selectKit(bot, kits, class)
    local rules = ServerRules.Get()
    if not ServerRules.KitAllowed(rules, class) then
        return nil
    end
    for _, name in ipairs(kits) do
        local container = ResourceManager:SearchForDataContainer(name)
        if container then
            local kit = VeniceSoldierCustomizationAsset(container)
            local plan = Loadout.Build(kit, class, false, rules)
            if plan and bot.player:SelectUnlockAssets(kit, {}, {}) then
                return kit, plan
            end
        end
    end
    return nil
end

-- A spawner with an empty vehicle on its spot refuses a deploy (result 2); skip it until a bot drives that one off.
-- 15 m because the spawn spot isn't on the spawner's origin.
local OCCUPIED_RANGE = 15.0
function occupied(spawner)
    local at = spawner.transform and spawner.transform.trans
    if not at then
        return false
    end
    for _, v in ipairs(Vehicles.List()) do
        if v.crewTeam == 0 and (v.position.x - at.x) ^ 2 + (v.position.z - at.z) ^ 2 < OCCUPIED_RANGE * OCCUPIED_RANGE then
            Stats.Add("tankDeploysSpawnerOccupied")
            return true
        end
    end
    return false
end

-- Once per tick.
function TankDeploys.Update(deltaTime)
    rescan(deltaTime)
end

local function tankLimit(team)
    local use = Behavior.For(team).vehicle
    return TANKS_PER_TEAM + math.round(use * (use > 0 and 2 or TANKS_PER_TEAM))
end

-- Whether this respawning bot should deploy a tank now. isBot(player): one of ours.
function TankDeploys.Wanted(bot, isBot)
    local team = bot.player.teamId
    -- (Not before the player's persistence data is in: a vehicle spawner refuses it until then, result 2.)
    if not bot.player.isPersistenceReady then
        Stats.Add("tankDeploysPersistenceWait")
        return false
    end
    -- Nor as its first spawn on the level: those are always refused (result 2) for an unknown reason; after one
    -- infantry life they work.
    if not bot.spawnedOnLevel then
        Stats.Add("tankDeploysFirstSpawnWait")
        return false
    end
    -- Fewer voluntary HQ deployments at low utilization. Do not cancel a deployment in flight.
    local use = Behavior.For(team).vehicle
    if use < 0 and math.random() >= 1 + use then
        return false
    end
    isBotFn = isBot -- Begin checks the tank count again.
    return #spawners > 0 and (pauseUntil[team] or 0) < Clock.now
        and (botTanks(team, isBot) < tankLimit(team) or (isBot ~= nil and planesOpenFor(team, nil)))
end

-- Starts a tank deploy for a dead bot: the tanker kit, a spawner and a bundle. True when one is under way
-- (TankDeploys.Continue finishes it); false leaves the bot to an infantry spawn.
function TankDeploys.Begin(bot)
    local player = bot.player
    local team = player.teamId
    local isBot = isBotFn
    local tanksOpen = not isBot or botTanks(team, isBot) < tankLimit(team)
    local planesOpen = isBot ~= nil and planesOpenFor(team, nil)
    local kind = planesOpen and (not tanksOpen or math.random() < 0.5) and "plane" or "tank"
    local options, skipped = collect(team, kind, player.id)
    if #options == 0 and kind == "plane" and tanksOpen then
        kind = "tank"
        options, skipped = collect(team, kind, player.id)
    elseif #options == 0 and kind == "tank" and planesOpen then
        kind = "plane"
        options, skipped = collect(team, kind, player.id)
    end
    return start(bot, kind, options, skipped)
end

-- The options open to team for a kind of deploy: (spawner, bundles) pairs, and why the others are out.
function collect(team, kind, playerId)
    local fits = kind == "plane" and allowedPlane or allowed
    local wantAA = kind == "tank" and enemyPlaneActive(team) and botAATanks(team) < AA_TANKS_PER_TEAM
    -- Spawners already claimed by another bot's pending deploy: don't overwrite its reservation.
    local claimed = {}
    for bot in pairs(pending) do
        if not bot.player.isValid then
            pending[bot] = nil
            pendingAA[bot] = nil
        elseif bot.tankDeploy and bot.tankDeploy.spawner and bot.tankDeploy.spawner.isValid then
            claimed[bot.tankDeploy.spawner.uniqueId] = true
        end
    end
    -- The options: (spawner, bundle) open to this team.
    local options = {}
    local skipped = {} -- (why each spawner is out, for the no-option line)
    for _, spawner in ipairs(spawners) do
        if spawner.isValid then
            local key = tostring(spawner.uniqueId) .. ":" .. team
            -- A disabled spawner (its flag not held) takes the selection but the deploy comes back 2, so skip it.
            -- (Nor a spawner on a walled-in deck spot: nothing it gives ever gets off the ship - Driving.Walled.)
            local at = spawner.transform and spawner.transform.trans
            local asSpawn = SpawnEntity(spawner)
            local isRefused = (refused[key] or 0) >= Clock.now
            local planeLost = kind == "plane" and Flying.LostOnSpawn(key)
            local holder = spawner.reservedBy
            local reservedOther = holder ~= nil and (not holder.isValid or holder.id ~= playerId)
            local alreadyClaimed = claimed[spawner.uniqueId] == true
            local wrongTeam = kind == "plane" and (not asSpawn or asSpawn.team ~= team)
            local isDisabled = asSpawn ~= nil and not asSpawn.isEnabled
            local isWalled = at ~= nil and Driving.Walled(at)
            local isOccupied = false
            -- (A plane's spawner isn't tested for a parked vehicle: other planes stand by on airfields.)
            if not isRefused and not planeLost and not reservedOther and not alreadyClaimed
                and not wrongTeam and spawner.canGiveVehicle and not isDisabled and not isWalled and kind ~= "plane" then
                isOccupied = occupied(spawner)
            end
            if not isRefused and not planeLost and not reservedOther and not alreadyClaimed
                and not wrongTeam and spawner.canGiveVehicle and not isOccupied and not isDisabled and not isWalled then
                local bundles, aaBundles = {}, {}
                for _, name in ipairs(spawner:GetVehicleBundles(team)) do
                    if wantAA and isAATankBundle(name) then
                        table.insert(aaBundles, name)
                    elseif fits(name) then
                        table.insert(bundles, name)
                    end
                end
                local chosen = #aaBundles > 0 and aaBundles or bundles
                if #chosen > 0 then
                    -- (Airfields lie outside the soldiers' combat area; planes have their own, larger one.)
                    table.insert(options, { spawner = spawner, bundles = chosen, key = key,
                        outside = kind ~= "plane" and at ~= nil and Game:IsOutsideCombatArea(at, team), at = at })
                else
                    table.insert(skipped, tostring(spawner.uniqueId) .. " no bundle")
                end
            else
                table.insert(skipped, tostring(spawner.uniqueId) .. " " .. (isRefused and "refused"
                    or planeLost and "plane lost on spawn"
                    or reservedOther and "reserved"
                    or alreadyClaimed and "claimed"
                    or wrongTeam and "wrong team"
                    or not spawner.canGiveVehicle and "can't give"
                    or isOccupied and "occupied"
                    or isDisabled and "disabled" or "walled"))
            end
        end
    end
    -- Only inside the team's combat area: one outside is a later sector's, and its crew dies as Deserters ~10 s later.
    local inside = {}
    for _, option in ipairs(options) do
        if not option.outside then
            table.insert(inside, option)
        end
    end
    if #inside < #options then
        Stats.Add("tankSpawnersOutsideArea_team" .. team)
        for _, option in ipairs(options) do
            if option.outside then
                table.insert(skipped, tostring(option.spawner.uniqueId) .. " outside")
                Log.Limited("tank spawner outside", string.format("tank deploys: spawner %s at [%.0f, %.0f, %.0f] is outside team %d's combat area, %d inside - skipped",
                    tostring(option.spawner.uniqueId), option.at.x, option.at.y, option.at.z, team, #inside))
            end
        end
        options = inside
    end
    return options, skipped
end

-- The selection itself: the kind's kit, then each option's spawner in random order.
function start(bot, kind, options, skipped)
    local player = bot.player
    local team = player.teamId
    -- (No pause for these two: the bot deploys on foot in the same attempt.)
    if #options == 0 then
        Stats.Add("tankDeploysNone")
        Stats.Add("tankDeploysNone_team" .. team)
        Log.Limited("tank deploy none", string.format("tank deploys: no spawner open to team %d for a %s - %s", team, kind, table.concat(skipped, ", ")))
        return false
    end
    local kit, plan = selectKit(bot, kind == "plane" and PILOT_KITS or TANKER_KITS, kind == "plane" and "Pilot" or "Tanker")
    if not kit then
        Log.Limited("tank no kit", string.format("tank deploys: no %s kit accepted for team %d", kind == "plane" and "pilot" or "tanker", team))
        return false
    end
    bot.kit = nil -- (the next infantry spawn picks a class kit again)
    -- Spawners in random order, a random bundle of the first that takes the selection. Ones that turned it away while
    -- another took it belong to another team or mode: skipped for this team for 60 s.
    local turnedAway, turnedAwayWhy = {}, {}
    while #options > 0 do
        local index = math.random(#options)
        local option = options[index]
        table.remove(options, index)
        local bundle = option.bundles[math.random(#option.bundles)]
        local selected, why = player:SelectVehicleSpawn(option.spawner, bundle)
        if selected then
            for _, key in ipairs(turnedAway) do
                refused[key] = Clock.now + 60
            end
            local isAA = kind == "tank" and isAATankBundle(bundle)
            bot.tankDeploy = { spawner = option.spawner, bundle = bundle, key = option.key, waited = 0.0, kind = kind, isAA = isAA,
                loadout = plan }
            pending[bot] = kind
            if isAA then
                pendingAA[bot] = true
                Stats.Add("aaTankDeploysStarted")
            end
            Stats.Add(kind == "plane" and "planeDeploysStarted" or "tankDeploysStarted")
            return true
        end
        table.insert(turnedAway, option.key)
        local asSpawn = SpawnEntity(option.spawner)
        table.insert(turnedAwayWhy, string.format("%s %s (team %s, enabled %s, can give %s)", tostring(option.spawner.uniqueId),
            tostring(why), asSpawn and tostring(asSpawn.team) or "?", asSpawn and tostring(asSpawn.isEnabled) or "?",
            tostring(option.spawner.canGiveVehicle)))
    end
    pauseUntil[team] = Clock.now + 5
    Stats.Add("tankDeploysRefused")
    Log.Limited("tank refused", string.format("tank deploys: no spawner took team %d's selection - paused 5 s: %s", team,
        table.concat(turnedAwayWhy, "; ")))
    return false
end

local function finish(bot)
    pending[bot] = nil
    pendingAA[bot] = nil
    bot.tankDeploy = nil
end

-- A deploy under way (bot.tankDeploy): spawns once the blueprint is in. True when the bot is now in its vehicle.
function TankDeploys.Continue(bot, deltaTime)
    local deploy = bot.tankDeploy
    local player = bot.player
    local short = deploy.bundle:match("[^/]+$") or deploy.bundle
    deploy.waited += deltaTime
    if not deploy.spawner.isValid or deploy.waited > READY_TIMEOUT then
        if deploy.spawner.isValid then
            player:CancelVehicleSpawn(deploy.spawner)
        end
        Stats.Add("tankDeploysTimedOut")
        Log.Limited("tank timeout", string.format("%s: %s blueprint never arrived in %.0f s - deploy dropped", bot.name, short, READY_TIMEOUT))
        pauseUntil[player.teamId] = Clock.now + 20
        finish(bot)
        return false
    end
    if deploy.waited < MIN_WAIT or not deploy.spawner.vehicleReady then
        return false
    end
    local holder = deploy.spawner.reservedBy
    local held = holder and holder.isValid and holder.id == player.id
    if deploy.kind == "plane" then
        -- Ownership and pilot counts can change during loading. Reserving a spawner can disable it.
        local spawn = SpawnEntity(deploy.spawner)
        if not spawn or spawn.team ~= player.teamId or not planesOpenFor(player.teamId, bot) then
            if held then
                player:CancelVehicleSpawn(deploy.spawner)
            end
            finish(bot)
            Stats.Add("planeDeploysCanceled")
            return false
        end
    end
    -- The spawner gives its vehicle only to the player holding its reservation (else result 2). Lost: select again
    -- and wait for the blueprint again.
    if not held then
        local selected, why = player:SelectVehicleSpawn(deploy.spawner, deploy.bundle)
        deploy.renewals = (deploy.renewals or 0) + 1
        Stats.Add(selected and "tankReservationsRenewed" or "tankReservationsLost")
        Log.Limited("tank reservation", string.format("%s: spawner %s no longer reserved for it (holder %s) - %s", bot.name,
            tostring(deploy.spawner.uniqueId), holder and holder.isValid and holder.name or "none", selected and "selected again" or ("lost: " .. tostring(why))))
        if not selected or deploy.renewals > 3 then
            refused[deploy.key] = Clock.now + 60
            player:CancelVehicleSpawn(deploy.spawner)
            finish(bot)
            return false
        end
        deploy.waited = 0.0
        return false
    end
    -- A round can change while the vehicle bundle is loading. Recheck applied rules before creating its crew.
    local rules = ServerRules.Get()
    local plan = deploy.loadout
    if not ServerRules.KitAllowed(rules, plan.class) then
        player:CancelVehicleSpawn(deploy.spawner)
        finish(bot)
        return false
    end
    if plan.snapshot.revision ~= rules.revision then
        plan = Loadout.Build(plan.kit, plan.class, false, rules)
        if not plan then
            player:CancelVehicleSpawn(deploy.spawner)
            finish(bot)
            return false
        end
        deploy.loadout = plan
    end
    local result, unlocks = player:SpawnInVehicle(deploy.spawner, deploy.bundle, planeWeapons(deploy.bundle))
    local vehicle = result == 0 and player.vehicle
    Log.Limited("tank deploy", string.format("%s: %s on team %d after %.1f s (%d loadout unlocks) -> result %d%s", bot.name, short,
        player.teamId, deploy.waited, unlocks or 0, result, vehicle and string.format(" (in %s, seat %s)", tostring(vehicle.controllableType):match("[^/]+$") or "?",
        tostring(player.controlledEntryId)) or ""))
    if result == 2 then
        refused[deploy.key] = Clock.now + 60
        -- Log what stands by the spawner when it refuses (a vehicle still on its spawn spot?).
        local at = deploy.spawner.transform and deploy.spawner.transform.trans
        local near, nearD = nil, math.huge
        for _, v in ipairs(at and Vehicles.List() or {}) do
            local dist = math.sqrt((v.position.x - at.x) ^ 2 + (v.position.z - at.z) ^ 2)
            if dist < nearD then
                near, nearD = v, dist
            end
        end
        -- (And soldiers: the spawn's area check counts every controllable within its SpawnAreaRadius, 2.5 m.)
        local soldierD, within5 = math.huge, 0
        for _, p in ipairs(at and PlayerManager:GetPlayers() or {}) do
            local s = p.soldier
            if s and s.isValid then
                local sp = s.worldTransform.trans
                local dist = math.sqrt((sp.x - at.x) ^ 2 + (sp.z - at.z) ^ 2)
                soldierD = math.min(soldierD, dist)
                within5 += dist < 5 and 1 or 0
            end
        end
        local asSpawn = SpawnEntity(deploy.spawner)
        Stats.Add(within5 > 0 and "tankRefusalsSoldierNear" or "tankRefusalsNoSoldierNear")
        -- (The spawn checks readable from here: persistence, give-check, blueprint, time into the level.)
        Log.Limited("tank spawner refused", string.format("%s: spawner %s at %s (enabled %s, can give %s, ready %s; persistence %s; %.0f s into the level) refused the %s - nearest vehicle %s, nearest soldier %.1f m (%d within 5 m)",
            bot.name, tostring(deploy.spawner.uniqueId), at and string.format("[%.0f, %.0f, %.0f]", at.x, at.y, at.z) or "?",
            asSpawn and tostring(asSpawn.isEnabled) or "?", tostring(deploy.spawner.canGiveVehicle), tostring(deploy.spawner.vehicleReady),
            tostring(player.isPersistenceReady), Clock.now - levelStart, short,
            near and string.format("%s %.1f m away (crew team %s)", (near.type or "?"):match("[^/]+$") or "?", nearD, tostring(near.crewTeam)) or "none",
            soldierD, within5))
    end
    if not vehicle or not player.soldier then
        finish(bot)
        Stats.Add("tankDeploysFailed")
        pauseUntil[player.teamId] = Clock.now + 20
        return false
    end
    Loadout.Apply(bot, player.soldier, deploy.loadout)
    bot.shipBorneAt = nil
    bot:ResetLife()
    Vehicles.Track(vehicle)
    if deploy.kind == "plane" then
        finish(bot)
        Stats.Add("planeDeploysSpawned")
        bot.kitClass = "Pilot"
        Flying.Adopt(bot, vehicle)
        if bot.flight then
            bot.flight.deployKey = deploy.key -- (Flying.LostOnSpawn)
        end
        return true
    end
    Stats.Add("tankDeploysSpawned")
    if deploy.isAA then
        deployedAATanks[vehicle.uniqueId] = player.teamId
        Stats.Add("aaTankDeploysSpawned")
    end
    bot.kitClass = "Tanker"
    Driving.Adopt(bot, vehicle)
    finish(bot)
    return true
end

-- The bot left (or the level ended) with a deploy under way.
function TankDeploys.Forget(bot)
    if bot.tankDeploy then
        if bot.player.isValid and bot.tankDeploy.spawner.isValid then
            bot.player:CancelVehicleSpawn(bot.tankDeploy.spawner)
        end
        finish(bot)
    end
end

return TankDeploys
